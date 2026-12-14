# Tunnelbroker --- Architecture and Design Specification

## 1. Objective

Build a Linux utility that runs an arbitrary command inside a dedicated
network namespace whose only external network path is an ephemeral
Private Internet Access (PIA) WireGuard tunnel.

Example:

``` sh
tunnelbroker ping google.com
```

The command runs as the invoking user, but its network traffic is
isolated from the host network and routed through its own WireGuard
identity. When the command exits or is cancelled, the sandbox is torn
down.

The project is implemented as a single Rust workspace. PIA identity
provisioning is Rust code in the workspace; there is no separately
maintained `pia-provision.sh` or other provider-specific shell
implementation.

The system must fail closed: **never start the requested command unless
the namespace, tunnel, routes, DNS, and firewall have been configured
and verified.** If the tunnel fails, the sandbox must not fall back to
host networking.

## 2. Goals and non-goals

### Goals

-   One isolated network namespace per sandbox invocation.
-   A distinct PIA WireGuard peer identity per provisioned identity.
-   Ephemeral tunnel and namespace lifecycle.
-   Reusable pool of provisioned identities, managed by the broker.
-   PIA authentication and peer registration implemented in Rust.
-   Clear privilege separation between the root broker and the
    credential-holding provisioner.
-   Commands execute as the requesting UID/GID, not as root.
-   No host default-route or unrelated host-firewall changes.
-   Deterministic cleanup and recovery after partial setup or process
    failure.
-   Native NixOS/systemd integration.

### Non-goals

-   Full process, filesystem, mount, PID, IPC, or syscall isolation.
-   A general-purpose VPN client or desktop VPN manager.
-   Hiding the fact that a process is running on the host.
-   Guaranteeing provider-side deletion of registered PIA peers unless
    PIA exposes a supported operation for it.
-   Supporting arbitrary VPN providers in the initial implementation.

A network namespace isolates networking, not the entire process
environment. If commands are considered hostile, add a separate process
sandbox such as bubblewrap, nsjail, or a VM. Do not treat this utility
alone as a complete security boundary for untrusted code.

## 3. High-level architecture

Use three independently managed processes, all implemented in Rust:

1.  **CLI --- `tunnelbroker`**
    -   Runs as the invoking user.
    -   Sends a command request to the broker.
    -   Relays stdout and stderr.
    -   Forwards signals and cancellation.
    -   Returns the command's exit status.
    -   Contains no PIA credentials and does not configure networking.
2.  **Broker --- `tunnelbroker-broker`**
    -   Runs as root.
    -   Authenticates clients using Unix-socket peer credentials
        (`SO_PEERCRED`).
    -   Owns the identity pool and lease state.
    -   Requests new identities from the provisioner when needed.
    -   Creates and configures network namespaces.
    -   Installs WireGuard, routes, DNS, and firewall policy.
    -   Launches and supervises commands as the authenticated caller.
    -   Cleans up resources and reconciles state after restart.
    -   Does not contain PIA account credentials or implement PIA
        authentication.
3.  **PIA provisioner --- Rust module/service**
    -   Runs under a dedicated unprivileged service account.
    -   Holds the PIA username/password and short-lived authentication
        token.
    -   Obtains and refreshes PIA authentication tokens.
    -   Generates WireGuard keypairs.
    -   Registers public keys with PIA and obtains peer/server
        configuration.
    -   Returns a validated WireGuard identity to the broker.
    -   Does not allocate identities to users, maintain the broker's
        pool, or manage sandbox lifecycles.
    -   Does not need `CAP_NET_ADMIN`.

The provisioner is a separate security boundary and service, but its
implementation belongs in the same Rust workspace. Keep the
provider-specific logic in a dedicated crate or module so it can be
tested independently without spreading implementation across shell
scripts.

## 4. Rust workspace organization

Start with a small workspace. Split code into crates where the boundary
is meaningful, not merely to maximize the crate count.

Suggested layout:

