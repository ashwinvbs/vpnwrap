# sandbox --- design

The sandbox side: take a wg-quick configuration and a command, and run the
command in a network namespace whose only external path is the tunnel. It knows
nothing about providers, keys it did not receive, or the socket; the
configuration is its only input.

The product description, goals, and install/use instructions are in
[`../README.md`](../README.md). The identity side is the other component:
[`../vpn-provisioner/design.md`](../vpn-provisioner/design.md).

## 1. Goals and constraints

-   One network namespace per invocation, owned by the caller's unprivileged
    user namespace.
-   The command runs as the invoking user, with no capabilities.
-   No host route, host firewall, or host interface changes: the host is never
    touched.
-   Fail closed: never start the command unless the namespace, tunnel, routes,
    resolver and firewall are configured and verified.
-   Deterministic teardown: everything dies with the process tree; the runtime
    directory is removed or swept.
-   The sandbox is a package, not a module; it can be installed and tested with
    a configuration as its only input.

Non-goals: process, filesystem, mount, PID, IPC or syscall isolation. The
sandbox is a network namespace; it is not a boundary for hostile code. If
commands are hostile, add a separate sandbox such as bubblewrap, nsjail or a VM.
It is also not a general-purpose VPN client, and it does not confine a user who
chooses not to use it.

## 2. Architecture

The sandbox is four processes, none privileged outside the caller's own user
namespace:

| Actor | Implementation | Lives in | Does | Privileges |
| --- | --- | --- | --- | --- |
| **Sandbox command** | shell (`bin/vpnwrap-sandbox`) | host user and network namespace | read the configuration on fd 3, stage the files, fork the holder, forward signals, tear down | none |
| **Holder** | shell (`libexec/vpnwrap/namespace`) | caller's user namespace (uid 0), host network namespace | fork the child, start the stack, supervise, report the status | `CAP_NET_ADMIN`/`CAP_SYS_ADMIN` **inside the user namespace only** |
| **Child** | shell (`libexec/vpnwrap/sandbox`) | caller's user namespace (uid 0), its own network and mount namespaces | configure the tunnel, resolver and firewall, verify, `setpriv`, `exec` the command | `CAP_NET_ADMIN`/`CAP_SYS_ADMIN` **inside the user namespace only, until the `exec`** |
| **Userspace stack** | `slirp4netns` | caller's user namespace (uid 1), host network namespace; tap inside the child's | carry the tunnel's encapsulated packets over host sockets | `CAP_NET_ADMIN`+`CAP_SYS_ADMIN` inside the user namespace, at a **different uid** |

``` text
vpnwrap-sandbox (supervisor)
  └─ user namespace (uid 0 inside) + network namespace
     ├─ holder     uid 0 in the userns, host netns
     ├─ child      uid 0 in the userns, its own netns and mount ns
     │             └─ vpnwrap0 (WireGuard), nft, the command
     └─ stack      uid 1 in the userns, host netns: slirp4netns
                   └─ tap0 (created inside the child's netns)
```

The **holder** exists because of two facts that pull in opposite directions:
the stack needs `CAP_SYS_ADMIN` in the child's user namespace to enter its
network namespace, so it must be a member of that user namespace; and its own
sockets must stay on the host's network path, so it must stay in the host
network namespace. A process inside the child's network namespace cannot be
both. So the holder creates the user namespace, forks the child into its own
network namespace, and starts the stack at uid 1 in the user namespace but in
the host network namespace.

### The boundary

The caller is `vpnwrap` (or a person). It hands the sandbox exactly two things:
a wg-quick configuration on **fd 3** and a command. The sandbox never reads a
path for the configuration, and it never talks to a provisioner. The identity
side — keypair, provider, socket — is in
[`../vpn-provisioner/design.md`](../vpn-provisioner/design.md).

The command is the supervisor. It stages the configuration, creates the
handshake channels, forks the holder, forwards signals, waits, and removes the
runtime directory. The holder and the child are below it.

### Why this is shell

The child holds capabilities only between `unshare` and the `exec`, and both
ends of that window are tool calls:

