//! The wire format: one request line, one response, and the exit codes that
//! carry the outcome to the shell.
//!
//! The format is private to this crate (vpn-provisioner/design.md §4.1).
//! Nothing outside it may parse or produce frames: scripts use the binaries as
//! processes.

use std::fmt;
use std::io::{self, BufRead, Read, Write};

/// Upper bound on a line or a body, so a peer cannot make us allocate without
/// limit. A local socket with our own client; the limit is a guard, not a
/// compatibility surface.
const MAX_FRAME: usize = 64 * 1024;

/// Exit code for a usage or malformed-key error.
pub const EXIT_USAGE: i32 = 12;
/// Exit code for a transport failure: cannot connect, or the peer closed.
pub const EXIT_TRANSPORT: i32 = 13;
/// Exit code for a definite failure: the request was not registered.
pub const EXIT_DEFINITE: i32 = 10;
/// Exit code for an unknown outcome: the registration may have happened.
pub const EXIT_UNKNOWN: i32 = 11;

/// A WireGuard public key: 32 bytes in base64, so 44 characters ending in `=`.
pub fn validate_public_key(key: &str) -> Result<(), Error> {
    let bytes = key.as_bytes();
    let valid = bytes.len() == 44
        && bytes[43] == b'='
        && bytes[..43]
            .iter()
            .all(|byte| byte.is_ascii_alphanumeric() || *byte == b'+' || *byte == b'/');
    if valid {
        Ok(())
    } else {
        Err(Error::Protocol(
            "the public key must be 44 base64 characters ending in `=`".into(),
        ))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status {
    Ok,
    /// The request failed and was not registered: try another provider.
    Definite,
    /// The registration may have happened: terminal, do not retry.
    Unknown,
}

impl Status {
    pub fn exit_code(self) -> i32 {
        match self {
            Self::Ok => 0,
            Self::Definite => EXIT_DEFINITE,
            Self::Unknown => EXIT_UNKNOWN,
        }
    }

    fn word(self) -> &'static str {
        match self {
            Self::Ok => "ok",
            Self::Definite => "definite",
            Self::Unknown => "unknown",
        }
    }
}

#[derive(Debug)]
pub enum Error {
    Io(io::Error),
    Protocol(String),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(err) => write!(f, "io error: {err}"),
            Self::Protocol(message) => f.write_str(message),
        }
    }
}

impl std::error::Error for Error {}

impl From<io::Error> for Error {
    fn from(err: io::Error) -> Self {
        Self::Io(err)
    }
}

pub fn write_request<W: Write>(writer: &mut W, key: &str) -> Result<(), Error> {
    validate_public_key(key)?;
    writeln!(writer, "PUBKEY {key}")?;
    writer.flush()?;
    Ok(())
}

pub fn read_request<R: BufRead>(reader: &mut R) -> Result<String, Error> {
    let line = read_line(reader)?;
    let key = line
        .strip_prefix("PUBKEY ")
        .ok_or_else(|| Error::Protocol("expected `PUBKEY <key>`".into()))?;
    let key = key.trim().to_string();
    validate_public_key(&key)?;
    Ok(key)
}

/// `OK` and then the configuration, terminated by end of stream.
pub fn write_ok<W: Write>(writer: &mut W, configuration: &str) -> Result<(), Error> {
    writer.write_all(b"OK\n")?;
    writer.write_all(configuration.as_bytes())?;
    writer.flush()?;
    Ok(())
}

pub fn write_error<W: Write>(writer: &mut W, status: Status, message: &str) -> Result<(), Error> {
    if status == Status::Ok {
        return Err(Error::Protocol("an error response needs a status".into()));
    }
    writeln!(writer, "ERR {} {}", status.word(), sanitise(message))?;
    writer.flush()?;
    Ok(())
}

#[derive(Debug, PartialEq, Eq)]
pub enum Response {
    Ok(String),
    Error(Status, String),
}

