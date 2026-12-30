//! Messages exchanged between the ddskk-bridge frontend and the Emacs server.
//!
//! The transport is UTF-8 JSON Lines: one message per line, at most
//! [`MAX_LINE_BYTES`] bytes including the newline. See
//! `protocol/specification.org` for the semantics of each operation.

use serde::{Deserialize, Serialize};

/// Protocol version carried in every message as `"v"`.
pub const PROTOCOL_VERSION: u32 = 1;

/// In [`RequestBody::Open`]'s `features`: send the minibuffer effects
/// by their names `show_minibuffer` and `hide_minibuffer`. Clients
/// without it (DLLs still loaded in applications after an update) get
/// the first names, `show_registration` and `hide_registration`.
pub const FEATURE_MINIBUFFER: &str = "minibuffer";

/// Every feature this crate's clients understand.
pub const FEATURES: [&str; 1] = [FEATURE_MINIBUFFER];

/// The error code with which the launcher answers a request for an
/// Emacs that it has replaced (restarted) since the connection was made:
/// the request did not reach any Emacs, so the client may connect again
/// and send it again.
pub const EMACS_REPLACED: &str = "emacs_replaced";

/// Maximum size of one message line, newline included.
pub const MAX_LINE_BYTES: usize = 64 * 1024;

/// A request sent to the server.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Request {
    pub v: u32,
    pub id: u64,
    #[serde(flatten)]
    pub body: RequestBody,
}

/// The operation of a request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum RequestBody {
    /// Must be the first request of a connection.
    Hello {
        token: String,
    },
    Ping,
    Open {
        context: String,
        /// What the client understands beyond protocol 1 as first
        /// published (see [`FEATURE_MINIBUFFER`]). An older server
        /// ignores it.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        features: Vec<String>,
    },
    Key {
        context: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        generation: Option<u64>,
        /// The application got a key since the last one sent: the cursor
        /// may no longer be after the last committed text.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        after_app_key: bool,
        key: KeyEvent,
    },
    Focus {
        context: String,
        focused: bool,
    },
    Reset {
        context: String,
    },
    Close {
        context: String,
    },
    /// The clipboard text a key asked for (a reply with `paste`): the
    /// engine does not read the OS's clipboard. See [`paste_text`].
    Paste {
        context: String,
        text: String,
    },
    /// Merge an SKK dictionary file into the personal dictionary. Carries
    /// the token again, so that clients of the launcher's pipe (which do
    /// not know it) cannot ask for it.
    MergeJisyo {
        token: String,
        /// Absolute path of the dictionary to merge.
        path: String,
    },
    /// How many connections and contexts the server has (tests). Needs
    /// the token like `MergeJisyo`.
    Stats {
        token: String,
    },
    /// Save the personal dictionary and exit (the launcher's restart).
    /// Needs the token like `MergeJisyo`.
    Shutdown {
        token: String,
    },
    /// What is wrong with the personal settings (the launcher shows it).
    /// Starts DDSKK, which reads them, if it has not started. Needs the
    /// token like `MergeJisyo`.
    Config {
        token: String,
    },
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum KeyKind {
    #[default]
    Down,
    Up,
}

impl KeyKind {
    fn is_down(&self) -> bool {
        *self == KeyKind::Down
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Modifier {
    Ctrl,
    Shift,
    Alt,
}

/// A normalized key event.
///
/// A printable character without Ctrl/Alt is sent as `text` (Shift is
/// already applied: `"A"`, not `a` + shift). Everything else is sent as
/// `symbol` + `modifiers`, e.g. Ctrl+J is `symbol: "j", modifiers: [ctrl]`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeyEvent {
    #[serde(default, skip_serializing_if = "KeyKind::is_down")]
    pub kind: KeyKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub symbol: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub modifiers: Vec<Modifier>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub repeat: bool,
}

/// Keys that have no text of their own.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NamedKey {
    Return,
    Backspace,
    Space,
    Tab,
    Escape,
    Left,
    Right,
    Home,
    End,
    Delete,
}

impl NamedKey {
    pub fn symbol(self) -> &'static str {
        match self {
            NamedKey::Return => "return",
            NamedKey::Backspace => "backspace",
            NamedKey::Space => "space",
            NamedKey::Tab => "tab",
            NamedKey::Escape => "escape",
            NamedKey::Left => "left",
            NamedKey::Right => "right",
            NamedKey::Home => "home",
            NamedKey::End => "end",
            NamedKey::Delete => "delete",
        }
    }
}