| What | Tool |
| --- | --- |
| namespace, uids, mounts | `unshare --user --map-auto --map-root-user --mount --net` |
| tunnel | `wg-quick up vpnwrap0.conf` |
| resolver | `mount --bind` |
| firewall | `nft -f` |
| capability drop | `setpriv --bounding-set=-all --inh-caps=-all --ambient-caps=-all --no-new-privs` |
| uid-separated stack | `setpriv --reuid=1 --regid=1 --clear-groups --inh-caps=+net_admin,+sys_admin --ambient-caps=+net_admin,+sys_admin` |
| supervision | `$!`, `wait`, `trap`, `kill` |

The one thing a shell cannot express is `PR_SET_PDEATHSIG`, and
`setpriv --pdeathsig=KILL` supplies it. No code of ours is compiled for the
sandbox; the identity crate is the only compiled component in the project and
is not involved here.

## 3. The configuration

The input is a valid wg-quick file. It carries:

-   `PrivateKey`, `Address` and the `[Peer]` fields;
-   the resolver as the standard `DNS=` key;
-   no provider-specific metadata: the readiness probe is fixed.

Before anything is created, the command validates the file in one place:
private key, address, peer public key, endpoint (an IPv4 literal), allowed IPs,
and resolver. An unusable configuration fails before a namespace, the stack or a
handshake wait.

### The rewrite

Routing and the resolver are the sandbox's business, not the fragment's.
`wg-quick`'s default (`Table = auto`) installs policy routing and an fwmark of
its own, which would take the encapsulated packets out of the mark the firewall
trusts; its `DNS=` writes the host's resolver through `resolvconf`, which is not
namespace-aware. So the child rewrites the fragment in place:

-   `Table = off` is forced into `[Interface]`;
-   `Table=` and `DNS=` are dropped from `[Interface]`;
-   every other line, including comments, is preserved.

The rewrite is `libexec/vpnwrap/rewrite.sh` and has a unit check
(`tests/rewrite.sh`).

### The resolver and the probe

The command reads `DNS=` and writes its own `resolv.conf`: the provider's
nameserver(s) and fixed options, no search domain and no host options. The child
binds it over `/etc/resolv.conf` and binds an `nsswitch.conf` with
`hosts: files dns`, then closes nscd's socket (§7).

The readiness probe is a fixed public name, `google.com`, not provider data.
E5 only needs a name the provider's resolver answers; a stable public name
removes a per-provider contract. The constant is `VPNWRAP_PROBE` in the child
(`libexec/vpnwrap/sandbox`), next to the mark and the ruleset that use it.

## 4. Process lifecycle

### End to end

One invocation, from the caller's identity to the command's exit status. The
identity step is the other component's; everything from `vpnwrap-sandbox` down
is this one (`../vpn-provisioner/design.md` §4.2).

