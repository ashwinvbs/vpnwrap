//! The provisioner and its client, exercised together.
//!
//! The format is private to the crate, so the only meaningful test is a round
//! trip: the real provisioner binary, a stub provider script, the real client.
//! The client generates its own keypair, so the tests read it back out of the
//! configuration and derive the public key from it.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

fn temp_dir(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("vpn-identity-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("create the temporary directory");
    dir
}

/// Writes `<dir>/stub`, a provider script whose stdin is the public key and
/// whose body is `body`, with `$key` in scope.
fn stub(dir: &Path, body: &str) {
    stub_at(dir, "stub", body);
}

fn stub_at(dir: &Path, name: &str, body: &str) {
    let path = dir.join(name);
    let mut file = std::fs::File::create(&path).expect("create the stub");
    writeln!(file, "#!/bin/sh").expect("write");
    writeln!(file, "key=$(cat)").expect("write");
    writeln!(file, "{body}").expect("write");
    drop(file);
    std::fs::set_permissions(&path, std::os::unix::fs::PermissionsExt::from_mode(0o755))
        .expect("make the stub executable");
}

struct Provisioner {
    child: Child,
}

impl Drop for Provisioner {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn start(dir: &Path, timeout_secs: u64) -> Provisioner {
    start_at(dir, "identity", "stub", timeout_secs)
}

fn start_at(dir: &Path, socket_name: &str, provider: &str, timeout_secs: u64) -> Provisioner {
    let socket = dir.join(format!("{socket_name}.sock"));
    let child = Command::new(env!("CARGO_BIN_EXE_vpn-identity-provisioner"))
        .arg("--provider")
        .arg(dir.join(provider))
        .arg("--socket")
        .arg(&socket)
        .arg("--timeout")
        .arg(timeout_secs.to_string())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn the provisioner");

    let deadline = Instant::now() + Duration::from_secs(10);
    while !socket.exists() {
        assert!(
            Instant::now() < deadline,
            "the provisioner did not create its socket"
        );
        std::thread::sleep(Duration::from_millis(20));
    }
    Provisioner { child }
}

fn client(socket_dir: &Path, extra: &[&str]) -> (i32, String, String) {
    let output = Command::new(env!("CARGO_BIN_EXE_vpn-identity-client"))
        .arg("--socket-dir")
        .arg(socket_dir)
        .args(extra)
        .stdin(Stdio::null())
        .output()
        .expect("run the client");
    (
        output.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&output.stdout).into_owned(),
        String::from_utf8_lossy(&output.stderr).into_owned(),
    )
}

fn private_key(configuration: &str) -> String {
    configuration
        .lines()
        .find_map(|line| {
            let (name, value) = line.split_once('=')?;
            name.trim()
                .eq_ignore_ascii_case("privatekey")
                .then(|| value.trim().to_string())
        })
        .expect("a PrivateKey line")
}

#[test]
fn returns_a_configuration() {
    let dir = temp_dir("ok");
    stub(&dir, "printf '[Interface]\\nAddress = 10.64.0.2/32\\n'");
    let _provisioner = start(&dir, 5);

    let (code, stdout, stderr) = client(&dir, &[]);
    assert_eq!(code, 0, "{stderr}");
    assert!(stdout.contains("Address = 10.64.0.2/32"), "{stdout}");
    assert_eq!(private_key(&stdout).len(), 44, "{stdout}");
}

#[test]
fn the_script_receives_the_public_key() {
    let dir = temp_dir("stdin");
    let seen = dir.join("seen");
    stub(
        &dir,
        &format!(
            "printf '%s' \"$key\" > {}; printf '[Interface]\\nAddress = 10.64.0.2/32\\n'",
            seen.display()
        ),
    );
    let _provisioner = start(&dir, 5);

    let (code, stdout, stderr) = client(&dir, &[]);
    assert_eq!(code, 0, "{stderr}");
    let public = vpn_identity::keys::public_from_private(&private_key(&stdout))
        .expect("derive the public key");
    assert_eq!(
        std::fs::read_to_string(&seen).expect("the stub recorded the key"),
        public
    );
}

#[test]
fn reports_a_definite_failure() {
    let dir = temp_dir("definite");
    stub(&dir, "echo refused >&2; exit 10");
    let _provisioner = start(&dir, 5);

    let (code, _, stderr) = client(&dir, &[]);
    assert_eq!(code, 10, "{stderr}");
    assert!(stderr.contains("refused"), "{stderr}");
    assert!(
        stderr.contains("no provider could supply an identity"),
        "{stderr}"
    );
}

#[test]
fn reports_an_unknown_outcome() {
    let dir = temp_dir("unknown");
    stub(&dir, "echo ambiguous >&2; exit 11");
    let _provisioner = start(&dir, 5);

    let (code, _, stderr) = client(&dir, &[]);
    assert_eq!(code, 11, "{stderr}");
    assert!(stderr.contains("ambiguous"), "{stderr}");
    assert!(stderr.contains("not retrying"), "{stderr}");
}

#[test]
fn a_slow_provider_is_an_unknown_outcome() {
    let dir = temp_dir("slow");
    stub(&dir, "sleep 30");
    let _provisioner = start(&dir, 1);

    let (code, _, stderr) = client(&dir, &[]);
    assert_eq!(code, 11, "{stderr}");
}

#[test]
fn generates_a_keypair_and_merges_it() {
    let dir = temp_dir("merge");
    stub(&dir, "printf '[Interface]\\nAddress = 10.64.0.2/32\\n'");
    let _provisioner = start(&dir, 5);

    let (code, stdout, stderr) = client(&dir, &[]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stdout.matches("PrivateKey").count(), 1, "{stdout}");
    assert_eq!(private_key(&stdout).len(), 44, "{stdout}");
    assert!(stdout.contains("Address = 10.64.0.2/32"), "{stdout}");
}

#[test]
fn keeps_a_provider_supplied_private_key() {
    let dir = temp_dir("provider-key");
    const PROVIDER_KEY: &str = "PPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPP=";
    stub(
        &dir,
        &format!("printf '[Interface]\\nPrivateKey = {PROVIDER_KEY}\\nAddress = 10.64.0.2/32\\n'"),
    );
    let _provisioner = start(&dir, 5);

    let (code, stdout, stderr) = client(&dir, &[]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(private_key(&stdout), PROVIDER_KEY);
    assert_eq!(stdout.matches("PrivateKey").count(), 1, "{stdout}");
    assert!(
        stderr.contains("the provider supplied a private key"),
        "{stderr}"
    );
}

#[test]
fn a_named_provider_that_does_not_exist_is_an_error() {
    let dir = temp_dir("named");

    let (code, _, stderr) = client(&dir, &["--provider", "nosuch"]);
    assert_ne!(code, 0, "{stderr}");
    assert!(stderr.contains("no provisioner named nosuch"), "{stderr}");
}

#[test]
fn a_missing_socket_directory_is_an_error() {
    let dir = temp_dir("dir");

    let (code, _, stderr) = client(&dir.join("absent"), &[]);
    assert_ne!(code, 0, "{stderr}");
    assert!(stderr.contains("no provisioner directory"), "{stderr}");
}

#[test]
fn falls_back_to_another_provider() {
    let dir = temp_dir("fallback");
    let marker = dir.join("bad-was-tried");
    stub_at(
        &dir,
        "bad",
        &format!(
            "printf tried > {}; echo refused >&2; exit 10",
            marker.display()
        ),
    );
    stub_at(
        &dir,
        "good",
        "printf '[Interface]\\nAddress = 10.64.0.2/32\\n'",
    );
    let _bad = start_at(&dir, "bad", "bad", 5);
    let _good = start_at(&dir, "good", "good", 5);

    // The provider order is random: a run that picks the good one first never
    // touches the bad one. Enough runs exercise both orders; the failing
    // provider must be tried at least once, and every run must succeed.
    let mut saw_refusal = false;
    for _ in 0..50 {
        let (code, stdout, stderr) = client(&dir, &[]);
        assert_eq!(code, 0, "{stderr}");
        assert!(stdout.contains("Address = 10.64.0.2/32"), "{stdout}");
        if marker.exists() {
            saw_refusal = true;
        }
    }
    assert!(saw_refusal, "the failing provider was never tried");
}
