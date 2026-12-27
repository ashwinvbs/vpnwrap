# vpn-provisioner --- design

The identity side: given a WireGuard public key, what peer configuration should
this caller use? It holds the provider credentials and the provider-specific
logic, and it never builds a namespace.

The product description, goals, and install/use instructions are in
[`../README.md`](../README.md). The sandbox is the other component:
[`../sandbox/design.md`](../sandbox/design.md).

## 1. Goals and constraints

-   One peer identity per request. The caller supplies the public key; the
    provisioner never handles a private key.
-   Provider credentials isolated per provider; the caller never sees them.
-   One unit per provider, `DynamicUser`, one secret each; the socket belongs to
    systemd.
-   Multiple providers, chosen per invocation.
-   No privileged component: the service is a `DynamicUser`, never root.
-   The wire format is private to the crate; the response is a wg-quick
    fragment, which is also the sandbox's only input.
-   The service is optional to a client install: `vpnwrap` depends on this
    package for its client, and the client fails at runtime when no service is
    reachable.

Non-goals: building the sandbox; being a general-purpose VPN client; deleting
registered peers (except where a provider backend does); providers that
generate the private key server-side (§4.4).

## 2. Architecture

Two processes and one script, none privileged:

``` text
vpnwrap (CLI)
  └─ vpn-identity-client ── unix socket ──> vpnwrap-provisioner@<provider>
                                                └─ provider script
```

-   **The crate** (`crates/vpn-identity`) is the only compiled component. It
    owns the wire format (`wire.rs`) and builds both binaries:
    `vpn-identity-provisioner` and `vpn-identity-client`. The two are one
    package with the provider scripts.
-   **The service** (`vpn-identity-provisioner`) accepts one request at a time
    on a systemd socket, reads the public key, runs the provider script, and
    returns its stdout or maps its exit code to the wire status.
-   **The client** (`vpn-identity-client`) is the identity path `vpnwrap` runs:
    it generates the keypair, chooses a provisioner, retries on a definite or
    transport failure, merges the private key, and prints the configuration.
-   **The provider script** is a process the service runs per request. It is
    provider-specific, has its own closure, and knows nothing about the socket.

The shell side uses the binaries as processes: stdin, stdout and the exit code.
Nothing outside the crate speaks the socket.

## 3. The service lifecycle

### 3.1 One unit per provider

One process, one provider, one secret, one token cache, one socket:

``` text
vpnwrap-provisioner@pia.service       /run/vpnwrap/provisioners/pia.sock
vpnwrap-provisioner@mullvad.service   /run/vpnwrap/provisioners/mullvad.sock
```

-   `DynamicUser=true`: each instance gets its own ephemeral uid, its own
    `StateDirectory` (persistent, `0700`, for the token file) and its own
    credential copy (`LoadCredential=%i:/etc/vpnwrap/secrets/%i`, `0400`).
-   **The socket belongs to systemd**, not to the process: a
    `vpnwrap-provisioner@<provider>.socket` with
    `ListenStream=/run/vpnwrap/provisioners/%i.sock`, `SocketMode=0660` and
    `SocketGroup=vpnwrap`. The socket exists whether or not the service runs, so
    discovery is a directory listing and the service starts on the first
    connection.
-   The template carries `ConditionPathExists` on the operator's secret. A
    provider with no secret has no socket: nothing for discovery to find, and a
    failed condition in `systemctl status` instead of a provider that accepts a
    connection and then breaks. Supplying the secret later takes a
    `systemctl start` of the socket, because the condition is evaluated when the
    unit starts.
-   `/run/vpnwrap/provisioners` is created once by tmpfiles (`0755 root:root`);
    a shared `RuntimeDirectory` would change owner as instances start and stop.
-   The secret is a flat string, one file per provider; there is no JSON map and
    no registry.
-   There is no frontend/backend abstraction: the provider is chosen by the unit
    name and a `match` in `main`. The provider logic is the backend.

### 3.2 Socket activation and one request

`vpn-identity-provisioner` is socket-activated: with `LISTEN_FDS` set it accepts
on the inherited descriptor; `--socket` is the fallback for running it outside
systemd. It handles one request at a time — which is also the serialisation the
provider needs — logs the caller's `SO_PEERCRED` uid and gid for attribution,
and never creates the socket itself under systemd.

One request:

``` text
accept; log the peer uid/gid
read the public key
exec <the --provider script>        # public key on stdin
  env: CREDENTIALS_DIRECTORY, STATE_DIRECTORY (from systemd; no other inputs)
stdout -> configuration body
exit 0/10/11 -> status; stderr -> journal only
deadline -> unknown
```