``` text
tunnelbroker/
├── Cargo.toml
├── flake.nix
├── flake.lock
├── crates/
│   ├── cli/
│   ├── broker/
│   ├── provisioner/
│   ├── protocol/
│   ├── identity-pool/
│   └── sandbox/
├── nix/
│   └── module.nix
├── tests/
└── README.md
```

Responsibilities:

  -----------------------------------------------------------------------
  Crate                               Responsibility
  ----------------------------------- -----------------------------------
  `cli`                               User-facing command parsing, broker
                                      connection, output and signal relay

  `broker`                            Root daemon, caller authentication,
                                      orchestration, leases, recovery

  `provisioner`                       PIA API/authentication, token
                                      refresh, WireGuard key generation
                                      and peer registration

  `protocol`                          Versioned IPC messages and shared
                                      data types

  `identity-pool`                     Identity state machine,
                                      reservations, pool policy and
                                      persistence

  `sandbox`                           Namespace, WireGuard, routes, DNS,
                                      firewall and command execution
                                      primitives
  -----------------------------------------------------------------------

If the project is still small, `protocol`, `identity-pool`, and
`sandbox` may initially be modules inside `broker`. Keep `provisioner`
logically isolated even if it is initially compiled into a single
binary. The key requirement is that PIA credentials and provider API
logic remain outside the privileged broker's trust boundary.

The workspace should build the CLI, broker, and provisioner service from
one source tree and one Cargo workspace. NixOS packaging should build
these Rust targets directly; there should be no runtime dependency on a
separately maintained provisioning script.

## 5. PIA provisioner design

### 5.1 Responsibilities

The provisioner owns all provider-specific operations:

1.  Load PIA credentials from a root-readable secret file or systemd
    credential.
2.  Obtain an authentication token from PIA.
3.  Cache the token in memory and reuse it while valid.
4.  Refresh the token when expired or rejected.
5.  Select a suitable PIA WireGuard server/region.
6.  Generate a fresh WireGuard private/public keypair.
7.  Register the public key with PIA.
8.  Parse and validate the returned peer configuration.
9.  Return a complete identity object to the broker.

Do not move provider API details into the broker. The broker should know
only the provisioner's stable request/response contract.

### 5.2 Token handling

The existing PIA manual-connection flow has used a time-limited token
(historically around 24 hours). Treat token lifetime as provider
behavior that must be verified and handled defensively, not as a
hard-coded guarantee.

-   Cache the token in provisioner memory.
-   Reuse it until its known expiry window or until PIA rejects it.
-   Coordinate concurrent refreshes so multiple identity requests do not
    trigger redundant token refreshes.
-   Apply a small safety margin before expiry if a reliable expiry is
    available.
-   If the provider does not return an explicit expiry, use a
    conservative configurable refresh policy based on verified behavior.
-   Never log the token, account password, or authentication response
    bodies that may contain secrets.
-   Do not persist the token unless there is a concrete requirement.
    In-memory caching is the preferred initial design.
-   Treat provider throttling as an unknown outcome, not a retryable
    failure: never retry through a 429 or its `Retry-After` window,
    record a cooldown, and surface the throttle as an observable event.
-   Never probe provider rate limits to discover them. Assume a
    conservative limit, reuse tokens, and single-flight refreshes.

The token is account-level authentication material. Do not assume it is
tied to a particular region unless the provider documentation or
observed API behavior establishes that.

### 5.3 WireGuard identity generation

For each `create_identity` operation:

-   Generate a fresh WireGuard keypair locally.
-   Send only the public key to PIA.
-   Receive the peer configuration associated with that public key.
-   Validate all required fields and their formats.
-   Return the private key only over the restricted local
    provisioner-to-broker channel.

The provisioner must not configure interfaces, routes, namespaces, or
firewall rules. It should not receive `CAP_NET_ADMIN`.

### 5.4 Provisioner API

Use a small versioned local protocol. A conceptual request:

``` json
{
  "version": 1,
  "operation": "create_identity",
  "request_id": "req-1234"
}
```