```mermaid
sequenceDiagram
    autonumber
    participant S as Caller (vpnwrap or a person, shell, host)
    participant D as vpnwrap-sandbox (shell, host)
    participant H as Holder (shell, userns, host netns)
    participant C as Child (shell, userns, own netns)
    participant U as Stack (slirp4netns, uid 1, host netns)

    S->>S: vpn-identity-client: keypair, choose, merge
    S->>D: vpnwrap-sandbox -- cmd, configuration on fd 3
    D->>D: re-check the host prerequisites (subuid range, newuidmap/newgidmap)
    D->>D: stage vpnwrap0.conf (0600), validate it in one place, write resolv.conf and nsswitch.conf
    D->>H: unshare --user --map-auto --map-root-user
    H->>C: unshare --net --mount, then the child script
    C->>C: bring up lo, disable IPv6, report ready on fd 5
    H->>H: open /proc/CHILD/ns/net (uid 0, before the stack exists)
    H->>U: setpriv --reuid=1 --ambient-caps=net_admin,sys_admin
    U->>C: slirp forks, enters the netns, creates and configures tap0
    U-->>H: ready on fd 7
    H->>C: go on fd 6
    C->>C: pin the endpoint to the tap, wg-quick up (Table=off)
    C->>C: wg set fwmark, default route via vpnwrap0
    C->>C: bind resolv.conf + nsswitch.conf, close nscd's socket
    C->>C: nft -f rules
    C->>C: verify (E1-E6)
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

-   **The stack comes up before `wg-quick`.** The endpoint is pinned to the
    stack's gateway (D1) before the default route moves to the tunnel (D4);
    bring the tunnel up first and the handshake has no underlay.
-   **The stack starts from a descriptor, not from the child's namespace
    path.** uid 1 cannot open `/proc/<child>/ns/net`, so the holder opens that
    descriptor itself while it still shares the child's uid (C1) and passes it
    to the stack. The tap exists when the stack reports ready on fd 7, not when
    the holder guesses.

### A. Prepare (sandbox command, host namespace)

| Step | Operation | Enforces |
| --- | --- | --- |
| A1 | re-check the host prerequisites: a subordinate id range, and `newuidmap`/`newgidmap` on `PATH` | a clear failure instead of a `unshare` error, and before a runtime directory exists; the caller already ran `vpnwrap-sandbox --check` before spending an identity |
| A2 | write the configuration to `vpnwrap0.conf`, mode `0600`, in a `0700` runtime dir under `$XDG_RUNTIME_DIR` (a tmpfs) or `$TMPDIR` | the key is never in argv or the environment, and on a normal host never on a disk |
| A3 | validate it in one place: private key, address, peer public key, endpoint (IPv4 literal), allowed IPs, resolver | an unusable configuration fails before a namespace, the stack or a handshake wait |
| A4 | write `resolv.conf` with the provider's resolver | DNS goes through the tunnel |
| A5 | write `nsswitch.conf` with `hosts: files dns` | the host's `mymachines`/`myhostname` cannot answer, and cannot end the lookup |

The command and the holder hold no capabilities, so neither needs
`PR_SET_DUMPABLE=0`: a payload that traced them would gain nothing it does not
already have as the caller.

### B. Namespace (holder, then child)

| Step | Operation | Enforces |
| --- | --- | --- |
| B1 | `unshare --user --map-auto --map-root-user` (holder) | the caller is uid 0 **inside**; the subordinate range becomes uid 1.. |
| B2 | `unshare --net --mount` (child) | a network namespace owned by the user namespace, and a mount namespace to bind into |
| B3 | `ip link set lo up`; `sysctl net.ipv6.conf.all.disable_ipv6=1` | the namespace is usable, and stays IPv4 |
| B4 | report `ready`, wait for `go` | the child does not configure a tunnel before the tap exists |
| B5 | `setpriv --pdeathsig=KILL` around the child | the sandbox dies if the command is `SIGKILL`ed, which a shell cannot arrange for itself |

The handshake channels are FIFOs opened read-write by the command and inherited
by the holder and the child: fd 5 is the child's readiness, fd 6 its go signal,
fd 7 the stack's readiness. The read-write open means neither end blocks on
open, so a silent child would look like a hang; the child's `EXIT` trap writes
`failed` to fd 5 until readiness is reported, and is cleared after it.

### C. Transport (holder starts, child waits)

| Step | Operation | Enforces |
| --- | --- | --- |
| C1 | `exec 9</proc/CHILD/ns/net` | the descriptor is opened while holder and child share a uid; uid 1 could not open it |
| C2 | `setpriv --reuid=1 --regid=1 --clear-groups --inh-caps=+net_admin,+sys_admin --ambient-caps=+net_admin,+sys_admin -- slirp4netns --netns-type=path ... /proc/self/fd/9 tap0` | invariant 3: an egress path whose process the payload cannot trace or signal |
| C3 | wait for the readiness byte | the tap exists before the tunnel is configured |

`setpriv`, not `capsh`: a capability survives `exec` for a non-root process only
in the ambient set, and `capsh`'s `--uid` drops the permitted set before
`--addamb` can raise it. `slirp4netns` forks, enters the child's namespace,
creates and configures `tap0`, and passes the descriptor back to the parent,
which is why its data path stays on the host's network path.

### D. Tunnel, resolver, firewall (child)

| Step | Operation | Enforces |
| --- | --- | --- |
| D1 | `ip route add <endpoint>/32 via <stack gateway> dev tap0` | the encapsulated packets have an underlay before the default route moves |
| D2 | force `Table = off` into the fragment, then `wg-quick up` | `wg-quick`'s own policy routing and fwmark would take the encapsulated packets out of the mark the firewall trusts |
| D3 | `wg set vpnwrap0 fwmark 0x7670` | invariant 2: the only mark the tap accepts |
| D4 | `ip route replace default dev vpnwrap0` | the tunnel is the default route, and the only one |
| D5 | `mount --bind resolv.conf` and `nsswitch.conf` | the host's resolver is untouched |
| D6 | bind an empty file over `/run/nscd/socket` | glibc asks nscd before the NSS modules, and the host answers: a DNS leak the namespace cannot see |
| D7 | `nft -f rules` | the ruleset below |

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

### E. Verify (child, before the command exists)

The six checks are in §6. A failure tears the namespace down and the command
never starts.

### F. Hand-off

``` sh
setpriv --bounding-set=-all --inh-caps=-all --ambient-caps=-all \
        --no-new-privs -- "$@"
