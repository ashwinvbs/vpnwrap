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
- `vpn-provisioner/module.nix` --- the provider services: the template socket/
  service pair, one instance per provider, the group and the credentials.
  `vpn-provisioner/tests/` holds the hermetic provisioner VM test.
- `sandbox/tests/` holds the live sandbox VM test, whose only input is a
  configuration. The sandbox is a package, not a module.
- `vpnwrap/` is a package, not a module; it has no tests of its own. It depends
  on the provisioner package (for the client) and the sandbox package, never on
  the service.

When the design and the code disagree, the design wins until it is amended;
record the amendment in `design.md` rather than in a comment.

## Layout

`design.md` §14 has the tree. The short version:

- `vpn-provisioner/` --- the identity side. `package.nix` is one package: the
  provisioner, its client and the providers. `crates/vpn-identity/` holds both
  binaries; the client generates the keypair, chooses a provisioner, retries on
  a definite or transport failure, merges the private key and prints the
  configuration. `libexec/vpnwrap/providers/*` is one directory per provider.
- `sandbox/` --- the sandbox side. `bin/vpnwrap-sandbox` is the client and
  command: `sandbox_run <configuration> <command...>`, with the configuration
  on fd 3. `namespace` is the user-namespace holder, `sandbox` the child,
  `common.sh` the fragment parser and logging they share, and `rewrite.sh` the
  fragment rewrite the child applies before wg-quick.
- `vpnwrap/` --- the command, a package. `bin/vpnwrap` parses argv, runs the
  provisioner package's client, then `vpnwrap-sandbox` with the configuration on
  fd 3.

## Status

| Area | State |
| --- | --- |
| `design.md`, `reference/cli-lifecycle.md` | done |
| `vpn-provisioner/crates/vpn-identity` | done (stage 1) |
| `vpn-provisioner/libexec/vpnwrap/providers/pia/{provisioner,ca.rsa.4096.crt}` | done (stage 2) |
| `sandbox/bin/vpnwrap-sandbox`, `sandbox/libexec/vpnwrap/{common.sh,rewrite.sh,namespace,sandbox}` | done (stage 3) |
| `vpn-provisioner/crates/vpn-identity/src/bin/client.rs` (identity acquisition) | done (stage 4) |
| `vpnwrap/bin/vpnwrap` (the composition) | done (stage 4) |
| `vpn-provisioner/package.nix`, `sandbox/package.nix`, `vpnwrap/package.nix` | done |
| `vpn-provisioner/module.nix` | done (stage 5) |
| `flake.nix` | done (packages, apps, the provisioner module, fmt, clippy, shellcheck, PIA and rewrite checks, VM tests) |
| Tests | the PIA stub-API and sandbox rewrite checks are hermetic; `vpn-provisioner/tests/` and `sandbox/tests/` hold the VM tests, and the sandbox test is the live app |

## Implementation order

Follow `design.md` §11, one patch per stage:

1. Identity crate: `vpn-provisioner/crates/vpn-identity` (`wire`,
   provisioner, client), socket activation, exit codes; flake with the identity
   checks.
2. PIA provider script: secret, token file, server list, `addKey`, the
   classification rules; hermetic tests against a stub provider API.
3. Sandbox scripts: the child, the holder and the sourced client, the four
   invariants, the VM test that asserts them.
4. Client wiring: the client's acquisition mode and `sandbox_run`, then `vpnwrap`
   sourcing both; end to end in the sandbox VM. No tests for `vpnwrap` itself
   for now.
5. Module and flake: `vpn-provisioner/module.nix` (template socket + service,
   per-provider instantiations, credentials); the sandbox and the command are
   packages; the provisioner VM test in `nix flake check`, the sandbox VM test
   as an app.
6. Hardening: `PDEATHSIG` and the stale-directory sweep (done); still deferred
   are the privileged helper, a second provider and qemu tap support.

Stages 2 and 3 are the ones that cannot be faked: the provider script is the
only thing that turns a public key into an identity, and the sandbox is the
product. Do not defer them, and do not replace their tests with fakes.

## Rules