The provider takes the **path** of the script, not a name and a directory: the
socket, the credential, the state directory and the unit name are systemd's
`%i`, so the layout belongs to whatever writes the unit
(`providersDirectory`, §8). A script that cannot be run is refused at startup,
so a misconfigured unit fails loudly instead of turning every request into a
definite failure the caller reads as "try another provider".

Two rules the pipe enforces so a script cannot leak by accident: the script's
stderr never reaches the client (the PIA `addKey` URL carries the token in its
query string), and a script killed by the deadline is reported as `unknown`,
because the registration may already have happened.

## 4. The identity API

### 4.1 The wire

The framing, statuses and exit-code mapping live in `wire.rs` and nowhere else.
The format is private, so it is not a compatibility surface:

``` text
request   PUBKEY <base64>\n
response  OK\n<configuration bytes, until EOF>
          ERR definite <message>\n
          ERR unknown <message>\n
```

The exit code is the whole interface the shell uses:

| Code | Meaning | Caller |
| --- | --- | --- |
| 0 | configuration on stdout | use it |
| 10 | definite failure (provider refused, no identity) | try another provider |
| 11 | unknown outcome (registration sent; includes a timeout) | terminal, do not retry |
| 12 | usage or malformed key | bug |
| 13 | transport failure (cannot connect, peer closed) | definite |

### 4.2 The client

`vpn-identity-client` is the identity path `vpnwrap` runs:

1.  Generate the keypair: 32 bytes from `getrandom(2)`, clamped exactly as
    `wg genkey` clamps, and the X25519 public key derived with `x25519-dalek`.
    A known-answer test pins the derivation to `wg pubkey`. The private half
    never reaches argv, the environment, a log line or an error message; it
    leaves the client only inside the configuration on stdout.
2.  List `<socket dir>/*.sock` (or use `--provider <name>`), shuffle, and ask
    each in turn.
3.  10 or 13 → next provider; 11 → stop; 12 or anything else → stop. An unknown
    outcome is terminal because the key may already be registered.
4.  Merge `PrivateKey` into the fragment — and only that; the routing
    directives are the sandbox's business — and print the configuration.

The client owns the runtime error when no service answers: a missing socket
directory, a missing named socket, or a failed connection is its failure, and
`vpnwrap` turns it into exit 1. The message names the service:

``` text
no provisioner sockets at /run/vpnwrap/provisioners: is the vpnwrap provisioner service enabled?
no provisioner named pia in /run/vpnwrap/provisioners: is the vpnwrap provisioner service running?
```

A provider may answer with a configuration that already carries a
`PrivateKey`. The client then takes the fragment as it is, logs that the
caller's keypair is unused, and continues: the peer only accepts the key the
provider chose. No production provider does this (§4.4); the test backend does,
which is what lets its peer be configured statically.

### 4.3 The provider script

The provider script is a process, not a library. It has one input and two
outputs:

``` text
stdin    the caller's WireGuard public key
stdout   a wg-quick fragment
exit     0 configuration, 10 definite failure, 11 unknown outcome
```

stderr is the journal's business only; its first line is repeated in the error
the caller sees, so it never carries a token or an `addKey` URL. The script
reads its credential and state from `CREDENTIALS_DIRECTORY` and
`STATE_DIRECTORY`; there are no other inputs and no overrides.

The fragment is a valid wg-quick file:

``` ini
[Interface]
Address = 10.64.0.2/32
MTU = 1420
DNS = 10.0.0.243,10.0.0.242

[Peer]
PublicKey = <provider peer key>
Endpoint = <ip>:<port>
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
```

No `PrivateKey` unless the provider supplies one (the client adds the caller's
otherwise). The resolver is the standard `DNS=` key; the sandbox reads it,
writes its own `resolv.conf`, and strips the line before `wg-quick` runs, so
`wg-quick` never writes the host's resolver (`../sandbox/design.md` §3).

### 4.4 Provider support

The contract requires the provider to accept a **client-supplied public key**
and return a peer configuration without private key material.

| Provider | Key model | Revoke | Notes |
| --- | --- | --- | --- |
| PIA | `addKey?pubkey=…` | none | reference implementation; the only production backend initially |
| Mullvad | create a device with the caller's `pubkey` | yes, delete the device | device limit (5) makes the per-server/per-provider limit real |
| IVPN | `session/new` with `wg_public_key` | yes, delete the session | session is bound to the key, so the token cache needs a sub-key per identity; also returns a PSK |
| Proton | certificate for the caller's public key | yes | SRP auth; heavier than a token POST |

Not supported, because the provider generates the private key and hands it
back: NordVPN (`nordlynx_private_key`), AirVPN (config generator), and most
consumer "download a config" APIs. Supporting them would reintroduce
provider-generated private key material and is out of scope.