```

No uid change: inside the namespace the caller's uid **is** 0, which is what
preserves access to their files. Capabilities are dropped; uid stays.

Verified on a NixOS host (util-linux 2.42.4): after this invocation the exec'd
process reports `uid=0` with `CapInh`, `CapPrm`, `CapEff`, `CapBnd` and `CapAmb`
all zero.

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

### G. Supervise and tear down (holder, then command)

| Step | Operation |
| --- | --- |
| G1 | the holder waits for the child *or* the stack; if the stack dies first it stops the command, because the namespace has lost its only network path |
| G2 | the command forwards `SIGINT`/`SIGTERM` to the holder, which forwards to the child and the stack |
| G3 | on exit: the holder reaps both, the command removes the runtime directory |
| G4 | the namespace, device and tap die with the last process in them |
| G5 | exit with the child's status: its code, or `128 + signal` |

### Failure paths

```mermaid
flowchart TD
    A["identity ready, configuration on fd 3"] --> B["vpnwrap-sandbox: prepare vpnwrap0.conf, resolv.conf, nsswitch.conf"]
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
reconcile: the only things outside the namespace are the stack process and the
runtime directory, both owned by the command.

## 5. The four invariants

The payload is the *same process* that configured the sandbox: the child sets up
the namespaces, then drops capabilities and `exec`s the command. So it inherits
the namespaces and the uid by design, and what has to hold is that it inherits
no capability and finds no usable path:

1.  **The payload has no capabilities.** `setpriv --bounding-set=-all
    --inh-caps=-all --ambient-caps=-all --no-new-privs`, which leaves uid 0
    (file access) with every capability set empty, bounding set included. The
    bounding set is the load-bearing flag: a uid-0 process otherwise regains
    capabilities on `exec`. Without this the payload can add a route to `tap0`,
    delete the ruleset, or repoint the peer.
