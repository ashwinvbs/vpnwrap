//! Hermetic tests for the PIA provider script.
//!
//! The script is the other side of the same contract as the identity socket
//! (design.md §10): the provisioner runs it per request, so what it does with a
//! stub provider API is testable without a network, a namespace or a token.
//!
//! Every case drives the real `libexec/vpnwrap/providers/pia` against an
//! in-process HTTP server. The TLS path — `--cacert` and `--resolve` — is only
//! exercised by the opt-in live check; here the base URLs are plain HTTP.

use std::collections::VecDeque;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread;

const KEY: &str = "MDEyMzQ1Njc4OWFiY2RlZmdoaWprbG1ub3BxcnN0dXY=";
const TOKEN: &str = "tok-first";
const PEER_KEY: &str = "ZmdoaWprbG1ub3BxcnN0dXZ3eHl6MDEyMzQ1Njc4OWFiY2RlZg=";
const SERVER_LIST: &str = r#"{"regions":[{"id":"us-east","servers":{"wg":[{"ip":"203.0.113.7","cn":"us-east.privateinternetaccess.com"}]}}]}"#;

// --- the stub provider API ---------------------------------------------------

#[derive(Clone, Debug)]
struct Request {
    method: String,
    target: String,
    body: String,
}

#[derive(Clone, Debug)]
struct Reply {
    status: u16,
    body: String,
}

impl Reply {
    fn ok(body: impl Into<String>) -> Self {
        Self {
            status: 200,
            body: body.into(),
        }
    }

    fn status(status: u16) -> Self {
        Self {
            status,
            body: String::new(),
        }
    }
}

struct Provider {
    address: String,
    requests: Arc<Mutex<Vec<Request>>>,
}

impl Provider {
    /// A stub API that answers the queued replies in order and records every
    /// request. It stops when the queue runs dry and the test is over.
    fn start(replies: Vec<Reply>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let address = format!("http://{}", listener.local_addr().expect("address"));
        let queue = Arc::new(Mutex::new(VecDeque::from(replies)));
        let requests = Arc::new(Mutex::new(Vec::new()));

        let recorded = Arc::clone(&requests);
        thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { continue };
                let reply = queue.lock().expect("queue").pop_front();
                let Some(reply) = reply else { continue };
                if let Some(request) = handle(stream, reply) {
                    recorded.lock().expect("requests").push(request);
                }
            }
        });

        Self { address, requests }
    }

    fn requests(&self) -> Vec<Request> {
        self.requests.lock().expect("requests").clone()
    }

    fn tokens_minted(&self) -> usize {
        self.requests()
            .iter()
            .filter(|request| request.target.ends_with("/token"))
            .count()
    }

    fn addkeys(&self) -> Vec<Request> {
        self.requests()
            .iter()
            .filter(|request| request.target.starts_with("/addKey?"))
            .cloned()
            .collect()
    }
}

fn handle(mut stream: TcpStream, reply: Reply) -> Option<Request> {
    let mut reader = BufReader::new(stream.try_clone().ok()?);
    let mut line = String::new();
    reader.read_line(&mut line).ok()?;
    let mut parts = line.split_whitespace();
    let method = parts.next()?.to_string();
    let target = parts.next()?.to_string();

    let mut length = 0usize;
    loop {
        let mut header = String::new();
        if reader.read_line(&mut header).ok()? == 0 {
            break;
        }
        let header = header.trim_end();
        if header.is_empty() {
            break;
        }
        if let Some((name, value)) = header.split_once(':') {
            if name.eq_ignore_ascii_case("content-length") {
                length = value.trim().parse().unwrap_or(0);
            }
        }
    }

    let mut body = vec![0u8; length];
    if length > 0 {
        reader.read_exact(&mut body).ok()?;
    }

    let body = String::from_utf8_lossy(&body).into_owned();
    let reason = match reply.status {
        200 => "OK",
        401 => "Unauthorized",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        _ => "Status",
    };
    let response = format!(
        "HTTP/1.1 {} {reason}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        reply.status,
        reply.body.len(),
        reply.body
    );
    stream.write_all(response.as_bytes()).ok()?;
    stream.flush().ok()?;

    Some(Request {
        method,
        target,
        body,
    })
}