PIA is the only production backend. Others are added only when they can be
tested against the provider, and each is a separate unit.

The one provider that answers with a private key is `testvpn`, and it is
test-only: it lives in `tests/providers/`, is never installed by the package,
and exists so the infrastructure can be tested against a real peer whose
configuration is static. A check asserts that the package ships `pia` and
nothing else.

## 5. Token handling

-   One token per provider instance, in a file `0600` inside the unit's
    `StateDirectory` (`0700`, owned by the service user), written atomically
    (temp file plus rename). It survives restarts and reboots, which keeps mints
    rare: one mint per token lifetime instead of one per boot.
-   Neither the credential nor the token is ever in argv or on disk while a
    request is in flight: `curl` reads both from pipes
    (`--data-urlencode name@<(printf …)`), so an argument vector or a process
    listing carries only a descriptor path.
-   The token is account-level authentication material at rest. The exposure is
    bounded to the provider's own service user and root; a dedicated user per
    provider is what makes that bound meaningful. The script never prints it: no
    `set -x`, no token in a log line, no `addKey` URL in an error message.
-   Reuse until expiry or rejection. On a `401`, clear and re-authenticate once;
    a second `401` fails the request.
-   The token cache is the primary rate-limit control. No mint budget, no
    probing of provider limits.
-   Retries are bounded and only where they are safe: token mint on network
    errors and 5xx; never at the registration stage. A `429` records a cooldown
    and the request fails.

The PIA cache is two lines: the epoch it was fetched at and the token. The
timestamp is what makes the cache reusable for the token's lifetime without a
mint per request.

## 6. Key handling

-   The **caller** generates the keypair; the provisioner only ever sees the
    public key. There is no keys directory, no purge, no handoff.
-   The private key is 32 bytes from `getrandom(2)`, clamped as `wg genkey`
    clamps; the public half is the X25519 base-point product (`x25519-dalek`).
-   It never appears in argv, the environment, logs or error text. It leaves the
    client only inside the configuration on stdout, which `vpnwrap` hands to the
    sandbox on fd 3; the sandbox writes it into its own `0600` file. The
    sandbox side is in `../sandbox/design.md` §8.

## 7. Security model

### 7.1 Access control

The socket's group is the only gate. It is a **resource and attribution
control**, not a host-protection control: every identity spends the operator's
provider quota and connection limit, and all resulting traffic is attributable
to the operator's account.

Removing the gate would let any local user mint endpoints against a shared
account. If openness is wanted, the shape that matches it is per-user
credentials (each user supplies their own provider secret), not an open gate on
a shared one.

The kernel enforces group membership at connect; the provisioner logs the
caller's `SO_PEERCRED` for attribution.

### 7.2 Secrets

-   One secret per provider, root-owned, outside the Nix store:
    `/etc/vpnwrap/secrets/<provider>`.
-   systemd copies it into the unit's credential directory (`0400`) and gives
    the unit a `DynamicUser`; the service user is the only non-root reader.
-   The provider script's stderr goes to the journal, never to the client. The
    first line may appear in the caller's error, so it never carries a secret,
    a token or an `addKey` URL.
-   The service has no capabilities and no host filesystem access beyond its
    state, credential and provider directories.

The sandbox's security model — what is confined, and the user who is not — is
in `../sandbox/design.md` §9.

## 8. NixOS integration

-   **One module, the service.** `module.nix` owns
    `services.vpnwrap.provisioner`:
    `enable`, `package`, `group`, `secretsDirectory`, `providersDirectory`,
    `providers`. The sandbox and the command are packages, not modules; the
    operator installs them with `nix profile install`/`environment.systemPackages`
    (see `../README.md`).
-   **A template pair plus one instantiation per provider**, generated from
    `services.vpnwrap.provisioner.providers`:

    ``` ini
    vpnwrap-provisioner@.socket    ListenStream=/run/vpnwrap/provisioners/%i.sock
                                   SocketMode=0660, SocketGroup=vpnwrap
    vpnwrap-provisioner@.service   DynamicUser, StateDirectory=vpnwrap-provisioner/%i
                                   LoadCredential=%i:/etc/vpnwrap/secrets/%i
                                   ExecStart=… --provider …/providers/%i/provisioner
    ```

    Instances are enabled by adding `vpnwrap-provisioner@<provider>.socket` to
    `sockets.target.wants` — not by defining
    `systemd.sockets."…@<provider>"`, which would emit a unit file that shadows
    the template.
-   `services.vpnwrap.provisioner.providersDirectory` defaults to the package's
    own provider directory and can point elsewhere, so a local provider script
    does not need a rebuild — and the module's own test can use a stand-in.