impl KeyEvent {
    fn empty() -> Self {
        KeyEvent {
            kind: KeyKind::Down,
            text: None,
            symbol: None,
            modifiers: Vec::new(),
            repeat: false,
        }
    }

    /// A printable character typed without Ctrl/Alt.
    pub fn text(c: char) -> Self {
        KeyEvent {
            text: Some(c.to_string()),
            ..Self::empty()
        }
    }

    pub fn named(key: NamedKey) -> Self {
        KeyEvent {
            symbol: Some(key.symbol().to_string()),
            ..Self::empty()
        }
    }

    /// Any key by its symbol, e.g. `("f13", [])` or `("space", [Shift])`.
    pub fn symbol(symbol: &str, modifiers: Vec<Modifier>) -> Self {
        KeyEvent {
            symbol: Some(symbol.to_owned()),
            modifiers,
            ..Self::empty()
        }
    }

    /// Ctrl + a letter, e.g. `KeyEvent::ctrl('j')`.
    pub fn ctrl(c: char) -> Self {
        KeyEvent {
            symbol: Some(c.to_ascii_lowercase().to_string()),
            modifiers: vec![Modifier::Ctrl],
            ..Self::empty()
        }
    }
}

/// Input modes reported by the engine.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum InputMode {
    Latin,
    Hiragana,
    Katakana,
    #[serde(rename = "jisx0208-latin")]
    Jisx0208Latin,
    Abbrev,
}

/// A change to apply to the document, in order.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Effect {
    /// Insert text into the document, and put the caret at `cursor`
    /// (UTF-16 code units into `text`), or at its end if `None`.
    Commit {
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cursor: Option<u32>,
    },
    /// Replace the composition. `cursor` counts UTF-16 code units.
    SetPreedit {
        text: String,
        cursor: u32,
    },
    ClearPreedit,
    /// Show (or replace) the candidate list.
    ShowCandidates(CandidateList),
    /// Close the candidate list.
    HideCandidates,
    /// Show (or update) what DDSKK asks for in the minibuffer: a
    /// dictionary registration, a yes or no, a character code...
    #[serde(alias = "show_registration")]
    ShowMinibuffer(Minibuffer),
    /// Close the minibuffer.
    #[serde(alias = "hide_registration")]
    HideMinibuffer,
    /// Show DDSKK's message until the next key. The server does not send
    /// this: it is made from [`Response::message`].
    ShowMessage {
        text: String,
    },
    /// Show the candidate's annotation after `delay_ms`, until the next
    /// key. Made from [`Response::annotation`].
    ShowAnnotation(Annotation),
    /// Remove the message or annotation; made by the frontend, never sent.
    HideMessage,
}

/// The annotation of the candidate in the composition.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Annotation {
    pub text: String,
    /// How long the candidate has to stay before it is shown.
    #[serde(default)]
    pub delay_ms: u32,
}

/// What DDSKK asks for in its minibuffer, such as a dictionary
/// registration: `prompt` (`[辞書登録] かんじ: `) then `text` with the
/// caret at `cursor` (UTF-16 code units into `text`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Minibuffer {
    pub prompt: String,
    pub text: String,
    pub cursor: u32,
    /// Lines of help to show with it (the types of number conversion).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub help: Option<String>,
}

/// One page of DDSKK's candidate list: `items[i]` is chosen with
/// `keys[i]`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CandidateList {
    pub keys: Vec<String>,
    pub items: Vec<String>,
    /// Candidates found after this page.
    pub rest: u32,
    /// More may be found by searching further.
    pub more: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ErrorInfo {
    pub code: String,
    pub message: String,
}

