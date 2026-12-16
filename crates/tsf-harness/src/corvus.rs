//! CorvusSKK's mode keys, read from its settings
//! (`%APPDATA%\CorvusSKK\config.xml`), so that `bench --ime corvus`
//! types the same sequence as with DDSKK Bridge whatever keys the user
//! set.
//!
//! CorvusSKK has two key maps: `keymap` matches the character a key
//! makes (`\cj` is Ctrl+J, `l` is l), `vkeymap` the virtual key with
//! modifiers (`C\xDD` is Ctrl and VK 0xDD). Alternatives are separated
//! by `|`. Only the first usable alternative is taken.

use std::path::PathBuf;

/// The keys `bench` needs, as `host::parse_keys` tokens.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModeKeys {
    /// Hiragana mode (DDSKK's C-j).
    pub hiragana: String,
    /// ASCII mode (DDSKK's C-l in hiragana mode).
    pub ascii: String,
}

/// CorvusSKK's defaults, for a setting that is not in the file.
const DEFAULT_JMODE: &str = "\\cj";
const DEFAULT_ASCII: &str = "l";

pub fn config_path() -> Option<PathBuf> {
    std::env::var_os("APPDATA").map(|d| PathBuf::from(d).join("CorvusSKK").join("config.xml"))
}

/// The mode keys from the user's settings (or CorvusSKK's defaults when
/// there is no file).
pub fn mode_keys() -> Result<ModeKeys, String> {
    let text = match config_path().map(std::fs::read_to_string) {
        Some(Ok(text)) => text,
        _ => String::new(),
    };
    mode_keys_from(&text)
}

pub fn mode_keys_from(config: &str) -> Result<ModeKeys, String> {
    let key = |name: &str, default: &str| -> Result<String, String> {
        let vkey = setting(config, "vkeymap", name);
        if let Some(token) = vkey.as_deref().and_then(first_vkey) {
            return Ok(token);
        }
        let chars = setting(config, "keymap", name);
        // A setting that is there but empty turns the key off.
        let chars = chars
            .as_deref()
            .unwrap_or(if vkey.is_some() { "" } else { default });
        first_char_key(chars).ok_or(format!(
            "CorvusSKK has no usable key for {name} (keymap {chars:?}, vkeymap {:?})",
            vkey.unwrap_or_default()
        ))
    };
    Ok(ModeKeys {
        hiragana: key("jmode", DEFAULT_JMODE)?,
        ascii: key("ascii", DEFAULT_ASCII)?,
    })
}

/// The value of `<key name="NAME" value="..."/>` in `<section name="SECTION">`.
fn setting(config: &str, section: &str, name: &str) -> Option<String> {
    let start = config.find(&format!("<section name=\"{section}\">"))?;
    let body = &config[start..];
    let body = &body[..body.find("</section>")?];
    let tag = format!("<key name=\"{name}\" value=\"");
    let rest = &body[body.find(&tag)? + tag.len()..];
    let value = &rest[..rest.find('"')?];
    Some(
        value
            .replace("&lt;", "<")
            .replace("&gt;", ">")
            .replace("&quot;", "\"")
            .replace("&apos;", "'")
            .replace("&amp;", "&"),
    )
}

/// `C\xDD` -> `C-<vkDD>`, `S\x09` -> `S-<vk09>`, `\x2E` -> `<vk2E>`.
fn first_vkey(value: &str) -> Option<String> {
    value.split('|').find_map(|alt| {
        let (modifier, hex) = match alt.split_once("\\x")? {
            ("", hex) => ("", hex),
            ("C", hex) => ("C-", hex),
            ("S", hex) => ("S-", hex),
            _ => return None,
        };
        let vk = u8::from_str_radix(hex, 16).ok()?;
        Some(format!("{modifier}<vk{vk:02X}>"))
    })
}