2.  **The nft ruleset admits only the tunnel's own packets on the tap, by
    socket mark.** Default-deny output; accept `lo` and `vpnwrap0`; on `tap0`
    accept only packets carrying the mark the sandbox set on the WireGuard
    device, and drop everything else.

    The discriminator cannot be the caller's uid: the kernel creates the
    WireGuard socket in the context of whoever configures the device, so its
    encapsulated packets carry the *caller's* uid, and a `meta skuid != <caller>`
    rule dropped every handshake. The mark is the right attribute. `SO_MARK`
    needs `CAP_NET_ADMIN`, the payload has no capabilities at all, and the
    kernel stamps the device's socket mark on every packet it encapsulates. It
    also works for a root caller, which a uid rule would not.

    The tap rule is not decoration: the stack gives the namespace a connected
    route to `10.0.2.0/24`, so without it the payload could reach the stack's
    gateway (`10.0.2.2`, the host's loopback) and its DNS proxy (`10.0.2.3`),
    which is an egress path around the tunnel and a resolver leak.
3.  **The userspace stack runs at a different uid**: uid 1 in the user
    namespace, which is the first id of the caller's subordinate range outside
    it, with `CAP_NET_ADMIN` and `CAP_SYS_ADMIN` as *ambient* capabilities
    (`setpriv --reuid=1 --regid=1 --clear-groups --inh-caps=+net_admin,+sys_admin
    --ambient-caps=+net_admin,+sys_admin`). Ambient is the only mechanism that
    carries a capability across `exec` for a non-root process, and `capsh`
    cannot do it: `--uid` drops the permitted set before the ambient raise.
    It is the one long-lived process holding a capability in the namespace; at
    the payload's uid the payload could `ptrace` it and make it use its host
    sockets, which would be a full egress path around the tunnel.
4.  **Verification runs before the `exec`** (§6). A failure tears the namespace
    down and the payload never starts.

None of this needs a compiled launcher: `setpriv` makes invariants 1 and 3 hold
and `nft` makes invariant 2 hold, all off-the-shelf tools. The one piece a shell
cannot do for itself is `PR_SET_PDEATHSIG`, and `setpriv --pdeathsig=KILL`
supplies it: the command, the holder, the child and the stack each carry a
parent-death signal, so a `SIGKILL`ed command takes the whole tree with it
instead of leaving a payload running inside a tunnel nobody is watching. What it
cannot do is remove the runtime directory it never got to clean, so the runtime
directory is named after the command's pid and the next invocation sweeps the
ones whose pid is gone — the directory holds a `0600` file with the private key,
and leaving that behind is not acceptable hygiene.

## 6. Fail-closed verification

Before the command starts, verify from inside the namespace:

-   E1: the interface set is exactly `lo`, `vpnwrap0` and `tap0`;
-   E2: the tunnel has the expected address and the peer is configured
    (`wg show`);
-   E3: there is one default route, and it is the tunnel;
-   E4: the nft ruleset is loaded, default-deny, and carries the tap rule;
-   E5: the tunnel completes a handshake — triggered by the probe itself, and
    waited for, because the first handshake can be lost while the provider's
    side is still coming up and WireGuard retries it after `REKEY_TIMEOUT`
    (5 s) — and a DNS query for the fixed probe name (`google.com`) succeeds. It
    goes through the resolver the provider named, which is only reachable
    through the tunnel; it is asked with `getent -s dns`, so `/etc/hosts` cannot
    satisfy it, and not with ICMP, which the userspace stack cannot carry;
-   E6: the command's own capability sets are empty — checked by running the
    same wrapper around a no-op, because a process's capabilities can only be
    observed by that process.

Any failure tears down the namespace and the command never starts.

## 7. What the sandbox does not permit

These are properties of "no capabilities", not of the namespace, and users will
hit them first:

| Operation | Why it fails |
| --- | --- |
| raw sockets: `ping`, `tcpdump`, SYN scans | needs `CAP_NET_RAW` |
| creating tap/tun/wg devices, `wireguard-go`, nested VPNs | needs `CAP_NET_ADMIN`; the launcher can pre-create a device and pass its fd |
| binding ports below 1024 | needs `CAP_NET_BIND_SERVICE`; the launcher can set `net.ipv4.ip_unprivileged_port_start=0` in the namespace |
| `sudo`, setuid or file-capability binaries | empty bounding set plus `NoNewPrivileges` |
| nested containers | they run, but a nested network namespace has no egress |
| IPv6 | disabled by design |
| ICMP through the userspace stack | libslirp has no raw sockets; it only answers its own gateway |
| a qemu guest on a tap | needs a pre-created tap fd **and** forwarding plus forward rules in the namespace; today the forward chain is default-deny |
| qemu with `-netdev user` | **works**: qemu's own NAT opens sockets inside the namespace, so the guest is tunneled |

Two channels are outside the network namespace's reach, because the command
shares the host's mount namespace and filesystem Unix sockets stay reachable:

-   **nscd.** glibc asks nscd *before* the NSS modules, over
    `/run/nscd/socket`, and the host answers out of its own resolver. Left alone
    this is a silent DNS leak on every lookup — it made a dead tunnel look alive
    during development, because the readiness probe was answered from the host's
    cache. The sandbox closes it by binding an empty file over the socket, so
    lookups fall back to `files dns` and the bound `resolv.conf`. It also forces
    `hosts: files dns` into the bound `nsswitch.conf`, because NixOS's
    `mymachines` and `myhostname` answer out of the host's `/run` and a
    `NOTFOUND` from either ends the lookup before DNS is consulted.
-   **resolved's own socket.** A program that resolves names through
    systemd-resolved's API rather than `/etc/resolv.conf` queries the host's
    resolver. That is a deliberate act, and the network namespace cannot see it.
    The session D-Bus and ssh-agent are in the same class.

`/sys/class/net` is also the host's view: it is a global sysfs, not a per-netns
one, so the host's interface names are visible to the command. Nothing can be
done with them — `ip` and the kernel's own lookups see only the namespace's
interfaces — but they are visible.

## 8. Key handling

-   The caller generates the keypair and merges it into the configuration; the
    sandbox receives the configuration on fd 3 and writes it into a `0600` file
    in its own runtime directory.
-   The private key never appears in argv, the environment, logs or error text.
    It reaches the sandbox on fd 3, never as a path in argv.
-   The runtime directory prefers the caller's own tmpfs (`$XDG_RUNTIME_DIR`)
    over the system temp directory, so on a normal host it never reaches a disk.
    The key dies with the sandbox process or that directory.
-   The runtime directory is removed on exit, and a `SIGKILL`ed command's
    directory is swept by the next invocation — unless that pid has been reused
    first, in which case the directory waits for the run after that.

The identity side of the key — generation, the provisioner, the merge — is in
[`../vpn-provisioner/design.md`](../vpn-provisioner/design.md) §6.

## 9. Security model

-   **The command's network egress** is confined to the tunnel, provided the
    four invariants hold.
-   **The host's network is untouched**: no interface, route or firewall rule is
    created there, so nothing can leak or be left behind.
-   **The user is not confined.** The caller owns the user namespace and can
    always build a different sandbox, or none. If the operator needs "commands
    run through this tool cannot escape", that requires a host egress policy (a
    firewall rule by uid or group) *and* a sandbox the caller cannot dismantle —
    see the deferred helper below.
