//! `ddskk-cli`: drive the real DDSKK in an Emacs server from the terminal.
//!
//! ```text
//! ddskk-cli [--emacs PATH] [--lisp-dir DIR] [--dump-file PDMP] [--verbose] [--check-routing] [--clipboard TEXT] [KEYS...]
//! ddskk-cli --server 127.0.0.1:PORT [KEYS...]   # token from DDSKK_BRIDGE_TOKEN
//! ddskk-cli --bench ROUNDS [KEYS...]           # latency of keys sent to DDSKK
//! ```
//!
//! Keys are routed like the TSF frontend does: `ddskk-bridge-routing` decides
//! from its cached state whether a key goes to DDSKK; other keys go to the
//! "application" (a simple text model) without any IPC. With
//! `--check-routing` every key is sent to DDSKK anyway, and the CLI reports
//! keys where the prediction differs from the engine's decision.
//!
//! KEYS use Emacs `kbd`-like notation: `C-j Kanji SPC RET`. Each
//! character of a word is one key; `C-x`, `SPC`, `RET`, `DEL`/`BS`, `TAB`
//! and `ESC` are single keys. Without KEYS, each line of standard input
//! is read as KEYS.
//!
//! `--clipboard TEXT` is the clipboard a paste (Ctrl+V in a registration)
//! gets, as the launcher reads it on Windows; without it, the clipboard is
//! empty.

use std::io::{self, BufRead, BufReader, Write};
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use ddskk_bridge_ipc_client::{Client, discovery};
use ddskk_bridge_protocol::{
    CandidateList, Effect, FEATURES, KeyEvent, Minibuffer, Modifier, NamedKey, RequestBody,
    Response, paste_text,
};
use ddskk_bridge_routing::{Action, Connection, Event, State, update};

const STARTUP_TIMEOUT: Duration = Duration::from_secs(60);
const CALL_DEADLINE: Duration = Duration::from_secs(5);
const CONTEXT: &str = "cli";

struct Options {
    emacs: String,
    lisp_dir: PathBuf,
    /// Start Emacs from this pdmp (lisp/ddskk-bridge-dump.el).
    dump: Option<PathBuf>,
    server: Option<SocketAddr>,
    verbose: bool,
    check_routing: bool,
    /// Type the keys this many times and report latencies.
    bench: Option<usize>,
    /// The clipboard text for pastes.
    clipboard: String,
    keys: Vec<String>,
}

/// Keys typed by `--bench` without KEYS: everyday conversions with words
/// of SKK-JISYO.L, okurigana, the candidate list and latin text; each
/// round ends committed.
const BENCH_KEYS: &str = "C-j Kanji SPC RET watasiha Henkan SPC RET wo Siyou SPC RET \
     simasu. KiNi SPC RET naru. Kanji SPC SPC SPC SPC SPC x x RET Ookii SPC RET \
     C-l abc RET";

fn parse_options() -> Result<Options, String> {
    let mut options = Options {
        emacs: "emacs".into(),
        lisp_dir: PathBuf::from("lisp"),
        dump: None,
        server: None,
        verbose: false,
        check_routing: false,
        bench: None,
        clipboard: String::new(),
        keys: Vec::new(),
    };
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        let mut value = |name: &str| args.next().ok_or(format!("{name} needs a value"));
        match arg.as_str() {
            "--emacs" => options.emacs = value("--emacs")?,
            "--lisp-dir" => options.lisp_dir = PathBuf::from(value("--lisp-dir")?),
            "--dump-file" => options.dump = Some(PathBuf::from(value("--dump-file")?)),
            "--server" => {
                let addr = value("--server")?;
                options.server = Some(addr.parse().map_err(|e| format!("--server {addr}: {e}"))?);
            }
            "--verbose" => options.verbose = true,
            "--clipboard" => options.clipboard = value("--clipboard")?,
            "--check-routing" => options.check_routing = true,
            "--bench" => {
                let n = value("--bench")?;
                options.bench = Some(n.parse().map_err(|e| format!("--bench {n}: {e}"))?);
            }
            "-h" | "--help" => return Err(String::new()),
            _ if arg.starts_with("--") => return Err(format!("unknown option {arg}")),
            _ => options.keys.push(arg),
        }
    }
    Ok(options)
}

