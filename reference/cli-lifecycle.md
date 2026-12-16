# CLI lifecycle --- from identity to exit

Scope: what `vpnwrap` does **after** the WireGuard keypair and the peer
configuration exist. The system-level design is
[`design.md`](../design.md); this document
is the operational sequence, the failure paths, and the invariants enforced at
each step.

## 1. Actors

| Actor | Implementation | Lives in | Does | Privileges |
| --- | --- | --- | --- | --- |
| **Supervisor** | shell (`bin/vpnwrap`) | host network namespace | fork, start the userspace stack, forward signals, tear down | none |
| **Child** | shell (`libexec/vpnwrap/sandbox`) | its own user, network and mount namespaces | configure the tunnel, resolver and firewall, verify, `setpriv`, `exec` the command | `CAP_NET_ADMIN`/`CAP_SYS_ADMIN` **inside its user namespace only, until the `exec`** |
| **Userspace stack** | `slirp4netns` / `pasta` | host network namespace, tap inside the child's | carry the tunnel's encapsulated packets over host sockets | `CAP_NET_ADMIN` inside the child's namespace, at a **different uid** |

The split matters: only the child can configure networking, and only inside a
namespace it owns. The supervisor cannot see the child's namespace; the stack
can create a device in it without any host privilege because that namespace
belongs to the caller's user namespace.

All three are orchestration: `ip`, `wg-quick`, `nft`, `mount`, `setpriv`,
`capsh`, `slirp4netns`/`pasta`. No code of ours is compiled for any of them —
The identity crate is the only compiled component in the project, and it is not
involved in the sandbox at all.

## 2. End-to-end sequence

```mermaid
sequenceDiagram
    autonumber
    participant S as Supervisor (shell, host netns)
    participant C as Child (shell, userns + netns + mountns)
    participant U as Userspace stack (slirp/pasta, uid 1)

    S->>S: write tb0.conf (0600) and resolv.conf
    S->>C: fork, then unshare(USER|NET|MOUNT)
    C->>C: map uids, bring up lo
    C-->>S: ready (pid)
    S->>U: spawn slirp --configure PID tap0 --ready-fd (as uid 1)
    U->>C: create tap0 with address and default route
    U-->>S: ready
    S->>C: go
    C->>C: wg-quick up tb0.conf
    C->>C: bind resolv.conf over /etc/resolv.conf
    C->>C: nft -f rules
    C->>C: verify
    alt verification fails
        C-->>S: exit non-zero
    else verification passes
        C->>C: setpriv (no capabilities), exec the command
        C-->>S: exit status
    end
    S->>U: kill
    S->>S: remove the runtime directory
```

Two steps in that diagram are load-bearing and easy to get wrong:

- **the stack comes up before `wg-quick`.** `wg-quick` pins the endpoint's route
  to the *existing* default gateway, which is the tap. Bring the tunnel up
  first and the handshake has no underlay.
- **`ready-fd` is the only synchronisation point.** The supervisor cannot
  inspect the child's namespace (it has no capability there), so it must learn
  that the tap exists from the stack itself.

## 3. Phases

### A. Prepare (supervisor, host namespace)

| Step | Operation | Enforces |
| --- | --- | --- |
| A1 | merge `PrivateKey` into the fragment → `tb0.conf`, mode `0600`, in a `0700` runtime dir | the key is never in argv or the environment |
| A2 | write `resolv.conf` with the provider's resolver | DNS goes through the tunnel |
| A3 | write the nft ruleset | §5 |

No `PR_SET_DUMPABLE` on the supervisor: it holds no capabilities, so a payload
that traced it would gain nothing it does not already have as the caller.

No `DNS=` line in `tb0.conf`: `wg-quick` writes `/etc/resolv.conf` directly and
is not namespace-aware.

### B. Namespace (child)

| Step | Operation | Enforces |
| --- | --- | --- |
| B1 | `unshare --user --map-auto --map-root-user --mount --net` | the caller is uid 0 **inside**; no capability exists outside |
| B2 | `ip link set lo up` | the namespace is usable |
| B3 | report `ready PID` to the supervisor, wait for `go` | the stack needs the pid; the tunnel needs the tap |
| B4 | *(optional)* `PR_SET_PDEATHSIG` | the sandbox dies if the supervisor is `SIGKILL`ed; a shell cannot make this call, so it is deferred — see §7 |

