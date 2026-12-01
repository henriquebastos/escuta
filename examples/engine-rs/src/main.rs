//! Example external engine for vo. See README.md for the contract.

mod cli;
mod model;
mod output;
mod parakeet;
mod segmenter;

use std::io::{self, ErrorKind, Read, Write};
use std::process::ExitCode;
use std::time::Instant;

use cli::Command;
use parakeet::ParakeetRecognizer;
use segmenter::{Cut, Segmenter, SegmenterConfig, Utterance};

/// stderr is only for logs, and a closed stderr must not take the engine down.
macro_rules! log {
    ($prefix:expr, $($arg:tt)*) => {{
        let _ = writeln!(io::stderr(), "engine-rs[{}]: {}", $prefix, format_args!($($arg)*));
    }};
}

const EXIT_FATAL: u8 = 1;
const EXIT_USAGE: u8 = 2;

fn main() -> ExitCode {
    let options = match cli::parse(std::env::args().skip(1)) {
        Ok(Command::Run(options)) => options,
        Ok(Command::FetchModel) => return fetch_model(),
        Ok(Command::Help) => {
            println!("{}", cli::USAGE);
            return ExitCode::SUCCESS;
        }
        Err(message) => {
            let _ = writeln!(io::stderr(), "engine-rs: {message}\n\n{}", cli::USAGE);
            return ExitCode::from(EXIT_USAGE);
        }
    };
    let channel = options.channel.as_str();
    for (key, value) in &options.ignored {
        log!(channel, "ignoring unknown option --{key} {value}");
    }
    log!(
        channel,
        "--lang {} is not passed to the model, Parakeet v3 takes no language input",
        options.lang
    );

    let hub = model::hub_cache_dir(&model::HubEnv::from_process());
    let Some(model_dir) = model::model_dir(
        options.model,
        std::env::var_os(model::MODEL_ENV),
        hub.as_deref(),
    ) else {
        log!(
            channel,
            "no model directory, pass --model, set ${} or set $HF_HUB_CACHE or $HOME",
            model::MODEL_ENV
        );
        return ExitCode::from(EXIT_FATAL);
    };
    let started = Instant::now();
    let mut recognizer = match ParakeetRecognizer::load(&model_dir) {
        Ok(recognizer) => recognizer,
        Err(error) => {
            log!(channel, "cannot load the model: {error}");
            log!(
                channel,
                "run engine-rs --fetch-model to download it, or pass --model or set ${}",
                model::MODEL_ENV
            );
            return ExitCode::from(EXIT_FATAL);
        }
    };
    let loaded = started.elapsed();
    if let Err(error) = recognizer.warm_up() {
        log!(channel, "warm-up failed: {error}");
        return ExitCode::from(EXIT_FATAL);
    }
    log!(
        channel,
        "model {} loaded in {} ms, warm-up {} ms",
        model_dir.display(),
        loaded.as_millis(),
        (started.elapsed() - loaded).as_millis()
    );

    match run(channel, &mut recognizer) {
        Ok(()) => ExitCode::SUCCESS,
        // The reader of stdout is gone, so there is nobody left to tell.
        Err(Failure::StdoutClosed) => ExitCode::SUCCESS,
        Err(Failure::Fatal(message)) => {
            log!(channel, "{message}");
            ExitCode::from(EXIT_FATAL)
        }
    }
}

/// Prints the snapshot path on stdout, so a script can capture it, and
/// everything else on stderr.
fn fetch_model() -> ExitCode {
    let Some(hub) = model::hub_cache_dir(&model::HubEnv::from_process()) else {
        let _ = writeln!(
            io::stderr(),
            "engine-rs: set $HF_HUB_CACHE or $HOME to place the Hugging Face cache"
        );
        return ExitCode::from(EXIT_FATAL);
    };
    match model::fetch(&hub) {
        Ok(snapshot) => {
            println!("{}", snapshot.display());
            ExitCode::SUCCESS
        }
        Err(error) => {
            let _ = writeln!(
                io::stderr(),
                "engine-rs: fetching the model failed: {error}"
            );
            ExitCode::from(EXIT_FATAL)
        }
    }
}