/// A reply from the server. Which fields are present depends on the
/// operation; `ok: false` replies carry `error`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Response {
    pub v: u32,
    pub id: Option<u64>,
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<ErrorInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub generation: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seq: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<InputMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub composing: Option<bool>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub effects: Vec<Effect>,
    /// What DDSKK said about the key (its echo area). Not an effect, so
    /// that a DLL from before it was added can still read the reply.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    /// The annotation of the candidate shown now; see `message`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub annotation: Option<Annotation>,
    /// `command-error` if a command ended with an error; `message` has its
    /// text.  (Up to 0.2.1 also `interaction-unsupported`.)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub warning: Option<String>,
    /// The user's frontend settings, in the reply to `open`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frontend: Option<FrontendSettings>,
    /// What `merge_jisyo` added.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub merge: Option<MergeResult>,
    /// The reply of `stats`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stats: Option<ServerStats>,
    /// The reply of `config`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config: Option<ConfigStatus>,
    /// The key asks for the clipboard text (a paste in a registration):
    /// send it with a `paste` request and use that reply instead.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub paste: bool,
    /// An item of the IME's menu for the frontend to do after the key
    /// (`/@restart` and the like): "restart", "open-settings", ...
    /// Emacs does nothing of the OS's itself.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub menu: Option<String>,
}

/// Most characters of the clipboard a `paste` request carries.
pub const PASTE_MAX_CHARS: usize = 1000;

/// What a `paste` request carries of the clipboard `text`: its first
/// line, at most [`PASTE_MAX_CHARS`] characters (the engine pastes one
/// line, and the rest of the clipboard is none of its business).
pub fn paste_text(text: &str) -> String {
    text.split(['\r', '\n'])
        .next()
        .unwrap_or("")
        .chars()
        .take(PASTE_MAX_CHARS)
        .collect()
}

/// The `paste` request answering `reply`, if it asks for the clipboard:
/// same id, same context, the first line of `clipboard`. A frontend sends
/// it and uses its reply in place of `reply`.
pub fn paste_request(reply: &Response, clipboard: &str) -> Option<Request> {
    if !reply.paste {
        return None;
    }
    Some(Request {
        v: PROTOCOL_VERSION,
        id: reply.id?,
        body: RequestBody::Paste {
            context: reply.context.clone()?,
            text: paste_text(clipboard),
        },
    })
}

/// The reply of `config`: problems with the personal settings, ready to
/// be shown to the user. Empty if all is well.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConfigStatus {
    pub errors: Vec<String>,
    /// As in the reply to `open`. The launcher keeps this and the next
    /// for the time when Emacs is not running.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frontend: Option<FrontendSettings>,
    /// Regular expressions (of Rust's `regex`) for the names of the
    /// applications without the IME.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disabled_applications: Option<Vec<String>>,
}

/// The reply of `stats`: open connections, their contexts, and the
/// engine's sessions (one per context).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServerStats {
    pub connections: u64,
    pub contexts: u64,
    pub sessions: u64,
}

/// The reply of `merge_jisyo`: how many entries (midashi) and candidates
/// were added to the personal dictionary, and where the personal
/// dictionary was backed up first (none if nothing was added or it did
/// not exist yet).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct MergeResult {
    pub entries: u64,
    pub candidates: u64,
    #[serde(default)]
    pub backup: Option<String>,
}

/// Frontend settings written in the user's DDSKK settings
/// (`ddskk-bridge-panel-font`...). A missing field means the default.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct FrontendSettings {
    /// Font name for the candidate list and the registration; default:
    /// Windows's message font.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub panel_font: Option<String>,
    /// Text size relative to Windows's message font, in percent.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub panel_font_percent: Option<u32>,
    /// The keys to take (`ddskk-bridge-latin-mode-map`...).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keys: Option<TakenKeys>,
    /// The faces `ddskk-bridge-panel` and `ddskk-bridge-panel-key`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub panel_colors: Option<PanelColors>,
    /// How long a message stays without a key (default 5000; 0: until the
    /// next key).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message_timeout_ms: Option<u32>,
    /// Characters for the taskbar (`ddskk-bridge-mode-labels`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode_labels: Option<ModeLabels>,
}

/// Colors as `#rrggbb`; those missing are the colors of Windows.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct PanelColors {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub foreground: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub background: Option<String>,
    /// For selection keys and the registration's prompt.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key_foreground: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key_background: Option<String>,
}

/// One character for each input mode; those missing have their default.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct ModeLabels {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub latin: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hiragana: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub katakana: Option<String>,
    #[serde(rename = "jisx0208-latin", skip_serializing_if = "Option::is_none")]
    pub jisx0208_latin: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub abbrev: Option<String>,
}

/// What the launcher tells an application's IME without asking Emacs,
/// which may not be running: from the last time it was.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct AppSettings {
    /// Whether the user wants no IME in this application. `None`: the
    /// launcher does not know yet (Emacs never ran).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub disabled: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frontend: Option<FrontendSettings>,
}