### C. Transport (supervisor starts, child waits)

| Step | Operation | Enforces |
| --- | --- | --- |
| C1 | `capsh --keep=1 --user=1 --caps="cap_net_admin+ep" -- slirp4netns --configure PID tap0 --ready-fd=N` (or `pasta`) | invariant 3: an egress path whose process the payload cannot trace or signal |
| C2 | wait for the readiness byte | the tap exists before `wg-quick` |

The tap lives in the child's namespace; the stack's own sockets live on the
host, which is what gives the namespace an internet path at all.

### D. Tunnel and network configuration (child)

| Step | Operation | Enforces |
| --- | --- | --- |
| D1 | `wg-quick up tb0.conf` | device, address, MTU, default route via the tunnel, endpoint route via the tap |
| D2 | `mount --bind $RUNDIR/resolv.conf /etc/resolv.conf` | the host's resolver is untouched |
| D3 | `nft -f rules` | §5 |

### E. Verify (child, before the command exists)

| Step | Check |
| --- | --- |
| E1 | interface set is exactly `lo`, `vpnwrap0`, `tap0` |
| E2 | the tunnel has its address and the peer (`wg show`) |
| E3 | the default route is the tunnel |
| E4 | the ruleset is loaded, default-deny, and carries the tap rule |
| E5 | a DNS query for a name only the provider's resolver answers succeeds (not ICMP --- the stack cannot carry it) |
| E6 | the capability drop works: run the same `setpriv` wrapper on a no-op and assert `CapEff` and `CapBnd` are zero |

E6 is the awkward one: the command's own capability sets can only be observed
by the command, so the check is made on an identical wrapper around a no-op
before the real `exec`.

### F. Hand-off

``` sh
setpriv --bounding-set=-all --inh-caps=-all --ambient-caps=-all \
        --no-new-privs -- "$@"
```

No uid change: inside the namespace the caller's uid **is** 0, which is what
preserves access to their files. Capabilities are dropped; uid stays.

Verified on a NixOS host (util-linux 2.42.4): after this invocation the exec'd
process reports `uid=0` with `CapInh`, `CapPrm`, `CapEff`, `CapBnd` and
`CapAmb` all zero.

**Why the bounding set is the load-bearing flag.** Capabilities survive `exec`,
and a uid-0 process normally *regains* them, because the kernel treats the
file's inheritable and permitted sets as all-ones when the real or effective
uid is 0. After `exec`:

``` text
P'(permitted) = P(inheritable) | P(bounding) | P'(ambient)
```

Clearing inheritable, bounding and ambient makes all three terms zero, so the
payload has no capabilities even though it is uid 0. `--no-new-privs` is the
second lock: it makes the kernel ignore setuid and file-capability elevation,
so a setuid binary inside the sandbox gains nothing either.

The drop needs `CAP_SETPCAP`, which the child has as uid 0 *in its own user
namespace* — the same command as an ordinary host user fails with `Operation
not permitted`. That is another way of saying the whole capability hand-off
lives inside the sandbox.

**What the child can do with its capabilities, and what it cannot.** With
`CAP_NET_ADMIN` in its own user namespace it cannot reach host interfaces: they
do not exist in its netns, and creating a veth to the host needs a capability
in the *initial* user namespace, which it never has. What it can do is
misconfigure its own namespace — add a route to the tap, or remove the ruleset.
That is the leak the drop closes, and the reason the builder must be our code
and verification must pass before the `exec`.

### G. Supervise and tear down (supervisor)

| Step | Operation |
| --- | --- |
| G1 | forward SIGINT/SIGTERM to the child's process group; on exit, kill the group and the stack |
| G2 | on exit: kill the userspace stack, remove the runtime directory |
| G3 | the namespace, device and tap die with the last process in them |
| G4 | exit with the child's status: its code, or `128 + signal` |

## 4. Failure paths

