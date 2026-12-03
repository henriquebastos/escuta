//! Turns the raw PCM byte stream into utterances with `SmoothedVad` over
//! `EnergyVad`, hands each utterance to a `Recognizer`, and places the text
//! on the absolute input timeline. Nothing here knows about the model, so the
//! tests drive it with a fake recognizer and synthetic PCM.

use std::error::Error;
use std::time::{Duration, Instant};

use transcribe_rs::vad::{EnergyVad, SmoothedVad, Vad};

pub const SAMPLE_RATE: usize = 16_000;

pub type BoxError = Box<dyn Error>;

/// Recognized text with times in seconds relative to the first sample passed
/// to `Recognizer::recognize`.
#[derive(Debug, Clone, PartialEq)]
pub struct Piece {
    pub start: f64,
    pub end: f64,
    pub text: String,
    /// The language the recognizer detected, None when it was told or
    /// cannot tell.
    pub lang: Option<String>,
}

pub trait Recognizer {
    /// `samples` are 16 kHz mono f32 in [-1, 1], one whole utterance.
    fn recognize(&mut self, samples: &[f32]) -> Result<Vec<Piece>, BoxError>;

    /// The first run allocates and optimizes, so it is done on silence
    /// before stdin is read and the first utterance is not delayed.
    fn warm_up(&mut self) -> Result<(), BoxError> {
        self.recognize(&vec![0.0; SAMPLE_RATE])?;
        Ok(())
    }
}

/// A finalized line, times in seconds from the first sample written to stdin.
#[derive(Debug, Clone, PartialEq)]
pub struct Segment {
    pub start: f64,
    pub end: f64,
    pub text: String,
    pub lang: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Cut {
    Silence,
    MaxLength,
    EndOfInput,
}

impl Cut {
    pub fn as_str(self) -> &'static str {
        match self {
            Cut::Silence => "silence",
            Cut::MaxLength => "max",
            Cut::EndOfInput => "eof",
        }
    }
}

/// Where the segment times came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TimingSource {
    Recognizer,
    Vad,
}

#[derive(Debug, Clone)]
pub struct Utterance {
    /// VAD bounds in seconds, pre-roll and hangover included.
    pub start: f64,
    pub end: f64,
    /// End of the last frame the energy VAD heard as speech. Equals `end`
    /// unless the cut was silence, where `end` also covers the hangover.
    pub speech_end: f64,
    /// Input time at which the cut was decided.
    pub decided_at: f64,
    pub cut: Cut,
    pub recognize_time: Duration,
    pub timing: TimingSource,
    pub segments: Vec<Segment>,
}

#[derive(Debug, Clone)]
pub struct SegmenterConfig {
    pub frame_samples: usize,
    pub energy_threshold: f32,
    pub onset_frames: usize,
    pub hangover_frames: usize,
    pub preroll_frames: usize,
    pub max_utterance_samples: usize,
}

impl SegmenterConfig {
    /// 30 ms frames. Onset and hangover follow the crate's recommended values
    /// (60 ms and 450 ms). The 300 ms pre-roll keeps soft word onsets that
    /// the energy threshold misses. The 14 s cap matches Escuta's built-in
    /// parakeet engine.
    pub fn live() -> Self {
        SegmenterConfig {
            frame_samples: 480,
            energy_threshold: 0.01,
            onset_frames: 2,
            hangover_frames: 15,
            preroll_frames: 10,
            max_utterance_samples: 14 * SAMPLE_RATE,
        }
    }
}

struct OpenUtterance {
    start: usize,
    samples: Vec<f32>,
}

pub struct Segmenter {
    vad: SmoothedVad,
    frame_samples: usize,
    hangover_samples: usize,
    max_utterance_samples: usize,
    odd_byte: Option<u8>,
    unframed: Vec<f32>,
    /// Absolute index of the next sample to classify.
    cursor: usize,
    /// End sample of the last closed utterance, so a pre-roll never reaches
    /// back into audio that was already transcribed.
    last_end: usize,
    open: Option<OpenUtterance>,
}

