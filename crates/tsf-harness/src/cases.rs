//! Test cases and what the DLL's trace says the IME showed.

use ddskk_bridge_protocol::{CandidateList, Effect, Registration};

/// One line of a case file: `KEYS<TAB>EXPECTED`.
#[derive(Debug, PartialEq, Eq)]
pub struct Case {
    pub keys: String,
    pub expected: String,
}

/// Lines `KEYS<TAB>EXPECTED`; empty lines and lines starting with `#`
/// are skipped.
pub fn parse(text: &str) -> Result<Vec<Case>, String> {
    let mut cases = Vec::new();
    for (n, line) in text.lines().enumerate() {
        let line = line.trim_end_matches('\r');
        if line.trim().is_empty() || line.starts_with('#') {
            continue;
        }
        let (keys, expected) = line
            .split_once('\t')
            .ok_or_else(|| format!("line {}: no tab between keys and expected", n + 1))?;
        cases.push(Case {
            keys: keys.trim().to_string(),
            expected: expected.trim().to_string(),
        });
    }
    Ok(cases)
}

/// What the IME shows besides the document.
#[derive(Debug, Default, Clone)]
pub struct Shown {
    pub preedit: String,
    pub candidates: Option<CandidateList>,
    pub registration: Option<Registration>,
    pub message: Option<String>,
}

impl Shown {
    pub fn apply(&mut self, effect: &Effect) {
        match effect {
            Effect::Commit { .. } | Effect::ClearPreedit => self.preedit.clear(),
            Effect::SetPreedit { text, .. } => self.preedit = text.clone(),
            Effect::ShowCandidates(list) => self.candidates = Some(list.clone()),
            Effect::HideCandidates => self.candidates = None,
            Effect::ShowRegistration(r) => self.registration = Some(r.clone()),
            Effect::HideRegistration => self.registration = None,
            Effect::ShowMessage { text } => self.message = Some(text.clone()),
            Effect::ShowAnnotation(a) => self.message = Some(a.text.clone()),
            Effect::HideMessage => self.message = None,
        }
    }

    pub fn is_empty(&self) -> bool {
        self.preedit.is_empty()
            && self.candidates.is_none()
            && self.registration.is_none()
            && self.message.is_none()
    }

    /// The line `ddskk-cli` prints. `text` is the control's text, which
    /// may hold the composition (TSF-aware controls do), usually at its end.
    pub fn describe(&self, text: &str) -> String {
        let text = text.replace("\r\n", "\n").replace('\r', "\n");
        let document = match text.rfind(self.preedit.as_str()) {
            Some(at) => text[..at].to_owned() + &text[at + self.preedit.len()..],
            None => text,
        };
        let mut out = format!("document: {document:?}  preedit: {:?}", self.preedit);
        if let Some(r) = &self.registration {
            out += &format!("  registration: {r}");
        }
        if let Some(list) = &self.candidates {
            out += &format!("  list: {list}");
        }
        if let Some(m) = &self.message {
            out += &format!("  message: {m}");
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_cases() {
        let cases = parse("# comment\n\nabc\tdocument: \"abc\"  preedit: \"\"\r\n").unwrap();
        assert_eq!(
            cases,
            vec![Case {
                keys: "abc".into(),
                expected: "document: \"abc\"  preedit: \"\"".into()
            }]
        );
        assert!(parse("no tab").is_err());
    }

    #[test]
    fn describes_like_the_cli() {
        let mut shown = Shown::default();
        shown.apply(&Effect::SetPreedit {
            text: "▼漢字".into(),
            cursor: 3,
        });
        assert_eq!(
            shown.describe("ok\r\n▼漢字"),
            "document: \"ok\\n\"  preedit: \"▼漢字\""
        );
        // A control that does not hold the composition.
        assert_eq!(shown.describe("ok"), "document: \"ok\"  preedit: \"▼漢字\"");
        // Between parens.
        assert_eq!(
            shown.describe("「▼漢字」"),
            "document: \"「」\"  preedit: \"▼漢字\""
        );
        shown.apply(&Effect::Commit {
            text: "漢字".into(),
            cursor: None,
        });
        assert!(shown.is_empty());
    }
}