pub fn read_response<R: BufRead>(reader: &mut R) -> Result<Response, Error> {
    let line = read_line(reader)?;
    if line == "OK" {
        let mut body = String::new();
        reader.take(MAX_FRAME as u64).read_to_string(&mut body)?;
        return Ok(Response::Ok(body));
    }
    let rest = line
        .strip_prefix("ERR ")
        .ok_or_else(|| Error::Protocol(format!("unexpected response: {line:?}")))?;
    let (kind, message) = match rest.split_once(' ') {
        Some((kind, message)) => (kind, message),
        None => (rest, ""),
    };
    let status = match kind {
        "definite" => Status::Definite,
        "unknown" => Status::Unknown,
        other => {
            return Err(Error::Protocol(format!(
                "unknown status {other:?} in the response"
            )));
        }
    };
    Ok(Response::Error(status, message.to_string()))
}

/// One line, bounded, with the terminator stripped.
fn read_line<R: BufRead>(reader: &mut R) -> Result<String, Error> {
    let mut line = String::new();
    let read = reader.take(MAX_FRAME as u64).read_line(&mut line)?;
    if read == 0 {
        return Err(Error::Protocol("the peer sent nothing".into()));
    }
    Ok(line.trim_end_matches(['\n', '\r']).to_string())
}

/// A message must not break the framing: no control characters, bounded.
fn sanitise(message: &str) -> String {
    message
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .take(200)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const KEY: &str = "MDEyMzQ1Njc4OWFiY2RlZmdoaWprbG1ub3BxcnN0dXY=";

    #[test]
    fn validates_public_keys() {
        validate_public_key(KEY).expect("valid");
        assert!(validate_public_key("").is_err());
        assert!(validate_public_key(&"a".repeat(43)).is_err());
        assert!(validate_public_key(&format!("{}=", "!".repeat(43))).is_err());
        assert!(validate_public_key(&format!("{}x", "a".repeat(43))).is_err());
    }

    #[test]
    fn request_round_trips() {
        let mut buffer = Vec::new();
        write_request(&mut buffer, KEY).expect("write");
        assert_eq!(buffer, format!("PUBKEY {KEY}\n").into_bytes());
        let read = read_request(&mut buffer.as_slice()).expect("read");
        assert_eq!(read, KEY);
    }

    #[test]
    fn malformed_requests_are_rejected() {
        for line in ["", "GET /\n", "PUBKEY\n", "PUBKEY short\n"] {
            assert!(read_request(&mut line.as_bytes()).is_err(), "{line:?}");
        }
    }

    #[test]
    fn ok_response_round_trips() {
        let configuration = "[Interface]\nAddress = 10.64.0.2/32\n";
        let mut buffer = Vec::new();
        write_ok(&mut buffer, configuration).expect("write");
        assert_eq!(
            read_response(&mut buffer.as_slice()).expect("read"),
            Response::Ok(configuration.to_string())
        );
    }

    #[test]
    fn error_responses_round_trip() {
        for status in [Status::Definite, Status::Unknown] {
            let mut buffer = Vec::new();
            write_error(&mut buffer, status, "no server").expect("write");
            assert_eq!(
                read_response(&mut buffer.as_slice()).expect("read"),
                Response::Error(status, "no server".to_string())
            );
        }
    }

    #[test]
    fn an_unknown_status_word_is_rejected() {
        let line = "ERR maybe nope\n";
        assert!(read_response(&mut line.as_bytes()).is_err());
    }

    #[test]
    fn a_message_cannot_break_the_framing() {
        let mut buffer = Vec::new();
        write_error(&mut buffer, Status::Definite, "line one\nline two").expect("write");
        let text = String::from_utf8(buffer.clone()).expect("utf8");
        assert_eq!(text.lines().count(), 1, "{text:?}");
        assert_eq!(
            read_response(&mut buffer.as_slice()).expect("read"),
            Response::Error(Status::Definite, "line one line two".to_string())
        );
    }

    #[test]
    fn an_empty_response_is_a_protocol_error() {
        assert!(read_response(&mut "".as_bytes()).is_err());
    }

    #[test]
    fn exit_codes_carry_the_status() {
        assert_eq!(Status::Ok.exit_code(), 0);
        assert_eq!(Status::Definite.exit_code(), 10);
        assert_eq!(Status::Unknown.exit_code(), 11);
    }

    #[test]
    fn writing_an_ok_error_is_a_bug() {
        let mut buffer = Vec::new();
        assert!(write_error(&mut buffer, Status::Ok, "nope").is_err());
    }
}
