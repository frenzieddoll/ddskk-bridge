//! The personal settings (`init.el`) a new user starts with: only the
//! dictionaries chosen at installation. The launcher makes them, not
//! setup.exe, which runs as an administrator and could put them into
//! another user's home.

use std::fs::File;
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};

/// The main dictionaries: used without any setting.
const BASE: [&str; 4] = ["L", "ML", "M", "S"];

/// Those to search before the main dictionary, which has other candidates
/// for their entries: "today" as a word, postal codes as plain numbers.
const FIRST: [&str; 3] = ["lisp", "zipcode", "office.zipcode"];

/// The order of the others in init.el, which is the order of their
/// candidates. Ones not listed here follow.
const ORDER: [&str; 17] = [
    "lisp",
    "zipcode",
    "office.zipcode",
    "jinmei",
    "fullname",
    "propernoun",
    "geo",
    "station",
    "okinawa",
    "law",
    "assoc",
    "pubdic+",
    "edict",
    "JIS2",
    "JIS2004",
    "JIS3_4",
    "itaiji",
];

/// `~/.ddskk-bridge/user`, made if missing (HOME as Emacs sees it).
pub fn user_dir() -> Result<PathBuf, String> {
    let home = std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .ok_or("cannot find the home directory")?;
    let dir = PathBuf::from(home).join(".ddskk-bridge").join("user");
    std::fs::create_dir_all(&dir).map_err(|e| format!("cannot create {}: {e}", dir.display()))?;
    Ok(dir)
}

/// Make init.el in `user` if this user has never used ddskk-bridge:
/// there are no settings and no personal dictionary yet. `lisp_dir` is
/// that of the installation.
pub fn make_for_new_user(user: &Path, lisp_dir: &Path) -> Result<(), String> {
    if ["init.el", "init", "jisyo"]
        .iter()
        .any(|name| user.join(name).exists())
    {
        return Ok(());
    }
    make(&user.join("init.el"), lisp_dir)
}

/// Make the first `init_el`; never overwrite one.
pub fn make(init_el: &Path, lisp_dir: &Path) -> Result<(), String> {
    let root = lisp_dir.parent().unwrap_or(lisp_dir);
    let text = text(
        &installed(&root.join("dict")),
        &root.join("doc").join("user-init-example.el"),
    );
    match File::create_new(init_el).and_then(|mut f| f.write_all(text.as_bytes())) {
        Err(e) if e.kind() != ErrorKind::AlreadyExists => {
            Err(format!("cannot create {}: {e}", init_el.display()))
        }
        _ => Ok(()),
    }
}

/// The installed dictionaries besides the main one, without `SKK-JISYO.`.
fn installed(dict: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(dict)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name().into_string().ok()?;
            Some(name.strip_prefix("SKK-JISYO.")?.to_string())
        })
        .filter(|name| !BASE.contains(&name.as_str()))
        .collect();
    let place = |name: &String| ORDER.iter().position(|o| o == name).unwrap_or(ORDER.len());
    names.sort_by(|a, b| place(a).cmp(&place(b)).then_with(|| a.cmp(b)));
    names
}

fn text(dictionaries: &[String], example: &Path) -> String {
    let mut text = format!(
        ";;; init.el --- DDSKK settings for ddskk-bridge  -*- lexical-binding: t; -*-

;; ddskk-bridge の個人設定。通常の DDSKK と同じ書き方で書く。
;; 書き換えたら、タスクバーの入力モードを右クリックして「Emacs を再起動」を選ぶ。
;; 設定の例: {}

",
        example.display()
    );
    if dictionaries.is_empty() {
        text.push_str(
            ";; 基本の辞書のほかに辞書を使うときは、インストーラーで選ぶか
;; ~/.ddskk-bridge/jisyo に置いて、次のように書く。
;; (ddskk-bridge-add-jisyo \"SKK-JISYO.jinmei\")
",
        );
    } else {
        text.push_str(
            ";; インストールのときに選んだ辞書。書いた順に、基本の辞書の後で引く
;; （'first を付けたものは先に引く）。使わない辞書は行を消す。
",
        );
        for name in dictionaries {
            let first = if FIRST.contains(&name.as_str()) {
                " 'first"
            } else {
                ""
            };
            text.push_str(&format!(
                "(ddskk-bridge-add-jisyo \"SKK-JISYO.{name}\"{first})\n"
            ));
        }
    }
    text
}

#[cfg(test)]
mod tests {
    use super::*;

    /// An installation with `dictionaries` and an empty user directory.
    fn place(test: &str, dictionaries: &[&str]) -> (PathBuf, PathBuf) {
        let root = std::env::temp_dir().join(format!("ddskk-first-{}-{test}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        for dir in ["dict", "lisp", "user"] {
            std::fs::create_dir_all(root.join(dir)).unwrap();
        }
        for name in dictionaries {
            std::fs::write(root.join("dict").join(name), "").unwrap();
        }
        (root.join("user"), root.join("lisp"))
    }

    fn settings(user: &Path) -> Vec<String> {
        std::fs::read_to_string(user.join("init.el"))
            .unwrap()
            .lines()
            .filter(|l| !l.is_empty() && !l.starts_with(';'))
            .map(Into::into)
            .collect()
    }

    #[test]
    fn lists_the_chosen_dictionaries() {
        let (user, lisp) = place(
            "chosen",
            &[
                "SKK-JISYO.L",
                "SKK-JISYO.geo",
                "SKK-JISYO.zipcode",
                "SKK-JISYO.lisp",
                "SKK-JISYO.jinmei",
                "other",
            ],
        );
        make_for_new_user(&user, &lisp).unwrap();
        assert_eq!(
            settings(&user),
            [
                "(ddskk-bridge-add-jisyo \"SKK-JISYO.lisp\" 'first)",
                "(ddskk-bridge-add-jisyo \"SKK-JISYO.zipcode\" 'first)",
                "(ddskk-bridge-add-jisyo \"SKK-JISYO.jinmei\")",
                "(ddskk-bridge-add-jisyo \"SKK-JISYO.geo\")",
            ]
        );
        std::fs::remove_dir_all(user.parent().unwrap()).unwrap();
    }

    #[test]
    fn only_comments_without_dictionaries() {
        let (user, lisp) = place("none", &["SKK-JISYO.M"]);
        make_for_new_user(&user, &lisp).unwrap();
        assert!(settings(&user).is_empty());
        std::fs::remove_dir_all(user.parent().unwrap()).unwrap();
    }

    #[test]
    fn leaves_users_from_before_alone() {
        for name in ["init.el", "init", "jisyo"] {
            let (user, lisp) = place(&format!("before-{name}"), &["SKK-JISYO.geo"]);
            std::fs::write(user.join(name), "mine").unwrap();
            make_for_new_user(&user, &lisp).unwrap();
            assert_eq!(std::fs::read_dir(&user).unwrap().count(), 1);
            make(&user.join(name), &lisp).unwrap();
            assert_eq!(std::fs::read_to_string(user.join(name)).unwrap(), "mine");
            std::fs::remove_dir_all(user.parent().unwrap()).unwrap();
        }
    }
}