impl Segmenter {
    pub fn new(config: SegmenterConfig) -> Self {
        let energy = EnergyVad::new(config.frame_samples, config.energy_threshold);
        Segmenter {
            vad: SmoothedVad::new(
                Box::new(energy),
                config.preroll_frames,
                config.hangover_frames,
                config.onset_frames,
            ),
            frame_samples: config.frame_samples,
            hangover_samples: config.hangover_frames * config.frame_samples,
            max_utterance_samples: config.max_utterance_samples,
            odd_byte: None,
            unframed: Vec::new(),
            cursor: 0,
            last_end: 0,
            open: None,
        }
    }

    /// Takes any number of bytes of s16le PCM, split anywhere, and returns
    /// the utterances that closed while classifying them.
    pub fn feed(
        &mut self,
        bytes: &[u8],
        recognizer: &mut dyn Recognizer,
    ) -> Result<Vec<Utterance>, BoxError> {
        self.decode(bytes);
        let unframed = std::mem::take(&mut self.unframed);
        let mut closed = Vec::new();
        let mut frames = unframed.chunks_exact(self.frame_samples);
        for frame in &mut frames {
            if let Some(utterance) = self.classify(frame, recognizer)? {
                closed.push(utterance);
            }
        }
        self.unframed.extend_from_slice(frames.remainder());
        Ok(closed)
    }

    /// True when the input so far ended in the middle of a sample.
    pub fn has_odd_byte(&self) -> bool {
        self.odd_byte.is_some()
    }

    /// Ends the input. Open speech is transcribed with whatever partial frame
    /// is left, so a stream that stops mid-word still gets its last line.
    pub fn finish(
        &mut self,
        recognizer: &mut dyn Recognizer,
    ) -> Result<Option<Utterance>, BoxError> {
        self.odd_byte = None;
        let tail = std::mem::take(&mut self.unframed);
        self.cursor += tail.len();
        match self.open.as_mut() {
            Some(open) => {
                open.samples.extend_from_slice(&tail);
                self.close(Cut::EndOfInput, recognizer).map(Some)
            }
            None => Ok(None),
        }
    }

    fn decode(&mut self, mut bytes: &[u8]) {
        if let Some(low) = self.odd_byte.take() {
            match bytes.split_first() {
                Some((&high, rest)) => {
                    self.unframed.push(sample(low, high));
                    bytes = rest;
                }
                None => {
                    self.odd_byte = Some(low);
                    return;
                }
            }
        }
        let mut pairs = bytes.chunks_exact(2);
        for pair in &mut pairs {
            self.unframed.push(sample(pair[0], pair[1]));
        }
        if let [byte] = pairs.remainder() {
            self.odd_byte = Some(*byte);
        }
    }

    fn classify(
        &mut self,
        frame: &[f32],
        recognizer: &mut dyn Recognizer,
    ) -> Result<Option<Utterance>, BoxError> {
        let frame_start = self.cursor;
        self.cursor += frame.len();
        let speech = self.vad.is_speech(frame)?;
        if !speech {
            return match self.open {
                Some(_) => self.close(Cut::Silence, recognizer).map(Some),
                None => Ok(None),
            };
        }
        if self.open.is_none() {
            // Empty after a forced cut, since the VAD never left speech.
            let mut preroll = self.vad.drain_prefill();
            let mut start = frame_start.saturating_sub(preroll.len());
            if start < self.last_end {
                preroll.drain(..self.last_end - start);
                start = self.last_end;
            }
            self.open = Some(OpenUtterance {
                start,
                samples: preroll,
            });
        }
        let open = self.open.as_mut().expect("opened above");
        open.samples.extend_from_slice(frame);
        if open.samples.len() >= self.max_utterance_samples {
            return self.close(Cut::MaxLength, recognizer).map(Some);
        }
        Ok(None)
    }

    fn close(&mut self, cut: Cut, recognizer: &mut dyn Recognizer) -> Result<Utterance, BoxError> {
        let open = self.open.take().expect("close needs an open utterance");
        let end = open.start + open.samples.len();
        self.last_end = end;
        let speech_end = match cut {
            Cut::Silence => end.saturating_sub(self.hangover_samples).max(open.start),
            Cut::MaxLength | Cut::EndOfInput => end,
        };
        let started = Instant::now();
        let pieces = recognizer.recognize(&open.samples)?;
        let recognize_time = started.elapsed();
        let (segments, timing) = place(&pieces, open.start, open.samples.len());
        Ok(Utterance {
            start: seconds(open.start),
            end: seconds(end),
            speech_end: seconds(speech_end),
            decided_at: seconds(self.cursor),
            cut,
            recognize_time,
            timing,
            segments,
        })
    }
}

