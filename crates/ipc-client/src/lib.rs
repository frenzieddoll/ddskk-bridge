//! Blocking client for the ddskk-bridge Emacs server.
//!
//! One persistent connection, one request in flight at a time. Every call
//! has a deadline; after a timeout or any I/O error the connection is
//! marked broken, because we can no longer tell whether the server
//! processed the request. The caller then reconnects and resets its
//! contexts instead of resending.

pub mod discovery;
#[cfg(windows)]
pub mod pipe;
#[cfg(feature = "settings")]
pub mod settings;

use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;

use ddskk_bridge_protocol::{
    DecodeError, MAX_LINE_BYTES, PROTOCOL_VERSION, Request, RequestBody, Response, decode_response,
    encode_request,
};

#[derive(Debug)]
pub enum Error {
    Io(io::Error),
    /// No reply before the deadline. The connection is now broken.
    Timeout,
    /// The server closed the connection.
    Closed,
    /// The reply could not be understood.
    Protocol(String),
    /// The server answered `ok: false`.
    Server {
        code: String,
        message: String,
    },
    /// An earlier failure left the connection in an unknown state.
    Broken,
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Io(e) => write!(f, "I/O error: {e}"),
            Error::Timeout => write!(f, "server did not reply in time"),
            Error::Closed => write!(f, "server closed the connection"),
            Error::Protocol(m) => write!(f, "protocol error: {m}"),
            Error::Server { code, message } => write!(f, "server error {code}: {message}"),
            Error::Broken => write!(f, "connection is broken; reconnect"),
        }
    }
}

impl std::error::Error for Error {}

impl From<DecodeError> for Error {
    fn from(e: DecodeError) -> Self {
        Error::Protocol(e.to_string())
    }
}

pub type Result<T> = std::result::Result<T, Error>;

/// A byte stream to the server whose reads and writes give up after a
/// timeout (`io::ErrorKind::TimedOut` or `WouldBlock`).
pub trait Transport: Read + Write {
    fn set_timeout(&mut self, timeout: Duration) -> io::Result<()>;
}

impl Transport for TcpStream {
    fn set_timeout(&mut self, timeout: Duration) -> io::Result<()> {
        self.set_read_timeout(Some(timeout))?;
        self.set_write_timeout(Some(timeout))
    }
}

pub struct Client {
    /// Requests are written through `get_mut`: one request in flight, so
    /// the buffer never holds a reply when writing.
    stream: BufReader<Box<dyn Transport>>,
    next_id: u64,
    broken: bool,
    /// The server's name and versions, from `hello` (`connect` only).
    server: Option<String>,
}

impl Client {
    /// Connect to `addr` and authenticate with `token`.
    pub fn connect(addr: SocketAddr, token: &str, deadline: Duration) -> Result<Client> {
        let stream = TcpStream::connect_timeout(&addr, deadline).map_err(Error::Io)?;
        stream.set_nodelay(true).map_err(Error::Io)?;
        let mut client = Client::over(Box::new(stream), deadline)?;
        let hello = client.call(RequestBody::Hello {
            token: token.to_owned(),
        })?;
        client.server = hello.server;
        Ok(client)
    }

    /// A client over a stream that is already authenticated (the
    /// launcher's pipe, see [`pipe`]).
    pub fn over(stream: Box<dyn Transport>, deadline: Duration) -> Result<Client> {
        let mut client = Client {
            stream: BufReader::new(stream),
            next_id: 1,
            broken: false,
            server: None,
        };
        client.set_deadline(deadline)?;
        Ok(client)
    }

    /// Set how long each call may wait for its reply.
    pub fn set_deadline(&mut self, deadline: Duration) -> Result<()> {
        self.stream
            .get_mut()
            .set_timeout(deadline)
            .map_err(Error::Io)
    }

    /// What the server said it is in `hello` (after [`Client::connect`]),
    /// e.g. `ddskk-bridge (Emacs 31.1; Daredevil SKK/17.1)`.
    pub fn server_name(&self) -> Option<&str> {
        self.server.as_deref()
    }

    pub fn is_broken(&self) -> bool {
        self.broken
    }

    /// Send one request and wait for its reply.
    ///
    /// `ok: false` replies become [`Error::Server`]; they leave the
    /// connection usable.
    pub fn call(&mut self, body: RequestBody) -> Result<Response> {
        if self.broken {
            return Err(Error::Broken);
        }
        let result = self.round_trip(body);
        if matches!(
            result,
            Err(Error::Io(_) | Error::Timeout | Error::Closed | Error::Protocol(_))
        ) {
            self.broken = true;
        }
        let response = result?;
        if !response.ok {
            let info = response
                .error
                .unwrap_or_else(|| ddskk_bridge_protocol::ErrorInfo {
                    code: "unknown".into(),
                    message: String::new(),
                });
            return Err(Error::Server {
                code: info.code,
                message: info.message,
            });
        }
        Ok(response)
    }