/// Parse `kbd`-like notation into (label, key) pairs.
fn parse_keys(notation: &str) -> Result<Vec<(String, KeyEvent)>, String> {
    let mut keys = Vec::new();
    for word in notation.split_whitespace() {
        let named = match word {
            "SPC" => Some(NamedKey::Space),
            "RET" => Some(NamedKey::Return),
            "DEL" | "BS" => Some(NamedKey::Backspace),
            "TAB" => Some(NamedKey::Tab),
            "ESC" | "<escape>" => Some(NamedKey::Escape),
            "<left>" => Some(NamedKey::Left),
            "<right>" => Some(NamedKey::Right),
            "<home>" => Some(NamedKey::Home),
            "<end>" => Some(NamedKey::End),
            "<delete>" => Some(NamedKey::Delete),
            _ => None,
        };
        if let Some(named) = named {
            keys.push((word.to_owned(), KeyEvent::named(named)));
        } else if let Some(key) = parse_symbol(word) {
            keys.push((word.to_owned(), key));
        } else if word.starts_with("C-") || word.starts_with("S-") {
            return Err(format!("unsupported key {word}"));
        } else {
            for c in word.chars() {
                keys.push((c.to_string(), KeyEvent::text(c)));
            }
        }
    }
    Ok(keys)
}

/// A key with modifiers or a name, in Emacs's notation: `C-j`, `S-SPC`,
/// `C-;`, `<f13>`, `S-<left>`...
fn parse_symbol(word: &str) -> Option<KeyEvent> {
    let mut modifiers = Vec::new();
    let mut base = word;
    while base.len() > 2 {
        let modifier = match &base.as_bytes()[..2] {
            b"C-" => Modifier::Ctrl,
            b"S-" => Modifier::Shift,
            _ => break,
        };
        modifiers.push(modifier);
        base = &base[2..];
    }
    if let Some(name) = base.strip_prefix('<').and_then(|b| b.strip_suffix('>')) {
        return Some(KeyEvent::symbol(name, modifiers));
    }
    if modifiers.is_empty() {
        return None;
    }
    let symbol = match base {
        "SPC" => "space",
        "RET" => "return",
        "TAB" => "tab",
        "DEL" => "backspace",
        _ if base.len() == 1 => base,
        _ => return None,
    };
    Some(KeyEvent::symbol(&symbol.to_ascii_lowercase(), modifiers))
}

fn random_token() -> Result<String, String> {
    let mut bytes = [0u8; 32];
    getrandom::fill(&mut bytes).map_err(|e| format!("cannot generate token: {e}"))?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

/// An Emacs server process started by this CLI. Killed on drop.
struct EmacsServer {
    child: Child,
    port: u16,
}

impl EmacsServer {
    fn spawn(
        emacs: &str,
        lisp_dir: &Path,
        dump: Option<&Path>,
        token: &str,
        verbose: bool,
    ) -> Result<Self, String> {
        let mut child = Command::new(emacs)
            .args(discovery::emacs_args(lisp_dir, dump))
            .env("DDSKK_BRIDGE_TOKEN", token)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| format!("cannot start {emacs}: {e}"))?;

        // Emacs reports the port on stderr. Keep reading it on a thread so
        // that Emacs never blocks on a full pipe; echo it with --verbose.
        let stderr = child.stderr.take().expect("stderr is piped");
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            let mut sent = false;
            for line in discovery::lossy_lines(BufReader::new(stderr)) {
                if !sent && let Some(port) = line.strip_prefix("DDSKK-BRIDGE-PORT ") {
                    let _ = tx.send(port.trim().parse::<u16>().ok());
                    sent = true;
                } else if verbose {
                    eprintln!("emacs: {line}");
                }
            }
        });
        let mut server = EmacsServer { child, port: 0 };
        match rx.recv_timeout(STARTUP_TIMEOUT) {
            Ok(Some(port)) => {
                server.port = port;
                Ok(server)
            }
            Ok(None) => Err("Emacs printed an invalid port".into()),
            Err(_) => Err(format!(
                "Emacs did not start the server (rerun with --verbose); exit status: {:?}",
                server.child.try_wait().ok().flatten()
            )),
        }
    }
}

impl Drop for EmacsServer {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// What an application without an IME would show, plus the composition.
#[derive(Default)]
struct Document {
    text: String,
    /// Bytes of `text` after the caret.
    after: usize,
    preedit: String,
    candidates: Option<CandidateList>,
    registration: Option<Minibuffer>,
    /// DDSKK's message about the last key, or the candidate's annotation.
    message: Option<String>,
}

impl Document {
    fn apply_effects(&mut self, effects: &[Effect]) {
        for effect in effects {
            match effect {
                Effect::Commit { text, cursor } => {
                    self.insert(text);
                    let units = text.encode_utf16().count();
                    let cursor = cursor.map_or(units, |c| c as usize).min(units);
                    let after: Vec<u16> = text.encode_utf16().skip(cursor).collect();
                    self.after += String::from_utf16_lossy(&after).len();
                }
                Effect::SetPreedit { text, .. } => self.preedit = text.clone(),
                Effect::ClearPreedit => self.preedit.clear(),
                Effect::ShowCandidates(list) => self.candidates = Some(list.clone()),
                Effect::HideCandidates => self.candidates = None,
                Effect::ShowMinibuffer(r) => self.registration = Some(r.clone()),
                Effect::HideMinibuffer => self.registration = None,
                Effect::ShowMessage { text } => self.message = Some(text.clone()),
                Effect::ShowAnnotation(a) => self.message = Some(a.text.clone()),
                Effect::HideMessage => self.message = None,
            }
        }
    }