/// `\cj` -> `C-j`, `l` -> `l`, `\x20` -> `SPC`.
fn first_char_key(value: &str) -> Option<String> {
    value.split('|').find_map(|alt| {
        if let Some(c) = alt.strip_prefix("\\c") {
            let c = c.chars().next().filter(char::is_ascii_alphabetic)?;
            return Some(format!("C-{}", c.to_ascii_lowercase()));
        }
        let c = match alt.strip_prefix("\\x") {
            Some(hex) => char::from(u8::from_str_radix(hex, 16).ok()?),
            None => {
                let mut chars = alt.chars();
                let c = chars.next()?;
                if chars.next().is_some() {
                    return None; // a class such as [0-9]
                }
                c
            }
        };
        match c {
            ' ' => Some("SPC".into()),
            'a'..='z' | 'A'..='Z' | '0'..='9' | '.' | ',' | '-' => Some(c.to_string()),
            _ => None,
        }
    })
}

/// DDSKK makes `n` before a consonant (or before SPC) ん; CorvusSKK
/// does only what its rule list says, and its usual list has `nn` but no
/// `n` alone, so `Kanji` would become かじ. Type `nn` there instead.
pub fn double_n(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    let mut out = String::new();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        out.push(c);
        if c.eq_ignore_ascii_case(&'n') {
            match chars.get(i + 1) {
                // nn is ん already: keep both.
                Some(next) if next.eq_ignore_ascii_case(&'n') => {
                    out.push(*next);
                    i += 1;
                }
                Some(next) if "aiueoyAIUEOY".contains(*next) => {}
                // A consonant, a symbol or the end of the word.
                Some(_) | None => out.push('n'),
            }
        }
        i += 1;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(jmode: (&str, &str), ascii: (&str, &str)) -> String {
        format!(
            "<skk>\n<section name=\"keymap\">\n<key name=\"ascii\" value=\"{}\" />\n\
             <key name=\"jmode\" value=\"{}\" />\n</section>\n\
             <section name=\"vkeymap\">\n<key name=\"ascii\" value=\"{}\" />\n\
             <key name=\"jmode\" value=\"{}\" />\n</section>\n</skk>",
            ascii.0, jmode.0, ascii.1, jmode.1
        )
    }

    #[test]
    fn virtual_keys_come_first() {
        let keys = mode_keys_from(&config(("", "C\\xDD"), ("", "C\\xDC"))).unwrap();
        assert_eq!(keys.hiragana, "C-<vkDD>");
        assert_eq!(keys.ascii, "C-<vkDC>");
    }

    #[test]
    fn character_keys() {
        let keys = mode_keys_from(&config(("\\cj|\\cq", ""), ("l", ""))).unwrap();
        assert_eq!(keys.hiragana, "C-j");
        assert_eq!(keys.ascii, "l");
    }

    #[test]
    fn defaults_without_a_file() {
        let keys = mode_keys_from("").unwrap();
        assert_eq!(keys.hiragana, "C-j");
        assert_eq!(keys.ascii, "l");
    }

    #[test]
    fn n_before_a_consonant_is_doubled() {
        assert_eq!(double_n("Kanji"), "Kannji");
        assert_eq!(double_n("Henkan"), "Hennkann");
        assert_eq!(double_n("naru."), "naru.");
        assert_eq!(double_n("KiNi"), "KiNi");
        assert_eq!(double_n("konnya"), "konnya");
        assert_eq!(double_n("kanya"), "kanya");
    }

    #[test]
    fn a_key_turned_off_is_an_error() {
        assert!(mode_keys_from(&config(("", ""), ("l", ""))).is_err());
    }

    #[cfg(windows)]
    #[test]
    fn the_keys_parse() {
        for token in ["C-<vkDD>", "S-<vk09>", "<vk2E>"] {
            assert_eq!(crate::host::parse_keys(token).unwrap().len(), 1, "{token}");
        }
        assert!(crate::host::parse_keys("<vkZZ>").is_err());
    }
}
