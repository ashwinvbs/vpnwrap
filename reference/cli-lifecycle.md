# CLI lifecycle --- from identity to exit

Scope: what `vpnwrap` does **after** the WireGuard keypair and the peer
configuration exist. The system-level design is
[`design.md`](../design.md); this document
is the operational sequence, the failure paths, and the invariants enforced at
each step.

## 1. Actors

| Actor | Implementation | Lives in | Does | Privileges |
| --- | --- | --- | --- | --- |
| **CLI** | shell (`vpnwrap/bin/vpnwrap`) | host | parse argv, run `vpn-identity-client`, run `vpnwrap-sandbox` with the configuration on fd 3, wait | none |
| **Sandbox command** | shell (`sandbox/bin/vpnwrap-sandbox`) | host user and network namespace | read the configuration on fd 3, stage the files, fork the holder, forward signals, tear down | none |
| **Holder** | shell (`sandbox/libexec/vpnwrap/namespace`) | caller's user namespace (uid 0), host network namespace | fork the child, start the stack, supervise, report the status | `CAP_NET_ADMIN`/`CAP_SYS_ADMIN` **inside the user namespace only** |
| **Child** | shell (`sandbox/libexec/vpnwrap/sandbox`) | caller's user namespace (uid 0), its own network and mount namespaces | configure the tunnel, resolver and firewall, verify, `setpriv`, `exec` the command | `CAP_NET_ADMIN`/`CAP_SYS_ADMIN` **inside the user namespace only, until the `exec`** |
| **Userspace stack** | `slirp4netns` | caller's user namespace (uid 1), host network namespace; tap inside the child's | carry the tunnel's encapsulated packets over host sockets | `CAP_NET_ADMIN`+`CAP_SYS_ADMIN` inside the user namespace, at a **different uid** |

The **CLI** runs `vpn-identity-client` and `vpnwrap-sandbox`, and the only
thing between them is a wg-quick configuration on fd 3. The client knows the
provider, the keypair and the socket; `vpnwrap-sandbox` knows the configuration
and the command. Neither can see the other's state, which is what lets the
sandbox be tested with a configuration as its only input.

The split matters. Only the child can configure its network namespace, and only
inside a namespace the caller's user namespace owns. The sandbox command
cannot see the child's namespace. And the stack needs two things at once:
membership of the caller's user namespace, to enter the child's network
namespace; and the host's network namespace, because that is where its sockets
have to live. That is why
the holder exists: it is in the user namespace, so it can start the stack
there, and it is in the host's network namespace, so the stack it starts stays
there too.

All of them are orchestration: `ip`, `wg-quick`, `nft`, `mount`, `setpriv`,
`slirp4netns`. No code of ours is compiled for any of them — the identity crate
is the only compiled component in the project, and it is not involved in the
sandbox at all.

## 2. End-to-end sequence

```mermaid
sequenceDiagram
    autonumber
    participant S as CLI (shell, host)
    participant D as vpnwrap-sandbox (shell, host)
    participant H as Holder (shell, userns, host netns)
    participant C as Child (shell, userns, own netns)
    participant U as Stack (slirp4netns, uid 1, host netns)

    S->>S: vpn-identity-client: keypair, choose, merge
    S->>D: vpnwrap-sandbox -- cmd, configuration on fd 3
    D->>D: stage vpnwrap0.conf (0600), resolv.conf, nsswitch.conf
    D->>H: unshare --user --map-auto --map-root-user
    H->>C: unshare --net --mount, then the child script
    C->>C: bring up lo, report ready
    H->>H: open /proc/CHILD/ns/net (ptrace access, uid 0)
    H->>U: setpriv --reuid=1 --ambient-caps=net_admin,sys_admin
    U->>C: slirp forks, enters the netns, creates tap0, configures it
    U-->>H: ready (--ready-fd)
    H->>C: go
    C->>C: pin the endpoint to the tap, wg-quick up (Table=off)
    C->>C: wg set fwmark, default route via vpnwrap0
    C->>C: bind resolv.conf + nsswitch.conf, close nscd's socket
    C->>C: nft -f rules
    C->>C: verify
    alt verification fails
        C-->>H: exit non-zero
        H-->>D: exit non-zero (the command never started)
        D-->>S: exit non-zero
    else verification passes
        C->>C: setpriv (no capabilities), exec the command
        C-->>H: exit status
        H-->>D: exit status
        D-->>S: exit status
    end
    D->>D: remove the runtime directory
```