enum Failure {
    StdoutClosed,
    Fatal(String),
}

fn run(channel: &str, recognizer: &mut ParakeetRecognizer) -> Result<(), Failure> {
    let mut segmenter = Segmenter::new(SegmenterConfig::live());
    let mut stdin = io::stdin().lock();
    let mut stdout = io::stdout().lock();
    // The model is loaded and warm, so vo can start its translation warm-up
    // without competing with ours.
    write_line(&mut stdout, output::READY_LINE)?;
    // 4096 bytes is 128 ms of audio, and read returns early with whatever
    // the pipe holds, so this does not add latency.
    let mut buffer = [0u8; 4096];
    let mut first_input: Option<Instant> = None;
    loop {
        let read = match stdin.read(&mut buffer) {
            Ok(0) => break,
            Ok(read) => read,
            Err(error) if error.kind() == ErrorKind::Interrupted => continue,
            Err(error) => return Err(Failure::Fatal(format!("reading stdin failed: {error}"))),
        };
        let first_input = *first_input.get_or_insert_with(Instant::now);
        let utterances = segmenter
            .feed(&buffer[..read], recognizer)
            .map_err(|e| Failure::Fatal(format!("transcription failed: {e}")))?;
        for utterance in &utterances {
            emit(&mut stdout, channel, utterance, Some(first_input))?;
        }
    }
    if segmenter.has_odd_byte() {
        log!(
            channel,
            "stdin ended inside a sample, dropping its last byte"
        );
    }
    let last = segmenter
        .finish(recognizer)
        .map_err(|e| Failure::Fatal(format!("transcription failed: {e}")))?;
    if let Some(utterance) = &last {
        emit(&mut stdout, channel, utterance, None)?;
    }
    Ok(())
}

fn emit(
    stdout: &mut impl Write,
    channel: &str,
    utterance: &Utterance,
    first_input: Option<Instant>,
) -> Result<(), Failure> {
    for segment in &utterance.segments {
        write_line(stdout, &output::json_line(segment))?;
    }
    trace(channel, utterance, first_input);
    Ok(())
}

fn write_line(stdout: &mut impl Write, line: &str) -> Result<(), Failure> {
    stdout
        .write_all(line.as_bytes())
        .and_then(|()| stdout.flush())
        .map_err(|error| match error.kind() {
            ErrorKind::BrokenPipe => Failure::StdoutClosed,
            _ => Failure::Fatal(format!("writing stdout failed: {error}")),
        })
}

/// One stderr line per utterance. `est_live_ms` is the silence the VAD waited
/// for plus the recognizer time, the end-of-speech-to-line latency a live
/// stream would see. `lag_ms` measures the same from the wall clock and is
/// only meaningful when stdin is paced at real time from the first byte.
fn trace(channel: &str, utterance: &Utterance, first_input: Option<Instant>) {
    let wait = utterance.decided_at - utterance.speech_end;
    let asr = utterance.recognize_time.as_secs_f64();
    let lag = match (utterance.cut, first_input) {
        (Cut::EndOfInput, _) | (_, None) => String::new(),
        (_, Some(first)) => {
            let lag = first.elapsed().as_secs_f64() - utterance.speech_end;
            format!(" lag_ms={:.0}", lag * 1000.0)
        }
    };
    log!(
        channel,
        "utterance cut={} audio={:.3}-{:.3} speech_end={:.3} lines={} timing={:?} wait_ms={:.0} asr_ms={:.0} est_live_ms={:.0}{}",
        utterance.cut.as_str(),
        utterance.start,
        utterance.end,
        utterance.speech_end,
        utterance.segments.len(),
        utterance.timing,
        wait * 1000.0,
        asr * 1000.0,
        (wait + asr) * 1000.0,
        lag
    );
}