    fn insert(&mut self, text: &str) {
        self.text.insert_str(self.text.len() - self.after, text);
    }

    fn pass_through(&mut self, key: &KeyEvent) {
        match (
            key.text.as_deref(),
            key.symbol.as_deref(),
            key.modifiers.is_empty(),
        ) {
            (Some(t), _, _) => self.insert(t),
            (_, Some("return"), true) => self.insert("\n"),
            (_, Some("space"), true) => self.insert(" "),
            (_, Some("backspace"), true) => {
                let at = self.text.len() - self.after;
                if let Some((start, _)) = self.text[..at].char_indices().next_back() {
                    self.text.remove(start);
                }
            }
            _ => {}
        }
    }
}

fn describe(label: &str, taken: bool, response: Option<&Response>) -> String {
    let mut out = format!("{label:<4} {}", if taken { "ime" } else { "app" });
    let Some(response) = response else {
        return out + "  (no IPC)";
    };
    if let Some(mode) = response.mode {
        out += &format!(" mode={}", format!("{mode:?}").to_lowercase());
    }
    for effect in &response.effects {
        match effect {
            Effect::Commit { text, cursor } => {
                out += &format!(" commit={text:?}");
                if let Some(cursor) = cursor {
                    out += &format!("@{cursor}");
                }
            }
            Effect::SetPreedit { text, cursor } => out += &format!(" preedit={text:?}@{cursor}"),
            Effect::ClearPreedit => {}
            Effect::ShowCandidates(list) => out += &format!(" list=[{list}]"),
            Effect::HideCandidates => out += " list=closed",
            Effect::ShowMinibuffer(r) => out += &format!(" registration=[{r}]"),
            Effect::HideMinibuffer => out += " registration=closed",
            // Never sent: see `Response::message`.
            Effect::ShowMessage { .. } | Effect::ShowAnnotation(_) | Effect::HideMessage => {}
        }
    }
    if let Some(m) = &response.message {
        out += &format!(" message={m:?}");
    }
    if let Some(a) = &response.annotation {
        out += &format!(" annotation={:?}+{}ms", a.text, a.delay_ms);
    }
    if let Some(w) = &response.warning {
        out += &format!(" warning={w}");
    }
    // The launcher would do it; the CLI only shows it.
    if let Some(m) = &response.menu {
        out += &format!(" menu={m}");
    }
    out
}

/// The CLI's stand-in for the TSF frontend.
struct Session {
    client: Client,
    state: State,
    doc: Document,
    check_routing: bool,
    mismatches: usize,
    /// No per-key output (benchmarks).
    quiet: bool,
    /// Round trip of every key sent to the server.
    timings: Vec<(String, Duration)>,
    /// What a paste gets (`--clipboard`).
    clipboard: String,
}

impl Session {
    /// Run `event`; return whether a taken key was given back.
    fn handle(&mut self, event: Event) -> bool {
        let (state, actions) = update(std::mem::take(&mut self.state), event);
        self.state = state;
        let mut given_back = false;
        for action in actions {
            match action {
                Action::ApplyEffects { effects, .. } => self.doc.apply_effects(&effects),
                Action::GiveBack => given_back = true,
                _ => {}
            }
        }
        given_back
    }

