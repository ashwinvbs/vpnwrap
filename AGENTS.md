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
- `nix/module.nix` --- the NixOS module. **Uncommitted on purpose until stage 4**
  (see `design.md` §11); it is the reference for the unit shape, not a finished
  deliverable.

When the design and the code disagree, the design wins until it is amended;
record the amendment in `design.md` rather than in a comment.

## Layout

`design.md` §14 has the tree. The short version:

- `bin/vpnwrap`, `libexec/vpnwrap/{sandbox,common.sh,providers/*}` --- shell.
- `crates/vpn-identity/` --- the only compiled component: `vpn-identity-provisioner`,
  `vpn-identity-client`, and the `wire` module that owns the framing.
- `nix/` --- module and VM tests.

## Status

| Area | State |
| --- | --- |
| `design.md`, `reference/cli-lifecycle.md` | done |
| `nix/module.nix` | written and evaluates; **uncommitted until stage 5** |
| `crates/vpn-identity` | done (stage 1) |
| `libexec/vpnwrap/providers/pia` | done (stage 2) |
| `libexec/vpnwrap/{common.sh,namespace,sandbox}`, `bin/vpnwrap` (supervisor) | done (stage 3) |
| `bin/vpnwrap` (identity path) | done (stage 4) |
| `flake.nix` | done for stages 1-4 (packages, fmt, clippy, shellcheck, both VM tests) |
| VM tests | `nix/tests/{sandbox,end-to-end}.{nix,py}` done (stages 3-4); provisioner test at stage 5 |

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
6. Hardening, deferred: `PDEATHSIG`/orphan reaper, the privileged helper, a
   second provider, qemu tap support.

Stage 2 is the one that cannot be faked. Do not defer it, and do not replace
its VM test with a fake.

## Rules

- **Fail closed.** Every step before the command either succeeds or tears the
  namespace down. The command never starts on a partially configured sandbox.
- **The four invariants** (`design.md` §6.2) are the product: no capabilities in
  the payload, the tap denied to the payload by uid, the userspace stack at a
  different uid, verification before `exec`. Keep them explicit in the code and
  assert them in the VM test.
- **Never put secrets, tokens or private keys** in the Nix store, argv, the
  environment, logs or error text. The provisioner holds one flat secret per
  provider; the caller holds one key.
- **Provider scripts never print a token or an `addKey` URL.** Their stderr goes
  to the journal, never to the client.
- **The wire format lives only in `crates/vpn-identity/src/wire.rs`.** Scripts use
  the binaries as processes: stdin, stdout, exit code.
- **Do not add a provider that returns a private key** without revisiting
  `design.md` §5.4.
- **Do not reintroduce a broker**, an identity pool, or a privileged daemon
  without revisiting `design.md` §8.3.
- Privileged and network behaviour is tested in a VM, never on a development
  host's network.

## Toolchain

Everything goes through Nix.

- `nix develop` --- cargo, rustc, clippy, rustfmt, shellcheck, nixfmt,
  `iproute2`, `wireguard-tools`, `nftables`, `slirp4netns`/`passt`.
- `cargo fmt --all`, `cargo clippy --workspace --all-targets -- -D warnings`,
  `cargo test --workspace`.
- `shellcheck bin/* libexec/vpnwrap/* libexec/vpnwrap/providers/*`.
- `nixfmt --check nix/*.nix`.
- `nix flake check` --- the full gate: identity tests, `shellcheck`, the VM
  tests, formatting, module evaluation.

## Git

- One patch per stage, and each patch leaves the tree green.
- Do not commit `nix/module.nix` before stage 4, and do not commit a VM test
  that is red.
- Keep the status table above in step with what exists.