A successful response should contain the fields required to configure a
WireGuard peer, for example:

``` json
{
  "version": 1,
  "request_id": "req-1234",
  "identity_id": "local-identity-id",
  "created_at": "2026-12-13T00:00:00Z",
  "region": "provider-region-label",
  "wireguard": {
    "private_key": "...",
    "address": "10.x.x.x/32",
    "peer_public_key": "...",
    "endpoint": "host:port",
    "allowed_ips": ["0.0.0.0/0", "::/0"]
  }
}
```

This is illustrative, not a claim about exact PIA response field names.
Map the actual provider response into a stable internal type. Preserve
any additional fields needed by the provider's current connection
procedure, but do not pass raw provider responses through the rest of
the application.

Validate: - Key encoding and expected key length. - IP address and
prefix syntax. - Endpoint hostname/IP and port. - Allowed-IP CIDRs. -
Required fields and nonempty values. - Response/request correlation. -
Protocol version.

Do not invent provider expiration or peer-deletion metadata if PIA does
not return or document it.

### 5.5 Idempotency and ambiguous failures

A request ID correlates requests; it does not automatically make peer
registration idempotent.

A provisioner can fail after PIA registers a public key but before the
response reaches the broker. Retrying may register another peer. Design
for this ambiguity:

-   Use a unique request ID and local operation record.
-   Distinguish definite failures from unknown outcomes.
-   Avoid blind rapid retries after timeouts or throttling at the
    registration stage; a 429 is an unknown outcome, not a definite
    failure.
-   If the provider supports querying an existing registration by public
    key, use that capability.
-   Otherwise record the ambiguous operation and accept that an orphaned
    provider registration may occur.

Do not claim that deleting a local identity unregisters the peer at PIA.
Implement provider-side deletion only if a documented and supported API
exists.

## 6. Broker and identity pool

### 6.1 Identity state machine

The broker owns the identity pool. Suggested states:

``` text
PROVISIONING
    |
    v
AVAILABLE
    |
    v
RESERVED
    |
    v
ACTIVE
    |
    v
RETIRED

Any state may transition to FAILED when an unrecoverable error occurs.
```

Meanings:

-   `PROVISIONING`: broker requested a new identity and is waiting for
    the provisioner.
-   `AVAILABLE`: identity is provisioned and eligible for allocation.
-   `RESERVED`: identity is atomically assigned to a sandbox request.
-   `ACTIVE`: sandbox setup succeeded and the command is running.
-   `RETIRED`: broker will not allocate this identity again.
-   `FAILED`: identity or its associated lifecycle encountered an error
    requiring investigation or retirement.

The broker must own all state transitions. The provisioner must not make
pool or allocation decisions.

### 6.2 Pool policy

Make policy configurable:

-   Minimum number of available identities.
-   Maximum number of identities retained.
-   Maximum concurrent provisioning operations.
-   Provisioning retry count and backoff.
-   Maximum age of an unused identity before retirement.
-   Optional maximum active-use duration.
-   Whether an identity may be reused after a sandbox exits.
-   Startup refill behavior.

Do not hard-code assumed PIA rate limits. Use conservative configurable
concurrency and backoff, and make provider throttling observable.

Distinguish **maximum age while unused** from **maximum active-use
duration**. They are different policies and should not be conflated.

### 6.3 Reservation and leases

-   Reserve identities atomically so concurrent requests cannot receive
    the same identity.
-   Generate a broker-owned lease ID distinct from the provider identity
    ID.
-   Associate each lease with caller UID/GID, sandbox ID, namespace
    name, timestamps, systemd unit/cgroup, and lifecycle state.
-   Release or retire the identity based on explicit reuse policy and
    cleanup outcome.
-   Never rely on in-memory-only state if doing so would make crash
    recovery unsafe.

### 6.4 Reuse policy