    fn type_keys(&mut self, notation: &str) -> Result<(), String> {
        for (label, key) in parse_keys(notation)? {
            self.doc.message = None;
            let taken = self.state.takes_key(&key);
            if !taken {
                self.state.note_app_key(&key);
            }
            if !taken && !self.check_routing {
                self.doc.pass_through(&key);
                if !self.quiet {
                    println!("{}", describe(&label, false, None));
                }
                continue;
            }
            let after_app_key = self
                .state
                .focus
                .as_mut()
                .is_some_and(|f| std::mem::take(&mut f.app_key));
            let start = Instant::now();
            let mut response = self
                .client
                .call(RequestBody::Key {
                    context: CONTEXT.into(),
                    generation: None,
                    after_app_key,
                    key: key.clone(),
                })
                .map_err(|e| e.to_string())?;
            if response.paste {
                // The engine does not read the clipboard: give it, as the
                // launcher does.
                response = self
                    .client
                    .call(RequestBody::Paste {
                        context: CONTEXT.into(),
                        text: paste_text(&self.clipboard),
                    })
                    .map_err(|e| e.to_string())?;
            }
            let elapsed = start.elapsed();
            self.timings.push((label.clone(), elapsed));
            let handled = response.handled == Some(true);
            let mut line = format!(
                "{}  ({:.2} ms)",
                describe(&label, taken, Some(&response)),
                elapsed.as_secs_f64() * 1e3
            );
            // A taken key the engine declines is given back to the
            // application (after its commit); a key the engine wants must
            // have been taken.
            if handled && !taken {
                self.mismatches += 1;
                line += &format!("  MISMATCH: routing={taken} engine={handled}");
            }
            if taken && !handled {
                line += "  (given back)";
            }
            if !self.quiet || line.contains("MISMATCH") {
                println!("{line}");
            }
            if taken {
                let key_copy = key.clone();
                if self.handle(Event::KeyReply {
                    context: CONTEXT.into(),
                    key,
                    response,
                }) {
                    self.doc.pass_through(&key_copy);
                }
            } else {
                self.doc.pass_through(&key);
                self.doc.apply_effects(&response.effects);
                self.handle(Event::ControlReply {
                    context: CONTEXT.into(),
                    response,
                });
            }
        }
        if self.quiet {
            return Ok(());
        }
        print!(
            "document: {:?}  preedit: {:?}",
            self.doc.text, self.doc.preedit
        );
        if let Some(r) = &self.doc.registration {
            print!("  registration: {r}");
        }
        if let Some(list) = &self.doc.candidates {
            print!("  list: {list}");
        }
        if let Some(m) = &self.doc.message {
            print!("  message: {m}");
        }
        println!();
        Ok(())
    }
}

fn run(options: Options) -> Result<(), String> {
    let (_server, addr, token) = match options.server {
        Some(addr) => {
            let token = std::env::var("DDSKK_BRIDGE_TOKEN")
                .map_err(|_| "--server needs DDSKK_BRIDGE_TOKEN".to_string())?;
            (None, addr, token)
        }
        None => {
            let token = random_token()?;
            let started = Instant::now();
            let server = EmacsServer::spawn(
                &options.emacs,
                &options.lisp_dir,
                options.dump.as_deref(),
                &token,
                options.verbose,
            )?;
            let addr = SocketAddr::from(([127, 0, 0, 1], server.port));
            eprintln!(
                "Emacs server on {addr} (started in {:.1} s)",
                started.elapsed().as_secs_f64()
            );
            (Some(server), addr, token)
        }
    };

    let client = Client::connect(addr, &token, CALL_DEADLINE).map_err(|e| e.to_string())?;
    let mut session = Session {
        client,
        state: State::default(),
        doc: Document::default(),
        check_routing: options.check_routing,
        mismatches: 0,
        quiet: options.bench.is_some(),
        timings: Vec::new(),
        clipboard: options.clipboard.clone(),
    };
    session.handle(Event::SetEnabled(true));
    session.handle(Event::ConnectionUp);
    session.handle(Event::FocusChanged(Some(CONTEXT.into())));
    for body in [
        RequestBody::Open {
            context: CONTEXT.into(),
            features: FEATURES.map(String::from).to_vec(),
        },
        RequestBody::Focus {
            context: CONTEXT.into(),
            focused: true,
        },
    ] {
        let response = session.client.call(body).map_err(|e| e.to_string())?;
        if let Some(keys) = response.frontend.as_ref().and_then(|f| f.keys.clone()) {
            session.state.keys = keys;
        }
        session.handle(Event::ControlReply {
            context: CONTEXT.into(),
            response,
        });
    }
    debug_assert_eq!(session.state.connection, Connection::Ready);

    if let Some(rounds) = options.bench {
        let keys = if options.keys.is_empty() {
            BENCH_KEYS.to_string()
        } else {
            options.keys.join(" ")
        };
        bench(&mut session, &keys, rounds)?;
    } else if options.keys.is_empty() {
        let stdin = io::stdin();
        print!("> ");
        io::stdout().flush().ok();
        for line in stdin.lock().lines() {
            let line = line.map_err(|e| e.to_string())?;
            if let Err(e) = session.type_keys(&line) {
                eprintln!("error: {e}");
                if session.client.is_broken() {
                    return Err("connection lost".into());
                }
            }
            print!("> ");
            io::stdout().flush().ok();
        }
        println!();
    } else {
        session.type_keys(&options.keys.join(" "))?;
    }
    if session.mismatches > 0 {
        return Err(format!("{} routing mismatch(es)", session.mismatches));
    }
    Ok(())
}

/// Type `keys` `rounds` times; print the latency distribution of the
/// keys sent to DDSKK (the first round separately: it loads the
/// dictionaries).
fn bench(session: &mut Session, keys: &str, rounds: usize) -> Result<(), String> {
    for round in 0..rounds {
        session.type_keys(keys)?;
        if session.doc.registration.is_some() || !session.doc.preedit.is_empty() {
            return Err(format!(
                "round {round} did not end committed (a word missing from the dictionary?)"
            ));
        }
        if round == 0 {
            println!("first round: {}", summary(&session.timings));
            session.timings.clear();
        }
    }
    if rounds > 1 {
        println!("other rounds: {}", summary(&session.timings));
    }
    Ok(())
}

/// `n keys  p50 … p95 … p99 … max … (KEY)` in milliseconds.
fn summary(timings: &[(String, Duration)]) -> String {
    if timings.is_empty() {
        return "no keys".into();
    }
    let mut ms: Vec<f64> = timings.iter().map(|(_, d)| d.as_secs_f64() * 1e3).collect();
    ms.sort_by(f64::total_cmp);
    let pct = |q: f64| ms[((q * ms.len() as f64).ceil() as usize).clamp(1, ms.len()) - 1];
    let (slowest, max) = timings
        .iter()
        .map(|(k, d)| (k, d.as_secs_f64() * 1e3))
        .max_by(|a, b| a.1.total_cmp(&b.1))
        .expect("not empty");
    format!(
        "{} keys  p50 {:.2} ms  p95 {:.2} ms  p99 {:.2} ms  max {:.2} ms ({slowest})",
        ms.len(),
        pct(0.50),
        pct(0.95),
        pct(0.99),
        max
    )
}

fn main() -> ExitCode {
    match parse_options() {
        Err(message) => {
            if !message.is_empty() {
                eprintln!("ddskk-cli: {message}");
            }
            eprintln!(
                "usage: ddskk-cli [--emacs PATH] [--lisp-dir DIR] [--dump-file PDMP] [--verbose] [--check-routing] [KEYS...]\n       \
                 ddskk-cli --server 127.0.0.1:PORT [KEYS...]  (token in DDSKK_BRIDGE_TOKEN)\n       \
                 ddskk-cli --bench ROUNDS [KEYS...]"
            );
            ExitCode::from(2)
        }
        Ok(options) => match run(options) {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("ddskk-cli: {e}");
                ExitCode::FAILURE
            }
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_kbd_notation() {
        let keys = parse_keys("C-j Ka SPC RET DEL").unwrap();
        let labels: Vec<_> = keys.iter().map(|(l, _)| l.as_str()).collect();
        assert_eq!(labels, ["C-j", "K", "a", "SPC", "RET", "DEL"]);
        assert_eq!(keys[0].1, KeyEvent::ctrl('j'));
        assert_eq!(keys[1].1, KeyEvent::text('K'));
        assert_eq!(keys[3].1, KeyEvent::named(NamedKey::Space));
        assert!(parse_keys("C-jj").is_err());
    }

    #[test]
    fn document_model() {
        let mut doc = Document::default();
        doc.pass_through(&KeyEvent::text('a'));
        doc.pass_through(&KeyEvent::named(NamedKey::Return));
        doc.pass_through(&KeyEvent::ctrl('l'));
        doc.pass_through(&KeyEvent::text('b'));
        doc.pass_through(&KeyEvent::named(NamedKey::Backspace));
        assert_eq!(doc.text, "a\n");
        doc.apply_effects(&[
            Effect::Commit {
                text: "漢字".into(),
                cursor: None,
            },
            Effect::SetPreedit {
                text: "▽か".into(),
                cursor: 2,
            },
        ]);
        assert_eq!(doc.text, "a\n漢字");
        assert_eq!(doc.preedit, "▽か");
        doc.apply_effects(&[Effect::Commit {
            text: "「」".into(),
            cursor: Some(1),
        }]);
        doc.pass_through(&KeyEvent::text('x'));
        assert_eq!(doc.text, "a\n漢字「x」");
        doc.pass_through(&KeyEvent::named(NamedKey::Backspace));
        doc.pass_through(&KeyEvent::named(NamedKey::Backspace));
        assert_eq!(doc.text, "a\n漢字」");
    }
}
