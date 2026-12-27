//! `vpn-identity-client`: the identity side's client.
//!
//! Generates the keypair, chooses a provisioner, retries on a definite or
//! transport failure, merges the private key, and prints the configuration.
//! This is what `vpnwrap` runs; there is no second mode.
//!
//! The private key never reaches argv, the environment, a log line or an error:
//! `wg genkey` prints it into this process, the merge writes it into the
//! configuration on stdout, and the sandbox writes that into its own `0600`
//! file.
//!
//! The exit code is the whole interface (vpn-provisioner/design.md §4.1):
//! 0 configuration, 10 definite, 11 unknown, 12 usage, 13 transport.

use std::fs;
use std::io::{BufReader, Write};
use std::os::unix::fs::FileTypeExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::Duration;

use vpn_identity::keys;
use vpn_identity::wire::{self, Response};

/// Where the provisioner sockets live. systemd creates the directory; the
/// module's tmpfiles rule owns it.
const SOCKET_DIR: &str = "/run/vpnwrap/provisioners";

fn main() {
    std::process::exit(run());
}

fn run() -> i32 {
    let arguments = match parse_arguments() {
        Ok(arguments) => arguments,
        Err(message) => {
            eprintln!("vpn-identity-client: {message}");
            return wire::EXIT_USAGE;
        }
    };

    acquire(&arguments)
}

fn acquire(arguments: &Arguments) -> i32 {
    let keypair = match keys::generate() {
        Ok(keypair) => keypair,
        Err(message) => {
            eprintln!("vpnwrap: {message}");
            return wire::EXIT_DEFINITE;
        }
    };
    let private_key = keypair.private;
    let public_key = keypair.public;

    let sockets = match sockets(arguments) {
        Ok(sockets) => sockets,
        Err(message) => {
            eprintln!("vpnwrap: {message}");
            return wire::EXIT_DEFINITE;
        }
    };

    let mut definite = false;
    for socket in sockets {
        let name = socket
            .file_stem()
            .and_then(|stem| stem.to_str())
            .unwrap_or("provisioner");

        match exchange(&socket, &public_key) {
            Ok(fragment) => {
                let configuration = if has_private_key(&fragment) {
                    eprintln!(
                        "vpnwrap: the provider supplied a private key; the caller's keypair is unused"
                    );
                    fragment
                } else {
                    match merge_private_key(&fragment, &private_key) {
                        Ok(configuration) => configuration,
                        Err(message) => {
                            eprintln!("vpnwrap: {message}");
                            return wire::EXIT_DEFINITE;
                        }
                    }
                };
                return match write_configuration(&configuration) {
                    Ok(()) => 0,
                    Err(message) => {
                        eprintln!("vpnwrap: {message}");
                        wire::EXIT_TRANSPORT
                    }
                };
            }
            Err((wire::EXIT_DEFINITE, message)) => {
                eprintln!("vpnwrap: {name} refused: {message}");
                definite = true;
            }
            Err((wire::EXIT_TRANSPORT, message)) => {
                eprintln!("vpnwrap: {name} is not reachable: {message}");
            }
            Err((wire::EXIT_USAGE, message)) => {
                eprintln!("vpnwrap: the provisioner rejected the request as malformed: {message}");
                return wire::EXIT_USAGE;
            }
            Err((wire::EXIT_UNKNOWN, message)) => {
                eprintln!("vpnwrap: {name}: {message}; not retrying");
                return wire::EXIT_UNKNOWN;
            }
            Err((status, message)) => {
                eprintln!("vpnwrap: vpn-identity-client failed with {status}: {message}");
                return status;
            }
        }
    }

    eprintln!("vpnwrap: no provider could supply an identity");
    if definite {
        wire::EXIT_DEFINITE
    } else {
        wire::EXIT_TRANSPORT
    }
}

// --- the exchange ------------------------------------------------------------

fn exchange(socket: &Path, key: &str) -> Result<String, (i32, String)> {
    let mut stream = UnixStream::connect(socket).map_err(|err| {
        (
            wire::EXIT_TRANSPORT,
            format!("cannot connect to {}: {err}", socket.display()),
        )
    })?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(120)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));

    wire::write_request(&mut stream, key).map_err(|err| (wire::EXIT_TRANSPORT, err.to_string()))?;

    let mut reader = BufReader::new(stream);
    match wire::read_response(&mut reader) {
        Ok(Response::Ok(configuration)) => Ok(configuration),
        Ok(Response::Error(status, message)) => Err((status.exit_code(), message)),
        Err(err) => Err((wire::EXIT_TRANSPORT, err.to_string())),
    }
}

// --- the configuration -------------------------------------------------------

/// The `[Interface]` header, `Some(true)`, or any other section, `Some(false)`;
/// `None` for a line that is not a section header. Comments and trailing
/// whitespace are stripped, and the comparison is case-insensitive.
fn interface_line(line: &str) -> Option<bool> {
    let trimmed = line.trim_start();
    if !trimmed.starts_with('[') {
        return None;
    }
    let token = trimmed.split('#').next().unwrap_or("").trim();
    Some(token.eq_ignore_ascii_case("[interface]"))
}

