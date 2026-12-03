//! Escuta's utterance mode (`--mode utterance`). Escuta cuts the input itself and
//! sends each utterance as one record, a JSON header line
//! `{"start":S,"end":E,"samples":N}` and then exactly N samples of 16 kHz mono
//! s16le. The engine answers each record with exactly one JSON line, in
//! order, and `{"text":""}` when it heard nothing.

use std::io::{self, BufRead, ErrorKind, Read};
use std::time::{Duration, Instant};

use serde::Deserialize;

use crate::output;
use crate::segmenter::{place_at, BoxError, Recognizer, Segment, SAMPLE_RATE};

/// The answer to an utterance in which the recognizer heard nothing.
pub const EMPTY_ANSWER: &str = "{\"text\":\"\"}\n";

/// Ten minutes. A header above this is a framing error, not an utterance,
/// and would otherwise allocate whatever it claims.
const MAX_SAMPLES: usize = 600 * SAMPLE_RATE;

/// Escuta's header is under 100 bytes. A longer line is not a header, and would
/// otherwise grow until stdin ends.
const MAX_HEADER_BYTES: u64 = 4096;

#[derive(Debug, Deserialize)]
struct Header {
    start: f64,
    end: f64,
    samples: usize,
}

/// One utterance as Escuta framed it. Times are seconds on Escuta's input timeline.
#[derive(Debug, Clone, PartialEq)]
pub struct Record {
    pub start: f64,
    pub end: f64,
    pub samples: Vec<f32>,
}

/// What one record gave, for the stderr trace.
pub struct Answered {
    pub record_start: f64,
    pub record_end: f64,
    pub samples: usize,
    pub recognize_time: Duration,
    pub segment: Option<Segment>,
}

/// Reads the next record. None at a clean end of input, between records.
pub fn read_record(reader: &mut impl BufRead) -> Result<Option<Record>, String> {
    let mut line = Vec::new();
    loop {
        match reader.by_ref().take(MAX_HEADER_BYTES - line.len() as u64).read_until(b'\n', &mut line) {
            Ok(_) => break,
            Err(error) if error.kind() == ErrorKind::Interrupted => continue,
            Err(error) => return Err(format!("reading stdin failed: {error}")),
        }
    }
    if line.is_empty() {
        return Ok(None);
    }
    if line.last() != Some(&b'\n') {
        if line.len() as u64 >= MAX_HEADER_BYTES {
            return Err(format!("record header is longer than {MAX_HEADER_BYTES} bytes"));
        }
        return Err("stdin ended inside a record header".into());
    }
    let header: Header = serde_json::from_slice(&line)
        .map_err(|error| format!("bad record header {:?}: {error}", String::from_utf8_lossy(&line).trim_end()))?;
    if header.samples > MAX_SAMPLES {
        return Err(format!("record header claims {} samples, more than {MAX_SAMPLES}", header.samples));
    }
    let mut bytes = vec![0u8; header.samples * 2];
    reader.read_exact(&mut bytes).map_err(|error| match error.kind() {
        ErrorKind::UnexpectedEof => format!("stdin ended inside a record of {} samples", header.samples),
        _ => format!("reading stdin failed: {error}"),
    })?;
    let samples = bytes
        .chunks_exact(2)
        .map(|pair| i16::from_le_bytes([pair[0], pair[1]]) as f32 / 32768.0)
        .collect();
    Ok(Some(Record {
        start: header.start,
        end: header.end,
        samples,
    }))
}

/// Recognizes one record whole. The answer is one segment, or none when the
/// recognizer heard nothing. Pieces are joined, because Escuta expects exactly
/// one line per utterance.
pub fn answer(record: &Record, recognizer: &mut dyn Recognizer) -> Result<Answered, BoxError> {
    let started = Instant::now();
    // A recognizer need not accept an empty input, and there is nothing to hear.
    let pieces = if record.samples.is_empty() { Vec::new() } else { recognizer.recognize(&record.samples)? };
    let recognize_time = started.elapsed();
    let duration = record.samples.len() as f64 / SAMPLE_RATE as f64;
    let (segments, _) = place_at(&pieces, record.start, duration);
    let segment = match (segments.first(), segments.last()) {
        (Some(first), Some(last)) => Some(Segment {
            start: first.start,
            end: last.end,
            text: segments.iter().map(|s| s.text.as_str()).collect::<Vec<_>>().join(" "),
            lang: segments.iter().find_map(|s| s.lang.clone()),
        }),
        _ => None,
    };
    Ok(Answered {
        record_start: record.start,
        record_end: record.end,
        samples: record.samples.len(),
        recognize_time,
        segment,
    })
}