// --- running the script ------------------------------------------------------

struct Sandbox {
    dir: PathBuf,
}

impl Sandbox {
    fn new(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!(
            "vpnwrap-pia-{}-{}-{name}",
            std::process::id(),
            unique()
        ));
        let credentials = dir.join("credentials");
        std::fs::create_dir_all(&credentials).expect("create the credential directory");
        std::fs::write(credentials.join("pia"), "p1234567:correct-horse\n")
            .expect("write the secret");
        Self { dir }
    }

    /// The credential directory, which the script reads as
    /// `$CREDENTIALS_DIRECTORY/pia`: the shape systemd's LoadCredential gives it.
    fn credentials(&self) -> PathBuf {
        self.dir.join("credentials")
    }

    fn secret(&self) -> PathBuf {
        self.credentials().join("pia")
    }

    fn state(&self) -> PathBuf {
        self.dir.join("state")
    }

    fn state_file(&self, name: &str) -> PathBuf {
        self.state().join(name)
    }

    /// Runs the script against `provider`, with the credential directory and the
    /// state directory systemd would give the unit.
    fn run(&self, provider: &Provider, key: &str) -> Outcome {
        let script = script();
        let mut command = Command::new("bash");
        command
            .arg(&script)
            .env_clear()
            .env("PATH", std::env::var("PATH").unwrap_or_default())
            .env("TMPDIR", &self.dir)
            .env("CREDENTIALS_DIRECTORY", self.credentials())
            .env("STATE_DIRECTORY", self.state())
            .env("TB_PIA_API", format!("{}/api/client/v2", provider.address))
            .env(
                "TB_PIA_SERVERS_URL",
                format!("{}/servers", provider.address),
            )
            .env("TB_PIA_ADDKEY_BASE", &provider.address)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        let mut child = command.spawn().expect("spawn the provider script");
        child
            .stdin
            .as_mut()
            .expect("stdin")
            .write_all(format!("{key}\n").as_bytes())
            .expect("write the key");
        let output = child.wait_with_output().expect("wait for the script");

        Outcome {
            code: output.status.code().unwrap_or(-1),
            stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
        }
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

#[derive(Debug)]
struct Outcome {
    code: i32,
    stdout: String,
    stderr: String,
}

impl Outcome {
    fn assert(&self, code: i32, what: &str) {
        assert_eq!(self.code, code, "{what}: stderr was {:?}", self.stderr);
    }
}

fn unique() -> u64 {
    use std::sync::atomic::{AtomicU64, Ordering};
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    COUNTER.fetch_add(1, Ordering::Relaxed)
}

fn script() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../libexec/vpnwrap/providers/pia")
        .canonicalize()
        .expect("the provider script exists")
}

fn registration() -> Reply {
    Reply::ok(format!(
        r#"{{"status":"OK","peer_ip":"10.64.0.2","peer_pubkey":"{PEER_KEY}","server_port":1337,"server_ip":"203.0.113.7","dns_servers":["10.0.0.243","10.0.0.242"]}}"#
    ))
}

fn servers() -> Reply {
    Reply::ok(format!(
        "{SERVER_LIST}\n{signature}",
        signature = "x".repeat(64)
    ))
}