Two steps in that diagram are load-bearing and easy to get wrong:

- **the stack comes up before `wg-quick`.** The endpoint is pinned to the
  stack's gateway before the default route moves to the tunnel; bring the
  tunnel up first and the handshake has no underlay.
- **`ready-fd` is the only synchronisation point.** The holder cannot inspect
  the child's network namespace for the stack's benefit — uid 1 cannot open
  `/proc/<pid>/ns/net` — so the holder opens that descriptor itself, while it
  still shares the child's uid, and hands it over. The tap exists when the
  stack says so, not when the holder guesses.

## 3. Phases

### 0. Identity (`vpn-identity-client`, before any namespace)

| Step | Operation | Enforces |
| --- | --- | --- |
| 0.0 | `vpnwrap-sandbox --check`: the host prerequisites | the host can build a sandbox, before an identity is spent |
| 0.1 | 32 bytes from `getrandom(2)`, clamped; the X25519 public key from that scalar | the private key is never in argv, the environment, a log line or an error |
| 0.2 | list `<socket dir>/*.sock`, shuffle, ask each in turn | the caller picks the provider, at random, with no weights |
| 0.3 | 10 or 13 → next provider; 11 → stop; 12 or anything else → stop | an unknown outcome is terminal: the key may already be registered |
| 0.4 | merge `PrivateKey` into the fragment and print it; the CLI hands it to `vpnwrap-sandbox` on fd 3 | the only thing the caller adds is its key; routing is the sandbox's, and the key never lands in a file the CLI owns |

### A. Prepare (`vpnwrap-sandbox`, host namespace)

| Step | Operation | Enforces |
| --- | --- | --- |
| A1 | write the configuration to `vpnwrap0.conf`, mode `0600`, in a `0700` runtime dir under `$XDG_RUNTIME_DIR` (a tmpfs) or `$TMPDIR` | the key is never in argv or the environment, and on a normal host never on a disk |
| A2 | validate it in one place: private key, address, peer public key, endpoint (IPv4 literal), allowed IPs, resolver | an unusable configuration fails before a namespace, the stack or a handshake wait |
| A3 | write `resolv.conf` with the provider's resolver | DNS goes through the tunnel |
| A4 | write `nsswitch.conf` with `hosts: files dns` | the host's `mymachines`/`myhostname` cannot answer, and cannot end the lookup |
| A5 | re-check the host prerequisites: a subordinate id range, and `newuidmap`/`newgidmap` on `PATH` | a clear failure instead of a `unshare` error; the CLI already ran `vpnwrap-sandbox --check` before spending an identity |

No `PR_SET_DUMPABLE` on the CLI: it holds no capability, so a payload that
traced it would gain nothing it does not already have as the caller.

`DNS=` is read for `resolv.conf`, then stripped from `vpnwrap0.conf` before
`wg-quick` runs: `wg-quick`'s own handling writes the host's `/etc/resolv.conf`
and is not namespace-aware.

### B. Namespace (holder, then child)

| Step | Operation | Enforces |
| --- | --- | --- |
| B1 | `unshare --user --map-auto --map-root-user` (holder) | the caller is uid 0 **inside**; the subordinate range becomes uid 1.. |
| B2 | `unshare --net --mount` (child) | a network namespace owned by the user namespace, and a mount namespace to bind into |
| B3 | `ip link set lo up`; `sysctl net.ipv6.conf.all.disable_ipv6=1` | the namespace is usable, and stays IPv4 |
| B4 | report `ready`, wait for `go` | the child does not configure a tunnel before the tap exists |
| B5 | `setpriv --pdeathsig=KILL` around the child | the sandbox dies if the CLI is `SIGKILL`ed, which a shell cannot arrange for itself |