fn sample(low: u8, high: u8) -> f32 {
    i16::from_le_bytes([low, high]) as f32 / 32768.0
}

fn seconds(samples: usize) -> f64 {
    samples as f64 / SAMPLE_RATE as f64
}

fn place(pieces: &[Piece], start_sample: usize, len: usize) -> (Vec<Segment>, TimingSource) {
    place_at(pieces, seconds(start_sample), seconds(len))
}

/// Offsets recognizer times by the utterance start (`offset`, in seconds) when
/// they fit inside the utterance, and otherwise falls back to one segment
/// spanning its bounds.
pub fn place_at(pieces: &[Piece], offset: f64, duration: f64) -> (Vec<Segment>, TimingSource) {
    let spoken: Vec<&Piece> = pieces
        .iter()
        .filter(|p| !p.text.trim().is_empty())
        .collect();
    if spoken.is_empty() {
        return (Vec::new(), TimingSource::Recognizer);
    }
    if recognizer_times_usable(&spoken, duration) {
        let segments = spoken
            .iter()
            .map(|p| Segment {
                start: offset + p.start,
                end: offset + p.end.min(duration),
                text: p.text.trim().to_string(),
                lang: p.lang.clone(),
            })
            .collect();
        return (segments, TimingSource::Recognizer);
    }
    let text = spoken
        .iter()
        .map(|p| p.text.trim())
        .collect::<Vec<_>>()
        .join(" ");
    let segment = Segment {
        start: offset,
        end: offset + duration,
        text,
        lang: spoken[0].lang.clone(),
    };
    (vec![segment], TimingSource::Vad)
}

