//! `vpn-identity-client`: the client half of the identity socket.
//!
//! Reads a public key (stdin or `--key-file`), asks the provisioner for a peer
//! configuration, and writes it to stdout or `--output`. The exit code is the
//! only interface the shell uses (design.md §5.2).

use std::io::{BufReader, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::Duration;

use vpn_identity::wire::{self, Response};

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

    let key = match read_key(arguments.key_file.as_deref()) {
        Ok(key) => key,
        Err(message) => {
            eprintln!("vpn-identity-client: {message}");
            return wire::EXIT_USAGE;
        }
    };
    if let Err(err) = wire::validate_public_key(&key) {
        eprintln!("vpn-identity-client: {err}");
        return wire::EXIT_USAGE;
    }

    let mut stream = match UnixStream::connect(&arguments.socket) {
        Ok(stream) => stream,
        Err(err) => {
            eprintln!(
                "vpn-identity-client: cannot connect to {}: {err}",
                arguments.socket.display()
            );
            return wire::EXIT_TRANSPORT;
        }
    };
    let _ = stream.set_read_timeout(Some(Duration::from_secs(120)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));

    if let Err(err) = wire::write_request(&mut stream, &key) {
        eprintln!("vpn-identity-client: {err}");
        return wire::EXIT_TRANSPORT;
    }

    let mut reader = BufReader::new(stream);
    match wire::read_response(&mut reader) {
        Ok(Response::Ok(configuration)) => {
            match write_configuration(arguments.output.as_deref(), &configuration) {
                Ok(()) => 0,
                Err(err) => {
                    eprintln!("vpn-identity-client: {err}");
                    wire::EXIT_TRANSPORT
                }
            }
        }
        Ok(Response::Error(status, message)) => {
            eprintln!("vpn-identity-client: {message}");
            status.exit_code()
        }
        Err(err) => {
            eprintln!("vpn-identity-client: {err}");
            wire::EXIT_TRANSPORT
        }
    }
}

fn read_key(path: Option<&Path>) -> Result<String, String> {
    match path {
        Some(path) => std::fs::read_to_string(path)
            .map(|key| key.trim().to_string())
            .map_err(|err| format!("cannot read {}: {err}", path.display())),
        None => {
            let mut key = String::new();
            std::io::stdin()
                .read_to_string(&mut key)
                .map_err(|err| format!("cannot read the public key from stdin: {err}"))?;
            Ok(key.trim().to_string())
        }
    }
}

fn write_configuration(path: Option<&Path>, configuration: &str) -> Result<(), String> {
    match path {
        Some(path) => std::fs::write(path, configuration)
            .map_err(|err| format!("cannot write {}: {err}", path.display())),
        None => {
            let mut stdout = std::io::stdout();
            stdout
                .write_all(configuration.as_bytes())
                .and_then(|()| stdout.flush())
                .map_err(|err| format!("cannot write the configuration: {err}"))
        }
    }
}

struct Arguments {
    socket: PathBuf,
    key_file: Option<PathBuf>,
    output: Option<PathBuf>,
}

fn parse_arguments() -> Result<Arguments, String> {
    let mut socket = None;
    let mut key_file = None;
    let mut output = None;

    let mut arguments = std::env::args().skip(1);
    while let Some(argument) = arguments.next() {
        let mut value = || {
            arguments
                .next()
                .ok_or_else(|| format!("{argument} needs a value"))
        };
        match argument.as_str() {
            "--socket" => socket = Some(PathBuf::from(value()?)),
            "--key-file" => key_file = Some(PathBuf::from(value()?)),
            "--output" => output = Some(PathBuf::from(value()?)),
            other => return Err(format!("unknown argument {other}")),
        }
    }

    Ok(Arguments {
        socket: socket.ok_or("--socket is required")?,
        key_file,
        output,
    })
}