-   **It is not a boundary for hostile code.** A network namespace isolates
    networking, not the whole process environment.

### Deferred: a privileged one-shot helper

If structural confinement is ever required (untrusted binaries), the broker does
not have to come back as a daemon. A small binary invoked per command can do it:

-   privileged by file capabilities
    (`cap_net_admin,cap_sys_admin,cap_setuid,cap_setgid`), not setuid root;
-   takes the caller's identity from `getuid()`/`getgid()`, never from argv;
-   creates the device in the host namespace, creates the namespace, moves the
    device in, configures, drops to the caller, `exec`s the command;
-   no socket, no protocol, no daemon, no reconciliation daemon.

That buys back structural confinement and the kernel transport (no userspace
stack, no ICMP limitation, no uid rules). It is deferred because it trades the
"no privileged component" property for robustness, and the current target is the
self-service case.

## 10. Package and host prerequisites

The sandbox is a package, not a module: `nix profile install .#sandbox`,
`environment.systemPackages`, or `nix run .#sandbox`. The package installs the
`vpnwrap-sandbox` command and the scripts it runs, with their own closure
(`slirp4netns`, `wireguard-tools`, `nftables`, `iproute2`, `util-linux`,
`glibc`).

The host must provide:

-   unprivileged user namespaces;
-   a subordinate uid/gid range for the user (`/etc/subuid`, `/etc/subgid`);
-   `newuidmap`/`newgidmap` on `PATH` (NixOS installs them as wrappers in
    `/run/wrappers/bin`);
-   `slirp4netns` in the package's closure, which the wrapper provides.

The module is not needed; the provisioner service is a separate component. If no
service is reachable, the identity client fails and the sandbox is never
started.

## 11. Testing