- **Fail closed.** Every step before the command either succeeds or tears the
  namespace down. The command never starts on a partially configured sandbox.
  The configuration is validated in one place before any namespace work:
  private key, address, peer public key, endpoint, allowed IPs and resolver.
- **The boundary is the configuration.** The provisioner client returns a
  wg-quick configuration; the sandbox client takes one and a command. Nothing
  else passes between them: the provisioner client never creates a namespace,
  and the sandbox client never talks to a provisioner. If a change needs the
  two to agree on anything else, the boundary is in the wrong place.
- **`vpnwrap-sandbox` sources the sandbox client, so its shell namespace is
  shared.** Prefix its helpers (`sandbox_*`, `VPNWRAP_*`). `vpnwrap` runs both
  clients as processes: the first's result reaches the second on fd 3.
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
- **The wire format lives only in `vpn-provisioner/crates/vpn-identity/src/wire.rs`.**
  Scripts use the binaries as processes: stdin, stdout, exit code.
- **Do not add a provider that returns a private key** without revisiting
  `design.md` §5.4. `vpn-provisioner/tests/providers/testvpn/` is the one
  exception: it is test-only, never installed by the package, and a check
  asserts that.
- **Do not reintroduce a broker**, an identity pool, or a privileged daemon
  without revisiting `design.md` §8.3.
- Privileged and network behaviour is tested in a VM, never on a development
  host's network.

## Toolchain

Everything goes through Nix.

- `nix develop` --- cargo, rustc, clippy, rustfmt, shellcheck, nixfmt, curl, jq,
  `iproute2`, `wireguard-tools`, `nftables`, `slirp4netns`/`passt`.
- `cargo fmt --all`, `cargo clippy --workspace --all-targets -- -D warnings`,
  `cargo test --workspace` --- the wire format's unit tests, the keypair's
  known-answer vector from `wg`, and the provisioner and client round trip
  against a stub provider script, including the multi-provider fallback.
- `shellcheck -x -P sandbox/libexec/vpnwrap <files>` --- `-x` follows the
  sourced `common.sh`/`rewrite.sh`, `-P` finds them. The flake runs it over
  `vpn-provisioner/libexec`, `sandbox/{bin,libexec}` and `vpnwrap/bin`,
  skipping the CA bundle, and over the PIA and rewrite test scripts.
- `nixfmt --check flake.nix vpn-provisioner/*.nix vpn-provisioner/tests/*.nix
  sandbox/*.nix sandbox/tests/*.nix vpnwrap/*.nix`.
- `nix flake check` --- the gate: the identity and provider tests, `shellcheck`,
  `nixfmt`, the `providers` check, the PIA stub-API check, the sandbox rewrite
  check and the provisioner VM test. It needs no network and no privileges.
- `nix run .#apps.x86_64-linux.live-test` --- the live sandbox test. It is an
  app and not a check because its tunnel is the endpoint in
  `sandbox/tests/testvpn/sandbox.conf`: a sandboxed Nix build gives QEMU's
  user-mode network nothing to forward to, while `nix run` builds the driver
  sandboxed and then executes it as a user, which does. That configuration is
  **provisioned by hand and never committed**: VPNBook generates it in the
  browser and hands it over with a private key, so it cannot be fetched by a
  script and must not be in the repository. Open
  <https://www.vpnbook.com/freevpn/wireguard-vpn>, generate a configuration,
  download the `.conf` and install it as `sandbox/tests/testvpn/sandbox.conf`
  (`0600`); the path is gitignored. It is the sandbox's only input: the test
  installs it in the guest and hands it to `vpnwrap-sandbox` on fd 3 with a
  command.
  The provisioner test's keyless fragment is
  `vpn-provisioner/tests/providers/testvpn/provisioner.conf`, installed in its
  guest as `testvpn.conf`, the name the provider reads.
  Run the app from the repository root, where it looks for that file. It says
  so before starting if the file or the guest's network is missing.

## Git

- One patch per stage, and each patch leaves the tree green. Never commit a VM
  test that is red.
- Keep the status table above in step with what exists.
