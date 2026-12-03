//! Parses `--channel mic|speaker|file --lang <bcp47> [--mode stream|utterance]
//! [--asr parakeet|whisper] [--whisper-model <name>] [--model <path>]`, in any
//! order, or
//! `--fetch-model` with only the model choice. Unknown `--key value` pairs are
//! kept aside so main can log and skip them, because Escuta may pass engine
//! options that way later.

use std::path::PathBuf;

use crate::model::{self, Asr};

pub const USAGE: &str = "usage: engine-rs --channel mic|speaker|file --lang <bcp47> [--mode stream|utterance]
                 [--asr parakeet|whisper] [--whisper-model <name>] [--model <path>]
       engine-rs --fetch-model [--asr parakeet|whisper] [--whisper-model <name>]

Reads 16 kHz mono s16le PCM on stdin and writes one JSON line per finalized
segment on stdout, after one {\"ready\":true} line once the model is
loaded.

--mode stream (the default) cuts the PCM stream into utterances with an energy
VAD. --mode utterance takes Escuta's utterances instead, each one a JSON header
line {\"start\":S,\"end\":E,\"samples\":N} and N samples, and answers each
with exactly one JSON line.

--asr picks the recognizer, parakeet (the default, Parakeet TDT 0.6b v3 int8
ONNX on the CPU) or whisper (whisper.cpp, on the GPU and the Neural Engine).
--whisper-model picks the Whisper model, one of base, base-q5_1, small,
small-q5_1, large-v3-turbo, large-v3-turbo-q8_0 and large-v3-turbo-q5_0 (the
default). --lang und makes Whisper detect the language of each utterance.

--model is Parakeet's model folder or Whisper's model file. It defaults to
$ENGINE_RS_MODEL for Parakeet and $ENGINE_RS_WHISPER_MODEL for Whisper,
then to the pinned snapshot of istupakov/parakeet-tdt-0.6b-v3-onnx or
ggerganov/whisper.cpp in the Hugging Face cache ($HF_HUB_CACHE, else
$HF_HOME/hub, else $XDG_CACHE_HOME/huggingface/hub, else
~/.cache/huggingface/hub).

--fetch-model downloads the chosen model into that cache, checks its SHA-256
sums, and prints its path. For Whisper it also unpacks the Core ML encoder and
loads the model once. A run never downloads.";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Channel {
    Mic,
    Speaker,
    /// Escuta's `--input` mode.
    File,
}

impl Channel {
    pub fn as_str(self) -> &'static str {
        match self {
            Channel::Mic => "mic",
            Channel::Speaker => "speaker",
            Channel::File => "file",
        }
    }
}

/// How stdin is framed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    /// Continuous PCM, cut by the engine's own VAD.
    Stream,
    /// Escuta's framed utterances, one answer line each.
    Utterance,
}

#[derive(Debug, PartialEq)]
pub struct Options {
    pub channel: Channel,
    pub lang: String,
    pub mode: Mode,
    pub asr: Asr,
    pub model: Option<PathBuf>,
    pub ignored: Vec<(String, String)>,
}

#[derive(Debug, PartialEq)]
pub enum Command {
    Run(Options),
    FetchModel(Asr),
    Help,
}

pub fn parse(args: impl IntoIterator<Item = String>) -> Result<Command, String> {
    let mut fetch = false;
    let mut channel = None;
    let mut lang = None;
    let mut mode = Mode::Stream;
    let mut asr = None;
    let mut whisper_model = None;
    let mut model = None;
    let mut ignored = Vec::new();
    let mut args = args.into_iter();
    while let Some(arg) = args.next() {
        if arg == "-h" || arg == "--help" {
            return Ok(Command::Help);
        }
        if arg == "--fetch-model" {
            fetch = true;
            continue;
        }
        let Some(flag) = arg.strip_prefix("--") else {
            return Err(format!("unexpected argument '{arg}'"));
        };
        let (key, value) = match flag.split_once('=') {
            Some((key, value)) => (key.to_string(), value.to_string()),
            None => {
                let value = args.next().filter(|v| !v.starts_with("--"));
                let value = value.ok_or_else(|| format!("--{flag} needs a value"))?;
                (flag.to_string(), value)
            }
        };
        match key.as_str() {
            "channel" => {
                channel = Some(match value.as_str() {
                    "mic" => Channel::Mic,
                    "speaker" => Channel::Speaker,
                    "file" => Channel::File,
                    _ => return Err(format!("--channel must be mic, speaker or file, not '{value}'")),
                })
            }
            "lang" if value.trim().is_empty() => return Err("--lang is empty".into()),
            "lang" => lang = Some(value),
            "mode" => {
                mode = match value.as_str() {
                    "stream" => Mode::Stream,
                    "utterance" => Mode::Utterance,
                    _ => return Err(format!("--mode must be stream or utterance, not '{value}'")),
                }
            }
            "asr" => asr = Some(value),
            "whisper-model" => whisper_model = Some(value),
            "model" => model = Some(PathBuf::from(value)),
            _ => ignored.push((key, value)),
        }
    }
    let asr = resolve_asr(asr.as_deref(), whisper_model.as_deref())?;
    if fetch {
        if channel.is_some() || lang.is_some() || model.is_some() || mode != Mode::Stream || !ignored.is_empty() {
            return Err("--fetch-model takes no argument but --asr and --whisper-model".into());
        }
        return Ok(Command::FetchModel(asr));
    }
    Ok(Command::Run(Options {
        channel: channel.ok_or("--channel is required")?,
        lang: lang.ok_or("--lang is required")?,
        mode,
        asr,
        model,
        ignored,
    }))
}

