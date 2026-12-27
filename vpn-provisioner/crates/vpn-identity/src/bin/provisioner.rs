//! `vpn-identity-provisioner`: the server half of the identity socket.
//!
//! systemd owns the socket (`LISTEN_FDS`); `--socket` is the fallback for
//! running it outside systemd. One request at a time, which is also the
//! serialisation the provider needs. The provider logic lives in a script that
//! this binary runs per request, so nothing provider-specific is compiled here
//! (vpn-provisioner/design.md §4.1).

use std::io::{BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::io::{AsRawFd, FromRawFd};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::Duration;

use vpn_identity::wire::{self, Error, Status};

const DEFAULT_TIMEOUT_SECS: u64 = 90;

struct Arguments {
    provider: PathBuf,
    socket: Option<PathBuf>,
    timeout: Duration,
}

fn main() {
    std::process::exit(run());
}

fn run() -> i32 {
    let arguments = match parse_arguments() {
        Ok(arguments) => arguments,
        Err(message) => {
            eprintln!("vpn-identity-provisioner: {message}");
            return wire::EXIT_USAGE;
        }
    };

    if let Err(message) = require_provider(&arguments.provider) {
        eprintln!("vpn-identity-provisioner: {message}");
        return wire::EXIT_USAGE;
    }

    let listener = match listen(&arguments) {
        Ok(listener) => listener,
        Err(message) => {
            eprintln!("vpn-identity-provisioner: {message}");
            return wire::EXIT_TRANSPORT;
        }
    };

    eprintln!(
        "vpn-identity-provisioner: serving provider {} (timeout {}s)",
        provider_name(&arguments.provider),
        arguments.timeout.as_secs()
    );

    for connection in listener.incoming() {
        match connection {
            Ok(stream) => {
                if let Err(err) = serve_one(stream, &arguments) {
                    eprintln!("vpn-identity-provisioner: request failed: {err}");
                }
            }
            Err(err) => eprintln!("vpn-identity-provisioner: accept failed: {err}"),
        }
    }
    wire::EXIT_TRANSPORT
}

/// The inherited descriptor when socket-activated, otherwise our own socket.
fn listen(arguments: &Arguments) -> Result<UnixListener, String> {
    if let Ok(count) = std::env::var("LISTEN_FDS") {
        if count.trim() == "1" {
            // SAFETY: systemd passed exactly one descriptor, numbered from 3,
            // and the process takes ownership of it.
            return Ok(unsafe { UnixListener::from_raw_fd(3) });
        }
    }
    match &arguments.socket {
        Some(path) => {
            match std::fs::remove_file(path) {
                Ok(()) => {}
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
                Err(err) => return Err(format!("cannot clear {}: {err}", path.display())),
            }
            UnixListener::bind(path).map_err(|err| format!("cannot bind {}: {err}", path.display()))
        }
        None => Err("no socket: set LISTEN_FDS (systemd) or pass --socket".into()),
    }
}

fn serve_one(stream: UnixStream, arguments: &Arguments) -> Result<(), Error> {
    match peer_credentials(&stream) {
        Ok((uid, gid, pid)) => {
            eprintln!("vpn-identity-provisioner: request from uid={uid} gid={gid} pid={pid}")
        }
        Err(err) => eprintln!("vpn-identity-provisioner: no peer credentials: {err}"),
    }

    stream.set_read_timeout(Some(Duration::from_secs(10)))?;
    stream.set_write_timeout(Some(Duration::from_secs(10)))?;

    let mut reader = BufReader::new(stream.try_clone()?);
    let mut writer = stream;

    let key = match wire::read_request(&mut reader) {
        Ok(key) => key,
        Err(err) => {
            let _ = wire::write_error(&mut writer, Status::Definite, &err.to_string());
            return Ok(());
        }
    };

    match run_provider(arguments, &key) {
        Ok(configuration) => wire::write_ok(&mut writer, &configuration),
        Err((status, message)) => wire::write_error(&mut writer, status, &message),
    }
}

/// Runs `<providers-dir>/<provider>` with the public key on stdin.
///
/// stdout is the configuration, the exit code is the outcome, and stderr is the
/// journal's business only: it may contain a token-bearing URL and must never
/// reach the client.
fn run_provider(arguments: &Arguments, key: &str) -> Result<String, (Status, String)> {
    let script = &arguments.provider;
    let mut child = Command::new(script)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|err| {
            (
                Status::Definite,
                format!("cannot run {}: {err}", script.display()),
            )
        })?;

    if let Some(mut stdin) = child.stdin.take() {
        let _ = writeln!(stdin, "{key}");
    }

    let pid = child.id();
    let (sender, receiver) = mpsc::channel();
    std::thread::spawn(move || {
        let _ = sender.send(child.wait_with_output());
    });

    match receiver.recv_timeout(arguments.timeout) {
        Ok(Ok(output)) => {
            let stderr = String::from_utf8_lossy(&output.stderr);
            for line in stderr.lines() {
                eprintln!("vpn-identity-provisioner: provider: {line}");
            }
            let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
            match output.status.code() {
                Some(0) => Ok(stdout),
                Some(10) => Err((Status::Definite, first_line(&stderr, "provider refused"))),
                Some(11) => Err((Status::Unknown, first_line(&stderr, "outcome unknown"))),
                other => Err((
                    Status::Definite,
                    format!("provider script exited with {other:?}"),
                )),
            }
        }
        Ok(Err(err)) => Err((Status::Definite, format!("provider script failed: {err}"))),
        Err(_) => {
            // The registration may already have happened, so the outcome is
            // unknown, not a failure to retry.
            // SAFETY: killing a child we spawned; the thread reaps it.
            unsafe {
                libc::kill(pid as i32, libc::SIGKILL);
            }
            Err((
                Status::Unknown,
                format!(
                    "the provider did not answer within {}s",
                    arguments.timeout.as_secs()
                ),
            ))
        }
    }
}