### C. Transport (holder starts, child waits)

| Step | Operation | Enforces |
| --- | --- | --- |
| C1 | `exec 9</proc/CHILD/ns/net` | the descriptor is opened while holder and child share a uid; uid 1 could not open it |
| C2 | `setpriv --reuid=1 --regid=1 --clear-groups --inh-caps=+net_admin,+sys_admin --ambient-caps=+net_admin,+sys_admin -- slirp4netns --netns-type=path ... /proc/self/fd/9 tap0` | invariant 3: an egress path whose process the payload cannot trace or signal |
| C3 | wait for the readiness byte | the tap exists before the tunnel is configured |

`setpriv`, not `capsh`: a capability survives `exec` for a non-root process
only in the ambient set, and `capsh`'s `--uid` drops the permitted set before
`--addamb` can raise it. `slirp4netns` forks, enters the child's namespace,
creates and configures `tap0`, and passes the descriptor back to the parent —
which is why its data path stays on the host's network path.

### D. Tunnel and network configuration (child)

| Step | Operation | Enforces |
| --- | --- | --- |
| D1 | `ip route add <endpoint>/32 via <stack gateway> dev tap0` | the encapsulated packets have an underlay before the default route moves |
| D2 | force `Table = off` into the fragment, then `wg-quick up` | `wg-quick`'s own policy routing and fwmark would take the encapsulated packets out of the mark the firewall trusts |
| D3 | `wg set vpnwrap0 fwmark 0x7670` | invariant 2: the only mark the tap accepts |
| D4 | `ip route replace default dev vpnwrap0` | the tunnel is the default route, and the only one |
| D5 | `mount --bind resolv.conf` and `nsswitch.conf` | the host's resolver is untouched |
| D6 | bind an empty file over `/run/nscd/socket` | glibc asks nscd before the NSS modules, and the host answers: a DNS leak the namespace cannot see |
| D7 | `nft -f rules` | §5 |

### E. Verify (child, before the command exists)

| Step | Check |
| --- | --- |
| E1 | interface set is exactly `lo`, `vpnwrap0`, `tap0` |
| E2 | the tunnel has its address and the peer the provider named (`wg show`) |
| E3 | one default route, and it is the tunnel |
| E4 | the ruleset is loaded, default-deny, and carries the tap rule |
| E5 | the tunnel completes a handshake, and a DNS query for the fixed probe name (`google.com`) answers — `getent -s dns`, so `/etc/hosts` and nscd cannot satisfy it, and not ICMP, which the stack cannot carry |
| E6 | the capability drop works: run the same `setpriv` wrapper on a no-op and assert `CapEff` and `CapBnd` are zero |

E5 waits for the handshake rather than assuming it: the first handshake can be
lost while the provider's side is still coming up, and WireGuard retries it
after `REKEY_TIMEOUT` (5 s). E6 is the awkward one: the command's own
capability sets can only be observed by the command, so the check is made on an
identical wrapper around a no-op before the real `exec`.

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

### G. Supervise and tear down (holder, then `vpnwrap-sandbox`)

| Step | Operation |
| --- | --- |
| G1 | the holder waits for the child *or* the stack; if the stack dies first it stops the command, because the namespace has lost its only network path |
| G2 | `vpnwrap-sandbox` forwards `SIGINT`/`SIGTERM` to the holder, which forwards to the child and the stack |
| G3 | on exit: the holder reaps both, `vpnwrap-sandbox` removes the runtime directory |
| G4 | the namespace, device and tap die with the last process in them |
| G5 | exit with the child's status: its code, or `128 + signal` |

## 4. Failure paths