/// The stdout line of an answer.
pub fn answer_line(answered: &Answered) -> String {
    match &answered.segment {
        Some(segment) => output::json_line(segment),
        None => EMPTY_ANSWER.to_string(),
    }
}

/// Answers every record of `input` on `write`, in order, until a clean end of
/// input. `trace` sees each answer after its line is written.
pub fn run<E: From<String>>(
    input: impl Read,
    recognizer: &mut dyn Recognizer,
    mut write: impl FnMut(&str) -> Result<(), E>,
    mut trace: impl FnMut(&Answered),
) -> Result<(), E> {
    let mut reader = io::BufReader::with_capacity(64 * 1024, input);
    while let Some(record) = read_record(&mut reader)? {
        let answered = answer(&record, recognizer).map_err(|e| format!("transcription failed: {e}"))?;
        write(&answer_line(&answered))?;
        trace(&answered);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::segmenter::Piece;

    /// Records each utterance and answers with `reply(len)`.
    struct FakeRecognizer {
        calls: Vec<Vec<f32>>,
        reply: fn(usize) -> Vec<Piece>,
    }

    impl Recognizer for FakeRecognizer {
        fn recognize(&mut self, samples: &[f32]) -> Result<Vec<Piece>, BoxError> {
            self.calls.push(samples.to_vec());
            Ok((self.reply)(samples.len()))
        }
    }

    fn fake(reply: fn(usize) -> Vec<Piece>) -> FakeRecognizer {
        FakeRecognizer {
            calls: Vec::new(),
            reply,
        }
    }

    fn record(start: f64, samples: &[i16]) -> Vec<u8> {
        let end = start + samples.len() as f64 / SAMPLE_RATE as f64;
        let mut bytes = format!("{{\"start\":{start},\"end\":{end},\"samples\":{}}}\n", samples.len()).into_bytes();
        bytes.extend(samples.iter().flat_map(|s| s.to_le_bytes()));
        bytes
    }

    fn run_all(input: &[u8], recognizer: &mut FakeRecognizer) -> Result<Vec<String>, String> {
        let mut lines = Vec::new();
        run::<String>(input, recognizer, |line| {
            lines.push(line.to_string());
            Ok(())
        }, |_| {})?;
        Ok(lines)
    }

    /// A reader that returns at most `step` bytes per read, as a pipe can.
    struct Trickle<'a> {
        data: &'a [u8],
        step: usize,
    }

    impl Read for Trickle<'_> {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            let n = self.step.min(buf.len()).min(self.data.len());
            buf[..n].copy_from_slice(&self.data[..n]);
            self.data = &self.data[n..];
            Ok(n)
        }
    }

    #[test]
    fn each_record_gets_one_answer_in_order() {
        let mut input = record(1.5, &[0, 16384, -32768, 32767]);
        input.extend(record(3.0, &[100; 1600]));
        let mut recognizer = fake(|len| {
            vec![Piece {
                start: 0.0,
                end: len as f64 / SAMPLE_RATE as f64,
                text: format!(" n{len} "),
                lang: None,
            }]
        });
        let lines = run_all(&input, &mut recognizer).unwrap();
        assert_eq!(
            lines,
            [
                "{\"start\":1.5,\"end\":1.5,\"text\":\"n4\"}\n",
                "{\"start\":3.0,\"end\":3.1,\"text\":\"n1600\"}\n",
            ]
        );
        assert_eq!(recognizer.calls[0], [0.0, 0.5, -1.0, 32767.0 / 32768.0]);
        assert_eq!(recognizer.calls[1].len(), 1600);
    }

    #[test]
    fn records_split_across_reads_decode_the_same() {
        let mut input = record(0.0, &[1, 2, 3]);
        input.extend(record(0.5, &(0..3000).map(|i| i as i16).collect::<Vec<_>>()));
        for step in [1, 2, 3, 7, 4096] {
            let mut recognizer = fake(|_| Vec::new());
            run::<String>(Trickle { data: &input, step }, &mut recognizer, |_| Ok(()), |_| {}).unwrap();
            assert_eq!(recognizer.calls.len(), 2, "step {step}");
            assert_eq!(recognizer.calls[0], [1.0 / 32768.0, 2.0 / 32768.0, 3.0 / 32768.0]);
            assert_eq!(recognizer.calls[1].len(), 3000);
        }
    }

    #[test]
    fn nothing_heard_is_an_empty_answer() {
        let mut recognizer = fake(|_| {
            vec![Piece {
                start: 0.0,
                end: 0.1,
                text: "  ".into(),
                lang: None,
            }]
        });
        let lines = run_all(&record(2.0, &[0; 160]), &mut recognizer).unwrap();
        assert_eq!(lines, [EMPTY_ANSWER]);
        let parsed: serde_json::Value = serde_json::from_str(EMPTY_ANSWER.trim_end()).unwrap();
        assert_eq!(parsed, serde_json::json!({"text": ""}));
    }

    #[test]
    fn pieces_join_into_one_answer_with_the_detected_language() {
        let mut recognizer = fake(|_| {
            vec![
                Piece { start: 0.1, end: 0.4, text: "olá".into(), lang: Some("pt".into()) },
                Piece { start: 0.5, end: 0.9, text: "mundo".into(), lang: Some("pt".into()) },
            ]
        });
        let lines = run_all(&record(10.0, &[0; 16000]), &mut recognizer).unwrap();
        assert_eq!(lines, ["{\"start\":10.1,\"end\":10.9,\"text\":\"olá mundo\",\"lang\":\"pt\"}\n"]);
    }

    #[test]
    fn unusable_recognizer_times_give_the_record_span() {
        let mut recognizer = fake(|_| {
            vec![Piece {
                start: 5.0,
                end: 6.0,
                text: "late".into(),
                lang: None,
            }]
        });
        let lines = run_all(&record(2.0, &[0; 8000]), &mut recognizer).unwrap();
        assert_eq!(lines, ["{\"start\":2.0,\"end\":2.5,\"text\":\"late\"}\n"]);
    }

    #[test]
    fn an_empty_record_is_answered_without_the_recognizer() {
        let mut recognizer = fake(|_| panic!("the recognizer got an empty record"));
        let lines = run_all(&record(4.0, &[]), &mut recognizer).unwrap();
        assert_eq!(lines, [EMPTY_ANSWER]);
        assert!(recognizer.calls.is_empty());
    }

    #[test]
    fn empty_input_ends_cleanly() {
        let mut recognizer = fake(|_| Vec::new());
        assert_eq!(run_all(b"", &mut recognizer).unwrap(), Vec::<String>::new());
        assert!(recognizer.calls.is_empty());
    }

    #[test]
    fn broken_framing_is_an_error() {
        let full = record(0.0, &[1; 100]);
        let mut long_header = vec![b' '; 5000];
        long_header.push(b'\n');
        let cases: [(&[u8], &str); 6] = [
            (b"{\"start\":0,\"end\":1,", "inside a record header"),
            (b"not json\n", "bad record header"),
            (b"{\"start\":0,\"end\":1}\n", "bad record header"),
            (&full[..full.len() - 1], "inside a record of 100 samples"),
            (b"{\"start\":0,\"end\":1,\"samples\":99999999999}\n", "more than"),
            (&long_header, "longer than 4096 bytes"),
        ];
        for (input, expected) in cases {
            let mut recognizer = fake(|_| Vec::new());
            let error = run_all(input, &mut recognizer).unwrap_err();
            assert!(error.contains(expected), "{error:?} lacks {expected:?}");
        }
    }

    #[test]
    fn a_write_failure_stops_the_run() {
        let mut recognizer = fake(|_| Vec::new());
        let mut input = record(0.0, &[0; 10]);
        input.extend(record(1.0, &[0; 10]));
        let error: String = run(&input[..], &mut recognizer, |_| Err("closed".to_string()), |_| {}).unwrap_err();
        assert_eq!(error, "closed");
        assert_eq!(recognizer.calls.len(), 1);
    }
}