/// A key to take, named as in [`KeyEvent`]: a symbol and its modifiers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeySpec {
    pub symbol: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub modifiers: Vec<Modifier>,
}

impl KeySpec {
    pub fn ctrl(c: char) -> Self {
        KeySpec {
            symbol: c.to_string(),
            modifiers: vec![Modifier::Ctrl],
        }
    }

    /// Whether `key` is this key (pressed or released).
    pub fn matches(&self, key: &KeyEvent) -> bool {
        key.symbol.as_deref() == Some(self.symbol.as_str())
            && [Modifier::Ctrl, Modifier::Shift, Modifier::Alt]
                .iter()
                .all(|m| key.modifiers.contains(m) == self.modifiers.contains(m))
    }
}

/// The keys the user's keymaps give to the IME. The default is also what
/// the server sends without any settings.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct TakenKeys {
    /// Start Emacs if it is not running (these are also in `latin`).
    pub start: Vec<KeySpec>,
    /// Taken in ASCII mode.
    pub latin: Vec<KeySpec>,
    /// Taken in Japanese modes with nothing composed, besides the
    /// printable characters and space.
    pub japanese: Vec<KeySpec>,
    /// Have a meaning of their own while composing. Every key but the
    /// Japanese keyboard's IME keys is taken then anyway.
    pub henkan: Vec<KeySpec>,
}

impl Default for TakenKeys {
    fn default() -> Self {
        let c = KeySpec::ctrl;
        TakenKeys {
            start: vec![c('j')],
            latin: vec![c('j')],
            japanese: vec![c('j')],
            henkan: vec![KeySpec {
                symbol: NamedKey::Escape.symbol().into(),
                modifiers: Vec::new(),
            }],
        }
    }
}

#[derive(Debug)]
pub enum DecodeError {
    TooLong,
    Json(serde_json::Error),
    Version(u32),
}

/// `A:漢字 S:感じ [rest 3+]`, like DDSKK's echo area.
impl std::fmt::Display for CandidateList {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        for (k, item) in self.keys.iter().zip(&self.items) {
            write!(f, "{k}:{item} ")?;
        }
        write!(
            f,
            "[rest {}{}]",
            self.rest,
            if self.more { "+" } else { "" }
        )
    }
}

/// `[辞書登録] かんじ: 感|じ`: the caret shown as `|`.
impl std::fmt::Display for Minibuffer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let text: Vec<u16> = self.text.encode_utf16().collect();
        let at = (self.cursor as usize).min(text.len());
        write!(
            f,
            "{}{}|{}",
            self.prompt,
            String::from_utf16_lossy(&text[..at]),
            String::from_utf16_lossy(&text[at..])
        )
    }
}

impl std::fmt::Display for DecodeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            DecodeError::TooLong => write!(f, "message exceeds {MAX_LINE_BYTES} bytes"),
            DecodeError::Json(e) => write!(f, "invalid message: {e}"),
            DecodeError::Version(v) => write!(f, "unsupported protocol version {v}"),
        }
    }
}

impl std::error::Error for DecodeError {}

/// Serialize a request as one line, newline included.
pub fn encode_request(request: &Request) -> Vec<u8> {
    // Serializing these types cannot fail: all keys are strings.
    let mut line = serde_json::to_vec(request).expect("request is serializable");
    line.push(b'\n');
    line
}

/// Parse one response line (with or without the trailing newline).
pub fn decode_response(line: &[u8]) -> Result<Response, DecodeError> {
    if line.len() > MAX_LINE_BYTES {
        return Err(DecodeError::TooLong);
    }
    let line = line.strip_suffix(b"\n").unwrap_or(line);
    let response: Response = serde_json::from_slice(line).map_err(DecodeError::Json)?;
    if response.v != PROTOCOL_VERSION {
        return Err(DecodeError::Version(response.v));
    }
    Ok(response)
}