/// `--whisper-model` is checked even with Parakeet, so a typo shows at once,
/// but is otherwise unused, so a config that names one can still switch
/// `--asr` back.
fn resolve_asr(asr: Option<&str>, whisper_model: Option<&str>) -> Result<Asr, String> {
    let name = whisper_model.unwrap_or(model::DEFAULT_WHISPER_MODEL);
    let whisper = model::whisper_model(name).ok_or_else(|| {
        let names: Vec<&str> = model::WHISPER_MODELS.iter().map(|m| m.name).collect();
        format!(
            "--whisper-model must be one of {}, not '{name}'",
            names.join(", ")
        )
    })?;
    match asr.unwrap_or("parakeet") {
        "parakeet" => Ok(Asr::Parakeet),
        "whisper" => Ok(Asr::Whisper(whisper)),
        other => Err(format!("--asr must be parakeet or whisper, not '{other}'")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    fn run(list: &[&str]) -> Options {
        match parse(args(list)).unwrap() {
            Command::Run(options) => options,
            other => panic!("expected options, got {other:?}"),
        }
    }

    #[test]
    fn flags_are_accepted_in_any_order() {
        let a = run(&["--channel", "mic", "--lang", "pt-BR"]);
        let b = run(&["--lang", "pt-BR", "--channel", "mic"]);
        assert_eq!(a, b);
        assert_eq!(a.channel, Channel::Mic);
        assert_eq!(a.lang, "pt-BR");
        assert_eq!(a.asr, Asr::Parakeet);
        assert_eq!(a.model, None);
        assert_eq!(a.mode, Mode::Stream);
    }

    #[test]
    fn mode_utterance_is_taken() {
        let o = run(&["--channel", "file", "--lang", "und", "--mode", "utterance", "--asr", "whisper"]);
        assert_eq!(o.mode, Mode::Utterance);
        assert!(o.ignored.is_empty());
        assert_eq!(run(&["--mode=stream", "--channel", "mic", "--lang", "und"]).mode, Mode::Stream);
    }

    #[test]
    fn asr_and_whisper_model_pick_the_recognizer() {
        let o = run(&["--channel", "mic", "--lang", "und", "--asr", "whisper"]);
        assert_eq!(
            o.asr,
            Asr::Whisper(model::whisper_model(model::DEFAULT_WHISPER_MODEL).unwrap())
        );
        let o = run(&[
            "--whisper-model=small",
            "--asr=whisper",
            "--channel=mic",
            "--lang=und",
        ]);
        assert_eq!(o.asr, Asr::Whisper(model::whisper_model("small").unwrap()));
        assert!(o.ignored.is_empty());
        let o = run(&["--asr", "parakeet", "--whisper-model", "small", "--channel", "mic", "--lang", "und"]);
        assert_eq!(o.asr, Asr::Parakeet);
    }

    #[test]
    fn unknown_pairs_are_kept_aside() {
        let o = run(&[
            "--beam",
            "4",
            "--channel",
            "speaker",
            "--x=y",
            "--lang",
            "und",
        ]);
        assert_eq!(o.channel, Channel::Speaker);
        assert_eq!(
            o.ignored,
            [("beam".into(), "4".into()), ("x".into(), "y".into())]
        );
    }

    #[test]
    fn file_channel_is_accepted() {
        let o = run(&["--channel", "file", "--lang", "und"]);
        assert_eq!(o.channel, Channel::File);
        assert_eq!(o.channel.as_str(), "file");
    }

    #[test]
    fn model_flag_is_taken() {
        let o = run(&["--model", "/m", "--channel", "mic", "--lang", "en-US"]);
        assert_eq!(o.model, Some(PathBuf::from("/m")));
    }

    #[test]
    fn bad_usage_is_an_error() {
        for list in [
            &["--channel", "mic"][..],
            &["--lang", "en-US"],
            &["--channel", "both", "--lang", "en-US"],
            &["--channel", "--lang", "en-US"],
            &["--channel", "mic", "--lang"],
            &["--channel", "mic", "--lang", ""],
            &["mic", "--channel", "mic", "--lang", "en-US"],
            &["--channel", "mic", "--lang", "en-US", "--asr", "vosk"],
            &["--channel", "mic", "--lang", "en-US", "--asr", "whisper", "--whisper-model", "large"],
            &["--channel", "mic", "--lang", "en-US", "--whisper-model", "tiny"],
            &["--channel", "mic", "--lang", "en-US", "--mode", "batch"],
        ] {
            assert!(parse(args(list)).is_err(), "{list:?}");
        }
    }

    #[test]
    fn help_wins() {
        assert_eq!(
            parse(args(&["--channel", "mic", "-h"])).unwrap(),
            Command::Help
        );
    }

    #[test]
    fn fetch_model_takes_only_the_model_choice() {
        assert_eq!(
            parse(args(&["--fetch-model"])).unwrap(),
            Command::FetchModel(Asr::Parakeet)
        );
        assert_eq!(
            parse(args(&["--asr", "whisper", "--fetch-model", "--whisper-model", "base"])).unwrap(),
            Command::FetchModel(Asr::Whisper(model::whisper_model("base").unwrap()))
        );
        for list in [
            &["--fetch-model", "--model", "/m"][..],
            &["--channel", "mic", "--lang", "en-US", "--fetch-model"],
            &["--fetch-model", "--beam", "4"],
            &["--fetch-model", "--mode", "utterance"],
            &["--fetch-model", "--asr", "whisper", "--whisper-model", "huge"],
        ] {
            assert!(parse(args(list)).is_err(), "{list:?}");
        }
    }
}