```mermaid
flowchart TD
    A["identity ready"] --> B["prepare: tb0.conf, resolv.conf, rules"]
    B --> C["unshare: userns + netns + mountns"]
    C -->|"fail"| T1["teardown: nothing to undo"]
    C --> D["start stack, wait for tap"]
    D -->|"fail"| T2["teardown: kill stack, remove rundir"]
    D --> E["wg-quick up"]
    E -->|"fail"| T3["teardown: kill stack, remove rundir; namespace dies"]
    E --> F["bind resolv.conf, nft -f"]
    F -->|"fail"| T3
    F --> G{"verify"}
    G -->|"fail"| T3
    G -->|"pass"| H["setpriv, exec the command"]
    H --> I["exit status"]
    I --> J["kill stack, remove rundir"]
    T1 --> X["fail closed: the command never started"]
    T2 --> X
    T3 --> X
```

Every arrow that leaves the happy path ends in the same place: the command is
never started, the stack is killed, the runtime directory is removed, and the
namespace disappears with its last process. There is no state on the host to
reconcile --- the only thing that ever exists outside the namespace is the
stack process and the runtime directory, both owned by the supervisor.

## 5. The ruleset

Default-deny output; the command may use the tunnel and loopback, nothing else.
The stack's traffic must pass while the command's must not.

``` nft
table inet vpnwrap {
  chain output {
    type filter hook output priority filter; policy drop;
    oifname "lo" accept
    oifname "vpnwrap0" accept
    # kernel-encapsulated WireGuard packets have no socket; the command's do.
    oifname "tap0" meta skuid != <caller-kuid> accept
  }
  chain input {
    type filter hook input priority filter; policy drop;
    iifname "lo" accept
    iifname "vpnwrap0" accept
  }
  chain forward {
    type filter hook forward priority filter; policy drop;
  }
}
```

The tap rule is not decoration. `wg-quick` replaces the *default* route, but the
tap's **connected** route (`10.0.2.0/24`) survives, so without it the command
could reach `10.0.2.2` --- the stack's gateway --- and bypass the tunnel
entirely.

Two details to settle when this is implemented:

- the literal is the caller's **outer** uid (read `/proc/self/uid_map`), because
  `meta skuid` compares kernel uids, not namespace uids;
- whether a packet with no socket evaluates `meta skuid` as `0` or as
  "no match" decides the shape of the rule, and it must be tested rather than
  assumed. A caller whose kuid is 0 is a separate edge case: `!= 0` would then
  also exclude the kernel's packets.

## 6. Why this is all shell

The child holds capabilities only between `unshare` and the `exec`, and both
ends of that window are tool calls:

| What | Tool |
| --- | --- |
| namespace, uids, mounts | `unshare --user --map-auto --map-root-user --mount --net` |
| tunnel | `wg-quick up tb0.conf` |
| resolver | `mount --bind` |
| firewall | `nft -f` |
| capability drop | `setpriv --bounding-set=-all --inh-caps=-all --ambient-caps=-all --no-new-privs` |
| uid-separated stack | `capsh --keep=1 --user=1 --caps="cap_net_admin+ep"` |
| supervision | `$!`, `wait`, `trap`, `kill` |

The one thing a shell cannot express is `PR_SET_DUMPABLE` / `PR_SET_PDEATHSIG`,
and neither is required: the supervisor holds no capabilities to protect, and
`PDEATHSIG` only closes the orphan-on-`SIGKILL` gap (§7).

So the compiled surface of the whole project is the identity crate — the
provisioner and its client — which is not involved in the sandbox at all.

## 7. Open items

- **Stack choice**: `slirp4netns` or `pasta`. Both unprivileged; `pasta` is
  faster, `slirp4netns` is more widely deployed.
- **Probe target**: which name the provider's resolver is guaranteed to answer,
  per provider.
- **Root caller**: a caller whose outer uid is 0 breaks the `meta skuid !=`
  discriminator; either refuse root or pick another attribute.
- **Stack supervision**: the stack is a child of the supervisor; if it dies, the
  tap loses its userspace stack and the tunnel's transport fails --- which fails
  closed, but the command should be terminated rather than left running without
  a network path.
- **Orphans on `SIGKILL`**: without `PR_SET_PDEATHSIG` a `SIGKILL`ed supervisor
  leaves the payload and the stack running *inside* the tunnel --- a resource
  leak, not a traffic leak. Options: a ~15-line `prctl` shim, or a stale
  process-group reaper that kills leftovers recorded in the runtime directory
  at the next invocation.
