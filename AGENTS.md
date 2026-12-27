# AGENTS.md --- vpnwrap

Instructions for coding agents. The product, installation and use are in
[`README.md`](./README.md); the component designs are
[`vpn-provisioner/design.md`](./vpn-provisioner/design.md) and
[`sandbox/design.md`](./sandbox/design.md). This file is the map and the rules;
it does not repeat the designs.

## Design authority

- [`README.md`](./README.md) --- what the product is, the goals and non-goals,
  installation, use.
- [`vpn-provisioner/design.md`](./vpn-provisioner/design.md) --- the identity
  side: the service lifecycle, the wire and exit codes, the client, tokens,
  providers, the module.
- [`sandbox/design.md`](./sandbox/design.md) --- the sandbox: the process tree,
  the configuration and the rewrite, the lifecycle, the four invariants, the
  ruleset, the security model.
- `vpnwrap/` has no design document. It is the command: it runs the provisioner
  package's client, then `vpnwrap-sandbox` with the configuration on fd 3.

When the design and the code disagree, the design wins until it is amended.
Record the amendment in the owning component's design document, not in a
comment.

## Structure

```
vpn-provisioner/        the identity side (one package: service + client + providers)
  package.nix           the provisioner, vpn-identity-client and the provider scripts
  module.nix            services.vpnwrap.provisioner: the only module
  design.md
  libexec/vpnwrap/providers/<provider>/
  crates/vpn-identity/  wire, provisioner, client
  tests/                provisioner VM test, PIA stub-API check, testvpn
sandbox/                the sandbox (a package, not a module)
  package.nix           vpnwrap-sandbox, holder, child, rewrite
  design.md
  bin/vpnwrap-sandbox   the client and command (configuration on fd 3)
  libexec/vpnwrap/{common.sh,rewrite.sh,namespace,sandbox}
  tests/                live sandbox VM test, rewrite unit check, testvpn
vpnwrap/                the command (a package, not a module)
  package.nix           depends on the provisioner package (client) and the sandbox
  bin/vpnwrap
```

The provisioner service is the only thing installed as a service; the sandbox
and the command are packages. The command depends on the provisioner package for
its client, never on the service; if no service is reachable, the client fails
the request. Installation is in [`README.md`](./README.md).

## Status

| Area | State |
| --- | --- |
| `README.md`, `vpn-provisioner/design.md`, `sandbox/design.md` | done |
| `vpn-provisioner/crates/vpn-identity` | done |
| `vpn-provisioner/libexec/vpnwrap/providers/pia/{provisioner,ca.rsa.4096.crt}` | done |
| `sandbox/bin/vpnwrap-sandbox`, `sandbox/libexec/vpnwrap/{common.sh,rewrite.sh,namespace,sandbox}` | done |
| `vpnwrap/bin/vpnwrap` (the composition) | done |
| `vpn-provisioner/package.nix`, `sandbox/package.nix`, `vpnwrap/package.nix` | done |
| `vpn-provisioner/module.nix` | done |
| `flake.nix` | done (packages, apps, the provisioner module, fmt, clippy, shellcheck, PIA and rewrite checks, VM tests) |
| Tests | the PIA stub-API and sandbox rewrite checks are hermetic; `vpn-provisioner/tests/` and `sandbox/tests/` hold the VM tests, and the sandbox test is the live app |

## Implementation order

One patch per stage, each leaving the tree green. The component designs have the
details.

1. Identity crate (`vpn-provisioner/crates/vpn-identity`): wire, provisioner,
   client, socket activation, exit codes; the round trip against a stub
   provider.
2. PIA provider script: secret, token, server list, `addKey`, classification,
   cooldown; the stub-API check.
3. Sandbox scripts: the holder, the child, `common.sh`, `rewrite.sh`, the
   `vpnwrap-sandbox` command; the live VM test that asserts the four invariants.
4. Client wiring: the client and `vpnwrap`; the command runs both as
   processes, configuration on fd 3.
5. Module and flake: the provisioner module, the packages and apps, the
   provisioner VM test in `nix flake check`, the sandbox VM test as an app.