Make identity reuse an explicit decision. Reusing a peer avoids repeated
provider registrations, but it means multiple sandbox invocations may
use the same provider identity at different times. A fresh identity per
invocation provides stronger separation but increases provider API
activity and may create more orphaned registrations.

A reasonable first implementation is: - Provision a bounded pool of
fresh identities. - Lease each identity to at most one active sandbox at
a time. - Do not reuse an identity after a tunnel/setup failure. - Make
successful post-use reuse configurable, rather than assuming it is safe
or required. - Apply an age limit to unused identities.

## 7. CLI-to-broker protocol

The CLI communicates with the broker over a Unix domain socket.

### Authentication

-   Broker obtains caller credentials using `SO_PEERCRED`.
-   Do not trust a UID supplied in the request.
-   Authorize based on the kernel-reported UID/GID and configured
    policy.
-   Restrict socket ownership and permissions.
-   Validate all request fields and impose reasonable size limits.

### Command request

Send structured fields, not a shell command string:

-   Protocol version.
-   Request ID.
-   Argument vector (`argv`).
-   Environment overrides.
-   Working directory.
-   TTY preference, if supported.
-   Optional resource limits or execution policy.

The broker must execute the argument vector directly. Never interpolate
it into a shell command.

### Streaming and cancellation

Support messages conceptually equivalent to:

-   `STARTED`
-   `STDOUT`
-   `STDERR`
-   `EXITED`
-   `CANCEL`
-   `ERROR`

Use explicit framing, such as length-prefixed messages. Do not use
newline-delimited JSON for arbitrary stdout/stderr because process
output is an arbitrary byte stream.

Handle: - Backpressure. - Client disconnect. - Signal forwarding. -
Cancellation. - Broker-side process termination. - Exit-status
propagation.

TTY allocation and terminal resize support can be deferred until the
basic non-interactive protocol is reliable.

## 8. Linux networking and sandbox lifecycle

Do not implement network protocols manually. Orchestrate established
Linux tools and kernel facilities first:

-   `iproute2` (`ip netns`, `ip link`, `ip addr`, `ip route`)
-   `wireguard-tools` (`wg`)
-   `nftables` (`nft`)
-   systemd transient units or D-Bus API

Keep an internal backend interface so orchestration is independent of
the concrete commands:

``` rust
create_sandbox(identity) -> Result<Sandbox>
start_command(sandbox, caller, command) -> Result<Process>
terminate_sandbox(sandbox) -> Result<()>
destroy_sandbox(sandbox) -> Result<()>
```

Use typed Rust structures for identities, namespaces, leases, commands,
and lifecycle results. Avoid passing loosely structured strings between
layers.

### 8.1 Suggested lifecycle

1.  Authenticate the caller and validate the command request.
2.  Reserve an available identity.
3.  Create a uniquely named network namespace.
4.  Configure loopback.
5.  Create/configure the WireGuard interface and move it into the
    intended namespace.
6.  Configure tunnel addresses and routes.
7.  Configure DNS inside the namespace.
8.  Install a default-deny firewall policy.
9.  Verify the expected interfaces, routes, firewall rules, and tunnel
    readiness.
10. Only after verification, launch the command as the caller UID/GID.
11. Supervise the command and stream output.
12. On exit, cancellation, or setup failure, stop all sandbox processes.
13. Remove WireGuard and namespace resources.
14. Remove temporary configuration and secret material.
15. Update lease and identity state, recording cleanup failures.

Every step must be failure-aware. If any required setup or verification
step fails, do not start the command.

### 8.2 WireGuard namespace behavior

Linux WireGuard supports creating an interface in one network namespace
and moving the interface into another. Its underlying UDP socket remains
associated with the namespace in which the interface was created, while
the interface itself can be moved into the target namespace.

This can be useful: - Create the WireGuard interface in the host
namespace. - Resolve the VPN endpoint in the host namespace. - Move the
WireGuard interface into the sandbox namespace. - Configure the
sandbox's default route through that interface.

This allows the WireGuard transport to use host connectivity while
sandbox applications see only the tunnel interface.

