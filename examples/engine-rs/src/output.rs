//! One JSON object per stdout line, as Escuta's external engine contract asks.
//! `lang` is written only when the recognizer detected it, and `confidence`
//! is left out, because neither recognizer here reports one.

/// The optional handshake line, written once after the model is loaded and
/// warmed up.
pub const READY_LINE: &str = "{\"ready\":true}\n";

use serde::Serialize;

use crate::segmenter::Segment;

#[derive(Serialize)]
struct Line<'a> {
    start: f64,
    end: f64,
    text: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    lang: Option<&'a str>,
}

/// Times are rounded to the millisecond so f32 model timings do not print as
/// long binary fractions.
pub fn json_line(segment: &Segment) -> String {
    let line = Line {
        start: millis(segment.start),
        end: millis(segment.end),
        text: &segment.text,
        lang: segment.lang.as_deref(),
    };
    let mut json = serde_json::to_string(&line).expect("a struct of finite numbers and a string");
    json.push('\n');
    json
}

fn millis(seconds: f64) -> f64 {
    (seconds * 1000.0).round() / 1000.0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn text_is_escaped_into_one_valid_line() {
        let text = "say \"hi\"\\ now\nnext\tline \u{1} café 東京";
        let segment = Segment {
            start: 1.23456,
            end: 2.0000001,
            text: text.into(),
            lang: None,
        };
        let line = json_line(&segment);
        assert!(line.ends_with('\n'));
        assert_eq!(line.matches('\n').count(), 1);
        let parsed: serde_json::Value = serde_json::from_str(line.trim_end()).unwrap();
        assert_eq!(parsed["text"], text);
        assert_eq!(parsed["start"], 1.235);
        assert_eq!(parsed["end"], 2.0);
        assert_eq!(parsed.as_object().unwrap().len(), 3);
    }

    #[test]
    fn ready_line_is_one_json_object() {
        assert!(READY_LINE.ends_with('\n'));
        let parsed: serde_json::Value = serde_json::from_str(READY_LINE.trim_end()).unwrap();
        assert_eq!(parsed, serde_json::json!({"ready": true}));
    }

    #[test]
    fn keys_follow_the_contract_order() {
        let segment = Segment {
            start: 0.5,
            end: 1.25,
            text: "ok".into(),
            lang: None,
        };
        assert_eq!(
            json_line(&segment),
            "{\"start\":0.5,\"end\":1.25,\"text\":\"ok\"}\n"
        );
    }

    #[test]
    fn a_detected_language_follows_the_text() {
        let segment = Segment {
            start: 0.5,
            end: 1.25,
            text: "olá".into(),
            lang: Some("pt".into()),
        };
        assert_eq!(
            json_line(&segment),
            "{\"start\":0.5,\"end\":1.25,\"text\":\"olá\",\"lang\":\"pt\"}\n"
        );
    }
}