-   The module installs the package, which carries the client too. A host that
    wants the client on `PATH` without the command can install the same
    package; `vpnwrap` depends on it for the client regardless.
-   A `vpnwrap` group owns the sockets; the operator adds users. No
    `nixosConfiguration` may add users to the group automatically.
-   The service wants `network-online.target`; the socket is created by
    systemd, so the service starts on the first connection.

## 9. Testing

-   **The crate**: unit tests for `wire` (framing, statuses, validation,
    limits), `keys` (the known-answer vector from `wg`, generate/derive), and
    `roundtrip.rs`, which starts the real provisioner against a stub provider
    and drives the real client. It covers each status, the deadline → `unknown`
    rule, socket activation, the exit-code mapping, and the multi-provider
    fallback.
-   **The PIA script**: `tests/pia.sh` runs the real script with a stub `curl`
    on `PATH` — the network replaced, the invocation not. It covers the happy
    path, token-cache reuse, a 401 that clears and retries once, a 429 cooldown,
    a refused key, and the missing credential.
-   **The module**: `tests/provisioner.nix` boots a NixOS guest and asserts the
    service's shape: the socket is systemd's (0660, group `vpnwrap`), the
    service is inactive until the first connection, a group member gets the
    provider's answer byte for byte, an outsider gets a transport failure, the
    `DynamicUser` state file is `0600`, the credential is a `0400` copy, and
    neither the secret nor the provider's private key reaches the journal. It is
    hermetic and part of `nix flake check`.
-   **The live provider check** is opt-in, bounded, one mint and one
    registration, stopping at the first 429, with a persisted budget and
    cooldown. Never in the default gate.

## 10. Implementation plan

1.  **Identity crate.** `crates/vpn-identity`: `wire.rs` (framing, statuses,
    exit codes), `bin/provisioner.rs` (socket activation with a `--socket`
    fallback, `SO_PEERCRED` logging, one request at a time, deadline →
    `unknown`, stderr to the journal), `bin/client.rs`. Exit: the round trip
    against a stub provider, every status covered.
2.  **PIA provider script.** Secret from `$CREDENTIALS_DIRECTORY`, token file in
    `$STATE_DIRECTORY`, server list, `addKey` with the vendored CA and the
    `cn` → IP mapping, classification, 429 cooldown, no token or URL on stderr.
    Exit: the stub-API check.
3.  **Module and flake.** `module.nix` (template pair plus one instantiation per
    provider, the secrets directory, the group); the provisioner VM test in
    `nix flake check`. Exit: the gate is green and a reference host boots with
    one provider.

## 11. Decisions and open questions

Resolved:

-   No broker. The provisioner only registers public keys; the client builds
    the configuration.
-   One provisioner unit per provider, one secret each, `DynamicUser`.
-   The caller generates the keypair; the provisioner never handles private
    keys.
-   The wire format lives in one crate with two entry points; the response is a
    wg-quick fragment. The format is private, so it is not a compatibility
    surface.
-   The sockets belong to systemd socket units, one per provider, so discovery
    is a directory listing and starting is lazy.
-   Selection: the client picks the provider, the provisioner picks the server,
    no weights.
-   The token cache is the primary rate-limit control; retries are bounded and
    only where safe.

Open:

-   Per-provider connection limits (Mullvad's device limit, IVPN's per-key
    sessions) and how a failure to obtain an identity is surfaced.
-   The second production provider (Mullvad), only when it can be tested
    against the provider.

## 12. Layout

``` text
vpn-provisioner/
├── package.nix                    # the provisioner, its client and the providers
├── module.nix                     # services.vpnwrap.provisioner: the provider units
├── libexec/vpnwrap/providers/
│   └── pia/
│       ├── provisioner            # shell: secret, token, server list, addKey, fragment
│       └── ca.rsa.4096.crt        # the provider's CA, vendored (not a secret)
├── crates/
│   └── vpn-identity/              # Rust: the provisioner and the client
│       ├── Cargo.toml
│       ├── src/
│       │   ├── wire.rs            # framing, statuses, exit codes (the only copy)
│       │   └── bin/{provisioner,client}.rs
│       └── tests/roundtrip.rs     # provisioner + client against a stub script
└── tests/
    ├── provisioner.nix  provisioner.py
    ├── pia.sh                     # the PIA script against a stub API
    └── providers/testvpn/{provisioner,provisioner.conf}
```

## 13. References

-   [`../README.md`](../README.md) — the product, installation, use.
-   [`../sandbox/design.md`](../sandbox/design.md) — the sandbox, the
    configuration, the four invariants.
-   [`../AGENTS.md`](../AGENTS.md) — the project rules and the toolchain.