/// Refuse to serve a provider script that cannot be run: a unit with the wrong
/// path should fail at start, not turn every request into a definite failure the
/// caller reads as "try another provider".
fn require_provider(script: &Path) -> Result<(), String> {
    match std::fs::metadata(script) {
        Ok(metadata) if metadata.is_file() && metadata.permissions().mode() & 0o111 != 0 => Ok(()),
        Ok(_) => Err(format!("{} is not an executable file", script.display())),
        Err(err) => Err(format!("cannot read {}: {err}", script.display())),
    }
}

/// The provider's name for the journal. The layout is
/// `providers/<name>/provisioner`, so the name is the directory when the script
/// carries the conventional file name, and the file name otherwise.
fn provider_name(script: &Path) -> String {
    let file_name = script.file_name().map(|name| name.to_string_lossy());
    if file_name.as_deref() == Some("provisioner") {
        if let Some(directory) = script.parent().and_then(|parent| parent.file_name()) {
            return directory.to_string_lossy().into_owned();
        }
    }
    file_name
        .map(|name| name.into_owned())
        .unwrap_or_else(|| script.display().to_string())
}

fn first_line(text: &str, fallback: &str) -> String {
    text.lines()
        .next()
        .filter(|line| !line.is_empty())
        .unwrap_or(fallback)
        .to_string()
}

/// `SO_PEERCRED`: the kernel's answer about the caller, for the journal.
fn peer_credentials(stream: &UnixStream) -> std::io::Result<(u32, u32, u32)> {
    let mut credentials = libc::ucred {
        pid: 0,
        uid: 0,
        gid: 0,
    };
    let mut length = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
    // SAFETY: the buffers outlive the call and match SO_PEERCRED's contract.
    let result = unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            &mut credentials as *mut libc::ucred as *mut libc::c_void,
            &mut length,
        )
    };
    if result != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok((
        credentials.uid,
        credentials.gid,
        credentials.pid.max(0) as u32,
    ))
}

fn parse_arguments() -> Result<Arguments, String> {
    let mut provider = None;
    let mut socket = None;
    let mut timeout = Duration::from_secs(DEFAULT_TIMEOUT_SECS);

    let mut arguments = std::env::args().skip(1);
    while let Some(argument) = arguments.next() {
        let mut value = || {
            arguments
                .next()
                .ok_or_else(|| format!("{argument} needs a value"))
        };
        match argument.as_str() {
            "--provider" => provider = Some(PathBuf::from(value()?)),
            "--socket" => socket = Some(PathBuf::from(value()?)),
            "--timeout" => {
                let seconds: u64 = value()?
                    .parse()
                    .map_err(|_| "--timeout needs a number of seconds".to_string())?;
                timeout = Duration::from_secs(seconds);
            }
            other => return Err(format!("unknown argument {other}")),
        }
    }

    Ok(Arguments {
        provider: provider.ok_or("--provider is required (the provider script's path)")?,
        socket,
        timeout,
    })
}