Be precise about interface ownership and cleanup: - Track which
namespace currently contains the WireGuard interface. - Do not assume
`wg-quick down` will correctly clean up after the interface has been
moved. - Explicitly remove the interface in the namespace where it
currently exists. - Avoid modifying host routes or the host default
route. - Consider `Table=off` if using `wg-quick`-style configuration to
avoid automatic route manipulation. - Ensure endpoint transport routing
does not create an application traffic bypass.

### 8.3 Routing, DNS, and IPv6

-   Route all sandbox application traffic through WireGuard.
-   Handle both IPv4 and IPv6. Either route both through the tunnel or
    explicitly disable IPv6 inside the namespace.
-   Do not leave an IPv6 path outside the tunnel.
-   DNS must be configured inside the namespace and must traverse the
    tunnel.
-   Do not silently fall back to the host resolver if the policy
    requires DNS privacy.
-   Consider MTU, path MTU discovery, and required ICMP/ICMPv6 behavior.
-   Confirm that no unexpected interfaces or routes are present.

### 8.4 Firewall and fail-closed behavior

Install a namespace-local default-deny firewall policy.

At minimum: - Permit loopback. - Permit the required traffic through the
WireGuard interface. - Block application traffic through any other
interface. - Block forwarding unless explicitly required. - Apply policy
to both IPv4 and IPv6. - Ensure tunnel loss does not permit traffic to
escape through another route. - Permit only the host-side WireGuard
transport required for tunnel establishment, outside the sandbox's
application network path.

Do not rely on the default route alone as a kill switch. The firewall
must enforce the no-leak policy even if routes change or the tunnel
interface disappears.

Verify the effective policy before launching the command. Test tunnel
loss and interface removal to confirm that traffic fails closed.

## 9. Command execution and systemd supervision

The broker must launch the command as the authenticated caller, not as
root.

Prefer a transient systemd service/unit for each sandbox, using
facilities such as: - `NetworkNamespacePath=` - `User=` and `Group=` -
cgroup-based process tracking - resource controls - capability
restrictions - explicit environment and working directory

An initial implementation may use `systemd-run`. A later implementation
can use the systemd D-Bus API for more reliable lifecycle management and
streaming.

Important constraints: - The command must not receive unnecessary
`CAP_NET_ADMIN`. - Do not expose the host network namespace FD. - Do not
expose writable `/run/netns` access. - Do not expose the broker or
provisioner sockets to the command. - Be deliberate about inherited file
descriptors and sockets. A process can continue using an inherited
socket even if its network namespace changes. - Ensure the command
cannot modify the namespace's network configuration unless explicitly
intended. - Track the unit/cgroup so cleanup can terminate every
descendant.

A network namespace does not isolate filesystem access, process
visibility, IPC, or syscalls. Document this clearly.

## 10. Privilege separation and secrets

### Broker

Runs as root because it manages namespaces, interfaces, routes, firewall
rules, and systemd units.

It should: - Authenticate clients through peer credentials. - Validate
every request. - Avoid shell interpolation. - Use narrowly scoped helper
operations. - Keep resource ownership explicit. - Avoid exposing
privileged FDs or control sockets to child processes.

### Provisioner

Runs as a dedicated unprivileged service account.

It should: - Read only the PIA credentials it needs. - Make outbound
HTTPS requests. - Generate WireGuard keypairs. - Return peer
configuration through a restricted local socket. - Have no
network-administration capability. - Never accept arbitrary commands
from the broker.

### WireGuard private key handling

The private key must pass from provisioner to broker because the broker
configures the tunnel. Minimize its lifetime and exposure:

-   Use a restricted Unix socket.
-   Avoid command-line arguments and environment variables for secrets.
-   Do not log private keys or full configurations.
-   Avoid persistent plaintext temporary files.
-   If a temporary file is unavoidable, use restrictive permissions, a
    private runtime directory, and deterministic cleanup.
