# AGENTS.md --- vpnwrap

Project instructions for agents working in this repository.

## What this is

`vpnwrap` runs an arbitrary command inside a network namespace whose only
external network path is a WireGuard tunnel to a commercial VPN provider. It is
unprivileged end to end: no daemon, no root, no capabilities outside the
sandbox's own user namespace.

## Design authority

- `design.md` --- the system design: architecture, request flow, the
  provisioner and identity API, the sandbox and its invariants, security model,
  NixOS integration, testing, implementation plan, project layout.
- `reference/cli-lifecycle.md` --- the CLI sequence, the failure paths and the
  nft ruleset. A companion to `design.md`, not a per-component split; there are
  no `crates/*/design.md` documents in this project.
- `nix/module.nix` --- the NixOS module: the template socket/service pair, one
  instance per provider, the group and the credentials. `nix/tests/` holds the
  two VM tests: the provisioner (hermetic) and the sandbox (live).

When the design and the code disagree, the design wins until it is amended;
record the amendment in `design.md` rather than in a comment.

## Layout

`design.md` §14 has the tree. The short version:

- `bin/vpnwrap`, `libexec/vpnwrap/{common.sh,namespace,sandbox,providers/*}` ---
  shell. `namespace` is the user-namespace holder, `sandbox` the child, and
  `common.sh` what they share.
- `crates/vpn-identity/` --- the only compiled component: `vpn-identity-provisioner`,
  `vpn-identity-client`, and the `wire` module that owns the framing.
- `nix/` --- module and VM tests.

## Status

| Area | State |
| --- | --- |
| `design.md`, `reference/cli-lifecycle.md` | done |
| `nix/module.nix` | done (stage 5) |
| `crates/vpn-identity` | done (stage 1) |
| `libexec/vpnwrap/providers/pia/{provisioner,ca.rsa.4096.crt}` | done (stage 2) |
| `libexec/vpnwrap/{common.sh,namespace,sandbox}`, `bin/vpnwrap` (supervisor) | done (stage 3) |
| `bin/vpnwrap` (identity path) | done (stage 4) |
| `flake.nix` | done for stages 1-6 (packages, module, fmt, clippy, shellcheck, VM tests) |
| VM tests | `nix/tests/{sandbox,provisioner}.{nix,py}` done; the sandbox test is the live app |

## Implementation order

Follow `design.md` §11, one patch per stage:

1. Identity crate: `crates/vpn-identity` (`wire`, provisioner, client), socket
   activation, exit codes; flake with the identity checks.
2. PIA provider script: secret, token file, server list, `addKey`, the
   classification rules; hermetic tests against a stub provider API.
3. Sandbox scripts: the child and the supervisor, the four invariants, the VM
   test that asserts them.
4. CLI wiring: argv, keypair, provider discovery and fallback, config merge,
   sandbox invocation; end to end in the VM.
5. NixOS module and flake: template socket + service, per-provider
   instantiations, credentials, the VM test in `nix flake check`.
6. Hardening: `PDEATHSIG` and the stale-directory sweep (done); still deferred
   are the privileged helper, a second provider and qemu tap support.

Stages 2 and 3 are the ones that cannot be faked: the provider script is the
only thing that turns a public key into an identity, and the sandbox is the
product. Do not defer them, and do not replace their tests with fakes.

## Rules

- **Fail closed.** Every step before the command either succeeds or tears the
  namespace down. The command never starts on a partially configured sandbox.
- **The four invariants** (`design.md` §6.2) are the product: no capabilities in
  the payload, the tap admitting only the tunnel's marked packets, the userspace
  stack at a different uid, verification before `exec`. Keep them explicit in
  the code and assert them in the VM test. The tap rule is a socket mark and
  cannot be a uid: the kernel creates the WireGuard socket with the configuring
  process's uid.
- **Never put secrets, tokens or private keys** in the Nix store, argv, the
  environment, logs or error text. The provisioner holds one flat secret per
  provider; the caller holds one key.
- **Provider scripts never print a token or an `addKey` URL.** Their stderr goes
  to the journal, never to the client.
- **The wire format lives only in `crates/vpn-identity/src/wire.rs`.** Scripts use
  the binaries as processes: stdin, stdout, exit code.
- **Do not add a provider that returns a private key** without revisiting
  `design.md` §5.4. `nix/tests/providers/testvpn/` is the one exception: it is
  test-only, never installed by the package, and a check asserts that.
- **Do not reintroduce a broker**, an identity pool, or a privileged daemon
  without revisiting `design.md` §8.3.
- Privileged and network behaviour is tested in a VM, never on a development
  host's network.

## Toolchain

Everything goes through Nix.

- `nix develop` --- cargo, rustc, clippy, rustfmt, shellcheck, nixfmt, curl, jq,
  `iproute2`, `wireguard-tools`, `nftables`, `slirp4netns`/`passt`.
- `cargo fmt --all`, `cargo clippy --workspace --all-targets -- -D warnings`,
  `cargo test --workspace` --- the wire format's unit tests and the provisioner
  and client round trip against a stub provider script.
- `shellcheck -x -P libexec/vpnwrap <files>` --- `-x` follows the sourced
  `common.sh`, `-P` finds it. The flake runs it over `bin/` and `libexec/`,
  skipping the CA bundle.
- `nixfmt --check flake.nix nix/*.nix nix/tests/*.nix`.
- `nix flake check` --- the gate: the identity and provider tests, `shellcheck`,
  `nixfmt`, the `providers` check and the provisioner VM test. It needs no
  network and no privileges.
- `nix run .#apps.x86_64-linux.live-test` --- the live sandbox test. It is an
  app and not a check because its tunnel is the endpoint in
  `nix/tests/providers/testvpn/sandbox.conf`: a sandboxed Nix build gives QEMU's
  user-mode network nothing to forward to, while `nix run` builds the driver
  sandboxed and then executes it as a user, which does. That configuration is
  **provisioned by hand and never committed**: VPNBook generates it in the
  browser and hands it over with a private key, so it cannot be fetched by a
  script and must not be in the repository. Open
  <https://www.vpnbook.com/freevpn/wireguard-vpn>, generate a configuration,
  download the `.conf` and install it as
  `nix/tests/providers/testvpn/sandbox.conf` (`0600`); the path is gitignored.
  `provisioner.conf` beside it is the keyless fragment the provisioner test
  uses. Each is installed in its guest as `testvpn.conf`, the name the provider
  reads; only the repository names follow the tests.
  Run the app from the repository root, where it looks for that file. It says
  so before starting if the file or the guest's network is missing.

## Git

- One patch per stage, and each patch leaves the tree green. Never commit a VM
  test that is red.
- Keep the status table above in step with what exists.