6. Hardening: `PDEATHSIG` and the stale-directory sweep; still deferred are the
   privileged helper, a second provider and qemu tap support.

Stages 2 and 3 cannot be faked: the provider script is the only thing that turns
a public key into an identity, and the sandbox is the product. Do not defer them
or replace their tests with fakes.

## Rules

- **Fail closed.** Every step before the command either succeeds or tears the
  namespace down. The configuration is validated in one place before any
  namespace work. See `sandbox/design.md` §4-§6.
- **The boundary is the configuration.** The provisioner client returns a
  wg-quick configuration; the sandbox takes it on fd 3 and a command, and
  nothing else. The client never creates a namespace; the sandbox never talks to
  a provisioner. See `sandbox/design.md` §2 and
  `vpn-provisioner/design.md` §4.2.
- **The four invariants** (`sandbox/design.md` §5) are the product: no
  capabilities in the payload, the tap admitting only the tunnel's marked
  packets, the stack at a different uid, verification before `exec`. Keep them
  explicit in the code and assert them in the live VM test.
- **Never put secrets, tokens or private keys** in the Nix store, argv, the
  environment, logs or error text. The provisioner holds one flat secret per
  provider; the caller holds one key. See `vpn-provisioner/design.md` §6-§7.
- **Provider scripts never print a token or an `addKey` URL.** Their stderr goes
  to the journal, never to the client.
- **The wire format lives only in
  `vpn-provisioner/crates/vpn-identity/src/wire.rs`.** Scripts use the binaries
  as processes: stdin, stdout, exit code. See `vpn-provisioner/design.md` §4.1.
- **The compiled surface is `vpn-provisioner/crates/`.** A second compiled
  component goes under the project that owns it, not into a shell tree; the
  scripts orchestrate `ip`, `wg-quick`, `nft`, `mount`, `setpriv` and the stack.
  See `sandbox/design.md` §2.
- **Do not add a provider that returns a private key** without revisiting
  `vpn-provisioner/design.md` §4.4. `vpn-provisioner/tests/providers/testvpn/`
  is the one exception: test-only, never installed, and a check asserts that.
- **Do not reintroduce a broker**, an identity pool, or a privileged daemon
  without revisiting `vpn-provisioner/design.md` §11 and
  `sandbox/design.md` §9.
- **Privileged and network behaviour is tested in a VM**, never on a development
  host's network.

## Toolchain

Everything goes through Nix.

- `nix develop` --- cargo, rustc, clippy, rustfmt, shellcheck, nixfmt, curl, jq,
  `iproute2`, `wireguard-tools`, `nftables`, `slirp4netns`.
- `cargo fmt --all`, `cargo clippy --workspace --all-targets -- -D warnings`,
  `cargo test --workspace` --- the wire, the keypair's known-answer vector, the
  provisioner/client round trip, and the multi-provider fallback.
- `shellcheck -x -P sandbox/libexec/vpnwrap <files>` --- `-x` follows the
  sourced `common.sh`/`rewrite.sh`, `-P` finds them. The flake runs it over
  `vpn-provisioner/libexec`, `sandbox/{bin,libexec}` and `vpnwrap/bin`, and
  over the PIA and rewrite test scripts.
- `nixfmt --check flake.nix vpn-provisioner/*.nix vpn-provisioner/tests/*.nix
  sandbox/*.nix sandbox/tests/*.nix vpnwrap/*.nix`.
- `nix flake check` --- the gate: the identity and provider tests, `shellcheck`,
  `nixfmt`, the `providers` check, the PIA stub-API check, the sandbox rewrite
  check and the provisioner VM test. It needs no network and no privileges.
- `nix run .#apps.x86_64-linux.live-test` --- the live sandbox VM test. It is an
  app and not a check because its tunnel is the endpoint in
  `sandbox/tests/testvpn/sandbox.conf`, a real provider's configuration
  provisioned by hand and gitignored. Run it from the repository root. See
  `sandbox/design.md` §11.

## Git

- One patch per stage, and each patch leaves the tree green. Never commit a VM
  test that is red.
- Keep the status table above in step with what exists.