-   Consider zeroizing sensitive buffers in Rust, while recognizing that
    memory zeroization is only a mitigation and cannot guarantee removal
    of all copies.
-   Do not include secrets in panic messages, tracing spans, error
    context, or debug formatting.

Use systemd credentials or an equivalent secret-delivery mechanism for
PIA account credentials.

## 11. Cleanup, failure handling, and recovery

Cleanup must be idempotent. It should be safe to invoke repeatedly after
partial setup.

Track enough state to identify every owned resource: - Sandbox ID. -
Namespace name. - WireGuard interface name and current namespace. -
systemd unit and cgroup. - Identity and lease IDs. - Setup and cleanup
stage. - Temporary configuration paths. - Resource ownership markers.

Cleanup order: 1. Stop the command's systemd unit/cgroup. 2. Confirm the
sandbox process tree is gone. 3. Remove the WireGuard interface from its
current namespace. 4. Remove namespace-specific firewall and routing
state. 5. Delete the network namespace. 6. Remove temporary
secrets/configuration. 7. Update lease and identity state. 8. Record any
cleanup failure for reconciliation.

Do not use broad cleanup commands that could affect unrelated host
resources. Use deterministic resource names and ownership markers.

### Broker restart behavior

Define restart semantics explicitly before calling the system
production-ready.

On startup: - Enumerate broker-owned namespaces and transient units. -
Inspect persisted leases and identity state. - Detect active sandboxes
and partially created resources. - Reconcile actual kernel/systemd state
with persisted state. - Clean up orphaned or incomplete resources. -
Refill the identity pool only after reconciliation.

Choose and document one policy for active sandboxes during broker
restart: - Terminate all active sandboxes and clean them up; or - Allow
them to survive and recover supervision from persistent state.

The first policy is simpler and safer for an initial version. The second
requires durable lifecycle state and careful handling of process
ownership and IPC reconnection.

## 12. Persistence and observability

Persist only what is necessary for safe recovery and pool management.

Potential persistent data: - Identity metadata and creation
timestamps. - Encrypted or tightly protected WireGuard private-key
material if identities are intended to survive broker restarts. - Lease
and sandbox lifecycle metadata. - Provisioning operation records,
including ambiguous outcomes. - Cleanup/reconciliation status.

Do not persist PIA account passwords or access tokens in broker state.

Use structured logs with stable IDs: - Request ID. - Sandbox ID. - Lease
ID. - Identity ID. - systemd unit name. - Lifecycle stage.

Never log credentials, tokens, private keys, or full WireGuard
configuration. Provide useful error categories without leaking secret
response bodies.

## 13. NixOS integration

Provide a single `flake.nix` at the workspace root that covers the three
use cases for this service and its associated tooling: **develop**,
**test**, and **deploy**. Commit `flake.lock` so nixpkgs and the Rust
toolchain are pinned; do not depend on ambient system packages or an
unpinned channel. The same flake provides the NixOS module.

### 13.1 Flake outputs

-   `devShells.default` — development environment (13.2).
-   `packages.default` — the deployable unit: all three Rust binaries
    built from the workspace. `packages.{cli,broker,provisioner}`, if
    present, are convenience aliases selecting one binary from the same
    closure, not separately deployable packages.
-   `checks` — everything `nix flake check` evaluates (13.3).
-   `nixosModules.default` — the module described in 13.5.
-   `nixosConfigurations.*` — at least one reference host or VM
    configuration, used for deployment and by the integration tests.

Build the workspace from the flake with a committed `cargoLock`
(`buildRustPackage`, crane, or naersk). Keep the vendor hash pinned,
build offline, and avoid network access and import-from-derivation in
the build so evaluation stays pure and builds are reproducible.

### 13.2 Develop

The dev shell provides a pinned Rust toolchain with `rustfmt`, `clippy`,
and the test tooling, plus the runtime tooling the broker orchestrates:
`iproute2`, `wireguard-tools`, `nftables`, and systemd tooling. This
lets a developer exercise `ip netns`, `wg`, and `nft` against the same
versions the module deploys, without installing them globally. The shell
itself needs no privileges; namespace experiments still require root and
belong in the VM (13.3), not on a primary network configuration.

