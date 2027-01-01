//! The table, and the cases to look at.

use std::collections::BTreeMap;

use crate::{Entry, Outcome, Results};

/// (name in the results, title, the cases are the same on every OS)
pub const SUITES: [(&str, &str, bool); 12] = [
    ("e2e", "変換の基本", true),
    ("stop", "Emacs が止まる・再起動する", true),
    ("keys", "IME のキーを変えた設定", true),
    ("keys-ime", "同、Emacs が止まったとき", true),
    ("password", "パスワード欄", true),
    ("features", "設定の要る機能・一部だけ使える機能", true),
    ("routing", "キーの予測とエンジンの一致", true),
    ("ert", "変換の中身（ERT）", true),
    ("merge", "個人辞書の取り込み", false),
    ("rust", "Rust の単体テスト", false),
    ("own", "その OS だけの確認", false),
    ("run", "スクリプト", false),
];

pub fn show(runs: &[Results]) -> String {
    let mut out = String::new();
    for run in runs {
        out += &format!("{}:", run.info("os"));
        for (key, value) in run.info.iter().filter(|(k, _)| k != "os") {
            out += &format!(" {key} {value} ");
        }
        out = out.trim_end().to_string() + "\n";
    }
    if runs
        .iter()
        .any(|r| r.info("commit") != runs[0].info("commit"))
    {
        out += "注意: コミットが違うので、ケースの違いは版の違いかもしれない\n";
    }
    out += "\n";
    out += &table(runs);
    out += &to_look_at(runs);
    out
}

/// "ok/all" for every suite and place, a column for each run.
fn table(runs: &[Results]) -> String {
    let mut rows = vec![vec!["確かめること".to_string(), "通したところ".to_string()]];
    rows[0].extend(runs.iter().map(|r| r.info("os").to_string()));
    for (suite, title, _) in SUITES.iter().filter(|s| s.0 != "run") {
        let mut places: Vec<&str> = Vec::new();
        for e in runs.iter().flat_map(|r| &r.entries) {
            if e.suite == *suite && !places.contains(&e.place.as_str()) {
                places.push(&e.place);
            }
        }
        for (i, place) in places.iter().enumerate() {
            let title = if i == 0 { title } else { "" };
            let mut row = vec![title.to_string(), place.to_string()];
            row.extend(runs.iter().map(|r| cell(&outcomes(r, suite, Some(place)))));
            rows.push(row);
        }
    }
    let columns = rows[0].len();
    let widths: Vec<usize> = (0..columns)
        .map(|c| rows.iter().map(|r| width(&r[c])).max().unwrap_or(0))
        .collect();
    let mut out = String::new();
    for row in rows {
        let mut line = String::new();
        for (text, width_) in row.iter().zip(&widths) {
            line += text;
            line += &" ".repeat(width_ - width(text) + 2);
        }
        out += line.trim_end();
        out.push('\n');
    }
    out
}

/// The worst outcome of each case, with its reason.
fn outcomes<'a>(
    run: &'a Results,
    suite: &str,
    place: Option<&str>,
) -> BTreeMap<&'a str, (Outcome, &'a Entry)> {
    let mut cases = BTreeMap::new();
    for e in &run.entries {
        if e.suite == suite && place.is_none_or(|p| p == e.place) {
            let worst = cases.entry(e.case.as_str()).or_insert((e.outcome, e));
            if e.outcome > worst.0 {
                *worst = (e.outcome, e);
            }
        }
    }
    cases
}

fn cell(cases: &BTreeMap<&str, (Outcome, &Entry)>) -> String {
    if cases.is_empty() {
        return "-".into();
    }
    let count = |o| cases.values().filter(|c| c.0 == o).count();
    let mut text = format!("{}/{}", count(Outcome::Ok), cases.len());
    for (outcome, word) in [
        (Outcome::Fail, "FAIL"),
        (Outcome::Missing, "未実行"),
        (Outcome::Known, "既知"),
        (Outcome::Skip, "対象外"),
    ] {
        if count(outcome) > 0 {
            text += &format!(" {word}{}", count(outcome));
        }
    }
    text
}

