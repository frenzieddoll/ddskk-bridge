//! How frontends find the running Emacs server.
//!
//! The launcher (`ddskk-bridge-server`) starts Emacs and writes the port and
//! token to a file only the user can read (by default
//! `%LOCALAPPDATA%\ddskk-bridge\server.json` on Windows). Frontends read it
//! to connect. The launcher deletes the file when Emacs exits; the pid
//! lets a frontend tell a stale file (left by a crash) from a live server
//! without trying to connect, which on Windows takes seconds to fail.

use std::fs;
use std::io::{self, Write};
use std::net::{Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// Contents of the discovery file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServerInfo {
    /// Port on 127.0.0.1.
    pub port: u16,
    /// Shared secret for `hello`.
    pub token: String,
    /// Process id of Emacs.
    pub pid: u32,
}

impl ServerInfo {
    pub fn addr(&self) -> SocketAddr {
        SocketAddr::from((Ipv4Addr::LOCALHOST, self.port))
    }

    /// Read the file at `path`. A missing or unreadable file is `None`:
    /// either way there is no server to connect to.
    pub fn read(path: &Path) -> Option<ServerInfo> {
        let bytes = fs::read(path).ok()?;
        serde_json::from_slice(&bytes).ok()
    }

    /// Write the file at `path` so that readers never see half of it.
    pub fn write(&self, path: &Path) -> io::Result<()> {
        if let Some(dir) = path.parent() {
            fs::create_dir_all(dir)?;
        }
        let tmp = path.with_extension("json.tmp");
        let json = serde_json::to_vec(self).map_err(io::Error::other)?;
        write_private(&tmp, &json)?;
        fs::rename(&tmp, path)
    }

    /// Read the file at `path` if the Emacs it describes still runs: a
    /// launcher that was killed leaves the file behind.
    #[cfg(target_os = "linux")]
    pub fn read_live(path: &Path) -> Option<ServerInfo> {
        ServerInfo::read(path).filter(|info| Path::new("/proc").join(info.pid.to_string()).exists())
    }

    /// Delete the file at `path` if it still describes this server.
    pub fn remove_if_current(&self, path: &Path) -> io::Result<()> {
        if ServerInfo::read(path).as_ref() == Some(self) {
            fs::remove_file(path)?;
        }
        Ok(())
    }
}

/// Write a file only the user can read: it holds the token. (On Windows
/// %LOCALAPPDATA% is already private.)
fn write_private(path: &Path, contents: &[u8]) -> io::Result<()> {
    let mut options = fs::File::options();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        // The mode only applies to a new file.
        match fs::remove_file(path) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
            _ => {}
        }
        options.mode(0o600);
    }
    options.open(path)?.write_all(contents)
}

/// Directory for the discovery file and the Emacs log.
///
/// `%LOCALAPPDATA%\ddskk-bridge` on Windows, `$XDG_RUNTIME_DIR/ddskk-bridge` or
/// `~/.cache/ddskk-bridge` elsewhere.
pub fn state_dir() -> Option<PathBuf> {
    let base = if cfg!(windows) {
        std::env::var_os("LOCALAPPDATA").map(PathBuf::from)
    } else {
        std::env::var_os("XDG_RUNTIME_DIR")
            .map(PathBuf::from)
            .or_else(|| std::env::var_os("HOME").map(|h| Path::new(&h).join(".cache")))
    };
    base.map(|b| b.join("ddskk-bridge"))
}

/// Default path of the discovery file.
pub fn default_path() -> Option<PathBuf> {
    state_dir().map(|d| d.join("server.json"))
}

/// Lines of Emacs's stderr. Not all of it is UTF-8 (Windows Emacs writes
/// some messages in the ANSI code page), so lines are decoded lossily
/// instead of ending the stream at the first invalid one.
pub fn lossy_lines(reader: impl std::io::BufRead) -> impl Iterator<Item = String> {
    reader.split(b'\n').map_while(|line| {
        let line = line.ok()?;
        let line = String::from_utf8_lossy(&line);
        Some(line.strip_suffix('\r').unwrap_or(&line).to_string())
    })
}

