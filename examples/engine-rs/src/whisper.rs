//! The `Recognizer` over OpenAI Whisper, run by whisper.cpp through
//! whisper-rs. On macOS the encoder runs on the Neural Engine through Core ML
//! when its `-encoder.mlmodelc` folder sits next to the model file, and on the
//! GPU through Metal otherwise. The decoder always runs on the GPU.

use std::ffi::{c_char, c_void, CStr};
use std::io::{self, Write};
use std::path::Path;

use whisper_rs::whisper_rs_sys::{
    self, ggml_log_level, ggml_log_level_GGML_LOG_LEVEL_CONT, ggml_log_level_GGML_LOG_LEVEL_WARN,
};
use whisper_rs::{
    FullParams, SamplingStrategy, WhisperContext, WhisperContextParameters, WhisperState,
};

use crate::segmenter::{BoxError, Piece, Recognizer};

/// What `--lang` means to Whisper.
#[derive(Debug, PartialEq)]
pub enum Language {
    /// A language Whisper knows, as its code.
    Known(&'static str),
    /// `und`, so Whisper detects the language of each utterance.
    Undetermined,
    /// A language Whisper does not know, so it detects one instead.
    Unknown,
}

/// Whisper takes the primary subtag of the BCP-47 tag, so `pt-BR` is `pt`.
pub fn language(lang: &str) -> Language {
    let primary = lang
        .split(['-', '_'])
        .next()
        .unwrap_or_default()
        .to_ascii_lowercase();
    if primary == "und" {
        return Language::Undetermined;
    }
    match whisper_rs::get_lang_id(&primary).and_then(whisper_rs::get_lang_str) {
        Some(code) => Language::Known(code),
        None => Language::Unknown,
    }
}

/// whisper.cpp and ggml print every load step and every timing to stderr,
/// which Escuta would forward line by line, so only warnings and errors pass.
pub fn route_logs() {
    // SAFETY: the callback is a plain function that only reads the C string
    // it is given, and it needs no user data.
    unsafe {
        whisper_rs_sys::whisper_log_set(Some(log_warnings), std::ptr::null_mut());
        whisper_rs_sys::ggml_log_set(Some(log_warnings), std::ptr::null_mut());
    }
}

unsafe extern "C" fn log_warnings(level: ggml_log_level, text: *const c_char, _: *mut c_void) {
    // CONT continues the previous line, whatever its level was.
    if text.is_null()
        || level < ggml_log_level_GGML_LOG_LEVEL_WARN
        || level == ggml_log_level_GGML_LOG_LEVEL_CONT
    {
        return;
    }
    // SAFETY: whisper.cpp and ggml pass a NUL-terminated string.
    let text = unsafe { CStr::from_ptr(text) }.to_string_lossy();
    let _ = writeln!(io::stderr(), "engine-rs[whisper]: {}", text.trim_end());
}

pub struct WhisperRecognizer {
    state: WhisperState,
    /// None detects the language of each utterance and reports it.
    language: Option<&'static str>,
}

impl WhisperRecognizer {
    pub fn load(model: &Path, language: Option<&'static str>) -> Result<Self, BoxError> {
        if !model.is_file() {
            return Err(format!("{} is not a file", model.display()).into());
        }
        let path = model
            .to_str()
            .ok_or_else(|| format!("{} is not valid UTF-8", model.display()))?;
        let mut params = WhisperContextParameters::default();
        // About 20% faster per utterance on Metal, measured on an M3 Pro.
        params.flash_attn(true);
        let context = WhisperContext::new_with_params(path, params)?;
        let state = context.create_state()?;
        Ok(WhisperRecognizer { state, language })
    }
}

impl Recognizer for WhisperRecognizer {
    fn recognize(&mut self, samples: &[f32]) -> Result<Vec<Piece>, BoxError> {
        // Greedy is whisper.cpp's default. Beam search, which transcribe-rs's
        // WhisperEngine fixes at 3, costs 4 to 9% more per utterance here.
        let mut params = FullParams::new(SamplingStrategy::Greedy { best_of: 1 });
        params.set_language(Some(self.language.unwrap_or("auto")));
        params.set_print_progress(false);
        params.set_print_realtime(false);
        params.set_print_timestamps(false);
        params.set_suppress_nst(true);
        self.state.full(params, samples)?;

        // The segment texts are joined as bytes, because a character can be
        // split across two segments.
        let mut bytes = Vec::new();
        let mut span: Option<(f64, f64)> = None;
        for segment in self.state.as_iter() {
            bytes.extend_from_slice(segment.to_bytes()?);
            let start = segment.start_timestamp() as f64 / 100.0;
            let end = segment.end_timestamp() as f64 / 100.0;
            span = Some(span.map_or((start, end), |(first, _)| (first, end)));
        }
        let text = String::from_utf8_lossy(&bytes);
        let (Some((start, end)), false) = (span, text.trim().is_empty()) else {
            return Ok(Vec::new());
        };
        let lang = match self.language {
            Some(_) => None,
            None => {
                whisper_rs::get_lang_str(self.state.full_lang_id_from_state()).map(String::from)
            }
        };
        // Whisper splits an utterance at its own timestamps, often inside a
        // sentence, so the utterance stays one line as with Parakeet.
        Ok(vec![Piece {
            start,
            end,
            text: text.trim().to_string(),
            lang,
        }])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_primary_subtag_is_the_whisper_language() {
        assert_eq!(language("pt-BR"), Language::Known("pt"));
        assert_eq!(language("EN_us"), Language::Known("en"));
        assert_eq!(language("ja"), Language::Known("ja"));
        assert_eq!(language("yue-Hant-HK"), Language::Known("yue"));
    }

    #[test]
    fn und_detects_the_language() {
        assert_eq!(language("und"), Language::Undetermined);
        assert_eq!(language("UND"), Language::Undetermined);
    }

    #[test]
    fn a_language_whisper_lacks_is_unknown() {
        assert_eq!(language("tlh"), Language::Unknown);
        assert_eq!(language("auto"), Language::Unknown);
    }
}