### 13.3 Test

`nix flake check` runs the unprivileged checks: workspace build, unit
tests, `clippy` and `rustfmt` verification, Nix formatting and lint
checks on the flake and module, and module evaluation. Provisioner and
identity-pool tests use the mock provider and need no network.

Privileged sandbox integration tests — namespace creation and
destruction, WireGuard interface placement, IPv4/IPv6 routing, DNS,
firewall enforcement, tunnel loss and fail-closed behaviour, absence of
host route or firewall changes, and cleanup after every setup-stage
failure — run as `nixosTest` VM tests from the flake, never on a
developer's host network. Live PIA integration tests stay opt-in,
require real credentials, and are excluded from `nix flake check`.

Live PIA integration tests are a bounded smoke test, not a suite: one
token mint, one or two peer registrations and one handshake, run
sequentially, stopping at the first 429. They must not attempt to
discover provider rate limits, and must not exercise failure modes that
can lock the account — wrong credentials, forced expiry, repeated
throttling — against the real service; those belong to the mock
provider. The harness enforces a persisted budget (mints and
registrations per rolling window) that fails closed, records a cooldown
after any 429, and serialises live runs so a throttle never becomes a
retry storm.

### 13.4 Deploy

Deployment consumes the same flake: `nixos-rebuild switch --flake
.#<host>` installs the CLI, broker, and provisioner from the workspace
and enables `nixosModules.default`. Do not maintain a second packaging
path.

### 13.5 NixOS module

Provide a NixOS module that: - Creates the broker and provisioner
service users/groups. - Installs the CLI, broker, and provisioner
binaries from the Rust workspace. - Creates restricted runtime
directories and Unix sockets. - Supplies PIA credentials using systemd
credentials or a suitable secret mechanism. - Installs required packages
(`iproute2`, `wireguard-tools`, `nftables`, systemd tooling). -
Configures service dependencies, restart behavior, and hardening. -
Enables structured logs through journald. - Exposes configurable pool
and lifecycle policy. - Avoids NixOS containers; use native systemd
services.

The broker runs as root. The provisioner runs as a dedicated
unprivileged user. The CLI is an ordinary user executable.

Do not put PIA credentials directly in the Nix store or in
world-readable NixOS configuration.

## 14. Testing strategy

Build tests around failure modes, not only the happy path.

### Provisioner tests

-   Token acquisition and refresh.
-   Concurrent refresh coordination.
-   Provider error and throttling handling.
-   Key generation and response validation.
-   Timeout after peer registration.
-   Malformed or incomplete provider responses.
-   Secret redaction in logs and errors.

Use a mock HTTP server or a provider API abstraction for deterministic
tests. Keep live PIA integration tests opt-in.

### Identity-pool tests

-   Atomic reservation under concurrency.
-   State transition validity.
-   Pool minimum/maximum enforcement.
-   Provisioning backoff.
-   Identity age and reuse policy.
-   Broker restart reconciliation.
-   Ambiguous provisioning outcomes.

### Sandbox integration tests

-   Namespace creation and destruction.
-   Correct WireGuard interface placement.
-   IPv4 and IPv6 routing.
-   DNS behavior.
-   Firewall enforcement.
-   Tunnel loss and fail-closed behavior.
-   No host route or firewall changes.
-   Cleanup after every setup-stage failure.
-   Process-tree termination after cancellation or client disconnect.

Run privileged integration tests in a disposable VM or dedicated test
machine, not on a developer's primary network configuration.

## 15. Incremental implementation plan

Implement in stages. Keep each stage independently testable.

### Stage 1 --- Validate Linux networking

Create a small Rust prototype that: - Creates a namespace. - Configures
loopback. - Creates and moves a WireGuard interface. - Configures
addresses and routes. - Installs a default-deny firewall. - Configures
DNS. - Runs a test command. - Tears everything down.