/// Every case that did not pass everywhere, with what each run said.
fn to_look_at(runs: &[Results]) -> String {
    let mut out = String::new();
    for (suite, title, shared) in SUITES {
        let of_runs: Vec<_> = runs.iter().map(|r| outcomes(r, suite, None)).collect();
        let mut cases: Vec<&str> = of_runs.iter().flat_map(|c| c.keys().copied()).collect();
        cases.sort_unstable();
        cases.dedup();
        for case in cases {
            let passed = |c: &BTreeMap<&str, (Outcome, &Entry)>| {
                c.get(case).is_some_and(|c| c.0 == Outcome::Ok)
            };
            // Absent is only worth a word where a suite ran on both.
            let fine = of_runs
                .iter()
                .all(|c| passed(c) || (!c.contains_key(case) && (!shared || c.is_empty())));
            if fine {
                continue;
            }
            out += &format!("\n{title}: {case}\n");
            for (run, cases) in runs.iter().zip(&of_runs) {
                if cases.is_empty() || (!shared && !cases.contains_key(case)) {
                    continue;
                }
                out += &format!("  {:<8} {}\n", run.info("os"), said(run, suite, case));
            }
        }
    }
    if out.is_empty() {
        "\n見直すものはない（どのケースも、流したところの全部で通った）\n".into()
    } else {
        format!(
            "\n全部では通らなかったもの（known は文書にある制約、skip はそこでは試せないもの）\n{out}"
        )
    }
}

/// "ok (2), known: x11-gtk4, wayland-gtk4 (reason)"
fn said(run: &Results, suite: &str, case: &str) -> String {
    let entries: Vec<_> = run
        .entries
        .iter()
        .filter(|e| e.suite == suite && e.case == case)
        .collect();
    let mut parts = Vec::new();
    for outcome in Outcome::ALL {
        let of: Vec<_> = entries.iter().filter(|e| e.outcome == outcome).collect();
        let Some(first) = of.first() else { continue };
        let mut part = format!("{}: ", outcome.word());
        let mut places: Vec<&str> = of.iter().map(|e| e.place.as_str()).collect();
        places.dedup();
        part += &places.join(", ");
        if !first.reason.is_empty() {
            part += &format!(" ({})", first.reason);
        }
        parts.push(part);
    }
    if parts.is_empty() {
        "このケースがない".into()
    } else {
        parts.join("  /  ")
    }
}

/// Columns in a terminal: Japanese takes two.
fn width(text: &str) -> usize {
    text.chars()
        .map(|c| if c >= '\u{2e80}' { 2 } else { 1 })
        .sum()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(os: &str, entries: &[(&str, &str, Outcome, &str)]) -> Results {
        Results {
            info: vec![("os".into(), os.into()), ("commit".into(), "1".into())],
            entries: entries
                .iter()
                .map(|(suite, place, outcome, case)| Entry {
                    suite: (*suite).into(),
                    place: (*place).into(),
                    outcome: *outcome,
                    case: (*case).into(),
                    reason: String::new(),
                })
                .collect(),
        }
    }

    #[test]
    fn two_runs() {
        use Outcome::*;
        let linux = run(
            "linux",
            &[
                ("e2e", "cli", Ok, "a"),
                ("e2e", "x11-gtk4", Known, "a"),
                ("own", "fcitx5", Ok, "panel"),
            ],
        );
        let windows = run(
            "windows",
            &[("e2e", "cli", Ok, "a"), ("e2e", "edit", Fail, "b")],
        );
        let text = show(&[linux, windows]);
        for line in [
            "変換の基本          cli           1/1        1/1",
            "                    edit          -          0/1 FAIL1",
            "変換の基本: a",
            "  linux    ok: cli  /  known: x11-gtk4",
            "  windows  ok: cli",
            "  linux    このケースがない",
        ] {
            assert!(text.contains(line), "{line}\n---\n{text}");
        }
        assert!(!text.contains("panel"));
    }

    #[test]
    fn nothing_to_look_at() {
        let runs = [
            run("linux", &[("e2e", "cli", Outcome::Ok, "a")]),
            run("windows", &[("ert", "ert", Outcome::Ok, "b")]),
        ];
        assert!(show(&runs).contains("見直すものはない"));
    }
}