/// The launcher's answer to the request `line` when it did not send it
/// on because the Emacs of the connection was replaced: an error reply
/// with [`EMACS_REPLACED`] and the request's id (none if the line does
/// not parse), newline included.
pub fn replaced_reply(line: &[u8]) -> Vec<u8> {
    let id = serde_json::from_slice::<serde_json::Value>(line)
        .ok()
        .and_then(|v| v.get("id").and_then(serde_json::Value::as_u64));
    let reply = serde_json::json!({
        "v": PROTOCOL_VERSION,
        "id": id,
        "ok": false,
        "error": {
            "code": EMACS_REPLACED,
            "message": "Emacs was restarted; the request was not sent",
        },
    });
    let mut line = serde_json::to_vec(&reply).expect("reply is serializable");
    line.push(b'\n');
    line
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_replaced_reply_answers_the_request() {
        let line = encode_request(&Request {
            v: PROTOCOL_VERSION,
            id: 7,
            body: RequestBody::Ping,
        });
        let reply = replaced_reply(&line);
        assert_eq!(reply.last(), Some(&b'\n'));
        let reply = decode_response(&reply).unwrap();
        assert_eq!(reply.id, Some(7));
        assert!(!reply.ok);
        assert_eq!(reply.error.unwrap().code, EMACS_REPLACED);
        assert_eq!(
            decode_response(&replaced_reply(b"junk\n")).unwrap().id,
            None
        );
    }

    #[test]
    fn paste_request_and_reply() {
        let line = encode_request(&Request {
            v: PROTOCOL_VERSION,
            id: 3,
            body: RequestBody::Paste {
                context: "c1".into(),
                text: paste_text("貼る\r\nほか"),
            },
        });
        assert_eq!(
            String::from_utf8(line).unwrap(),
            "{\"v\":1,\"id\":3,\"op\":\"paste\",\"context\":\"c1\",\"text\":\"貼る\"}\n"
        );
        let reply = decode_response(br#"{"v":1,"id":2,"ok":true,"handled":true,"paste":true}"#);
        assert!(reply.unwrap().paste);
        let reply = decode_response(br#"{"v":1,"id":2,"ok":true}"#);
        assert!(!reply.unwrap().paste);
    }

    #[test]
    fn paste_request_answers_a_reply() {
        let reply = |json: &str| decode_response(json.as_bytes()).unwrap();
        let asks = reply(r#"{"v":1,"id":7,"ok":true,"context":"c1","paste":true}"#);
        assert_eq!(
            paste_request(&asks, "怪綺談\nほか"),
            Some(Request {
                v: PROTOCOL_VERSION,
                id: 7,
                body: RequestBody::Paste {
                    context: "c1".into(),
                    text: "怪綺談".into()
                },
            })
        );
        assert_eq!(
            paste_request(&reply(r#"{"v":1,"id":7,"ok":true,"context":"c1"}"#), "x"),
            None
        );
        assert_eq!(
            paste_request(&reply(r#"{"v":1,"id":7,"ok":true,"paste":true}"#), "x"),
            None
        );
    }

    #[test]
    fn paste_text_is_one_short_line() {
        assert_eq!(paste_text(""), "");
        assert_eq!(paste_text("\nabc"), "");
        assert_eq!(paste_text("怪綺談\n"), "怪綺談");
        assert_eq!(
            paste_text(&"あ".repeat(PASTE_MAX_CHARS + 5))
                .chars()
                .count(),
            PASTE_MAX_CHARS
        );
    }

    fn request(id: u64, body: RequestBody) -> String {
        String::from_utf8(encode_request(&Request {
            v: PROTOCOL_VERSION,
            id,
            body,
        }))
        .unwrap()
    }

    #[test]
    fn encodes_key_request() {
        let line = request(
            42,
            RequestBody::Key {
                context: "c1".into(),
                generation: Some(1),
                after_app_key: true,
                key: KeyEvent::ctrl('J'),
            },
        );
        assert_eq!(
            line,
            r#"{"v":1,"id":42,"op":"key","context":"c1","generation":1,"after_app_key":true,"key":{"symbol":"j","modifiers":["ctrl"]}}"#
                .to_owned()
                + "\n"
        );
    }

    #[test]
    fn encodes_unit_and_text_requests() {
        assert_eq!(
            request(1, RequestBody::Ping),
            "{\"v\":1,\"id\":1,\"op\":\"ping\"}\n"
        );
        let line = request(
            2,
            RequestBody::Key {
                context: "c".into(),
                generation: None,
                after_app_key: false,
                key: KeyEvent::text('K'),
            },
        );
        assert_eq!(
            line,
            "{\"v\":1,\"id\":2,\"op\":\"key\",\"context\":\"c\",\"key\":{\"text\":\"K\"}}\n"
        );
    }

    #[test]
    fn decodes_key_response() {
        let r = decode_response(
            "{\"v\":1,\"id\":9,\"ok\":true,\"context\":\"a\",\"generation\":1,\"seq\":3,\
             \"handled\":true,\"mode\":\"hiragana\",\"composing\":false,\
             \"effects\":[{\"type\":\"commit\",\"text\":\"漢字\"},{\"type\":\"clear_preedit\"}]}\n"
                .as_bytes(),
        )
        .unwrap();
        assert_eq!(r.mode, Some(InputMode::Hiragana));
        assert_eq!(
            r.effects,
            vec![
                Effect::Commit {
                    text: "漢字".into(),
                    cursor: None,
                },
                Effect::ClearPreedit
            ]
        );
        let r = decode_response(
            r#"{"v":1,"id":7,"ok":true,"effects":[{"type":"commit","text":"「」","cursor":1}]}"#
                .as_bytes(),
        )
        .unwrap();
        assert_eq!(
            r.effects,
            [Effect::Commit {
                text: "「」".into(),
                cursor: Some(1),
            }]
        );
    }

    #[test]
    fn decodes_candidate_effects() {
        let r = decode_response(
            r#"{"v":1,"id":9,"ok":true,"effects":[{"type":"show_candidates","keys":["A","S"],"items":["寛治","莞爾"],"rest":1,"more":true},{"type":"hide_candidates"}]}"#
                .as_bytes(),
        )
        .unwrap();
        assert_eq!(
            r.effects,
            vec![
                Effect::ShowCandidates(CandidateList {
                    keys: vec!["A".into(), "S".into()],
                    items: vec!["寛治".into(), "莞爾".into()],
                    rest: 1,
                    more: true,
                }),
                Effect::HideCandidates
            ]
        );
    }

    #[test]
    fn colors_and_labels() {
        let json = r##"{"panel_colors":{"background":"#112233"},"mode_labels":{"hiragana":"か","jisx0208-latin":"全"}}"##;
        let f: FrontendSettings = serde_json::from_str(json).unwrap();
        let labels = f.mode_labels.clone().unwrap();
        assert_eq!(labels.hiragana.as_deref(), Some("か"));
        assert_eq!(labels.jisx0208_latin.as_deref(), Some("全"));
        assert_eq!(serde_json::to_string(&f).unwrap(), json);
    }

    #[test]
    fn taken_keys() {
        let keys: TakenKeys = serde_json::from_str(
            r#"{"start":[{"symbol":"henkan"}],"latin":[{"symbol":"henkan"},{"symbol":"space","modifiers":["shift"]}]}"#,
        )
        .unwrap();
        let s_spc = KeyEvent::symbol("space", vec![Modifier::Shift]);
        assert!(keys.latin[1].matches(&s_spc));
        assert!(!keys.latin[1].matches(&KeyEvent::named(NamedKey::Space)));
        assert!(!keys.latin[0].matches(&KeyEvent::ctrl('j')));
        // What is missing has its default.
        assert_eq!(keys.japanese, TakenKeys::default().japanese);
    }

    #[test]
    fn config_messages() {
        let line = encode_request(&Request {
            v: PROTOCOL_VERSION,
            id: 6,
            body: RequestBody::Config { token: "t".into() },
        });
        assert_eq!(
            String::from_utf8(line).unwrap().trim_end(),
            r#"{"v":1,"id":6,"op":"config","token":"t"}"#
        );
        let r = decode_response(
            r#"{"v":1,"id":6,"ok":true,"config":{"errors":["init.el:2: だめ"]}}"#.as_bytes(),
        )
        .unwrap();
        assert_eq!(r.config.unwrap().errors, ["init.el:2: だめ"]);
    }

    #[test]
    fn decodes_frontend_settings() {
        let line = r#"{"v":1,"id":2,"ok":true,"context":"c","generation":1,"seq":0,"handled":false,"mode":"latin","composing":false,"effects":[],"frontend":{"panel_font":"BIZ UDGothic","panel_font_percent":175}}"#;
        let r: Response = serde_json::from_str(line).unwrap();
        assert_eq!(
            r.frontend,
            Some(FrontendSettings {
                panel_font: Some("BIZ UDGothic".into()),
                panel_font_percent: Some(175),
                ..Default::default()
            })
        );
        let r: Response =
            serde_json::from_str(r#"{"v":1,"id":2,"ok":true,"frontend":{}}"#).unwrap();
        assert_eq!(r.frontend, Some(FrontendSettings::default()));
    }

    #[test]
    fn merge_jisyo_round_trip() {
        assert_eq!(
            request(
                3,
                RequestBody::MergeJisyo {
                    token: "t".into(),
                    path: "C:\\d\\jisyo".into(),
                }
            ),
            r#"{"v":1,"id":3,"op":"merge_jisyo","token":"t","path":"C:\\d\\jisyo"}"#.to_owned()
                + "\n"
        );
        let r = decode_response(
            br#"{"v":1,"id":3,"ok":true,"merge":{"entries":2,"candidates":5,"backup":null}}"#,
        )
        .unwrap();
        assert_eq!(
            r.merge,
            Some(MergeResult {
                entries: 2,
                candidates: 5,
                backup: None,
            })
        );
    }

    #[test]
    fn stats_round_trip() {
        assert_eq!(
            request(4, RequestBody::Stats { token: "t".into() }),
            "{\"v\":1,\"id\":4,\"op\":\"stats\",\"token\":\"t\"}\n"
        );
        let r = decode_response(
            br#"{"v":1,"id":4,"ok":true,"stats":{"connections":2,"contexts":1,"sessions":1}}"#,
        )
        .unwrap();
        assert_eq!(
            r.stats,
            Some(ServerStats {
                connections: 2,
                contexts: 1,
                sessions: 1,
            })
        );
    }

    #[test]
    fn shutdown_round_trip() {
        assert_eq!(
            request(5, RequestBody::Shutdown { token: "t".into() }),
            "{\"v\":1,\"id\":5,\"op\":\"shutdown\",\"token\":\"t\"}\n"
        );
    }

    #[test]
    fn decodes_minibuffer_effects() {
        let minibuffer = Effect::ShowMinibuffer(Minibuffer {
            prompt: "[辞書登録] ほげ: ".into(),
            text: "▼漢字".into(),
            cursor: 3,
            help: Some("#0\n#1".into()),
        });
        // The first names too, from a server older than the DLL.
        for (show, hide) in [
            ("show_minibuffer", "hide_minibuffer"),
            ("show_registration", "hide_registration"),
        ] {
            let line = format!(
                r##"{{"v":1,"id":9,"ok":true,"effects":[{{"type":"{show}","prompt":"[辞書登録] ほげ: ","text":"▼漢字","cursor":3,"help":"#0\n#1"}},{{"type":"{hide}"}}]}}"##
            );
            let r = decode_response(line.as_bytes()).unwrap();
            assert_eq!(r.effects, vec![minibuffer.clone(), Effect::HideMinibuffer]);
        }
    }

    #[test]
    fn open_says_what_the_client_understands() {
        assert_eq!(
            request(
                2,
                RequestBody::Open {
                    context: "c".into(),
                    features: vec![FEATURE_MINIBUFFER.into()],
                }
            ),
            "{\"v\":1,\"id\":2,\"op\":\"open\",\"context\":\"c\",\"features\":[\"minibuffer\"]}\n"
        );
        // Without features, as from an older client.
        let old: Request =
            serde_json::from_str(r#"{"v":1,"id":2,"op":"open","context":"c"}"#).unwrap();
        assert_eq!(
            old.body,
            RequestBody::Open {
                context: "c".into(),
                features: vec![],
            }
        );
    }

    #[test]
    fn decodes_error_and_modes() {
        let r = decode_response(
            br#"{"v":1,"id":null,"ok":false,"error":{"code":"bad_json","message":"Invalid JSON"}}"#,
        )
        .unwrap();
        assert!(!r.ok);
        assert_eq!(r.error.unwrap().code, "bad_json");
        let r = decode_response(br#"{"v":1,"id":1,"ok":true,"mode":"jisx0208-latin"}"#).unwrap();
        assert_eq!(r.mode, Some(InputMode::Jisx0208Latin));
    }

    #[test]
    fn rejects_bad_input() {
        assert!(matches!(
            decode_response(br#"{"v":2,"id":1,"ok":true}"#),
            Err(DecodeError::Version(2))
        ));
        assert!(matches!(
            decode_response(b"{oops"),
            Err(DecodeError::Json(_))
        ));
        let long = vec![b' '; MAX_LINE_BYTES + 1];
        assert!(matches!(decode_response(&long), Err(DecodeError::TooLong)));
    }
}
