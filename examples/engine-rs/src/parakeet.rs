//! The `Recognizer` over transcribe-rs's Parakeet TDT v3 ONNX model, run by
//! ONNX Runtime on the CPU.

use std::path::Path;

use transcribe_rs::onnx::parakeet::{ParakeetModel, ParakeetParams, TimestampGranularity};
use transcribe_rs::onnx::Quantization;

use crate::segmenter::{BoxError, Piece, Recognizer, SAMPLE_RATE};

pub struct ParakeetRecognizer {
    model: ParakeetModel,
    params: ParakeetParams,
}

impl ParakeetRecognizer {
    pub fn load(model_dir: &Path) -> Result<Self, BoxError> {
        // load falls back to FP32 file names when the int8 ones are missing,
        // which would fail later with a less useful message.
        for name in [
            "encoder-model.int8.onnx",
            "decoder_joint-model.int8.onnx",
            "nemo128.onnx",
            "vocab.txt",
        ] {
            if !model_dir.join(name).is_file() {
                return Err(format!("{} has no {name}", model_dir.display()).into());
            }
        }
        let model = ParakeetModel::load(model_dir, &Quantization::Int8)?;
        let params = ParakeetParams {
            // ParakeetParams.language is documented as unused, so it stays None.
            language: None,
            timestamp_granularity: Some(TimestampGranularity::Token),
        };
        Ok(ParakeetRecognizer { model, params })
    }

    /// The first ONNX Runtime run allocates and optimizes, so it is done on
    /// silence before stdin is read and the first utterance is not delayed.
    pub fn warm_up(&mut self) -> Result<(), BoxError> {
        self.recognize(&vec![0.0; SAMPLE_RATE])?;
        Ok(())
    }
}

impl Recognizer for ParakeetRecognizer {
    fn recognize(&mut self, samples: &[f32]) -> Result<Vec<Piece>, BoxError> {
        let result = self.model.transcribe_with(samples, &self.params)?;
        // The crate's word and segment granularities drop the stand-alone
        // space token ("at 9" becomes "at9"), and result.text removes every
        // space before a symbol ("reaching $3.5" becomes "reaching$3.5").
        // Joining the raw token pieces is plain SentencePiece decoding, the
        // same as FluidAudio in vo's built-in parakeet engine, so each
        // utterance becomes one piece spanning its tokens.
        let tokens = result.segments.unwrap_or_default();
        let (Some(first), Some(last)) = (tokens.first(), tokens.last()) else {
            return Ok(Vec::new());
        };
        let text: String = tokens.iter().map(|t| t.text.as_str()).collect();
        Ok(vec![Piece {
            start: first.start as f64,
            end: last.end as f64,
            text: text.trim().to_string(),
        }])
    }
}