fn token(token: &str) -> Reply {
    Reply::ok(format!(r#"{{"token":"{token}"}}"#))
}

// --- cases -------------------------------------------------------------------

#[test]
fn a_registration_renders_a_wg_quick_fragment() {
    let provider = Provider::start(vec![token(TOKEN), servers(), registration()]);
    let sandbox = Sandbox::new("success");

    let outcome = sandbox.run(&provider, KEY);
    outcome.assert(0, "a successful registration");

    for line in [
        "[Interface]",
        "Address = 10.64.0.2/32",
        "MTU = 1420",
        "[Peer]",
        &format!("PublicKey = {PEER_KEY}"),
        "Endpoint = 203.0.113.7:1337",
        "AllowedIPs = 0.0.0.0/0",
        "PersistentKeepalive = 25",
        "# vpnwrap: dns = 10.0.0.243,10.0.0.242",
        "# vpnwrap: probe = privateinternetaccess.com",
    ] {
        assert!(
            outcome.stdout.lines().any(|candidate| candidate == line),
            "missing {line:?} in {:?}",
            outcome.stdout
        );
    }
    assert!(
        !outcome.stdout.contains("PrivateKey"),
        "the fragment must not carry a private key"
    );

    let requests = provider.requests();
    assert_eq!(requests.len(), 3, "{requests:?}");
    assert_eq!(requests[0].method, "POST");
    assert!(requests[0].target.ends_with("/token"), "{:?}", requests[0]);
    assert_eq!(
        requests[0].body, "username=p1234567&password=correct-horse",
        "the mint sends a form body"
    );
    assert!(
        requests[1].target.ends_with("/servers"),
        "{:?}",
        requests[1]
    );

    let addkey = &provider.addkeys()[0];
    assert!(
        addkey.target.contains(&format!("pubkey={KEY}")),
        "the public key travels in the query string: {:?}",
        addkey.target
    );
    assert!(
        addkey.target.contains(&format!("token={TOKEN}")),
        "the token travels in the query string: {:?}",
        addkey.target
    );
}

#[test]
fn the_token_is_reused_between_requests() {
    let provider = Provider::start(vec![
        token(TOKEN),
        servers(),
        registration(),
        servers(),
        registration(),
    ]);
    let sandbox = Sandbox::new("reuse");

    sandbox
        .run(&provider, KEY)
        .assert(0, "the first registration");
    sandbox
        .run(&provider, KEY)
        .assert(0, "the second registration");

    assert_eq!(provider.tokens_minted(), 1, "one mint for two requests");
    assert_eq!(provider.addkeys().len(), 2, "two registrations");
    assert!(
        sandbox.state_file("token").exists(),
        "the token is cached in the state directory"
    );
}

#[test]
fn a_refused_token_is_renewed_once() {
    let provider = Provider::start(vec![
        token(TOKEN),
        servers(),
        Reply::status(401),
        token("tok-second"),
        registration(),
    ]);
    let sandbox = Sandbox::new("renew");

    let outcome = sandbox.run(&provider, KEY);
    outcome.assert(0, "a registration after one renewal");

    assert_eq!(provider.tokens_minted(), 2, "the token was renewed once");
    let addkeys = provider.addkeys();
    assert_eq!(addkeys.len(), 2, "{addkeys:?}");
    assert!(
        addkeys[1].target.contains("token=tok-second"),
        "{:?}",
        addkeys[1]
    );
}

#[test]
fn a_second_refusal_is_definite() {
    let provider = Provider::start(vec![
        token(TOKEN),
        servers(),
        Reply::status(401),
        token("tok-second"),
        Reply::status(401),
    ]);
    let sandbox = Sandbox::new("refused-twice");

    sandbox.run(&provider, KEY).assert(10, "a second refusal");
    assert_eq!(provider.tokens_minted(), 2, "renewed exactly once");
}

#[test]
fn a_rate_limit_parks_the_provider() {
    let provider = Provider::start(vec![token(TOKEN), servers(), Reply::status(429)]);
    let sandbox = Sandbox::new("rate-limited");

    sandbox
        .run(&provider, KEY)
        .assert(10, "a rate-limited registration");
    assert!(
        sandbox.state_file("cooldown").exists(),
        "a 429 records a cooldown"
    );

    // The next request fails without touching the network.
    let before = provider.requests().len();
    let outcome = sandbox.run(&provider, KEY);
    outcome.assert(10, "a request inside the cooldown");
    assert_eq!(
        provider.requests().len(),
        before,
        "no request while cooling"
    );
    assert!(
        outcome.stderr.contains("cooling down"),
        "{:?}",
        outcome.stderr
    );
}

#[test]
fn an_unreachable_provider_is_definite() {
    // A port that nothing listens on: bind, then drop the listener.
    let address = {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        format!("http://{}", listener.local_addr().expect("address"))
    };
    let provider = Provider {
        address: address.clone(),
        requests: Arc::new(Mutex::new(Vec::new())),
    };
    let sandbox = Sandbox::new("unreachable");

    let outcome = sandbox.run(&provider, KEY);
    outcome.assert(10, "an unreachable provider");
    assert!(
        outcome.stderr.contains("unreachable"),
        "{:?}",
        outcome.stderr
    );
}

#[test]
fn a_malformed_server_list_is_definite() {
    let provider = Provider::start(vec![token(TOKEN), Reply::ok("this is not json")]);
    let sandbox = Sandbox::new("bad-servers");

    let outcome = sandbox.run(&provider, KEY);
    outcome.assert(10, "a malformed server list");
    assert!(
        outcome.stderr.contains("no WireGuard servers"),
        "{:?}",
        outcome.stderr
    );
}

#[test]
fn a_registration_error_is_unknown() {
    let provider = Provider::start(vec![token(TOKEN), servers(), Reply::status(500)]);
    let sandbox = Sandbox::new("server-error");

    sandbox
        .run(&provider, KEY)
        .assert(11, "a 500 at registration");
}

#[test]
fn a_malformed_registration_is_unknown() {
    let provider = Provider::start(vec![token(TOKEN), servers(), Reply::ok("{}")]);
    let sandbox = Sandbox::new("bad-registration");

    sandbox
        .run(&provider, KEY)
        .assert(11, "a registration without a status");
}

#[test]
fn a_refused_key_is_definite() {
    let provider = Provider::start(vec![
        token(TOKEN),
        servers(),
        Reply::ok(r#"{"status":"ERROR","message":"key already registered"}"#),
    ]);
    let sandbox = Sandbox::new("refused-key");

    let outcome = sandbox.run(&provider, KEY);
    outcome.assert(10, "a refused key");
    assert!(
        outcome.stderr.contains("key already registered"),
        "the provider's reason reaches the journal: {:?}",
        outcome.stderr
    );
}

#[test]
fn no_token_or_registration_url_reaches_stderr() {
    let provider = Provider::start(vec![
        token(TOKEN),
        servers(),
        Reply::ok(r#"{"status":"ERROR","message":"nope"}"#),
    ]);
    let sandbox = Sandbox::new("no-leak");

    let outcome = sandbox.run(&provider, KEY);
    for secret in [TOKEN, "addKey", "p1234567", "correct-horse"] {
        assert!(
            !outcome.stderr.contains(secret),
            "{secret:?} reached stderr: {:?}",
            outcome.stderr
        );
    }
}

#[test]
fn a_missing_secret_is_definite() {
    let provider = Provider::start(vec![]);
    let sandbox = Sandbox::new("no-secret");
    std::fs::remove_file(sandbox.secret()).ok();

    let outcome = sandbox.run(&provider, KEY);
    outcome.assert(10, "a missing secret");
    assert!(
        outcome.stderr.contains("no credentials"),
        "{:?}",
        outcome.stderr
    );
    assert_eq!(provider.requests().len(), 0, "nothing was sent");
}

#[test]
fn a_malformed_public_key_never_reaches_the_provider() {
    let provider = Provider::start(vec![]);
    let sandbox = Sandbox::new("bad-key");

    sandbox
        .run(&provider, "not-a-key")
        .assert(10, "a malformed key");
    assert_eq!(provider.requests().len(), 0, "nothing was sent");
}