```mermaid
flowchart TD
    A["CLI: identity ready, configuration on fd 3"] --> B["vpnwrap-sandbox: prepare vpnwrap0.conf, resolv.conf, nsswitch.conf"]
    B --> C["unshare: userns (holder), netns + mountns (child)"]
    C -->|"fail"| T1["teardown: nothing to undo"]
    C --> D["start stack, wait for the tap"]
    D -->|"fail"| T2["teardown: kill the stack, the child; remove the rundir"]
    D --> E["pin the endpoint, wg-quick up, mark, default route"]
    E -->|"fail"| T3["teardown: kill the stack, the child; remove the rundir"]
    E --> F["bind resolv.conf + nsswitch.conf, close nscd, nft -f"]
    F -->|"fail"| T3
    F --> G{"verify"}
    G -->|"fail"| T3
    G -->|"pass"| H["setpriv, exec the command"]
    H --> I["exit status"]
    I --> J["kill the stack, remove the rundir"]
    T1 --> X["fail closed: the command never started"]
    T2 --> X
    T3 --> X
```

Every arrow that leaves the happy path ends in the same place: the command is
never started, the stack is killed, the runtime directory is removed, and the
namespace disappears with its last process. There is no state on the host to
reconcile --- the only thing that ever exists outside the namespace is the
stack process and the runtime directory, both owned by the CLI.

## 5. The ruleset

Default-deny output; the command may use the tunnel and loopback, nothing else.
The stack's encapsulated packets must pass while everything the command sends
to the tap must not.

``` nft
table inet vpnwrap {
  chain output {
    type filter hook output priority filter; policy drop;
    oifname "lo" accept
    oifname "vpnwrap0" accept
    # Only the tunnel's own packets: the WireGuard socket carries this mark,
    # and SO_MARK needs CAP_NET_ADMIN, which the command does not have.
    oifname "tap0" meta mark 0x7670 accept
  }
  chain input {
    type filter hook input priority filter; policy drop;
    iifname "lo" accept
    iifname "vpnwrap0" accept
    iifname "tap0" accept
  }
  chain forward {
    type filter hook forward priority filter; policy drop;
  }
}
```

The tap rule is not decoration. The stack gives the namespace a **connected**
route to `10.0.2.0/24`, so without it the command could reach `10.0.2.2` (the
stack's gateway, which is the host's loopback) and `10.0.2.3` (its DNS proxy) —
an egress path around the tunnel and a resolver leak. Both are also closed by
`--disable-host-loopback` and `--disable-dns`; the rule is the enforcement, the
flags are the second lock.

Input is accepted from all three interfaces, and that is not a hole: the
decapsulated replies arrive on `vpnwrap0`, the encapsulated ones on `tap0`, and
nothing can be *sent* through the input hook.

**The mark, not the uid.** An earlier draft said `meta skuid != <caller>`,
reasoning that the kernel's encapsulated packets have no socket. They do have
one, and the kernel creates it in the context of whoever configures the device,
so its packets carry the configuring process's uid — measured on this host: the
uid rule dropped every handshake and the tunnel never came up. The mark is the
attribute that actually distinguishes the tunnel's packets, and it also works
for a root caller, which a uid rule would not.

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
| uid-separated stack | `setpriv --reuid=1 --regid=1 --clear-groups --inh-caps=+net_admin,+sys_admin --ambient-caps=+net_admin,+sys_admin` |
| supervision | `$!`, `wait`, `trap`, `kill` |

The one thing a shell cannot express is `PR_SET_DUMPABLE` / `PR_SET_PDEATHSIG`,
and neither is required: the CLI and `vpnwrap-sandbox` hold no capabilities to protect, and
`PDEATHSIG` only closes the orphan-on-`SIGKILL` gap (§7).

So the compiled surface of the whole project is the identity crate — the
provisioner and its client — which is not involved in the sandbox at all.

## 7. Open items

-   **Stack supervision**: the holder stops the command if the stack dies,
    which is the fail-closed direction. It does not restart it.
-   **Orphans on `SIGKILL`**: closed by `setpriv --pdeathsig=KILL` on the
    sandbox command, the holder, the child and the stack. The residue is the
    runtime directory, which a killed `vpnwrap-sandbox` cannot remove; it is
    named after its pid and swept by the next invocation, unless that pid has
    been reused first, in which case it waits for the run after that.
-   **`pasta`** as an alternative stack: it is a different way to satisfy the
    same split, and nothing in the design depends on `slirp4netns` beyond the
    netns-descriptor handoff.