fn recognizer_times_usable(pieces: &[&Piece], duration: f64) -> bool {
    let mut previous_start = 0.0;
    pieces.iter().all(|p| {
        let ok = p.start.is_finite()
            && p.end.is_finite()
            && p.start >= previous_start
            && p.start < p.end
            && p.start < duration;
        previous_start = p.start;
        ok
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Records each utterance it gets and answers with `reply(len)`.
    struct FakeRecognizer {
        calls: Vec<Vec<f32>>,
        reply: fn(usize) -> Vec<Piece>,
    }

    impl FakeRecognizer {
        fn new(reply: fn(usize) -> Vec<Piece>) -> Self {
            FakeRecognizer {
                calls: Vec::new(),
                reply,
            }
        }
    }

    impl Recognizer for FakeRecognizer {
        fn recognize(&mut self, samples: &[f32]) -> Result<Vec<Piece>, BoxError> {
            self.calls.push(samples.to_vec());
            Ok((self.reply)(samples.len()))
        }
    }

    /// One piece covering the whole utterance.
    fn whole(len: usize) -> Vec<Piece> {
        vec![Piece {
            start: 0.0,
            end: seconds(len),
            text: format!("n{len}"),
            lang: None,
        }]
    }

    /// 10 ms frames make the expected sample positions easy to write down.
    fn config() -> SegmenterConfig {
        SegmenterConfig {
            frame_samples: 160,
            energy_threshold: 0.01,
            onset_frames: 2,
            hangover_frames: 3,
            preroll_frames: 4,
            max_utterance_samples: SAMPLE_RATE,
        }
    }

    fn silence(samples: usize) -> Vec<i16> {
        vec![0; samples]
    }

    fn speech(samples: usize) -> Vec<i16> {
        (0..samples)
            .map(|i| if i % 2 == 0 { 8000 } else { -8000 })
            .collect()
    }

    fn bytes(parts: &[Vec<i16>]) -> Vec<u8> {
        parts
            .iter()
            .flatten()
            .flat_map(|s| s.to_le_bytes())
            .collect()
    }

    fn run(pcm: &[u8], read_size: usize, recognizer: &mut FakeRecognizer) -> Vec<Utterance> {
        let mut segmenter = Segmenter::new(config());
        let mut utterances = Vec::new();
        for chunk in pcm.chunks(read_size) {
            utterances.extend(segmenter.feed(chunk, recognizer).unwrap());
        }
        utterances.extend(segmenter.finish(recognizer).unwrap());
        utterances
    }

    fn all_segments(utterances: &[Utterance]) -> Vec<Segment> {
        utterances.iter().flat_map(|u| u.segments.clone()).collect()
    }

    fn assert_close(actual: f64, expected: f64) {
        assert!((actual - expected).abs() < 1e-9, "{actual} != {expected}");
    }

    #[test]
    fn framing_is_independent_of_read_size() {
        let pcm = bytes(&[
            silence(3000),
            speech(4000),
            silence(2000),
            speech(1234),
            silence(77),
        ]);
        let mut reference = FakeRecognizer::new(whole);
        let expected = all_segments(&run(&pcm, pcm.len(), &mut reference));
        assert_eq!(expected.len(), 2);
        for read_size in [1, 2, 3, 7, 159, 320, 321, 4096] {
            let mut recognizer = FakeRecognizer::new(whole);
            let segments = all_segments(&run(&pcm, read_size, &mut recognizer));
            assert_eq!(segments, expected, "read size {read_size}");
            assert_eq!(recognizer.calls, reference.calls, "read size {read_size}");
        }
    }

    #[test]
    fn bytes_split_inside_a_sample_decode_to_the_same_value() {
        let pcm = bytes(&[vec![-12345, 678, i16::MIN, i16::MAX]]);
        let mut segmenter = Segmenter::new(config());
        let mut recognizer = FakeRecognizer::new(whole);
        for byte in &pcm {
            segmenter
                .feed(std::slice::from_ref(byte), &mut recognizer)
                .unwrap();
        }
        let expected: Vec<f32> = [-12345i16, 678, i16::MIN, i16::MAX]
            .iter()
            .map(|&s| s as f32 / 32768.0)
            .collect();
        assert_eq!(segmenter.unframed, expected);
    }

    #[test]
    fn times_are_absolute_and_include_the_preroll() {
        // Speech starts at sample 3200 (frame 20). Onset needs 2 frames, so
        // it fires on frame 21 (sample 3360) and the 4 pre-roll frames reach
        // back to frame 17 (sample 2720).
        let pcm = bytes(&[silence(3200), speech(1600), silence(1600)]);
        let mut recognizer = FakeRecognizer::new(|_| {
            vec![Piece {
                start: 0.04,
                end: 0.12,
                text: " hello ".into(),
                lang: Some("en".into()),
            }]
        });
        let utterances = run(&pcm, 1000, &mut recognizer);
        assert_eq!(utterances.len(), 1);
        let u = &utterances[0];
        assert_eq!(u.cut, Cut::Silence);
        assert_eq!(u.timing, TimingSource::Recognizer);
        assert_close(u.start, 2720.0 / 16000.0);
        // Speech ends at 4800 and the 3 hangover frames run to 5280.
        assert_close(u.end, 5280.0 / 16000.0);
        assert_close(u.speech_end, 4800.0 / 16000.0);
        assert_close(u.decided_at, 5440.0 / 16000.0);
        assert_eq!(recognizer.calls[0].len(), 5280 - 2720);
        let s = &u.segments[0];
        assert_eq!(s.text, "hello");
        assert_eq!(s.lang.as_deref(), Some("en"));
        assert_close(s.start, 2720.0 / 16000.0 + 0.04);
        assert_close(s.end, 2720.0 / 16000.0 + 0.12);
    }

    #[test]
    fn unusable_recognizer_times_fall_back_to_vad_bounds() {
        let pcm = bytes(&[silence(3200), speech(1600), silence(1600)]);
        let mut recognizer = FakeRecognizer::new(|_| {
            vec![
                Piece {
                    start: 0.10,
                    end: 0.05,
                    text: "one".into(),
                    lang: Some("pt".into()),
                },
                Piece {
                    start: 0.0,
                    end: 0.2,
                    text: "two".into(),
                    lang: None,
                },
            ]
        });
        let utterances = run(&pcm, 1000, &mut recognizer);
        let u = &utterances[0];
        assert_eq!(u.timing, TimingSource::Vad);
        assert_eq!(u.segments.len(), 1);
        assert_eq!(u.segments[0].text, "one two");
        assert_eq!(u.segments[0].lang.as_deref(), Some("pt"));
        assert_close(u.segments[0].start, u.start);
        assert_close(u.segments[0].end, u.end);
    }

    #[test]
    fn recognizer_end_is_clamped_to_the_utterance() {
        let pcm = bytes(&[speech(1600), silence(1600)]);
        let mut recognizer = FakeRecognizer::new(|_| {
            vec![Piece {
                start: 0.0,
                end: 99.0,
                text: "x".into(),
                lang: None,
            }]
        });
        let u = &run(&pcm, 1000, &mut recognizer)[0];
        assert_eq!(u.timing, TimingSource::Recognizer);
        assert_close(u.segments[0].end, u.end);
    }

    #[test]
    fn open_speech_is_flushed_at_end_of_input() {
        // 5000 samples is 31 frames plus a 40-sample partial frame.
        let pcm = bytes(&[silence(1600), speech(3400)]);
        let mut recognizer = FakeRecognizer::new(whole);
        let mut segmenter = Segmenter::new(config());
        assert!(segmenter.feed(&pcm, &mut recognizer).unwrap().is_empty());
        let u = segmenter
            .finish(&mut recognizer)
            .unwrap()
            .expect("open speech");
        assert_eq!(u.cut, Cut::EndOfInput);
        assert_close(u.end, 5000.0 / 16000.0);
        assert_close(u.segments[0].end, 5000.0 / 16000.0);
        assert!(segmenter.finish(&mut recognizer).unwrap().is_none());
    }

    #[test]
    fn long_speech_is_cut_at_the_maximum_length() {
        let pcm = bytes(&[speech(40_000)]);
        let mut recognizer = FakeRecognizer::new(whole);
        let utterances = run(&pcm, 4096, &mut recognizer);
        let cuts: Vec<Cut> = utterances.iter().map(|u| u.cut).collect();
        assert_eq!(cuts, [Cut::MaxLength, Cut::MaxLength, Cut::EndOfInput]);
        // The first utterance opens on the onset frame with its one-frame
        // pre-roll, so it starts at 0 and the next ones are contiguous.
        let bounds: Vec<(f64, f64)> = utterances.iter().map(|u| (u.start, u.end)).collect();
        assert_eq!(bounds, [(0.0, 1.0), (1.0, 2.0), (2.0, 2.5)]);
        assert!(recognizer.calls.iter().all(|c| c.len() <= SAMPLE_RATE));
    }

    #[test]
    fn silence_produces_no_utterance() {
        let mut pcm = bytes(&[silence(48_000)]);
        pcm.push(0x7f);
        let mut recognizer = FakeRecognizer::new(whole);
        let mut segmenter = Segmenter::new(config());
        assert!(segmenter.feed(&pcm, &mut recognizer).unwrap().is_empty());
        assert!(segmenter.has_odd_byte());
        assert!(segmenter.finish(&mut recognizer).unwrap().is_none());
        assert!(recognizer.calls.is_empty());
    }

    #[test]
    fn empty_text_produces_no_segment() {
        let pcm = bytes(&[speech(1600), silence(1600)]);
        let mut recognizer = FakeRecognizer::new(|_| {
            vec![Piece {
                start: 0.0,
                end: 0.1,
                text: "  ".into(),
                lang: None,
            }]
        });
        let utterances = run(&pcm, 1000, &mut recognizer);
        assert_eq!(utterances.len(), 1);
        assert!(utterances[0].segments.is_empty());
    }

    #[test]
    fn preroll_never_overlaps_the_previous_utterance() {
        // The gap after the first hangover is two frames, shorter than the
        // four-frame pre-roll.
        let pcm = bytes(&[
            speech(1600),
            silence(480 + 320),
            speech(1600),
            silence(1600),
        ]);
        let mut recognizer = FakeRecognizer::new(whole);
        let utterances = run(&pcm, 1000, &mut recognizer);
        assert_eq!(utterances.len(), 2);
        assert!(utterances[1].start >= utterances[0].end);
        let first_len = recognizer.calls[0].len();
        assert_close(utterances[0].end, first_len as f64 / 16000.0);
    }
}
