//! `ddskk-cli`: drive the real DDSKK in an Emacs server from the terminal.
//!
//! ```text
//! ddskk-cli [--emacs PATH] [--lisp-dir DIR] [--verbose] [KEYS...]
//! ddskk-cli --server 127.0.0.1:PORT [KEYS...]   # token from DDSKK_IME_TOKEN
//! ```
//!
//! KEYS use Emacs `kbd`-like notation: `C-j Kanji SPC RET`. Each
//! character of a word is one key; `C-x`, `SPC`, `RET`, `DEL`/`BS`, `TAB`
//! and `ESC` are single keys. Without KEYS, each line of standard input
//! is read as KEYS.

use std::io::{self, BufRead, BufReader, Write};
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use ddskk_ime_ipc_client::Client;
use ddskk_ime_protocol::{Effect, KeyEvent, NamedKey, RequestBody, Response};

const STARTUP_TIMEOUT: Duration = Duration::from_secs(60);
const CALL_DEADLINE: Duration = Duration::from_secs(5);
const CONTEXT: &str = "cli";

struct Options {
    emacs: String,
    lisp_dir: PathBuf,
    server: Option<SocketAddr>,
    verbose: bool,
    keys: Vec<String>,
}

fn parse_options() -> Result<Options, String> {
    let mut options = Options {
        emacs: "emacs".into(),
        lisp_dir: PathBuf::from("lisp"),
        server: None,
        verbose: false,
        keys: Vec::new(),
    };
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        let mut value = |name: &str| args.next().ok_or(format!("{name} needs a value"));
        match arg.as_str() {
            "--emacs" => options.emacs = value("--emacs")?,
            "--lisp-dir" => options.lisp_dir = PathBuf::from(value("--lisp-dir")?),
            "--server" => {
                let addr = value("--server")?;
                options.server = Some(addr.parse().map_err(|e| format!("--server {addr}: {e}"))?);
            }
            "--verbose" => options.verbose = true,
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
            "ESC" => Some(NamedKey::Escape),
            _ => None,
        };
        if let Some(named) = named {
            keys.push((word.to_owned(), KeyEvent::named(named)));
        } else if let Some(letter) = word.strip_prefix("C-") {
            let mut chars = letter.chars();
            match (chars.next(), chars.next()) {
                (Some(c), None) if c.is_ascii_alphabetic() => {
                    keys.push((word.to_owned(), KeyEvent::ctrl(c)))
                }
                _ => return Err(format!("unsupported key {word}")),
            }
        } else {
            for c in word.chars() {
                keys.push((c.to_string(), KeyEvent::text(c)));
            }
        }
    }
    Ok(keys)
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
    fn spawn(emacs: &str, lisp_dir: &Path, token: &str, verbose: bool) -> Result<Self, String> {
        let lisp = |name: &str| lisp_dir.join(name).to_string_lossy().into_owned();
        let mut child = Command::new(emacs)
            .args(["-Q", "--batch", "-L"])
            .arg(lisp_dir)
            .args(["-l", &lisp("ddskk-ime-init.el")])
            .args(["-l", &lisp("ddskk-server.el")])
            .args(["-f", "ddskk-server-run-batch"])
            .env("DDSKK_IME_TOKEN", token)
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
            for line in BufReader::new(stderr).lines() {
                let Ok(line) = line else { break };
                if !sent && let Some(port) = line.strip_prefix("DDSKK-IME-PORT ") {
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
    preedit: String,
}

impl Document {
    fn apply(&mut self, key: &KeyEvent, response: &Response) {
        if response.handled != Some(true) {
            self.pass_through(key);
        }
        for effect in &response.effects {
            match effect {
                Effect::Commit { text } => self.text.push_str(text),
                Effect::SetPreedit { text, .. } => self.preedit = text.clone(),
                Effect::ClearPreedit => self.preedit.clear(),
            }
        }
    }

    fn pass_through(&mut self, key: &KeyEvent) {
        match (
            key.text.as_deref(),
            key.symbol.as_deref(),
            key.modifiers.is_empty(),
        ) {
            (Some(t), _, _) => self.text.push_str(t),
            (_, Some("return"), true) => self.text.push('\n'),
            (_, Some("space"), true) => self.text.push(' '),
            (_, Some("backspace"), true) => {
                self.text.pop();
            }
            _ => {}
        }
    }
}

fn describe(label: &str, response: &Response) -> String {
    let mut out = format!(
        "{label:<4} {} mode={}",
        if response.handled == Some(true) {
            "ime"
        } else {
            "app"
        },
        response
            .mode
            .map(|m| format!("{m:?}").to_lowercase())
            .unwrap_or_default()
    );
    for effect in &response.effects {
        match effect {
            Effect::Commit { text } => out += &format!(" commit={text:?}"),
            Effect::SetPreedit { text, cursor } => out += &format!(" preedit={text:?}@{cursor}"),
            Effect::ClearPreedit => {}
        }
    }
    if let Some(w) = &response.warning {
        out += &format!(" warning={w}");
    }
    out
}

fn type_keys(client: &mut Client, doc: &mut Document, notation: &str) -> Result<(), String> {
    for (label, key) in parse_keys(notation)? {
        let start = Instant::now();
        let response = client
            .call(RequestBody::Key {
                context: CONTEXT.into(),
                generation: None,
                key: key.clone(),
            })
            .map_err(|e| e.to_string())?;
        let elapsed = start.elapsed();
        doc.apply(&key, &response);
        println!(
            "{}  ({:.2} ms)",
            describe(&label, &response),
            elapsed.as_secs_f64() * 1e3
        );
    }
    println!("document: {:?}  preedit: {:?}", doc.text, doc.preedit);
    Ok(())
}

fn run(options: Options) -> Result<(), String> {
    let (_server, addr, token) = match options.server {
        Some(addr) => {
            let token = std::env::var("DDSKK_IME_TOKEN")
                .map_err(|_| "--server needs DDSKK_IME_TOKEN".to_string())?;
            (None, addr, token)
        }
        None => {
            let token = random_token()?;
            let started = Instant::now();
            let server =
                EmacsServer::spawn(&options.emacs, &options.lisp_dir, &token, options.verbose)?;
            let addr = SocketAddr::from(([127, 0, 0, 1], server.port));
            eprintln!(
                "Emacs server on {addr} (started in {:.1} s)",
                started.elapsed().as_secs_f64()
            );
            (Some(server), addr, token)
        }
    };

    let mut client = Client::connect(addr, &token, CALL_DEADLINE).map_err(|e| e.to_string())?;
    for body in [
        RequestBody::Open {
            context: CONTEXT.into(),
        },
        RequestBody::Focus {
            context: CONTEXT.into(),
            focused: true,
        },
    ] {
        client.call(body).map_err(|e| e.to_string())?;
    }

    let mut doc = Document::default();
    if options.keys.is_empty() {
        let stdin = io::stdin();
        print!("> ");
        io::stdout().flush().ok();
        for line in stdin.lock().lines() {
            let line = line.map_err(|e| e.to_string())?;
            if let Err(e) = type_keys(&mut client, &mut doc, &line) {
                eprintln!("error: {e}");
                if client.is_broken() {
                    return Err("connection lost".into());
                }
            }
            print!("> ");
            io::stdout().flush().ok();
        }
        println!();
        Ok(())
    } else {
        type_keys(&mut client, &mut doc, &options.keys.join(" "))
    }
}

fn main() -> ExitCode {
    match parse_options() {
        Err(message) => {
            if !message.is_empty() {
                eprintln!("ddskk-cli: {message}");
            }
            eprintln!(
                "usage: ddskk-cli [--emacs PATH] [--lisp-dir DIR] [--verbose] [KEYS...]\n       \
                 ddskk-cli --server 127.0.0.1:PORT [KEYS...]  (token in DDSKK_IME_TOKEN)"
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
    fn document_passes_through_unhandled_keys() {
        let mut doc = Document::default();
        let unhandled = Response {
            v: 1,
            id: Some(1),
            ok: true,
            error: None,
            server: None,
            context: None,
            generation: None,
            seq: None,
            handled: Some(false),
            mode: None,
            composing: None,
            effects: vec![Effect::ClearPreedit],
            warning: None,
        };
        doc.apply(&KeyEvent::text('a'), &unhandled);
        doc.apply(&KeyEvent::named(NamedKey::Return), &unhandled);
        doc.apply(&KeyEvent::ctrl('l'), &unhandled);
        assert_eq!(doc.text, "a\n");
        let handled = Response {
            handled: Some(true),
            effects: vec![
                Effect::Commit {
                    text: "漢字".into(),
                },
                Effect::SetPreedit {
                    text: "▽か".into(),
                    cursor: 2,
                },
            ],
            ..unhandled
        };
        doc.apply(&KeyEvent::text('a'), &handled);
        assert_eq!(doc.text, "a\n漢字");
        assert_eq!(doc.preedit, "▽か");
    }
}