Verify that tunnel loss cannot leak traffic and that host routing
remains unchanged.

### Stage 2 --- Implement the Rust PIA provisioner

-   Implement PIA authentication and token refresh.
-   Implement WireGuard key generation.
-   Implement peer registration and server selection.
-   Map provider responses into typed internal structures.
-   Add validation, timeouts, retry policy, and secret redaction.
-   Single-flight token refresh; treat a 429 as an unknown outcome with
    a recorded cooldown, never a blind retry.
-   Expose a restricted local API.
-   Do not build pool management into the provisioner.

Exit criterion: one bounded live check — mint, register, handshake —
run sequentially, stopping at the first 429, with the harness budget
already enforced.

### Stage 3 --- Implement the broker identity pool

-   Add the identity state machine.
-   Add atomic reservations and leases.
-   Add configurable pool sizing and provisioning concurrency.
-   Integrate the provisioner API.
-   Persist enough state to recover safely.

### Stage 4 --- Implement one-shot sandbox execution

-   Accept a command request.
-   Authenticate the caller.
-   Reserve an identity.
-   Configure the namespace and tunnel.
-   Verify fail-closed networking.
-   Launch the command as the caller.
-   Clean up on exit and failure.

### Stage 5 --- Implement the CLI protocol

-   Add framed IPC.
-   Stream stdout/stderr.
-   Forward signals and cancellation.
-   Propagate exit status.
-   Add TTY support only after the basic protocol is stable.

### Stage 6 --- Recovery and hardening

-   Implement broker restart reconciliation.
-   Test client disconnects and broker crashes.
-   Audit file descriptors, capabilities, socket permissions, and secret
    handling.
-   Test cleanup at every lifecycle stage.
-   Add resource limits and operational diagnostics.

### Stage 7 --- Flake and NixOS module

-   Add the root `flake.nix` with the dev shell, packages, checks, VM
    tests, and deployment outputs.
-   Add native systemd services and credentials.
-   Add configuration options for pool policy and runtime behavior.
-   Test install, restart, upgrade, and rollback behavior.

## 16. Initial engineering decisions

The coding agent should identify these decisions and propose defaults
before implementation:

1.  **systemd interface:** begin with `systemd-run` or use the D-Bus API
    immediately. Prefer the simplest reliable implementation, but avoid
    an architecture that makes later migration difficult.
2.  **Identity reuse:** decide whether successful identities return to
    `AVAILABLE` or are retired after one use. Keep the policy
    configurable.
3.  **Broker restart policy:** initially terminate active sandboxes on
    broker restart unless there is a compelling requirement for them to
    survive.
4.  **Persistence format:** choose a small, versioned state format and
    atomic update strategy. Protect private-key material if persisted.
5.  **Provisioner deployment:** decide whether the provisioner is a
    separate Rust binary (recommended for privilege separation) or
    initially an internal module exposed through a dedicated service
    process. Do not collapse its trust boundary into the root broker
    merely to simplify deployment.

## 17. Instructions to the implementation agent

Before writing the implementation:

1.  Read this document and produce a concise implementation plan.
2.  Identify assumptions that need verification against the current PIA
    manual WireGuard API.
3.  Inspect the current NixOS/systemd environment and available Linux
    tooling.
4.  Propose crate boundaries and typed protocol structures.
5.  Identify security-sensitive operations and their required
    privileges.
6.  Define failure handling and cleanup behavior for each lifecycle
    stage.
7.  Present unresolved decisions with recommended defaults.

Do not immediately scaffold the entire system. First validate the Linux
networking lifecycle and the PIA provisioning API independently. Then
implement the smallest end-to-end vertical slice.

Prefer direct, explicit Rust code and Linux primitives over introducing
large frameworks. Keep all project-owned implementation in the Rust
workspace. External system utilities may be invoked where they are the
most reliable interface to Linux, but do not use shell scripts as a
second implementation language for project logic.
