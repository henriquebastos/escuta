//! Example external engine for Escuta. See README.md for the contract.

mod cli;
mod model;
mod output;
mod parakeet;
mod segmenter;
mod utterance;
mod whisper;

use std::io::{self, ErrorKind, Read, Write};
use std::path::Path;
use std::process::ExitCode;
use std::time::Instant;

use cli::{Command, Mode, Options};
use model::Asr;
use parakeet::ParakeetRecognizer;
use segmenter::{BoxError, Cut, Recognizer, Segmenter, SegmenterConfig, Utterance};
use whisper::WhisperRecognizer;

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
        Ok(Command::FetchModel(asr)) => return fetch_model(asr),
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

    let hub = model::hub_cache_dir(&model::HubEnv::from_process());
    let env = options.asr.model_env();
    let Some(model_path) = model::model_path(
        options.asr,
        options.model.clone(),
        std::env::var_os(env),
        hub.as_deref(),
    ) else {
        log!(
            channel,
            "no model path, pass --model, set ${env} or set $HF_HUB_CACHE or $HOME"
        );
        return ExitCode::from(EXIT_FATAL);
    };
    let started = Instant::now();
    let mut recognizer = match load(channel, &options, &model_path) {
        Ok(recognizer) => recognizer,
        Err(error) => {
            log!(channel, "cannot load the model: {error}");
            log!(
                channel,
                "run {} to download it, or pass --model or set ${env}",
                options.asr.fetch_command()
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
        model_path.display(),
        loaded.as_millis(),
        (started.elapsed() - loaded).as_millis()
    );

    let result = match options.mode {
        Mode::Stream => run(channel, recognizer.as_mut()),
        Mode::Utterance => run_utterances(channel, recognizer.as_mut()),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        // The reader of stdout is gone, so there is nobody left to tell.
        Err(Failure::StdoutClosed) => ExitCode::SUCCESS,
        Err(Failure::Fatal(message)) => {
            log!(channel, "{message}");
            ExitCode::from(EXIT_FATAL)
        }
    }
}

fn load(channel: &str, options: &Options, path: &Path) -> Result<Box<dyn Recognizer>, BoxError> {
    match options.asr {
        Asr::Parakeet => {
            log!(
                channel,
                "--lang {} is not passed to the model, Parakeet v3 takes no language input",
                options.lang
            );
            Ok(Box::new(ParakeetRecognizer::load(path)?))
        }
        Asr::Whisper(_) => {
            whisper::route_logs();
            let language = match whisper::language(&options.lang) {
                whisper::Language::Known(code) => {
                    log!(channel, "Whisper decodes --lang {} as {code}", options.lang);
                    Some(code)
                }
                whisper::Language::Undetermined => {
                    log!(
                        channel,
                        "Whisper detects the language of each utterance, which costs one more encoder run"
                    );
                    None
                }
                whisper::Language::Unknown => {
                    log!(
                        channel,
                        "Whisper has no language {}, so it detects the language of each utterance",
                        options.lang
                    );
                    None
                }
            };
            let recognizer = WhisperRecognizer::load(path, language)?;
            let encoder = model::coreml_encoder_path(path);
            if !encoder.is_dir() {
                log!(
                    channel,
                    "no Core ML encoder at {}, the encoder runs on the GPU",
                    encoder.display()
                );
            }
            Ok(Box::new(recognizer))
        }
    }
}

/// Prints the model path on stdout, so a script can capture it, and
/// everything else on stderr.
fn fetch_model(asr: Asr) -> ExitCode {
    let Some(hub) = model::hub_cache_dir(&model::HubEnv::from_process()) else {
        let _ = writeln!(
            io::stderr(),
            "engine-rs: set $HF_HUB_CACHE or $HOME to place the Hugging Face cache"
        );
        return ExitCode::from(EXIT_FATAL);
    };
    let fetched = model::fetch(&hub, asr).and_then(|path| match asr {
        Asr::Parakeet => Ok(path),
        Asr::Whisper(_) => compile_encoder(&path).map(|()| path),
    });
    match fetched {
        Ok(path) => {
            println!("{}", path.display());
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

/// Core ML compiles the encoder for the Neural Engine the first time a binary
/// loads it, 40 s to 2 min for large-v3-turbo on an M3 Pro, and caches the result
/// per binary. Loading here once keeps that out of the first run, where Escuta
/// starts both channels at the same time.
fn compile_encoder(path: &Path) -> Result<(), BoxError> {
    whisper::route_logs();
    let _ = writeln!(
        io::stderr(),
        "engine-rs: loading {} once, the first load compiles the Core ML encoder",
        path.display()
    );
    let started = Instant::now();
    WhisperRecognizer::load(path, Some("en"))?.warm_up()?;
    let _ = writeln!(
        io::stderr(),
        "engine-rs: loaded and warmed up in {} ms",
        started.elapsed().as_millis()
    );
    Ok(())
}

enum Failure {
    StdoutClosed,
    Fatal(String),
}

impl From<String> for Failure {
    fn from(message: String) -> Self {
        Failure::Fatal(message)
    }
}

/// Escuta cuts the utterances (`--mode utterance`), so the energy VAD does not run
/// and each record is recognized whole.
fn run_utterances(channel: &str, recognizer: &mut dyn Recognizer) -> Result<(), Failure> {
    let mut stdout = io::stdout().lock();
    write_line(&mut stdout, output::READY_LINE)?;
    utterance::run(
        io::stdin().lock(),
        recognizer,
        |line| write_line(&mut stdout, line),
        |answered| {
            log!(
                channel,
                "utterance audio={:.3}-{:.3} samples={} heard={} asr_ms={:.0}",
                answered.record_start,
                answered.record_end,
                answered.samples,
                answered.segment.is_some(),
                answered.recognize_time.as_secs_f64() * 1000.0
            );
        },
    )
}

fn run(channel: &str, recognizer: &mut dyn Recognizer) -> Result<(), Failure> {
    let mut segmenter = Segmenter::new(SegmenterConfig::live());
    let mut stdin = io::stdin().lock();
    let mut stdout = io::stdout().lock();
    // The model is loaded and warm, so Escuta can start its translation warm-up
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
