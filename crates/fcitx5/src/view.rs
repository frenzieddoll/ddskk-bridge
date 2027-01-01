//! What the input panel shows. The engine sends changes; fcitx5 wants the
//! whole panel each time, so the changes are folded into a [`View`].

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use ddskk_bridge_frontend::DocOp;
use ddskk_bridge_protocol::{CandidateList, Minibuffer};

/// Text and the caret in it, in bytes as fcitx5 counts.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Line {
    pub text: String,
    pub cursor: usize,
}

impl Line {
    fn new(text: String, cursor_utf16: u32) -> Self {
        let cursor = prefix(&text, cursor_utf16).len();
        Line { text, cursor }
    }
}

/// The first `units` UTF-16 code units of `text`, in whole characters.
fn prefix(text: &str, units: u32) -> &str {
    let mut left = units as usize;
    for (i, c) in text.char_indices() {
        if left < c.len_utf16() {
            return &text[..i];
        }
        left -= c.len_utf16();
    }
    text
}

/// How wide a line of a message may be, in columns.
const MESSAGE_WIDTH: usize = 76;

/// `text` with lines of at most `width` columns, if possible broken at a
/// space: fcitx5 makes its window as wide as the longest line.
fn wrap(text: &str, width: usize) -> String {
    let mut out: Vec<String> = Vec::new();
    for line in text.lines() {
        let mut current = String::new();
        let mut columns = 0;
        for c in line.chars() {
            // Near enough: what is not ASCII is mostly Japanese.
            let wide = if c.is_ascii() { 1 } else { 2 };
            if columns + wide > width {
                let rest = match current.rfind(' ') {
                    Some(at) if at >= current.len() / 2 => current.split_off(at + 1),
                    _ => String::new(),
                };
                out.push(std::mem::replace(&mut current, rest));
                columns = current
                    .chars()
                    .map(|c| if c.is_ascii() { 1 } else { 2 })
                    .sum();
            }
            current.push(c);
            columns += wide;
        }
        out.push(current);
    }
    out.join("\n")
}

/// Text for the application.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Commit {
    pub text: String,
    /// Where the caret goes, in characters; `None`: to the end.
    pub cursor: Option<usize>,
}

#[derive(Debug, Default)]
pub struct View {
    /// Texts to commit, in order, before the rest is shown.
    pub commits: VecDeque<Commit>,
    pub preedit: Option<Line>,
    pub candidates: Option<CandidateList>,
    /// What DDSKK asks for in the minibuffer, and the caret in its text.
    pub minibuffer: Option<(Minibuffer, usize)>,
    /// DDSKK's message or the candidate's annotation.
    pub message: Option<String>,
    /// When the message goes away.
    expires: Option<Instant>,
    /// An annotation to show later.
    annotation: Option<(String, Instant)>,
}

impl View {
    pub fn apply(&mut self, op: DocOp, now: Instant, message_timeout: Option<Duration>) {
        match op {
            DocOp::Commit { text, cursor } => {
                self.preedit = None;
                if !text.is_empty() {
                    let cursor = cursor.map(|c| prefix(&text, c).chars().count());
                    self.commits.push_back(Commit { text, cursor });
                }
            }
            DocOp::SetPreedit { text, cursor } => self.preedit = Some(Line::new(text, cursor)),
            DocOp::EndComposition => {
                self.preedit = None;
                self.candidates = None;
            }
            DocOp::ShowCandidates(list) => self.candidates = Some(list),
            DocOp::HideCandidates => self.candidates = None,
            DocOp::ShowMinibuffer(m) => {
                let cursor = prefix(&m.text, m.cursor).len();
                self.minibuffer = Some((m, cursor));
            }
            DocOp::HideMinibuffer => self.minibuffer = None,
            DocOp::ShowMessage(text) => {
                self.hide_message();
                self.message = Some(wrap(&text, MESSAGE_WIDTH));
                self.expires = message_timeout.map(|t| now + t);
            }
            DocOp::ShowAnnotation(a) => {
                self.hide_message();
                let text = wrap(&a.text, MESSAGE_WIDTH);
                if a.delay_ms == 0 {
                    self.message = Some(text);
                } else {
                    let due = now + Duration::from_millis(a.delay_ms.into());
                    self.annotation = Some((text, due));
                }
            }
            DocOp::HideMessage => {
                self.hide_message();
            }
        }
    }

    /// Returns whether one was shown.
    pub fn hide_message(&mut self) -> bool {
        self.expires = None;
        self.annotation = None;
        self.message.take().is_some()
    }

    /// Show nothing any more. Texts not yet committed stay.
    pub fn clear(&mut self) {
        *self = View {
            commits: std::mem::take(&mut self.commits),
            ..View::default()
        };
    }

    /// When [`View::tick`] has something to do.
    pub fn deadline(&self) -> Option<Instant> {
        self.annotation.as_ref().map(|a| a.1).or(self.expires)
    }

    /// Do what is due at `now`; returns whether anything changed.
    pub fn tick(&mut self, now: Instant) -> bool {
        if let Some((text, _)) = self.annotation.take_if(|(_, due)| *due <= now) {
            self.message = Some(text);
            return true;
        }
        self.expires.is_some_and(|t| t <= now) && self.hide_message()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ddskk_bridge_protocol::Annotation;

    fn apply(view: &mut View, op: DocOp, now: Instant) {
        view.apply(op, now, Some(Duration::from_secs(5)));
    }

    #[test]
    fn cursors_count_bytes_and_characters() {
        // U+20BB7 takes two UTF-16 units.
        let text = "𠮷野家";
        assert_eq!(prefix(text, 2), "𠮷");
        assert_eq!(prefix(text, 1), "");
        assert_eq!(prefix(text, 99), text);
        let mut view = View::default();
        let now = Instant::now();
        let (text, cursor) = (text.to_string(), 3);
        apply(
            &mut view,
            DocOp::SetPreedit {
                text: text.clone(),
                cursor,
            },
            now,
        );
        assert_eq!(view.preedit.as_ref().unwrap().cursor, 7);
        let cursor = Some(cursor);
        apply(&mut view, DocOp::Commit { text, cursor }, now);
        assert_eq!(view.preedit, None);
        assert_eq!(view.commits[0].cursor, Some(2));
    }

    #[test]
    fn long_lines_are_broken() {
        assert_eq!(wrap("短い\nline", 10), "短い\nline");
        assert_eq!(
            wrap("init.el:4: wrong thing", 14),
            "init.el:4: \nwrong thing"
        );
        assert_eq!(wrap("あいうえおか", 10), "あいうえお\nか");
        assert_eq!(wrap("a bcdefghijkl", 10), "a bcdefghi\njkl");
    }

    #[test]
    fn messages_expire_and_annotations_wait() {
        let start = Instant::now();
        let later = |ms| start + Duration::from_millis(ms);
        let mut view = View::default();
        apply(&mut view, DocOp::ShowMessage("m".into()), start);
        assert_eq!(view.deadline(), Some(later(5000)));
        assert!(!view.tick(later(4999)));
        assert!(view.tick(later(5000)));
        assert_eq!((view.message.as_ref(), view.deadline()), (None, None));

        let annotation = Annotation {
            text: "a".into(),
            delay_ms: 100,
        };
        apply(&mut view, DocOp::ShowAnnotation(annotation), start);
        assert_eq!(view.message, None);
        assert!(view.tick(later(100)));
        assert_eq!(view.message.as_deref(), Some("a"));
        // It has no time limit.
        assert_eq!(view.deadline(), None);
    }
}
