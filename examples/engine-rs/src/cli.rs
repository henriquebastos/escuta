//! Parses `--channel mic|speaker|file --lang <bcp47> [--model <dir>]`, in any
//! order. Unknown `--key value` pairs are kept aside so main can log and
//! skip them, because vo may pass engine options that way later.

use std::ffi::OsString;
use std::path::PathBuf;

pub const USAGE: &str = "usage: engine-rs --channel mic|speaker|file --lang <bcp47> [--model <dir>]

Reads 16 kHz mono s16le PCM on stdin and writes one JSON line per finalized
segment on stdout, after one {\"ready\":true} line once the model is
loaded. --model defaults to $VO_ENGINE_RS_MODEL, then to
models/parakeet-tdt-0.6b-v3-int8 next to the crate's Cargo.toml.";

pub const MODEL_ENV: &str = "VO_ENGINE_RS_MODEL";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Channel {
    Mic,
    Speaker,
    /// vo's `--input` mode.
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

#[derive(Debug, PartialEq)]
pub struct Options {
    pub channel: Channel,
    pub lang: String,
    pub model: Option<PathBuf>,
    pub ignored: Vec<(String, String)>,
}

#[derive(Debug, PartialEq)]
pub enum Command {
    Run(Options),
    Help,
}

pub fn parse(args: impl IntoIterator<Item = String>) -> Result<Command, String> {
    let mut channel = None;
    let mut lang = None;
    let mut model = None;
    let mut ignored = Vec::new();
    let mut args = args.into_iter();
    while let Some(arg) = args.next() {
        if arg == "-h" || arg == "--help" {
            return Ok(Command::Help);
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
            "model" => model = Some(PathBuf::from(value)),
            _ => ignored.push((key, value)),
        }
    }
    Ok(Command::Run(Options {
        channel: channel.ok_or("--channel is required")?,
        lang: lang.ok_or("--lang is required")?,
        model,
        ignored,
    }))
}

/// `--model`, else the environment variable, else the directory that
/// `scripts/fetch-model.sh` fills.
pub fn model_dir(flag: Option<PathBuf>, env: Option<OsString>) -> PathBuf {
    flag.or_else(|| env.filter(|v| !v.is_empty()).map(PathBuf::from))
        .unwrap_or_else(|| {
            PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("models/parakeet-tdt-0.6b-v3-int8")
        })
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
            Command::Help => panic!("expected options"),
        }
    }

    #[test]
    fn flags_are_accepted_in_any_order() {
        let a = run(&["--channel", "mic", "--lang", "pt-BR"]);
        let b = run(&["--lang", "pt-BR", "--channel", "mic"]);
        assert_eq!(a, b);
        assert_eq!(a.channel, Channel::Mic);
        assert_eq!(a.lang, "pt-BR");
        assert_eq!(a.model, None);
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
    fn model_dir_prefers_flag_then_env_then_crate() {
        let env = Some(OsString::from("/env"));
        assert_eq!(
            model_dir(Some("/flag".into()), env.clone()),
            PathBuf::from("/flag")
        );
        assert_eq!(model_dir(None, env), PathBuf::from("/env"));
        let fallback = model_dir(None, Some(OsString::new()));
        assert!(fallback.ends_with("models/parakeet-tdt-0.6b-v3-int8"));
        assert!(fallback.starts_with(env!("CARGO_MANIFEST_DIR")));
    }
}