    fn round_trip(&mut self, body: RequestBody) -> Result<Response> {
        let id = self.next_id;
        self.next_id += 1;
        let line = encode_request(&Request {
            v: PROTOCOL_VERSION,
            id,
            body,
        });
        let stream = self.stream.get_mut();
        stream.write_all(&line).map_err(io_error)?;
        stream.flush().map_err(io_error)?;
        let reply = self.read_line()?;
        let response = decode_response(&reply)?;
        // Error replies to unparsable input carry no id; ours always parse.
        if response.id != Some(id) {
            return Err(Error::Protocol(format!(
                "reply id {:?} does not match request id {id}",
                response.id
            )));
        }
        Ok(response)
    }

    fn read_line(&mut self) -> Result<Vec<u8>> {
        let mut line = Vec::new();
        let limit = MAX_LINE_BYTES as u64 + 1;
        let n = (&mut self.stream)
            .take(limit)
            .read_until(b'\n', &mut line)
            .map_err(io_error)?;
        if n == 0 {
            return Err(Error::Closed);
        }
        if line.last() != Some(&b'\n') {
            return Err(if line.len() as u64 >= limit {
                Error::Protocol("reply too long".into())
            } else {
                Error::Closed
            });
        }
        Ok(line)
    }
}

fn io_error(e: io::Error) -> Error {
    match e.kind() {
        io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut => Error::Timeout,
        _ => Error::Io(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::thread;

    /// Run a fake server that answers each request line with `reply(line)`.
    fn fake_server(
        reply: impl Fn(&str) -> Option<String> + Send + 'static,
    ) -> (SocketAddr, thread::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut writer = stream.try_clone().unwrap();
            for line in BufReader::new(stream).lines() {
                let Ok(line) = line else { break };
                match reply(&line) {
                    Some(r) => writer.write_all(r.as_bytes()).unwrap(),
                    None => break,
                }
            }
        });
        (addr, handle)
    }

    fn id_of(line: &str) -> u64 {
        let request: Request = serde_json::from_str(line).unwrap();
        request.id
    }

    #[test]
    fn hello_and_ping() {
        let (addr, h) =
            fake_server(|line| Some(format!("{{\"v\":1,\"id\":{},\"ok\":true}}\n", id_of(line))));
        let mut c = Client::connect(addr, "t", Duration::from_secs(2)).unwrap();
        assert!(c.call(RequestBody::Ping).unwrap().ok);
        drop(c);
        h.join().unwrap();
    }

    #[test]
    fn server_error_keeps_connection() {
        let (addr, h) = fake_server(|line| {
            let id = id_of(line);
            Some(if line.contains("\"open\"") {
                format!(
                    "{{\"v\":1,\"id\":{id},\"ok\":false,\"error\":{{\"code\":\"exists\",\"message\":\"x\"}}}}\n"
                )
            } else {
                format!("{{\"v\":1,\"id\":{id},\"ok\":true}}\n")
            })
        });
        let mut c = Client::connect(addr, "t", Duration::from_secs(2)).unwrap();
        let err = c
            .call(RequestBody::Open {
                context: "a".into(),
                features: vec![],
            })
            .unwrap_err();
        assert!(matches!(err, Error::Server { ref code, .. } if code == "exists"));
        assert!(!c.is_broken());
        assert!(c.call(RequestBody::Ping).is_ok());
        drop(c);
        h.join().unwrap();
    }

    #[test]
    fn timeout_breaks_connection() {
        let (addr, h) = fake_server(|line| {
            if line.contains("hello") {
                Some(format!("{{\"v\":1,\"id\":{},\"ok\":true}}\n", id_of(line)))
            } else {
                thread::sleep(Duration::from_millis(300));
                None
            }
        });
        let mut c = Client::connect(addr, "t", Duration::from_millis(100)).unwrap();
        assert!(matches!(c.call(RequestBody::Ping), Err(Error::Timeout)));
        assert!(matches!(c.call(RequestBody::Ping), Err(Error::Broken)));
        h.join().unwrap();
    }

    #[test]
    fn mismatched_id_is_protocol_error() {
        let (addr, h) = fake_server(|line| {
            let id = id_of(line);
            let id = if line.contains("hello") { id } else { id + 100 };
            Some(format!("{{\"v\":1,\"id\":{id},\"ok\":true}}\n"))
        });
        let mut c = Client::connect(addr, "t", Duration::from_secs(2)).unwrap();
        assert!(matches!(c.call(RequestBody::Ping), Err(Error::Protocol(_))));
        assert!(c.is_broken());
        drop(c);
        h.join().unwrap();
    }

    #[test]
    fn closed_connection() {
        let (addr, h) = fake_server(|line| {
            if line.contains("hello") {
                Some(format!("{{\"v\":1,\"id\":{},\"ok\":true}}\n", id_of(line)))
            } else {
                None
            }
        });
        let mut c = Client::connect(addr, "t", Duration::from_secs(2)).unwrap();
        assert!(matches!(c.call(RequestBody::Ping), Err(Error::Closed)));
        h.join().unwrap();
    }
}