/// Arguments for the Emacs that runs the server, with the Lisp in
/// `lisp_dir`. With `dump`, Emacs starts from that pdmp (made by
/// `lisp/ddskk-bridge-dump.el`, which already holds the Lisp) and only does
/// what each start needs.
pub fn emacs_args(lisp_dir: &Path, dump: Option<&Path>) -> Vec<std::ffi::OsString> {
    let mut args: Vec<std::ffi::OsString> = Vec::new();
    if let Some(dump) = dump {
        let mut option = std::ffi::OsString::from("--dump-file=");
        option.push(dump);
        args.push(option);
    }
    args.extend(["-Q", "--batch", "-L"].map(Into::into));
    args.push(lisp_dir.into());
    if dump.is_some() {
        args.extend(["-f", "ddskk-bridge--start"].map(Into::into));
    } else {
        for file in ["ddskk-bridge-init.el", "ddskk-server.el"] {
            args.push("-l".into());
            args.push(lisp_dir.join(file).into());
        }
    }
    args.extend(["-f", "ddskk-server-run-batch"].map(Into::into));
    args
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn emacs_args_with_and_without_a_dump() {
        let lisp = Path::new("L");
        let plain: Vec<String> = emacs_args(lisp, None)
            .iter()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        assert_eq!(plain[..4], ["-Q", "--batch", "-L", "L"]);
        assert_eq!(plain[4], "-l");
        assert!(plain[5].ends_with("ddskk-bridge-init.el"));
        assert_eq!(plain[plain.len() - 2..], ["-f", "ddskk-server-run-batch"]);
        let dumped: Vec<String> = emacs_args(lisp, Some(Path::new("D.pdmp")))
            .iter()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        assert_eq!(
            dumped,
            [
                "--dump-file=D.pdmp",
                "-Q",
                "--batch",
                "-L",
                "L",
                "-f",
                "ddskk-bridge--start",
                "-f",
                "ddskk-server-run-batch"
            ]
        );
    }

    #[test]
    fn lossy_lines_survive_other_encodings() {
        let input: &[u8] = b"Starting\r\n\x81\x65quote\x81\x66\nDDSKK-BRIDGE-PORT 1\n";
        let lines: Vec<String> = lossy_lines(input).collect();
        assert_eq!(lines.len(), 3);
        assert_eq!(lines[0], "Starting");
        assert_eq!(lines[2], "DDSKK-BRIDGE-PORT 1");
    }

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "ddskk-bridge-discovery-{name}-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        dir
    }

    fn info(port: u16) -> ServerInfo {
        ServerInfo {
            port,
            token: "x".repeat(64),
            pid: 42,
        }
    }

    #[test]
    fn write_then_read() {
        let dir = temp_dir("rw");
        let path = dir.join("sub").join("server.json");
        assert_eq!(ServerInfo::read(&path), None);
        info(5000).write(&path).unwrap();
        assert_eq!(ServerInfo::read(&path), Some(info(5000)));
        assert_eq!(info(5000).addr().to_string(), "127.0.0.1:5000");
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn remove_only_the_current_server() {
        let dir = temp_dir("rm");
        let path = dir.join("server.json");
        info(5001).write(&path).unwrap();
        // An older server exiting must not remove its successor's file.
        info(5000).remove_if_current(&path).unwrap();
        assert!(path.exists());
        info(5001).remove_if_current(&path).unwrap();
        assert!(!path.exists());
        info(5001).remove_if_current(&path).unwrap(); // already gone: fine
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn garbage_is_no_server() {
        let dir = temp_dir("bad");
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("server.json");
        fs::write(&path, b"{not json").unwrap();
        assert_eq!(ServerInfo::read(&path), None);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn private_and_only_while_emacs_runs() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("ddskk-live-{}", std::process::id()));
        let path = dir.join("server.json");
        let mut info = ServerInfo {
            port: 1,
            token: "t".into(),
            pid: std::process::id(),
        };
        info.write(&path).unwrap();
        let mode = fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
        assert_eq!(ServerInfo::read_live(&path).as_ref(), Some(&info));
        // Above the largest pid Linux gives out.
        info.pid = u32::MAX;
        info.write(&path).unwrap();
        assert_eq!(ServerInfo::read_live(&path), None);
        fs::remove_dir_all(&dir).unwrap();
    }
}