fn has_private_key(fragment: &str) -> bool {
    let mut in_interface = false;
    for line in fragment.lines() {
        if let Some(interface) = interface_line(line) {
            in_interface = interface;
            continue;
        }
        if !in_interface {
            continue;
        }
        let body = line.split('#').next().unwrap_or("");
        if let Some((name, _)) = body.split_once('=') {
            if name.trim().eq_ignore_ascii_case("privatekey") {
                return true;
            }
        }
    }
    false
}

fn merge_private_key(fragment: &str, private_key: &str) -> Result<String, String> {
    let mut configuration = String::with_capacity(fragment.len() + private_key.len() + 16);
    let mut added = false;

    for line in fragment.lines() {
        configuration.push_str(line);
        configuration.push('\n');
        if let Some(interface) = interface_line(line) {
            if interface && !added {
                configuration.push_str("PrivateKey = ");
                configuration.push_str(private_key);
                configuration.push('\n');
                added = true;
            }
        }
    }

    if !added {
        return Err("the configuration has no [Interface] section".to_string());
    }
    Ok(configuration)
}

// --- choosing a provisioner --------------------------------------------------

fn sockets(arguments: &Arguments) -> Result<Vec<PathBuf>, String> {
    if let Some(provider) = &arguments.provider {
        let socket = arguments.socket_dir.join(format!("{provider}.sock"));
        let is_socket = fs::metadata(&socket)
            .map(|metadata| metadata.file_type().is_socket())
            .unwrap_or(false);
        if !is_socket {
            return Err(format!(
                "no provisioner named {provider} in {}: is the vpnwrap provisioner service running?",
                arguments.socket_dir.display()
            ));
        }
        return Ok(vec![socket]);
    }

    let entries = fs::read_dir(&arguments.socket_dir).map_err(|_| {
        format!(
            "no provisioner sockets at {}: is the vpnwrap provisioner service enabled?",
            arguments.socket_dir.display()
        )
    })?;

    let mut sockets = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|extension| extension.to_str()) != Some("sock") {
            continue;
        }
        if entry
            .file_type()
            .map(|file_type| file_type.is_socket())
            .unwrap_or(false)
        {
            sockets.push(path);
        }
    }

    if sockets.is_empty() {
        return Err(format!(
            "no provisioners in {}: is the vpnwrap provisioner service enabled?",
            arguments.socket_dir.display()
        ));
    }

    shuffle(&mut sockets);
    Ok(sockets)
}

/// Fisher-Yates, seeded from the kernel. Selection is a preference, not a
/// security boundary: a fallback seed is fine when `getrandom` is unavailable.
fn shuffle<T>(items: &mut [T]) {
    let mut bytes = [0u8; 8];
    let seeded = unsafe { libc::getrandom(bytes.as_mut_ptr().cast(), bytes.len(), 0) }
        == bytes.len() as isize;
    let mut state = if seeded {
        u64::from_ne_bytes(bytes)
    } else {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos() as u64)
            .unwrap_or(0)
            ^ u64::from(std::process::id())
    };
    state |= 1;

    for index in (1..items.len()).rev() {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        let swap = (state % (index as u64 + 1)) as usize;
        items.swap(index, swap);
    }
}

// --- output ------------------------------------------------------------------

fn write_configuration(configuration: &str) -> Result<(), String> {
    let mut stdout = std::io::stdout();
    stdout
        .write_all(configuration.as_bytes())
        .and_then(|()| stdout.flush())
        .map_err(|err| format!("cannot write the configuration: {err}"))
}

// --- arguments ---------------------------------------------------------------

struct Arguments {
    socket_dir: PathBuf,
    provider: Option<String>,
}

fn parse_arguments() -> Result<Arguments, String> {
    let mut socket_dir = None;
    let mut provider = None;

    let mut arguments = std::env::args().skip(1);
    while let Some(argument) = arguments.next() {
        let mut value = || {
            arguments
                .next()
                .ok_or_else(|| format!("{argument} needs a value"))
        };
        match argument.as_str() {
            "--socket-dir" => socket_dir = Some(PathBuf::from(value()?)),
            "--provider" => provider = Some(value()?),
            "-h" | "--help" => {
                print_usage();
                std::process::exit(0);
            }
            other => return Err(format!("unknown argument {other}")),
        }
    }

    Ok(Arguments {
        socket_dir: socket_dir.unwrap_or_else(|| PathBuf::from(SOCKET_DIR)),
        provider,
    })
}

fn print_usage() {
    eprintln!(
        "usage: vpn-identity-client [--socket-dir <dir>] [--provider <name>]\n\n  --socket-dir <dir>   where the provisioner sockets are (default: {SOCKET_DIR})\n  --provider <name>    use <dir>/<name>.sock instead of choosing one at random\n\nGenerates the keypair, chooses a provisioner, retries on a definite or\ntransport failure, merges the private key, and prints the configuration."
    );
}