-   **The live sandbox VM test** (`tests/sandbox.nix`, an app, not a check):
    one NixOS guest, the sandbox package installed directly, and the sandbox's
    only input a configuration. It asserts the four invariants from inside —
    `CapEff`/`CapBnd` and the other sets are zero, the interface set is exactly
    `lo`/`tap0`/`vpnwrap0`, the default route is the tunnel, the resolver is the
    one the fragment names, the tap and its DNS proxy are unreachable, the
    stack's uid is 1 inside and the first subordinate id outside, the exit
    status propagates, nothing is left behind after a `SIGKILL`ed sandbox, and a
    configuration without a private key means the command never starts.
    The tunnel is the endpoint in `tests/testvpn/sandbox.conf`, a real
    provider's configuration provisioned by hand and gitignored: VPNBook
    generates it in the browser and hands it over with a private key, so it
    cannot be fetched by a script and no key material belongs in the repository.
    The test says how to obtain it when it is missing. It is an **app** because
    a sandboxed Nix build gives QEMU's user-mode network nothing to forward to
    (the handshake fails with `0 B received`), while `nix run` builds the driver
    sandboxed and then executes it as a user, which does.
-   **The rewrite unit check** (`tests/rewrite.sh`, a check): `Table = off` is
    inserted, `DNS=`/`Table=` are dropped, peers and comments survive, and a
    fragment without `[Interface]` is rejected. No namespace.
-   **`shellcheck`** over the sandbox tree, and `nix flake check` for the rest.

## 12. Implementation plan

1.  **Sandbox scripts.** `libexec/vpnwrap/namespace` (the holder: user
    namespace, child, stack at uid 1 via `setpriv`), `libexec/vpnwrap/sandbox`
    (the child: `wg-quick`, routes, `resolv.conf` and `nsswitch.conf` binds,
    nscd, the nft ruleset, verify, `setpriv`, `exec`),
    `libexec/vpnwrap/common.sh`, `libexec/vpnwrap/rewrite.sh` and the client in
    `bin/vpnwrap-sandbox`, whose only input is the configuration on fd 3. Exit:
    the VM test asserts the four invariants, fail-closed behaviour and no
    leftovers. This stage cannot be faked; do not replace its VM test with a
    fake.
2.  **Hardening.** `setpriv --pdeathsig=KILL` on the command, the holder, the
    child and the stack, and the sweep of the runtime directories a `SIGKILL`ed
    command left behind (the test kills it and asserts that nothing survives and
    that the next run removes the directory).

## 13. Layout

``` text
sandbox/
├── package.nix                    # the client, holder, child and command
├── bin/
│   └── vpnwrap-sandbox            # the command and the client: the configuration on fd 3
├── libexec/vpnwrap/
│   ├── common.sh                  # fragment parser and logging
│   ├── rewrite.sh                 # Table=off / DNS= rewrite before wg-quick
│   ├── namespace                  # userns holder; forks the child and the uid-1 stack
│   └── sandbox                    # child; configure, verify, setpriv, exec
└── tests/
    ├── sandbox.nix  sandbox.py    # the four invariants, teardown, fail-closed (live)
    ├── rewrite.sh                 # the fragment rewrite, without a namespace
    └── testvpn/sandbox.conf       # the live configuration (gitignored)
```

## 14. Open questions

-   **qemu tap**: a qemu guest on a tap needs a pre-created tap fd, forwarding
    and forward rules; today the forward chain is default-deny.
-   **`pasta`** as an alternative stack: it is a different way to satisfy the
    same split; nothing in the design depends on `slirp4netns` beyond the
    netns-descriptor handoff.
-   **Stack supervision**: the holder stops the command if the stack dies, which
    is the fail-closed direction. It does not restart it.
-   **The live test's configuration** is a real provider's and expires; when it
    does, the handshake stops completing and the test goes red. That is the
    price of a live backend.

## 15. References

-   [`../README.md`](../README.md) — the product, installation, use.
-   [`../vpn-provisioner/design.md`](../vpn-provisioner/design.md) — the
    identity side, the provider contract, the token handling.
-   [`../AGENTS.md`](../AGENTS.md) — the project rules and the toolchain.
