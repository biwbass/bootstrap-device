# ADR 0003: Power off the GPU's Proxmox host when idle, wake it with Wake-on-LAN

- **Status:** Accepted
- **Date:** 2026-12-02
- **Builds on:** [ADR 0001](0001-gpu-worker-sleep-wake.md) (VM sleep and
  wake), which `gpu-power` implements and which went live on 2026-12-02
  (biwbass/homelab-infra#124)
- **Implemented in:** biwbass/gpu-power#2

## Context

ADR 0001 powers **VM 201** on and off. The Proxmox host that runs it stays
on. That host will not do work most of the time, and VM 201 is the only
guest on it, so while the VM is asleep the host draws power for nothing.

What is already true:

- **gpu-power is live.** On 2026-12-02 the VM slept 10 minutes after the
  node went idle and stopped 26s after the shutdown call. A request woke it
  and got an answer in 126s, about 2m08s of which was boot, the GPU stack
  and model load.
- **Wake-on-LAN is set up** on the host's NIC, and that NIC is on the same
  LAN segment as the Pis.
- **VM 201 has `onboot=1`.** When the host boots, Proxmox starts the VM by
  itself.
  *Amended 2026-12-16:* the VM now has `onboot: 0`, and
  `playbooks/proxmox-host.yml` keeps it that way. gpu-power's `waking`
  state starts it, which section 1 already allows for.
- **The host runs nothing else.** If that changes, this design must change
  too (see "Guards").

ADR 0001 rejected Wake-on-LAN sent **by callers**, because every caller
would then need to know about power. That reason doesn't apply here: one
controller sends it, the same one that already decides power.

## Decision summary

| Question | Decision |
|---|---|
| Who powers the host off and on | `gpu-power`, as a second stage of its existing state machine. No new component. |
| When the host powers off | After the VM has been `asleep` for `HOST_IDLE_GRACE` (default 30m; `0` turns stage 2 off), when nothing wants the node awake and no other guest is running on the host. |
| How it powers off | The Proxmox API: `POST /nodes/{node}/status` with `command=shutdown`. Never `reboot`. |
| How it powers on | A Wake-on-LAN magic packet, UDP to the limited broadcast address `255.255.255.255:9`, from the gpu-power pod using the Pi's host network. Resent until the API answers. |
| How it tells the host is off | The API does not answer at all (connection refused or timeout). An HTTP error, such as a 401, means the host is up. In the `host-*` states an HTTP error means Proxmox is still booting or still stopping, and is not a fault. |
| New states | `host-stopping`, `host-off`, `host-waking`, in the same Node label. |
| Permissions | The existing token also gets `Sys.PowerMgmt` on `/nodes/pve`, and `VM.Audit` on `/vms` so it can see other guests. |

## 1. States

```
awake ─▶ draining ─▶ asleep ──(asleep for HOST_IDLE_GRACE, guards pass)──▶ host-stopping
                       ▲                                                        │
                       │                                        (API stops answering)
                       │                                                        ▼
                    waking ◀──(API answers)── host-waking ◀──(wake wanted)── host-off
```

- **`asleep` → `host-stopping`.** The VM has been stopped for
  `HOST_IDLE_GRACE`, measured from a new `asleep-since` annotation. Nothing
  wants it awake: no Pending GPU pod, no `hold=awake`, not in the
  maintenance window. The guards in section 3 pass. gpu-power records
  `host-shutdown-started` and calls the node shutdown.
- **`host-stopping` → `host-off`.** The API has stopped answering for three
  polls in a row. If it still answers after `HOST_SHUTDOWN_TIMEOUT`
  (default 5m), the state goes back to `asleep`, with a `HostShutdownFailed`
  Event and `gpu_power_host_shutdown_failures_total`. A wake signal during
  `host-stopping` does not cancel the shutdown, which can't be cancelled
  anyway. It is acted on once the host is off.
- **`host-off`.** The API not answering is expected here. It is not counted
  in `gpu_power_proxmox_api_errors_total` and does not back off. gpu-power
  polls every minute. The Node stays cordoned.
- **`host-off` → `host-waking`.** The same wake signals as ADR 0001. gpu-power
  records `host-wake-started` and sends a magic packet.
- **`host-waking` → `waking`.** The API answers. `wake-started` is set to
  `host-wake-started`, so the wake duration covers the whole wake. From here
  the normal ADR 0001 path runs. With `onboot=1` the VM is already starting.
  If it is still `stopped`, the existing `waking` logic sends `start`. So the
  design works with either `onboot` setting.
- **Packet resends.** A host that is still powering down ignores the
  packet, and a single UDP packet can be lost. While `host-waking`, gpu-power
  resends every 30s. After `HOST_WAKE_TIMEOUT` (default 5m) it records a
  `HostWakeTimeout` Event and `gpu_power_host_wake_timeouts_total`, and
  keeps resending every 2m. It never gives up, because a Pending pod is
  waiting.

## 2. Wake-on-LAN from the cluster

A magic packet is a UDP broadcast. It has to leave a machine on the host's
LAN segment.

- **From the pod network it doesn't reach the LAN.** A broadcast from the
  pod network stays inside Cilium's VXLAN overlay. A directed broadcast
  (the subnet's `.255` address) would put a subnet address in the config,
  which can't go in this public repo, and Linux does not forward directed
  broadcasts by default.
- **So gpu-power runs with `hostNetwork: true`** on the Pis. It sends to
  `255.255.255.255:9` with `SO_BROADCAST`, which goes out the Pi's LAN
  interface. That needs no address in the config and no extra capability.
  Consequences:
  - The metrics and probe ports move off 8080 and 8081 to ports nothing
    else on the Pis uses, checked when this is built.
  - `dnsPolicy: ClusterFirstWithHostNet`.
  - The pod shares the Pi's network namespace. It already runs as non-root
    with every capability dropped and a read-only root filesystem, and
    keeps those.
- **The MAC address** goes in the `proxmox-api-token` Secret, as a new key
  `wol-mac`. It is not a secret, but it identifies hardware and has no
  reason to be in a public repo.

### Alternatives considered

- **A separate Wake-on-LAN relay pod** with host networking, called by
  gpu-power. It is one more Deployment and one more endpoint that needs its
  own authentication, only to keep gpu-power off the host network.
- **SSH from a Pi to run `wakeonlan`.** It needs an SSH key in the cluster,
  and sudo or a user on the Pi.
- **Suspend-to-RAM instead of shutdown.** It is faster to resume, but
  suspend with a vfio-bound GPU is fragile, and Wake-on-LAN from S3 depends
  on the board. Shutdown and Wake-on-LAN from S5 is the path the hardware is
  already set up for.
- **A smart plug.** That's a hard power cut, never a clean shutdown.

## 3. Guards before powering off the host

All of these must hold. If one fails, the host stays on and gpu-power checks
again at the next poll.

1. The state has been `asleep` for `HOST_IDLE_GRACE`, and Proxmox reports
   VM 201 `stopped`.
2. **No other guest is running on the host.** gpu-power lists
   `/nodes/{node}/qemu` and `/nodes/{node}/lxc`. That is why the token gets
   `VM.Audit` on `/vms`: without it, the lists show only VM 201. If any
   other guest is `running`, it records a `HostBusy` Event once and leaves
   the host on. Adding a second VM later is then safe by default.
3. Nothing wants the node awake (ADR 0001's signals).

## 4. Unplanned host loss and power cuts

Today, while the Proxmox API is unreachable, every reconcile fails, and
controller-runtime backs off exponentially, up to about 16 minutes between
retries. Two changes:

- **No backoff for an unreachable API.** It requeues every minute, in every
  state, and counts `gpu_power_proxmox_api_errors_total{op="status"}`
  except in the `host-*` states, where silence is expected.
- **Recovery by Wake-on-LAN.** If a wake is wanted and the API has not
  answered for more than a minute in any state, gpu-power treats it as
  `host-off` and starts `host-waking`. After a power cut, the next request
  brings the host back on its own. The BIOS "power on after AC loss" setting
  becomes optional.

## 5. Permissions

The same token and user. Shutting down a host is a much larger permission
than powering one VM, and a leaked token could now turn the host off. The
host runs only VM 201, and everything is internal, so that is accepted for
now. Revisit it if the host gains other guests.

| Path | Privileges | Why |
|---|---|---|
| `/vms/201` | `VM.Audit`, `VM.PowerMgmt` | Unchanged |
| `/vms` | `VM.Audit` | See other guests (guard 2). Read-only. |
| `/nodes/pve` | `Sys.PowerMgmt` | Shut the host down |

The client still has no call for `stop`, `reset`, `forceStop` or a node
`reboot`.

## 6. What it costs

- **A slower cold start.** POST, Proxmox boot and VM autostart come before
  the 2m08s measured today. This must stay under the KEDA interceptor's 600s
  response timeout, so measure it on the first host wake.
  `gpu_power_last_host_wake_duration_seconds` records it.
- **A host that doesn't come back is a real outage.** Examples: the NIC
  loses its Wake-on-LAN setting after a kernel or firmware update, or the
  board doesn't wake. `HostWakeTimeout` is the alert. The fix is pressing the
  power button.
- **Host updates only happen while it's on.** The monthly maintenance window
  from ADR 0001 wakes the host too.
- **Alerting (#96).** The `host-*` states count as asleep for every
  exclusion. Rules should match `state!="awake"`, not `state="asleep"`.

## Host side, by hand

*Amended 2026-12-16:* `playbooks/proxmox-host.yml` now grants these roles
and ACLs. See the README, "Proxmox host". The original by-hand steps were:

```bash
pveum role add K8sGpuHost --privs "Sys.PowerMgmt"
pveum role add K8sGuestAudit --privs "VM.Audit"
pveum acl modify /nodes/pve --users gpu-power@pve --roles K8sGpuHost
pveum acl modify /nodes/pve --tokens 'gpu-power@pve!controller' --roles K8sGpuHost
pveum acl modify /vms --users gpu-power@pve --roles K8sGuestAudit
pveum acl modify /vms --tokens 'gpu-power@pve!controller' --roles K8sGuestAudit
pveum user permissions 'gpu-power@pve!controller'
```

Then check Wake-on-LAN survives a full power-off. Shut the host down from the
UI and send a packet from a Pi:

```bash
wakeonlan <host-mac>
```

## Testing

- **Unit tests:** each new transition, the guards (another guest running, a
  wake wanted), the API not answering in each state, packet resends, the
  wake timeout, and a restart resuming in each `host-*` state.
- **Live:**
  1. Idle → the VM is `asleep` → `HOST_IDLE_GRACE` later → `host-stopping` →
     `host-off`, and the host is off at the wall.
  2. A request wakes the host, then the VM, and gets an answer. Record the
     wake time against the 600s limit.
  3. Shut the host down by hand while the node is `awake`, then send a
     request. gpu-power wakes it again (section 4).
