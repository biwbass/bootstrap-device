# Bootstrap Device

An Ansible automation project for bootstrapping a small kubeadm Kubernetes cluster — one Ubuntu Server 26.04 control-plane VM and two Raspberry Pi 5 workers (Raspberry Pi OS, 64-bit) — plus general device provisioning (shell setup, remote desktop, ML tooling).

## Overview

This project bootstraps a kubeadm-based Kubernetes cluster across a control-plane VM and Raspberry Pi worker nodes (containerd, kube-vip, Cilium, ArgoCD), and layers on general device configuration: remote desktop access, development tools, and shell customization.

## Features

- **GPU worker**: an amd64 Ubuntu 24.04 Proxmox VM joined as a worker that is tainted from the moment it registers — see [GPU Worker](#gpu-worker)
- **Kubernetes cluster bootstrap**: kubeadm-based control plane (kube-vip for a stable VIP endpoint, Cilium as the CNI, ArgoCD as the GitOps controller for everything else) and worker nodes, via the `k8s_common`/`k8s_control_plane`/`k8s_worker` roles
- **Custom MOTD**: Distinct message-of-the-day for Raspberry Pi workers and the control-plane VM
- **xRDP Remote Desktop**: Remote desktop access with SSL certificate configuration (workers)
- **Development Tools**: Git and other essential development packages
- **Oh-My-ZSH**: Popular ZSH shell framework for enhanced terminal experience (control plane + workers)
- **Machine Learning**: Additional ML-related tooling and setup for designated worker(s)
- **Kata Containers**: a VM per pod for CI runners on the Pi workers that opt in — see [Kata Containers](#kata-containers)
- **gVisor**: a user-space kernel per pod for CI runners on the Pi workers that opt in — see [gVisor](#gvisor)
- **CI Disk**: a separate NVMe drive on gpio for CI scratch space, so Docker-in-Docker jobs stay off the USB SSD — see [CI Disk](#ci-disk)
- **MLX Inference Host**: `mlx-openai-server` on an Apple-Silicon Mac (`pi.dev`), run as a launchd daemon and serving an OpenAI-compatible API to the cluster — see [MLX Inference Host](#mlx-inference-host-pidev)

## Prerequisites

- One Ubuntu Server 26.04 control-plane VM and one or more Raspberry Pi 5 workers running Raspberry Pi OS (64-bit)
- Ansible installed on your control machine
- SSH access to all devices
- An inventory defining `control_plane` and `workers` groups (see `inventory/hosts.yml`)
- (Optional) An Apple-Silicon Mac reachable over SSH for the `inference` group, if you run [MLX inference](#mlx-inference-host-pidev)

## Installation

1. Clone this repository:
   ```bash
   git clone <repository-url>
   cd bootstrap-device
   ```

2. Install required Ansible collections:
   ```bash
   ansible-galaxy collection install -r requirements.yml
   ```

3. Edit `inventory/hosts.yml` with your real hostnames/IPs for the `control_plane` and `workers` groups (and `ml` for any worker running ML workloads)

4. (Optional, one-time) If your SSH user needs a password for `sudo`, every
   `become: true` task below will fail with `Missing sudo password` unless
   you either pass `-K` on every run or grant passwordless sudo once:
   ```bash
   ansible-playbook -i inventory/hosts.yml playbooks/passwordless-sudo.yml -K
   ```

5. Run the playbook:
   ```bash
   ansible-playbook -i inventory/hosts.yml main.yml
   ```

## Unattended VM Install (Control Plane)

For the control-plane VM, `playbooks/build-autoinstall-iso.yml` generates an Ubuntu Server `autoinstall` seed ISO (written against the 24.04 installer) so the OS installation requires no manual TUI steps:

```bash
ansible-playbook playbooks/build-autoinstall-iso.yml
```

Attach the resulting `build/autoinstall-seed.iso` as a second CD-ROM drive on the VM (alongside the Ubuntu installer ISO) and boot — hostname, disk layout, OpenSSH, and your SSH public key are all pre-seeded. Override defaults with `-e control_plane_username=... -e ssh_pubkey_path=...`.

## ArgoCD

`main.yml` installs ArgoCD automatically (`roles/k8s_control_plane/tasks/argocd.yml`,
right after Cilium) via the official non-HA install manifest, pinned to
`argocd_version` in `inventory/group_vars/control_plane/vars.yml`. This is
imperative, like kube-vip and Cilium — ArgoCD can't manage its own initial
install. Immediately after, the same task applies `homelab-infra`'s
`root-app.yaml` (rendered locally from the role's template, its `main`
branch), which is the app-of-apps entry point — from that point on, ArgoCD
syncs and self-heals everything under `homelab-infra`'s `apps/` on its own
(Cilium, kube-vip, and ArgoCD itself stay imperative, since none of them can
manage their own bootstrap).

The install also sets `server.insecure` in `argocd-cmd-params-cm`. The gateway
in `homelab-infra` (`apps/gateway-config`) terminates TLS and forwards plain
HTTP to `argocd-server:80`; left at its default `argocd-server` does its own
TLS and answers every plaintext request with a 307 to `https://<host>/`, which
comes straight back through the same gateway and is forwarded as plaintext
again. That is an infinite redirect loop, and it looks like a broken
certificate when it isn't — the cert is fine, the redirect is the bug.

**Dex SSO login is the one deliberate exception, not automated**: once Dex is
up via GitOps, run `playbooks/argocd-dex-sso.yml` to put the Dex client
secret into `argocd-secret` in the `argocd` namespace. That's all it does:
`argocd-cm` (the URL and the Dex `oidc.config`) and `argocd-rbac-cm` are
owned by homelab-infra's `apps/argocd-config`. It's not part of `main.yml`'s
automatic chain since Dex itself doesn't exist until `root-app.yaml` has
synced, and the shared client secret has to be set on both sides first (see
below).

### Ansible Vault

The Dex OIDC client secret lives ansible-vault-encrypted in
`inventory/vault/argocd_dex.yml`. `inventory/vault/*.yml` is gitignored so a
real secret can never land in git unencrypted by accident; once a file is
actually encrypted it is committed deliberately with `git add -f`, which is
why `argocd_dex.yml` is tracked despite the ignore rule. The
`.yml.example` templates carry no secret and are tracked normally. It's also kept out of `group_vars`/`host_vars` on purpose, so
unrelated playbook runs never need the vault password. One-time setup:

```bash
cp inventory/vault/argocd_dex.yml.example inventory/vault/argocd_dex.yml
openssl rand -hex 32                    # generate the shared secret, paste it into the copy above
echo -n 'your-chosen-password' > .vault_pass.txt
ansible-vault encrypt inventory/vault/argocd_dex.yml --vault-password-file .vault_pass.txt
```

Then run the SSO playbook:

```bash
ansible-playbook -i inventory/hosts.yml \
  -e @inventory/vault/argocd_dex.yml \
  --vault-password-file .vault_pass.txt \
  playbooks/argocd-dex-sso.yml
```

**Coordination with `homelab-infra`**: the same generated secret value must
also be in OpenBao at `secret/dex/oidc-clients`, key `ARGOCD_CLIENT_SECRET`,
which Dex reads — Dex and ArgoCD must agree on the client secret for SSO to
work. Generate it once here, then put it there.

## Signing in to the Kubernetes API

Headlamp and `kubectl` can sign people in with Authentik, and the API server
then treats them as themselves. `playbooks/apiserver-oidc.yml` tells it whose
tokens to accept, from `apiserver_oidc_issuers` in
`inventory/group_vars/control_plane/vars.yml`:

```bash
ansible-playbook -i inventory/hosts.yml playbooks/apiserver-oidc.yml
```

It writes an `AuthenticationConfiguration` to `/etc/kubernetes/authn/config.yaml`
and points `kube-apiserver` at it. Unlike the `--oidc-*` flags it replaces, the
file can name several issuers, so a new one can be tried beside the old. What
each group may do is in homelab-infra's RoleBindings, and so is
[how to set up `kubectl`](https://github.com/biwbass/homelab-infra/blob/main/docs/kubectl-login.md).

- **The first run restarts `kube-apiserver`,** a brief full API outage
  (~15-30s). Running workloads keep running. Take an etcd snapshot first if the
  last one is old: `/usr/local/sbin/etcd-snapshot`.
- **Later changes to the issuers need no restart.** The API server re-reads the
  file within a minute.
- **A config the API server refuses is rolled back.** The playbook waits up to 3
  minutes for the API server to report that it runs on the new file. If it
  doesn't, the playbook puts back what it changed and fails.
- **Every issuer must be up** when the playbook runs: it checks them first.
- `kubeadm upgrade` drops the flag; `kubernetes-upgrade.yml` puts it back.

To go back to the flags from before the first run, on the control plane:

```bash
sudo cp /etc/kubernetes/kube-apiserver.yaml.pre-oidc /etc/kubernetes/manifests/kube-apiserver.yaml
```

That file is the manifest from before the last time the manifest changed, so
check that it has the `--oidc-*` flags first. After a Kubernetes upgrade it no
longer does. The admin kubeconfig (`/etc/kubernetes/admin.conf`) uses a
certificate and works whatever the issuers are.

## etcd Encryption at Rest

By default Kubernetes stores Secrets in etcd as plain base64 — anyone with an
etcd snapshot, a backup, or the control-plane disk can read every Secret in the
cluster. `playbooks/etcd-encryption-at-rest.yml` turns on AES-CBC encryption for
Secrets:

```bash
ansible-playbook -i inventory/hosts.yml \
  -e @inventory/vault/etcd_encryption.yml \
  --vault-password-file .vault_pass.txt \
  playbooks/etcd-encryption-at-rest.yml
```

Like the Dex SSO playbook this is deliberately **not** in `main.yml` — it
restarts `kube-apiserver` and rewrites every Secret in the cluster. On this
single-control-plane cluster that restart is a brief full API outage (roughly
15-30s): running workloads keep running, but `kubectl` and ArgoCD will error
for that window.

What it does, in order: installs the 32-byte key from the vault file, writes an
`EncryptionConfiguration`, wires it into the `kube-apiserver` static pod
manifest, restarts the apiserver, rewrites every existing Secret so it actually
gets encrypted, and then verifies the result by reading a canary Secret
*straight out of etcd with `etcdctl`* and asserting the stored bytes carry the
`k8s:enc:aescbc:v1:key1` prefix. Reading it back through the apiserver would
prove nothing, since the apiserver decrypts on read.

The playbook is safe to re-run: it installs the same key from the vault every
time, and the manifest patcher is idempotent. That patcher keeps a
`.pre-encryption` backup of the manifest the first time it changes it, written
to `/etc/kubernetes/` — deliberately **outside** `/etc/kubernetes/manifests/`,
because the kubelet parses every non-hidden file in that directory as a static
pod. A backup left there becomes a second Pod named `kube-apiserver` carrying
the old unencrypted spec, and the kubelet will happily run it instead: the
apiserver comes up with no `--encryption-provider-config`, nothing errors, and
encryption is silently off.

### Where the key lives

The key is **not** generated on the control plane. It is the source of truth in
`inventory/vault/etcd_encryption.yml`, ansible-vault encrypted and tracked in
git, exactly like the Dex client secret above; the playbook pushes it out to
`/etc/kubernetes/enc/key1.b64` (mode 0600).

That is a deliberate reversal of the obvious instinct to keep the key off disk
and out of the repo. Minting it on the control plane means it exists in exactly
one place, so losing that single VM loses every Secret in the cluster with no
way back — a guaranteed total loss traded against a hypothetical one. Storing it
vault-encrypted means an off-host copy is a *property of where the key lives*
rather than a backup job someone has to keep running and remember to check, and
it makes rebuilding a control plane reproducible: the replacement gets the same
key and can read what is already in etcd.

The tradeoff is real and worth stating plainly: anyone holding **both** this
repo and `.vault_pass.txt` can decrypt an etcd snapshot. `.vault_pass.txt` stays
gitignored and out of band in a password manager, which is the whole basis of
that separation — the same trust model already accepted for the Dex secret.

### Provider order, and why `identity` stays

The `EncryptionConfiguration` lists `aescbc` first and `identity` second. The
first provider is the one the apiserver *writes* with; all providers are tried,
in order, on *read*. So this order means new writes are encrypted while anything
still sitting in etcd as plaintext remains readable — which is exactly what makes
it safe to enable on a cluster that already has Secrets in it.

Two ways to get this wrong, both destructive:

- Putting `identity` **first** silently decrypts everything on the next write.
- Removing `identity` **before** every Secret has been rewritten makes the
  not-yet-encrypted ones permanently unreadable.

### Rotating the key

Rotation has to keep the old key readable until everything has been rewritten
under the new one:

1. Add the new key as a **second** entry under `aescbc.keys` — order matters,
   the first key in the list is the one used for writes, later ones are still
   tried on read. Bump `etcd_encryption_key_name` and add the new secret ahead
   of the old one. Note this needs a template change, not just a new value in
   the vault file: overwriting `vault_etcd_encryption_key` in place replaces the
   only key the apiserver knows, which is precisely the failure this sequence
   exists to avoid.
2. Restart `kube-apiserver` so it picks the config up.
3. Rewrite every Secret so they are re-encrypted under the new key:
   `kubectl get secrets --all-namespaces -o json | kubectl replace -f -`
4. Only now drop the old key from the list and restart again.

### What this does and doesn't protect

It protects an etcd snapshot, a backup, or a stolen disk. It does **not**
protect against anyone who can reach the apiserver with cluster-admin — the
apiserver holds the key and decrypts on read. It is a defence against offline
access to the data, not against cluster access.

It also does nothing at all for **availability** — see the next section.
Encryption stops a stolen snapshot being readable; it does not help when the
control plane is simply gone.

## etcd Snapshots

Encryption and snapshots are the two halves of protecting etcd, and they solve
opposite problems. Encryption is confidentiality; snapshots are availability.
On a single-control-plane cluster losing that one VM loses all cluster state,
and a surviving encryption key does not help if there is nothing left to
decrypt.

`playbooks/etcd-snapshot-backup.yml` installs a systemd timer that takes a
verified snapshot and ships it off the host:

```bash
ansible-playbook -i inventory/hosts.yml playbooks/etcd-snapshot-backup.yml
```

Safe and boring to run, unlike the encryption playbook: it writes a script, a
service and a timer, and never touches the apiserver manifest. No API outage.

Three design choices worth knowing, because each one is about the backup still
working when things are broken:

- **It uses `crictl`, not `kubectl`.** `kubectl` needs a healthy apiserver, and
  the moment you most want a snapshot is the moment the apiserver is broken.
  `crictl` talks to containerd directly.
- **It is a systemd timer on the host, not a CronJob in the cluster.** A backup
  that needs the cluster healthy in order to run is not a backup.
- **It verifies before keeping.** `etcdutl snapshot status` parses the file and
  checks its hash, and the script refuses to keep a snapshot reporting zero
  keys. The difference between having a backup and having a file is whether
  anything ever checked.

Remote shipping goes over **NFS, not scp or rsync**. DSM only grants SSH to
accounts in the `administrators` group, so an SSH-based copy would mean parking
a key on the control plane that grants NAS admin — on the machine most exposed
to the cluster, and the same NAS that serves the directory. An NFS export
restricted to this host's IP needs no account and stores no credential at all.

rsync was considered and rejected for this specific job: its advantage is delta
transfer, and every snapshot is a new gzipped file with a fresh timestamped
name, so there is nothing to diff against. It would still need a password in a
secrets file, which is the thing NFS avoids.

Shipping **enables itself only once the export demonstrably works** — the
playbook mounts it and writes a probe file rather than merely checking the port
answers, because "NFS is running" says nothing about whether this host is
allowed in or the export is writable, and both fail silently at 06:00
otherwise. Until it passes, the playbook says so loudly and reports the probe's
exit code (10 = could not mount, 11/12 = mounted but not writable, usually the
export's squash setting).

### Setting up the export on the NAS

In DSM: Control Panel → File Services → NFS → **Enable NFS service**. Then on
the shared folder, Edit → NFS Permissions → Create:

- **Hostname/IP**: the control plane's address only
- **Privilege**: Read/Write
- **Squash**: `No mapping`. This is the setting that catches people — the
  default maps all users to guest, so the snapshot script runs as root and
  cannot write, which surfaces as probe exit 11 or 12 rather than a mount
  failure.

Snapshots are ~30 MB gzipped, so frequency is cheap. Defaults: every 6 hours
and 10 minutes after each boot, 3 kept locally as staging, 28 kept remotely (a
week).

### Snapshot at shutdown

The same playbook installs `etcd-snapshot-on-shutdown.service`. It takes a
local, verified snapshot whenever the control plane is told to power off, and
the next normal run ships it. A normal run ships any staged snapshot the export
doesn't have yet, so one staged while the NAS was down catches up the same way.

This is for the Mac's update restarts ([#111](https://github.com/biwbass/bootstrap-device/issues/111)). The VM runner's own `vm-ctl
snapshot` goes over SSH, and during an update restart the Mac loses its path to
the guest before that runs. The guest still gets the ACPI power button.

How it works:

- **The service holds a logind delay lock** (`systemd-inhibit --mode=delay`).
  On `PrepareForShutdown`, it runs `etcd-snapshot.sh --local` and exits, which
  releases the lock. An `ExecStop=` would be too late: once shutdown begins,
  systemd stops every container scope at once, etcd's included.
- **Local only**, because the guest's network may be gone too. The 10-minute
  boot run ships it.
- **Bounded**: the snapshot is killed after `etcd_snapshot_shutdown_timeout`
  (25 s), and logind waits at most `etcd_snapshot_inhibit_delay_max_sec` (30 s,
  pinned in `/etc/systemd/logind.conf.d/zz-etcd-snapshot-inhibit-delay.conf`).
- **Skipped if a snapshot from the last 10 minutes is already staged**, so a
  runner stop that did reach the guest doesn't take two.

Check that it's armed:

```bash
systemd-inhibit --list    # shows etcd-snapshot ... shutdown ... delay
journalctl -b -1 -u etcd-snapshot-on-shutdown   # what it did at the last shutdown
```

### Heartbeats to n8n

After a snapshot is verified on the NAS, the script POSTs `{"job": "etcd"}` to
`backup_heartbeat_url` (`inventory/group_vars/all.yml`), and the OpenBao
snapshot script on the Mac does the same with `{"job": "openbao"}`. n8n's daily
homelab report (homelab-infra `apps/n8n/workflows`) flags either one it has not
heard from in 7 hours. Prometheus cannot see these two backups because they run
outside the cluster. A run with remote shipping disabled sends nothing, so the
report flags it. The heartbeat is best effort: if n8n is down, the run logs a
warning and still succeeds. Set `backup_heartbeat_url` to `""` to turn it off.

### App backup folders on the same export

Cluster apps that back themselves up to the NAS use this export too, each in
its own folder. The export admits only the control plane, so their backup pods
are pinned there and mount only their own folder, never the etcd snapshots and
CA keys at the export root. Today that is n8n's nightly `pg_dump` (homelab-infra
`apps/n8n/manifests/backup.yaml`).

The folders are listed in `nas_backup_app_dirs` in
`inventory/group_vars/control_plane/vars.yml`, with the uid, gid and mode each
app's pod writes as. This playbook creates them, or fixes their owner and mode,
once its NFS probe passes. To add an app, add an entry and re-run the playbook.

Note snapshot size tracks etcd's **file** size, not its live data — a snapshot
copies free pages too. This cluster once sat at 740 MiB `dbSize` against 15 MiB
of real data, which would have made every snapshot 50x larger than necessary.
Check with `etcdctl endpoint status --write-out=json` and compare `dbSize`
against `dbSizeInUse`; if the gap is large, `etcdctl defrag` reclaims it.

### What ships alongside each snapshot

Two files share a timestamp on every run:

| File | Why |
| --- | --- |
| `etcd-<ts>.db.gz` | The snapshot itself |
| `pki-<ts>.tar.gz` | `/etc/kubernetes/pki` — **required to make the snapshot restorable** |

**The PKI is not optional.** An etcd snapshot restores *data*, but every
ServiceAccount token inside it was signed by `sa.key`, and every kubelet and
admin certificate by `ca.key` — neither of which is in the snapshot, because
both live on the filesystem. Restore a snapshot onto a control plane with a
freshly generated CA and you get a cluster holding all the right data in which
nothing can authenticate and no node can rejoin. They share a timestamp so the
matching pair is obvious at 3am.

The PKI is pruned on the same retention as the snapshots, and written mode
0600. Treat the export as a secret store: it holds CA private keys and etcd
snapshots whose ConfigMaps are plaintext. The IP-restricted export and `No
mapping` squash are doing real work.

### Restoring

Snapshots restore into a *new* data directory — restore never writes over a
live one. To recover a control plane:

1. Get a snapshot: from `/var/backups/etcd/` if the host survives, otherwise
   from the remote copy. Decompress it: `gunzip etcd-<ts>.db.gz`.
2. Stop the apiserver and etcd by moving their manifests out of
   `/etc/kubernetes/manifests/` — **to somewhere outside that directory**. The
   kubelet parses every non-hidden file there, so a manifest "moved aside" but
   left in place still runs.
3. Restore into a fresh directory:
   ```bash
   etcdutl snapshot restore etcd-<ts>.db --data-dir=/var/lib/etcd-restored
   ```
4. Move the old data dir aside and put the restored one at `/var/lib/etcd`.
5. Restore the PKI **before** starting the apiserver, from the `pki-<ts>.tar.gz`
   matching the snapshot: `tar xzf pki-<ts>.tar.gz -C /etc/kubernetes`. Skipping
   this is the difference between a cluster that comes back and one that holds
   the right data while nothing can authenticate.
6. Move the manifests back. The kubelet restarts etcd and the apiserver against
   the restored data.
7. If encryption at rest is on, the restored data is still ciphertext — the
   apiserver needs the same key from `inventory/vault/etcd_encryption.yml` to
   read it. Restoring onto a rebuilt control plane means running the encryption
   playbook with that vault file **before** expecting Secrets to be readable.

You can rehearse step 3 without touching anything live: restore a snapshot to a
scratch `--data-dir` and confirm it produces a `member/` subdirectory. That is
worth doing occasionally — it is the only check that proves a snapshot is
genuinely restorable rather than merely well-formed.
## Longhorn Host Preparation

Longhorn is deployed by GitOps from `homelab-infra` (`apps/longhorn`), but it
depends on things that live below Kubernetes and cannot be expressed as a
manifest. `playbooks/longhorn-prereqs.yml` does those:

```bash
ansible-playbook -i inventory/hosts.yml playbooks/longhorn-prereqs.yml
```

Run it **before** syncing the Longhorn app. Skipping it does not produce a
clear error — the CSI plugin starts happily and volumes simply never attach,
which surfaces as pods stuck in `ContainerCreating` with nothing obvious in the
logs. Safe to re-run; the only service it starts is `iscsid`, and it never
touches the API server.

What it does:

- Installs `open-iscsi` (Longhorn attaches every volume as an iSCSI target on
  the node) and `nfs-common` (needed for ReadWriteMany volumes and an NFS
  backup target — neither in use yet, installed now so enabling either later
  is not a second round of host changes).
- Loads `iscsi_tcp` **and persists it** via `/etc/modules-load.d`. A node that
  silently loses iSCSI across a reboot takes its Longhorn volumes with it.
- Enables and starts `iscsid`.
- **Blacklists Longhorn's devices from `multipathd`** where multipath-tools is
  installed. multipathd claims those block devices out from under Longhorn; the
  symptom is volumes failing to mount or mounting and then corrupting, with
  errors about the device being busy. Only the control plane has the package
  here, but a node that gains it later would otherwise break quietly.
- Labels which nodes may host Longhorn disks.

### Why the control plane holds no data

`longhorn_storage_nodes` in `inventory/group_vars/all.yml` lists only the two
Pis. The control plane is a 7 GB VM on a 64 GB virtual disk, against
400–860 GB of SSD on the Pis, so hosting replicas there would fill the disk
that etcd and the API server depend on. Longhorn's own components still run on it; only
the storage is kept off.

The node labels drive Longhorn's `createDefaultDiskLabeledNodes` setting. Nodes
that should not hold data are labelled `false` rather than left unlabelled —
both behave the same today, but the explicit value makes the intent legible to
whoever later wonders why the control plane has no disk.

## CI Disk

The org's GitHub Actions runners (homelab-infra `apps/arc-runners-org`) run
Docker-in-Docker jobs that pull images and write build output. On the Pis that
all landed on the same USB-attached SSD as root, container images and Longhorn
replicas, and queued it (`NodeDiskIOSaturation` on gpio, 2026-12-12). gpio now
has an NVMe drive on its PCIe slot for CI alone, and
`playbooks/ci-disk.yml` (also in `main.yml`'s chain) prepares it:

```bash
ansible-playbook -i inventory/hosts.yml playbooks/ci-disk.yml --limit pi5-gpio
```

- Runs on workers that set `ci_disk_device` in `inventory/host_vars/`, today
  only `pi5-gpio` (`/dev/nvme0n1`).
- Formats the drive ext4 (label `ci`) **only if it has no filesystem**, and
  mounts it at `/var/lib/ci` with `nofail`, so a dead drive does not stop the
  Pi booting.
- Writes `/var/lib/ci/.ci-disk` onto the mounted drive. homelab-infra's
  `ci-local` provisioner checks for that file before creating a runner
  volume, so if the drive is missing or unmounted, runner pods wait in
  `Pending` instead of writing to the root SSD.
- Adds `dtparam=pciex1` to `/boot/firmware/config.txt`. The Pi 5 only powers
  its PCIe connector by itself for a HAT+ with an EEPROM, and the GeeekPi N04
  has none. It's read at boot, and the play never reboots.
- If the drive is not fitted yet, it says so and changes nothing else.

Fitting the drive, in order:

1. Run the playbook once (`--check --diff` first). It adds the PCIe line.
2. `kubectl drain gpio.k8s.internal --ignore-daemonsets --delete-emptydir-data`,
   then `sudo poweroff` on gpio and unplug it.
3. Fit the N04 and the drive, plug in, and let it boot.
4. On gpio, `lspci` lists a "Non-Volatile memory controller" and `lsblk`
   shows `nvme0n1`.
5. Run the playbook again. It formats and mounts the drive and writes the
   marker. A third run reports `changed=0`.
6. `kubectl uncordon gpio.k8s.internal`.

Before relying on a new drive, check it is healthy on the Pi 5's PCIe link:
`lspci` lists a "Non-Volatile memory controller", `lsblk` shows `nvme0n1`, and
after writing and reading back a few GB, `dmesg` shows no `nvme`, `pcie` or
`AER` errors.

## GPU Worker

`gpu-worker` (`gpu.k8s.internal`, Proxmox VM 201, Ryzen 5800X with a 3080 Ti
to be passed through later) is the cluster's first **amd64** node and its
first worker that is not a Pi. It runs Ubuntu 24.04 rather than 26.04
because the NVIDIA GPU Operator support matrix does not list 26.04 yet.
Tracked in issue #57.

It goes through the same `main.yml` as the Pis, with four differences:

- **Tainted at registration.** `kubelet_register_taints` in
  `inventory/group_vars/gpu.yml` (`dedicated=gpu:NoSchedule`) is written to
  `/etc/default/kubelet` as `--register-with-taints` by `k8s_worker` *before*
  `kubeadm join`. The Node therefore never exists untainted. Running
  `kubectl taint` after the join would leave a window in which arm64-only
  images could be scheduled there and fail with `exec format error`. The role
  then reads the Node back and fails if the taint is missing.
  `kubelet-reservations.yml` writes the same flag alongside
  `--hostname-override`, so the two writers of that file never disagree.
- **Name checked before the join.** `k8s_node_name` in
  `inventory/host_vars/gpu-worker.yml` must equal the VM's hostname, or the
  join is refused. Node names cannot be changed after a join.
- **No Pi-only plays.** The Pi MOTD and xRDP/colord now target the
  `raspberry_pi` group instead of `workers`.
- **No Longhorn storage.** It is listed in `longhorn_non_storage_nodes`
  because it is meant to sleep on demand, and replicas there would leave volumes
  degraded every time it sleeps. Run `longhorn-prereqs.yml` only after the node
  has joined: its labelling task fails on a node name the API has not seen.

### Storage on the GPU worker

The GPU worker **cannot mount Longhorn volumes**, and this is intended.
`longhorn-manager`, `longhorn-csi-plugin` and the engine-image DaemonSets do
not tolerate `dedicated=gpu`, so none of them run there, and no Longhorn Node
exists for it. Leave it that way:

- **Replicas** there would leave volumes degraded every time the node sleeps,
  and Longhorn would rebuild them on every wake-up.
- **Attaching** a volume there without replicas is also fragile. Every PV here
  is RWO, and a Longhorn volume's engine runs on the node that uses it. If the
  VM shuts down with a volume attached, the volume stays stuck to a node that
  is gone until Kubernetes clears it, which takes minutes and sometimes a
  manual step. Every shutdown would need a careful drain first.
- **Speed.** Reads would cross the network to the Pis' SSDs. Pulling several
  GB of model weights that way on every wake-up is slow.

What to use instead:

- **Model weights and caches** go on the VM's own disk, through a `hostPath`
  or a local-path StorageClass. Shutting the VM down keeps that disk; only a
  `qm rollback` wipes it, which is fine for a cache. The VM has a second
  500 GB disk (`scsi1`) for this, mounted at `/var/lib/models` by
  `roles/gpu_node` (ext4, `nofail`), so a full model cache cannot fill `/`
  under the kubelet and containerd.
- **Data that matters** (results, fine-tunes) goes to something that stays
  up, reached through a Service or object storage, not a volume mounted on
  this node.

**Watch for the default StorageClass.** `longhorn` is the cluster default,
with `Immediate` binding. A chart scheduled onto the GPU worker that creates a
PVC without naming a class gets a Longhorn volume, and its pod then sits in
`ContainerCreating` because the volume cannot attach there. Always set
`storageClassName` explicitly for GPU workloads.

Pods that should run there need both a toleration and a selector. The taint
only keeps other pods off; it does not attract these ones:

```yaml
tolerations:
  - key: dedicated
    operator: Equal
    value: gpu
    effect: NoSchedule
nodeSelector:
  node-role.kubernetes.io/gpu: ""
```

### GPU passthrough and driver

Issue #60. The two 3080 Tis are passed through whole, and the driver is
installed on the VM by Ansible, not by the GPU Operator.

**Proxmox host (done by hand, once).** `pve` boots with GRUB, and IOMMU is on
by default on this AMD board. The two cards (both `10de:2208`, RTX 3080 Ti)
sit at `07:00.0` and `08:00.0`, each with an HD-audio function (`10de:1aef`)
at `.1`. They sat at `0c:00` before a 2026-12-15 BIOS reset renumbered the
bus; see [docs/troubleshooting.md](docs/troubleshooting.md).

- `/etc/modprobe.d/vfio.conf` binds them to `vfio-pci` (`ids=10de:2208,10de:1aef`,
  with softdeps ahead of `snd_hda_intel` and `nouveau`). The binding is by
  device ID, so it survives the cards' PCI addresses moving. vfio modules
  are loaded from `/etc/modules`.
- `GRUB_CMDLINE_LINUX_DEFAULT` adds `iommu=pt initcall_blacklist=sysfb_init`.
  The 5800X has no iGPU, so the passed-through cards are the host's only
  displays. The
  sysfb blacklist stops the firmware framebuffer from holding its BAR, and
  as a result the host's own screen is blank after GRUB. Manage `pve` over
  SSH or the web UI.
- VM 201 was already `machine: q35` and `bios: ovmf` with
  `pre-enrolled-keys=0` (no Secure Boot), so no firmware change was needed.
  It has `hostpci0: 0000:07:00,pcie=1` and `hostpci1: 0000:08:00,pcie=1`,
  `memory: 49152` (no balloon), `cores: 8` and `scsi1: local-lvm:500`.
- Passthrough pins all 48 GB of the VM's RAM while it runs. A VM with a
  `hostpci` device cannot be live-migrated or snapshotted with RAM state.
  Disk-only snapshots still work.

**In the VM (`roles/gpu_node`, run by `main.yml` on the `gpu` group).**

- Ubuntu's `nvidia-headless-580-server-open` and `nvidia-utils-580-server`,
  built with DKMS, pinned by `gpu_node_nvidia_version` and held. DKMS rather
  than Ubuntu's precompiled modules: those follow whatever 580 point release
  is current, so with the userspace held, a kernel upgrade would leave no
  matching module.
- NVIDIA Container Toolkit `1.20.2-1` from NVIDIA's repo, held.
- Persistence mode and a 280 W power limit on every GPU, reapplied on each
  boot. See [GPU power limit](#gpu-power-limit).
- **containerd has one writer per file.** `k8s_common` owns
  `/etc/containerd/config.toml`. The NVIDIA runtime lives in
  `/etc/containerd/conf.d/99-nvidia.toml`, which containerd 2.x's generated
  config already imports. The role asserts the import is there instead of
  editing `config.toml`, and it never runs `nvidia-ctk runtime configure`,
  because that also edits `config.toml`. `nvidia` is not the default
  runtime: GPU pods select it with `runtimeClassName: nvidia`.
- The `node-role.kubernetes.io/gpu=""` label, set through the API from the
  control plane. NodeRestriction rejects `node-role.*` labels from a kubelet.
- The `gpu` group has its own `kubelet_reservations` in
  `inventory/group_vars/gpu.yml`, sized for 48 GB: 2.5 GiB reserved and 1 GiB
  hard eviction.
- Kubelet graceful node shutdown (`shutdownGracePeriod: 60s`, 20s of it for
  critical pods) and logind's `InhibitDelayMaxSec` to match. See
  [Graceful node shutdown](#graceful-node-shutdown) below.

**GPU Operator (homelab-infra#93).** Install it with `driver.enabled=false`
and `toolkit.enabled=false`. The operator's driver container would rebuild
the driver on every wake (#61), and its toolkit container would edit
`config.toml`. Its support matrix does not list GeForce cards.

Check from the VM:

```bash
nvidia-smi
```

Bring-up, from a clean snapshot:

```bash
ansible-playbook main.yml -i inventory/hosts.yml --limit gpu --check --diff
```

```bash
ansible-playbook main.yml -i inventory/hosts.yml --limit gpu
```

If the card ever stops showing up on the node after host-side maintenance,
a BIOS reset can renumber the PCI bus and orphan the VM's `hostpci` address
— see
[docs/troubleshooting.md](docs/troubleshooting.md).

### GPU power limit

`roles/gpu_node` caps every NVIDIA GPU in the VM at
`gpu_node_power_limit_watts` (default **280 W**, in
`roles/gpu_node/defaults/main.yml`) and turns on persistence mode.

**Why 280 W.** The 3080 Ti allows 100–450 W and ships at 400 W. Measured in
November 2026 with llama-server serving Qwen3.6-35B-A3B, a 78K-token benchmark
peaked at 212 W and averaged 39 W, at 65 °C at most; idle is about 23 W.
Token generation is bound by memory bandwidth, not by the cores, so 280 W
sits well above the measured peak and costs little or no throughput. The
real reason is the second 3080 Ti planned for this VM: two cards at 400 W,
plus their transient spikes, could trip the PSU (homelab-infra#97 also has
checking PSU headroom before that card goes in).

**How it is applied.** `nvidia-smi -pl` is lost on every reboot and driver
reload, and this VM powers off when idle and boots on demand
([ADR 0001](docs/adr/0001-gpu-worker-sleep-wake.md)). So the role installs a
oneshot unit, `gpu-power-limit.service`, that runs on every boot after the
`nvidia` module loads and before the kubelet:

1. It enables the packaged `nvidia-persistenced` daemon, when the driver
   ships one. Because Ubuntu's unit can start the daemon with
   `--no-persistence-mode`, the script then checks each card and falls back
   to `nvidia-smi -pm 1` where persistence is still off.
2. For **every GPU `nvidia-smi` lists**, it reads the card's min and max
   limit and runs `nvidia-smi -i <n> -pl <watts>`. A second card is covered
   without any change here. A card whose range does not contain the limit is
   left alone, and the unit fails, so the problem shows in
   `systemctl --failed`.

The role checks the same range before writing anything, restarts the unit
when the script or the wattage changes (safe on a running card, no reboot
needed), and asserts that every card reports the limit and `Enabled`. The
unit is ordered before the kubelet but not required by it, so a failed cap
does not take the node out of the cluster.

To change the limit, set `gpu_node_power_limit_watts` (for example in
`inventory/group_vars/gpu.yml`) and run the role:

```bash
ansible-playbook main.yml -i inventory/hosts.yml --limit gpu --check --diff
```

```bash
ansible-playbook main.yml -i inventory/hosts.yml --limit gpu
```

Check from the VM:

```bash
nvidia-smi -q -d POWER | grep -E 'Current Power Limit|Persistence'
```

```bash
nvidia-smi --query-gpu=index,power.limit,persistence_mode --format=csv
```

```bash
systemctl status gpu-power-limit.service
```

### Sleep and wake on demand

Live since 2026-12-02. The controller is
[biwbass/gpu-power](https://github.com/biwbass/gpu-power), deployed from
homelab-infra `apps/gpu-power`. The decision is in
[docs/adr/0001-gpu-worker-sleep-wake.md](docs/adr/0001-gpu-worker-sleep-wake.md)
(issue #61). In short:

- **The inference server scales between 0 and 1.** KEDA and its HTTP add-on
  do the scaling, and hold requests while it starts from cold.
- **`gpu-power` controls the power.** It is a small controller that runs on
  the Pis. It starts VM 201 through the Proxmox API when a GPU pod is Pending.
  When the node is idle, it cordons and drains it, checks the result, then
  calls the API's `shutdown`, never `stop`.
- **Its Proxmox token is limited.** It has `VM.PowerMgmt` and `VM.Audit` on
  `/vms/201`, plus `Sys.PowerMgmt` on the node and `VM.Audit` on `/vms` for
  host power-off (ADR 0003). The secret is in OpenBao.
- **The Node is kept while the VM is off.** It stays cordoned and labelled
  `power.homelab.internal/state=asleep`. Its DaemonSet pods stay bound to it,
  shown as not ready.
- **Alerts for planned sleep are handled at the source.** The sleeping node's
  scrape targets are dropped, and three kube-state-metrics rules are replaced
  with copies that skip an asleep node. There are no silences.

Assume nothing about the node staying up. For maintenance on the VM, set the
annotation `power.homelab.internal/hold=awake` on the Node first.

**The host powers off too.** Decided in
[docs/adr/0003-gpu-host-power-off-wake-on-lan.md](docs/adr/0003-gpu-host-power-off-wake-on-lan.md).
Once the VM has been asleep for 30 minutes and no other guest runs, gpu-power
shuts down the Proxmox host as well, and wakes it with Wake-on-LAN when GPU
work arrives. Its grants are set by `playbooks/proxmox-host.yml`; see [Proxmox host](#proxmox-host) below.

### Graceful node shutdown

The backstop for a shutdown that does not come from `gpu-power`, such as
Shutdown pressed in the Proxmox UI or `qm shutdown 201` (ADR 0001, section 2;
issue #65). `roles/gpu_node` sets `shutdownGracePeriod` and
`shutdownGracePeriodCriticalPods`
(`gpu_node_shutdown_grace_seconds`, `gpu_node_shutdown_grace_critical_seconds`)
in the kubelet drop-in
`/etc/kubernetes/kubelet.conf.d/60-graceful-shutdown.conf` (ADR 0002), and
writes `/etc/systemd/logind.conf.d/zz-kubelet-graceful-shutdown.conf` with
`InhibitDelayMaxSec` set to the same period. logind's default is 5s, and
Ubuntu's `unattended-upgrades` ships a drop-in that sets 30s. Either one cuts
the grace period short, and the kubelet then starts without graceful shutdown
at all ("Failed to start node shutdown manager"). logind applies drop-ins from
`/etc`, `/run` and `/usr/lib` in file-name order, so the `zz-` prefix makes
this one win. To see which file wins:

```bash
systemd-analyze cat-config systemd/logind.conf
```

On shutdown the kubelet holds the machine for up to 60s: it marks the Node
`NotReady` with "node is shutting down", terminates ordinary pods first, then
critical ones in the last 20s. Whatever shuts the VM down must wait longer than
that. The Proxmox UI and `gpu-power` both wait 180s; don't pass `--forceStop`.

The role checks that the kubelet holds the lock. To look by hand, on the VM:

```bash
systemd-inhibit --list
```

Expect a `kubelet` entry for `shutdown` in mode `delay`.

To test the whole path, run a throwaway pod that tolerates the taint and logs
its own SIGTERM, then from the Proxmox host:

```bash
qm shutdown 201 --timeout 180
```

The Node should show `NotReady` with "node is shutting down", and the pod
should end with its normal termination (exit 143 after `SIGTERM`), not as
killed. Start the VM again afterwards with `qm start 201`.

The drop-in is read only with `--config-dir`, which
`kubelet-reservations.yml` writes to `/etc/default/kubelet`. On an
already-joined node, run that playbook first; the role fails with a clear
message if the flag is missing.

### Proxmox host

`playbooks/proxmox-host.yml` (role `roles/proxmox_host`) sets up the Proxmox
host `pve` that runs VM 201. Everything on it is now in the play except the
BIOS and the API tokens' secrets. The host is in the `proxmox` inventory
group. `main.yml` never touches it.

```bash
ansible-playbook -i inventory/hosts.yml playbooks/proxmox-host.yml --check --diff -K
```

```bash
ansible-playbook -i inventory/hosts.yml playbooks/proxmox-host.yml -K
```

It logs in as you (`ssh pve`) and uses sudo, so `-K` asks for your sudo
password. A fresh host has no sudo and no user yet, so its first run is
different (see "On a rebuilt host" below).

**What it manages, in order:**

- **Your login.** `proxmox_host_admin_user`, with the key in
  `proxmox_host_admin_pubkey_file` (`~/.ssh/id_ed25519.pub`, the one you
  already use for `pve`), in the `sudo` group. sudo asks for your password:
  unlike the cluster nodes, there's no passwordless rule, and the play
  removes one if it finds it. The play never sets or sees the password.
  Root login over SSH is turned off with
  `PermitRootLogin no` in `/etc/ssh/sshd_config.d/00-no-root-login.conf`. The
  play does that only when it got in as a non-root user through sudo, so the
  same way in still works afterwards. It then checks the setting sshd
  actually uses. Proxmox's own `root@pam` web login is separate and
  untouched.
- **GPU passthrough** ([GPU passthrough and driver](#gpu-passthrough-and-driver)).
  `/etc/modprobe.d/vfio.conf`, the vfio modules in `/etc/modules` and
  `GRUB_CMDLINE_LINUX_DEFAULT` (`proxmox_host_grub_cmdline`, the whole
  value). A change rebuilds the initramfs and `grub.cfg`, then ends with a
  reminder to reboot. The play never reboots the host, because that takes
  the GPU node down too. With nothing pending, it checks that every NVIDIA
  function is on `vfio-pci`.
- **Networking.** `/etc/network/interfaces` from `proxmox_host_bridges`: one
  bridge per onboard port, and `ethtool -s <port> wol g` on each port in
  `proxmox_host_wol_ports`. The management bridge's address and the gateway
  are copied from the running host's facts, so they never appear in this
  repo and the play can't move the host to another address. The file is
  syntax-checked by ifupdown2 before it's written, then applied with
  `ifreload -a` (`proxmox_host_network_apply: false` leaves that to you).
  Port names follow the board: after a board swap, check `ip -br link` and
  fix `proxmox_host_bridges` first. The play stops if a port is missing.
- **API users, roles and ACLs.** `proxmox_host_api_users`:
  - `gpu-power@pve` (ADR 0001 "Proxmox API token", ADR 0003 section 5), with
    `K8sGpuPower` on `/vms/201`, `K8sGpuHost` on `/nodes/pve` and
    `K8sGuestAudit` on `/vms`. Its token is privilege-separated, so every
    grant goes to the user and to the token.
  - `certpush@pve`, which OPNsense's ACME client uses to upload the
    certificate, with `CertUpload` on `/nodes/pve`.

  Each piece is read first and changed only if it's missing or different.
- **The API certificate, checked only.** OPNsense pushes the
  `*.jordanthomas.site` wildcard. The play fails if
  `/etc/pve/local/pveproxy-ssl.pem` is self-signed, doesn't cover
  `proxmox_host_api_cert_names`, or expires within 14 days. Any of those
  means the push has stopped.
- **VM 201.** If the VM exists, the play compares its config with
  `proxmox_host_gpu_vm_settings` and the GPU addresses in
  `proxmox_host_gpu_pci`, then runs `qm set` with only what differs.
  `hostpci` entries it doesn't expect are removed. `net0` keeps its MAC.
  `ipconfig0` and `nameserver` are built when the play runs: the address is
  the VM's DNS name as the host resolves it, and the prefix and gateway are
  the host's. Disks are checked, never resized or removed. Hardware changes
  wait for the VM's next start. A changed cloud-init setting gives the VM a
  new instance ID, so its next boot re-runs first-boot modules and makes new
  SSH host keys.

  If the VM is missing, the play builds it, stopped. It uses the Ubuntu
  24.04 cloud image (`ubuntu_cloud_image_release` and its checksum in
  `inventory/group_vars/all.yml`), an imported root disk grown to
  `proxmox_host_gpu_vm_root_size`, a new 500 GB models disk, an EFI disk
  without Secure Boot keys, the cloud-init drive and your SSH key. The
  vendor snippet `/var/lib/vz/snippets/base-vendor.yaml` installs the guest
  agent. It's kept byte for byte as the live VM's, because a change could
  give that VM a new cloud-init instance ID and new SSH host keys. So it
  doesn't fix the short hostname: on a new VM, write
  `prefer_fqdn_over_hostname: true` to
  `/etc/cloud/cloud.cfg.d/99-fqdn-hostname.cfg`, set the hostname, and check
  `uname -n` ([the node-name trap](#the-node-name-trap)). The play prints
  these steps. Then run `main.yml --limit gpu`.
- **Case fans that follow the GPU temperature**
  ([ADR 0004](docs/adr/0004-case-fans-follow-gpu-temperature.md), steps
  2–7). lm-sensors, `nct6775`, fan2go (`fan2go_version` and
  `fan2go_sha256` in `inventory/group_vars/all.yml`), the
  `vm-gpu-temp` scripts, the poller and fan2go units, and
  `/etc/fan2go/fan2go.yaml`. The config is checked with
  `fan2go config validate` before it's written. The channels in
  `proxmox_host_fans` are this board's, so the play refuses any board other
  than `proxmox_host_fan_board_name`.

**The first run on the live host.** These files were written by hand, so
expect the first `--check --diff` to differ in comments and layout. A change
to `vfio.conf` or `/etc/modules` rebuilds the initramfs and asks for a
reboot, even when the binding itself is the same. Read the GRUB line in the
diff carefully: the play sets the whole value. After that, a second run must
report `changed=0`.

**On a rebuilt host:**

1. Install Proxmox with the management address on `vmbr0`.
2. The first run goes in as root, because there's no sudo and no user yet.
   Copy your key to root (this asks for root's password), then run the play
   with `proxmox_host_bootstrap`:

   ```bash
   ssh-copy-id root@pve.internal
   ```

   ```bash
   ansible-playbook -i inventory/hosts.yml playbooks/proxmox-host.yml -u root -e proxmox_host_bootstrap=true
   ```

   That run installs sudo, makes your user with your key, and does everything
   else as root. It leaves root SSH login on. Your user has no password yet,
   so set one, still as root:

   ```bash
   ssh -t root@pve.internal passwd jordanthomas
   ```

   Check that `ssh pve` works and `sudo -v` takes your password, then run
   the `-K` command. That run, as you, turns root login off.
3. Set `proxmox_host_fan2go_enabled: false` for the first run. fan2go's first
   start stops and ramps each fan to measure it, so start it with the VM
   stopped and the host idle (ADR 0004, step 7), then set it back to `true`.

There are no vzdump backups of VM 201, so a rebuild builds it from scratch
and rejoins it to the cluster.

#### Still done by hand

1. **The BIOS.** These settings:
   - IOMMU on, Wake-on-LAN on, and ErP off (it cuts standby power to the NIC).
   - Chassis fan headers in PWM mode, with Q-Fan left on for `CPU_FAN` and
     the pumps.
   - "Restore on AC power loss" is still unchecked (homelab-infra#126).

   **Keep a copy on the USB key.** A BIOS update or a CMOS reset wipes these
   settings, and an update usually clears the profiles saved on the board
   too. In the BIOS, open Tool → ASUS User Profile, then use "Save to
   USB" (or "Save Profile to USB") onto the FAT32 key left in the host. Save
   again after every BIOS change. To restore, use "Load from USB" in the
   same place. A profile usually loads only on the BIOS version that saved
   it, so after an update check the settings above by hand, then save a new
   profile.

2. **API token secrets.** `pveum` prints a token's secret only once, so the
   play never creates tokens. It stops with the command to run, and with
   where the secret goes:
   - `gpu-power@pve!controller`: OpenBao, for gpu-power's `ExternalSecret`
     (homelab-infra `apps/gpu-power`).
   - `certpush@pve!acme` (not privilege-separated): OPNsense's ACME
     automation for Proxmox VE.

   Never put a secret in a file. Then run the play again for the token's
   ACLs, and check them:

   ```bash
   pveum user permissions 'gpu-power@pve!controller'
   ```

   Expect `/vms/201` with `VM.Audit` and `VM.PowerMgmt`, `/nodes/pve` with
   `Sys.PowerMgmt`, `/vms` with `VM.Audit`, and nothing else.

3. **Reachability from the cluster.** gpu-power runs on a Pi. Check from a
   throwaway pod pinned to a Pi:

   ```bash
   kubectl run pve-reach --rm -it --restart=Never --image=curlimages/curl \
     --overrides='{"spec":{"nodeSelector":{"kubernetes.io/arch":"arm64"}}}' \
     -- curl -sS -o /dev/null -w '%{http_code}\n' https://<proxmox-domain>:8006/api2/json/version
   ```

   There's no `-k`, so this checks what the controller needs. A `401` means
   it works: the domain resolves, the port is open, the certificate verifies,
   and the API answered with no token. A resolve error means the cluster's
   DNS doesn't know the domain. A certificate error means the name doesn't
   match the certificate. A timeout means a firewall or VLAN rule is in the
   way.

## Control-Plane Taint

The control plane carries
`node-role.kubernetes.io/control-plane:PreferNoSchedule`: the scheduler puts
pods on the workers when it can, and still uses the control plane when it can't.
`kubeadm init` sets the stricter `NoSchedule`, which `main.yml` replaces. The
workers are too small to take everything that runs there, and the DaemonSets
without a toleration (Longhorn, the gateway) would not come back after a
restart.

A soft taint moves nothing that is already running.

## CoreDNS Placement

Every pod resolves names through the two CoreDNS replicas, so they must not
share a node. kubeadm gives them only a *preferred* anti-affinity, which the
scheduler ignores when one node is the better fit. With gpio cordoned, both
replicas moved to `ml`, and when `ml` overloaded, DNS failed for the whole
cluster (bootstrap-device#114).

`roles/k8s_control_plane/tasks/coredns.yml` adds a topology spread:
`maxSkew: 1` across `kubernetes.io/hostname`, with `DoNotSchedule` and
`nodeTaintsPolicy: Honor`. `maxSkew` limits the difference in replica
count between eligible nodes, so while two or more are eligible, each gets
one replica. The GPU worker doesn't count, because its taint isn't
tolerated, and neither do cordoned nodes. The control plane does count,
because its taint is soft. So with one worker cordoned, the replicas run on
the other worker and the control plane. Only if a single eligible node is
left do both replicas run on it.

kubeadm owns the Deployment, and `kubeadm upgrade apply` re-renders it
without the spread. The task runs from `main.yml` and again in the Verify
play of `playbooks/kubernetes-upgrade.yml`. Applying it changes the pod
template, so CoreDNS rolls once, one replica at a time.

To apply it on its own, check first, then run:

```bash
ansible-playbook -i inventory/hosts.yml main.yml --limit control_plane --tags coredns --check --diff
```

```bash
ansible-playbook -i inventory/hosts.yml main.yml --limit control_plane --tags coredns
```

## CoreDNS Registry Rewrite

Pods resolve `registry.jordanthomas.site` to the gateway's ClusterIP Service
(`nginx-gateway-nginx` in `gateway`), not to its LAN LoadBalancer address.
Cilium runs without kube-proxy replacement, so an egress NetworkPolicy sees a
LoadBalancer address as a plain LAN address, not as the gateway pods. With the
rewrite, the CI runners' policy can allow the gateway by label without naming
any address (biwbass/homelab-infra#293, bootstrap-device#116). TLS doesn't
change: clients still send `registry.jordanthomas.site` as SNI. Image pulls by
containerd use the node's resolver and still go to the LAN address.

`roles/k8s_control_plane/tasks/coredns.yml` keeps a marked block in the
kubeadm-owned `coredns` ConfigMap, after `errors` in the `.:53` server block:

```text
rewrite stop {
    name exact registry.jordanthomas.site nginx-gateway-nginx.gateway.svc.cluster.local
    answer auto
}
```

`answer auto` puts the original name back in the answer, so clients see
`registry.jordanthomas.site`. Other names under `jordanthomas.site` go to
upstream DNS as before. To add one, extend
`k8s_control_plane_coredns_gateway_names` in the task, but only for names the
gateway serves.

The task replaces the block between its markers on every run, so it is a
no-op once in place. It stops with an error if the Corefile no longer starts
with `.:53 {` then `errors`. Like the topology spread, it runs again after
`kubeadm upgrade apply`. CoreDNS's `reload` plugin picks up the change within
about a minute, with no restart. Apply it with the same `--tags coredns`
commands as in "CoreDNS Placement".

To check it from a pod (the answer should be the Service's ClusterIP):

```bash
kubectl run dnscheck --rm -it --restart=Never --image=busybox:1.37 -- nslookup registry.jordanthomas.site
```

## Dell Worker

`dell-worker` (`dell.k8s.internal`) is a Dell Latitude 7400 laptop: amd64, 16 GB,
Ubuntu 26.04, wired through a USB Ethernet adapter. It is meant for the
monitoring stack, to take load off the Pis. The hand steps (BIOS, network,
installing Ubuntu) are in issue #130.

Once `uname -n` on it prints exactly `dell.k8s.internal`:

```bash
# 1. Only if sudo asks for a password
ansible-playbook -i inventory/hosts.yml playbooks/passwordless-sudo.yml -K --limit dell-worker

# 2. Prepare it and join it
ansible-playbook -i inventory/hosts.yml main.yml --limit dell-worker

# 3. After it has joined
ansible-playbook -i inventory/hosts.yml playbooks/kubelet-reservations.yml --limit dell-worker
ansible-playbook -i inventory/hosts.yml playbooks/longhorn-prereqs.yml --limit 'dell-worker:control_plane'
```

- **It joins tainted,** with `dedicated=setup:NoSchedule`
  (`inventory/host_vars/dell-worker.yml`), so ordinary pods stay off until their
  images are known to have an amd64 build. Longhorn's pods don't tolerate the
  taint either, so nothing with a Longhorn volume can run there until it is off.
- **It stores no Longhorn data** for now (`longhorn_non_storage_nodes`).
- **It never sleeps,** and ignores its lid (`playbooks/laptop.yml`).

When the images are checked, delete `kubelet_register_taints` from its host_vars,
run `kubelet-reservations.yml` again, and take the taint off:

```bash
kubectl taint node dell.k8s.internal dedicated=setup:NoSchedule-
```

## Kubelet Resource Reservations

The control plane global-OOM'd and the kernel killed `cilium-operator`:

```
kubelet invoked oom-killer: ... global_oom
Out of memory: Killed process 31452 (cilium-operator)
```

`constraint=CONSTRAINT_NONE` means the whole node ran out of memory, not a
container exceeding its own limit. The cause was accounting, not capacity:
memory *requests* on that node totalled 410Mi while real usage was ~2.2 GB, so
the scheduler believed the node was nearly empty. Nothing was reserved for
systemd, sshd, the kubelet or containerd, and no eviction thresholds were set,
so the node had no way to shed load — the kernel's OOM killer acted instead and
picked a victim arbitrarily.

```bash
ansible-playbook -i inventory/hosts.yml playbooks/kubelet-reservations.yml
```

Reservations shrink `allocatable` so the scheduler stops overcommitting, and
eviction thresholds let the kubelet evict a pod *gracefully* before the kernel
kills one at random. Adding RAM alone does not fix this — it only moves the
cliff.

Values live in `inventory/group_vars/all.yml`. The Pis are ~8 GB / 4 cores and
the control-plane VM 12 GB / 4 cores, close enough that one set applies to all
three: roughly 1 GB held back plus a 500Mi hard
eviction headroom. Afterwards each node reports allocatable about 1524Mi below
capacity, and 3600m of CPU instead of 4.

Runs one host at a time — restarting every kubelet at once would take all three
NotReady together, and that includes the only control plane. Restarting a
kubelet does not stop running containers.

### Where the settings live

In a kubelet drop-in, `/etc/kubernetes/kubelet.conf.d/50-reservations.conf`,
read through `--config-dir` in `/etc/default/kubelet`. They are **not** in
`/var/lib/kubelet/config.yaml`. They used to be, and the 1.31→1.36 upgrade
wiped them on the control plane and both Pis: `kubeadm upgrade` regenerates
that file from the cluster's `kubelet-config` ConfigMap. kubeadm never touches
the drop-in directory, so nothing has to be re-applied after an upgrade. The
decision is in
[docs/adr/0002-kubelet-config-drop-ins.md](docs/adr/0002-kubelet-config-drop-ins.md).

Check a node from the API, without logging in:

```bash
kubectl get nodes -o custom-columns='NAME:.metadata.name,CAPACITY:.status.capacity.memory,ALLOCATABLE:.status.allocatable.memory'
```

Allocatable should be about 1.5Gi below capacity on the Pis and the control
plane, and about 3.5Gi below on the GPU worker. A gap of about 100Mi means the
reservations are not applied.

### The node-name trap

The playbook pins each kubelet to the name it was joined as, via
`--hostname-override` in `/etc/default/kubelet`, and this is **not** optional
housekeeping.

The kubelet defaults to `uname -n` for the name it registers under. Both
workers here were joined as `pi5-gpio` / `pi5-ml`, then had their hostnames
changed to `gpio.k8s.internal` and `ml.k8s.interna`. A *running* kubelet keeps
its original identity, so nothing looked wrong for as long as they stayed up. A
*restarted* one tries to claim the new hostname and is rejected by the node
authorizer, because its client certificate says otherwise:

```
leases.coordination.k8s.io "gpio.k8s.internal" is forbidden:
User "system:node:pi5-gpio" can only access node lease with the same name
as the requesting node
```

The node then goes `NotReady` with *"Kubelet stopped posting node status"*. Any
restart triggers it — this playbook, a package upgrade, a reboot. The override
is set unconditionally, even where the hostname currently matches, so a future
rename cannot reintroduce it.

Note the correct name is read from the kubelet's client certificate CN, not
from the hostname or the inventory — the certificate is the identity it
actually authenticates as.

## OS Package Updates

Ubuntu's unattended-upgrades installs security updates on its own but never
reboots, so new kernels and libraries sit installed and not running.
`playbooks/os-patch.yml` does a full `apt-get dist-upgrade` on every
Kubernetes node, and reboots where needed. It works one node at a time,
control plane first, with a drain around each node.

```bash
ansible-playbook -i inventory/hosts.yml playbooks/os-patch.yml --check --diff
```

```bash
ansible-playbook -i inventory/hosts.yml playbooks/os-patch.yml
```

On each node it refreshes apt and lists the pending upgrades with a dry run.
A node with nothing pending and no reboot pending is left alone, without a
drain, so a second run reports `changed=0`. Otherwise it waits until no
Longhorn volume is degraded, drains the node, upgrades, reboots if needed,
waits for the kubelet and the node to be Ready, and uncordons it. The
uncordon runs even if a step fails.

- **Held packages stay where they are.** kubeadm, kubelet, kubectl and the
  NVIDIA driver are held, and `dist-upgrade` keeps them back. Kubernetes moves
  with [Kubernetes Version Upgrades](#kubernetes-version-upgrades), the driver
  with `gpu_node_nvidia_version`.
- **Reboots** follow `os_patch_reboot`: `auto` (default) when
  `/var/run/reboot-required` exists, or when the upgrade replaced a kernel,
  firmware, bootloader, libc or systemd package (Raspberry Pi OS doesn't
  reliably write that file); `always`; or `never`, which reports a pending
  reboot in the summary instead.
- **The control plane** gets an etcd snapshot first, when the helper from
  [etcd Snapshots](#etcd-snapshots) is installed. Its reboot takes the API
  server down for a few minutes. Workloads keep running.
- **The GPU worker** is skipped if it is asleep, without failing the run;
  wake it first to patch it. While it is patched, the playbook sets
  `power.homelab.internal/hold=awake` on the Node so gpu-power can't shut it
  down mid-run, and removes the annotation afterwards if it set it. After a
  reboot it checks `nvidia-smi -L`, since a new kernel needs the DKMS module
  rebuilt.
- **Not covered:** OS release upgrades, the Proxmox host and the Macs.

Use `--limit <host>` to patch one node. `os_patch_drain_timeout` (default
`300s`) and `os_patch_drain_extra_args` tune the drain.

## Kubernetes Version Upgrades

The cluster fell a long way behind — pinned at v1.31 while upstream had moved
on five minors. kubeadm refuses to skip a minor, so closing that gap is a
*sequence* of upgrades (1.31 → 1.32 → 1.33 → …), each the same order-sensitive
dance of packages, drains and kubelet restarts.
`playbooks/kubernetes-upgrade.yml` is that dance, done the same way every time.

```bash
# One minor per run:
#  1. confirm Cilium / kube-vip support the target minor
#  2. bump BOTH pins in inventory/group_vars/all.yml to the next minor only:
#        kubernetes_series:          "1.32"
#        kubernetes_package_version: "1.32.9-1.1"   # apt-cache madison kubeadm
ansible-playbook -i inventory/hosts.yml playbooks/kubernetes-upgrade.yml
#  3. repeat for the minor after that
```

The preflight play asserts the new series is exactly one minor above what the
API server reports and stops otherwise, so a two-minor jump in the pins fails
fast instead of halfway through. It also takes a pre-upgrade etcd snapshot
(via the helper from `etcd-snapshot-backup.yml`) and refuses to run if that
helper is not installed.

Order per run: `kubeadm upgrade apply` on the control plane, then
`kubeadm upgrade node` on each worker one at a time, with a cordon/drain and a
kubelet restart around every node. Every step is guarded on the version
actually observed, so a run that fails partway can be re-run and resumes where
it stopped.

`kubeadm upgrade` rewrites the `kube-apiserver` static pod manifest and keeps
only the flags it manages itself, which drops the `--encryption-provider-config`
that [etcd Encryption at Rest](#etcd-encryption-at-rest) adds out of band — the
new apiserver then can't read encrypted Secrets, never reports Ready, and the
drain hangs. The playbook re-applies that patch (idempotently, using the same
`kube-apiserver-encryption-patch.py`) right after `kubeadm upgrade` on the
control plane, whenever `/etc/kubernetes/enc/encryption-config.yaml` is present,
and waits for `/readyz` before draining.

The same regeneration also resets the control-plane components' metrics
endpoints to loopback, so the Verify play re-runs the
[Control-Plane Metrics Endpoints](#control-plane-metrics-endpoints) reconcile at
the end of every hop.

### Two things it does not do

- **Compatibility checks.** Cilium (`cilium_version`) and kube-vip
  (`kube_vip_version`) are pinned in
  `inventory/group_vars/control_plane/vars.yml` and upgraded separately. Each
  Kubernetes minor has a supported Cilium range; running a Cilium that
  predates the target Kubernetes is how the CNI breaks after an upgrade. Check
  the release notes and bump `cilium_version` *first* if needed — the playbook
  prints the current pins but cannot validate them.
- **Avoid an API outage.** With a single control-plane node,
  `kubeadm upgrade apply` restarts the static control-plane pods and etcd
  under itself, so the API server is briefly unavailable mid-run. Workloads
  keep running; `kubectl` and Argo CD reconciliation pause for a minute or
  two.

### Draining the Pi workers

The workers run Longhorn, which puts PodDisruptionBudgets on its
instance-manager pods to protect the last healthy replica of a volume. If a
worker drain blocks on one, the drain task times out. Make sure every volume
is healthy in the Longhorn UI before running, or scale the noisy workloads
down first. `k8s_upgrade_drain_timeout` (default `300s`) and
`k8s_upgrade_drain_extra_args` are the knobs if you need them.

## Control-Plane Metrics Endpoints

`kube-prometheus-stack` ships ServiceMonitors and `*Down` alerts for
`kube-controller-manager`, `kube-scheduler`, `kube-etcd` and `kube-proxy`, all
on by default. A stock `kubeadm init` — what this repo does — binds every one of
those metrics endpoints to `127.0.0.1`:

| component | flag / setting | default |
| --- | --- | --- |
| kube-controller-manager | `--bind-address` | `127.0.0.1` (:10257) |
| kube-scheduler | `--bind-address` | `127.0.0.1` (:10259) |
| etcd | `--listen-metrics-urls` | `http://127.0.0.1:2381` |
| kube-proxy | `metricsBindAddress` | `""` → `127.0.0.1:10249` |

Prometheus runs on a worker, so it can't reach any of them. The four targets
sit permanently down and fire `KubeControllerManagerDown`, `KubeSchedulerDown`,
`KubeProxyDown`, `etcdMembersDown` and — alarmingly — `etcdInsufficientMembers`
(*"insufficient members (0)"*), even with etcd perfectly healthy: that rule is
just `count(up{job="kube-etcd"})`, and nothing can scrape it.

```bash
ansible-playbook -i inventory/hosts.yml playbooks/control-plane-metrics-endpoints.yml
```

The playbook flips each bind address to `0.0.0.0` in the live static-pod
manifests (each pod restarts once; the API server is untouched and stays up
through the VIP) and writes the same intent into `configmap/kubeadm-config`
(`controllerManager` / `scheduler` / `etcd.local` `extraArgs`) and
`configmap/kube-proxy` (`metricsBindAddress`), so a later `kubeadm upgrade`
regenerates everything already correct. Idempotent and safe to re-run;
deliberately not in `main.yml`.

`:10257` and `:10259` keep kubeadm's authn/authz gate. etcd's `:2381` is
unauthenticated but serves metrics only — no key/value access — which is the
standard trade-off for this on a trusted LAN.

## containerd source per distribution

Each node runs its distribution's `containerd` package, except where
`k8s_common_containerd_from_docker` is set in host_vars. Those nodes get
`containerd.io` from Docker's apt repo, pinned and held:

| Node | Package | containerd |
|---|---|---|
| control plane (Ubuntu 26.04) | Ubuntu `containerd` | 2.2.2 |
| `gpu-worker` (Ubuntu 24.04) | Ubuntu `containerd` | 2.2.1 |
| `dell-worker` (Ubuntu 26.04) | Ubuntu `containerd` | 2.2.2 |
| `pi5-gpio` (Debian trixie) | Docker `containerd.io` | `containerd_package_version` (2.4.x) |
| `pi5-ml` (Debian trixie) | Docker `containerd.io` | `containerd_package_version` (2.4.x) |

The reason is **Kubernetes user namespaces** (`hostUsers: false`), which
Debian's containerd 1.7 cannot run. They let the privileged dind workloads on
the Pis map their root to an unprivileged host UID
(biwbass/bootstrap-device#106). Both Pis take containerd.io, so the CI runners
can use either one rather than being pinned to gpio.

The gap between 2.4.x on the Pis and 2.2.x on the Ubuntu nodes doesn't matter to
Kubernetes. Expect it, and don't "fix" it by moving the Ubuntu nodes.

- **Pins** are in `inventory/group_vars/all.yml`: `containerd_package_version`
  and `docker_apt_key_fingerprint`. The role fetches Docker's key on the
  control node (which needs `gpg`) and refuses it unless the fingerprint
  matches.
- **The flag is per host, not per distribution.** Turning it on swaps the
  package and restarts containerd, which restarts every pod on the node. Only
  set it on a node you are about to drain.
- **The config is regenerated** when the installed containerd's config schema
  (`version = 2` on 1.7, `3` on 2.x) differs from `config.toml`'s, so the
  switch and its rollback both get a fresh config. The usual edits
  (`SystemdCgroup`, CNI `bin_dir`, `config_path`) then run as on any node.
- **`os-patch.yml` leaves it alone,** because the package is held.
- **The old `docker.list` goes.** The Pis had Docker from this same repo
  before they joined the cluster, through a one-line
  `/etc/apt/sources.list.d/docker.list`. On opted-in nodes the role removes
  it, since `docker.sources` replaces it, so apt doesn't list the repo twice.
  The leftover Docker CLI packages keep updating through `docker.sources`.

### Switching a node to containerd.io

1. Check Longhorn volumes have healthy replicas on another node, then drain:

   ```bash
   kubectl drain gpio.k8s.internal --ignore-daemonsets --delete-emptydir-data
   ```

2. Set `k8s_common_containerd_from_docker: true` in the host's host_vars, then
   check and run:

   ```bash
   ansible-playbook main.yml -i inventory/hosts.yml --limit pi5-gpio --check --diff
   ansible-playbook main.yml -i inventory/hosts.yml --limit pi5-gpio
   ```

   `--check` can't resolve `containerd.io` before Docker's repo exists, so it
   reports the install instead of simulating it. The config regeneration shows
   up on the real run.

3. Confirm the runtime, then uncordon:

   ```bash
   kubectl-ro get node gpio.k8s.internal -o wide   # CONTAINER-RUNTIME containerd://2.4.x
   kubectl uncordon gpio.k8s.internal
   ```

4. Run the playbook again: it should report `changed=0`.

### Bumping containerd.io

Find the version with `apt-cache madison containerd.io` on the node. Drain,
run `sudo apt-mark unhold containerd.io` on the node, change
`containerd_package_version`, run the playbook limited to that host, and
uncordon. Without the unhold, apt stops with "Held packages were changed".
That's the guard, so don't add `allow_change_held_packages`.

### Rolling back to Debian's containerd

Drain, then on the node:

```bash
sudo apt-mark unhold containerd.io
```

Remove `k8s_common_containerd_from_docker` from host_vars and run the playbook
limited to the host. It installs Debian's `containerd`, which swaps out
`containerd.io`, then regenerates the config for 1.7 and restarts
containerd. Uncordon. Docker's apt source and key stay on the node and are
harmless. Delete `/etc/apt/sources.list.d/docker.sources` if you want them gone.

## Kata Containers

`roles/kata_node` installs [Kata Containers](https://katacontainers.io) on Pi
workers that set `kata_node_enabled: true` in their host vars (gpio for now).
Pods that ask for the `kata` RuntimeClass (in homelab-infra) each run in
their own small VM, so a kernel exploit in a CI job lands in the VM's
kernel, not the node's. This is step 3 of biwbass/homelab-infra#293, tracked
in biwbass/bootstrap-device#123.

What the role does:

- **Install:** downloads the pinned `kata-static` arm64 release (`kata_version`
  and its sha256 in `inventory/group_vars/all.yml`), and unpacks it to
  `/opt/kata`: QEMU, the runtime-rs shim, and Kata's guest kernel and image.
  A marker file per version makes reruns do nothing.
- **Config:** writes `config.d/50-homelab.toml` over Kata's shipped
  `configuration-qemu-runtime-rs.toml`. Pod annotations can't change VM
  settings. A VM is sized to its pod's memory limits
  (`static_sandbox_resource_mgmt`), and a pod without limits gets
  `kata_node_default_memory_mb` (512). virtiofsd passes extended attributes
  (`--xattr`), so file capabilities in images still work in the VM (the
  rootless dind image's `newuidmap` needs one). emptyDirs are block devices
  formatted inside the VM (`kata_node_emptydir_mode: block-plain`), not
  virtio-fs shares, because Docker's overlay storage can't sit on virtio-fs.
- **containerd:** adds the `kata` runtime in
  `/etc/containerd/conf.d/50-kata.toml` and restarts containerd. Running
  containers keep running. `privileged_without_host_devices` keeps host
  devices (`/dev/kvm`, ml's `/dev/hailo0`) out of privileged containers in a
  VM.
- **Label:** labels the Node `homelab/kata=true`, which the RuntimeClass
  selects on.

Why QEMU with runtime-rs: the Pis run the 16K-page kernel by default, which
gVisor doesn't support (see [gVisor](#gvisor) for the 4K-kernel route). Kata's Firecracker path needs a devmapper thin pool, and
its arm64 bundle ships no Firecracker binary. QEMU with the runtime-rs shim
is known to work on a Pi 5 with this kernel.

```bash
ansible-playbook -i inventory/hosts.yml main.yml --limit pi5-gpio --check --diff
```

**Bumping `kata_version`** replaces `/opt/kata` whole, which breaks pods
already running in Kata VMs on that node, so drain it first. Take the new
checksum from GitHub's digest for the asset:

```bash
gh api repos/kata-containers/kata-containers/releases/tags/<version> --jq '.assets[]|select(.name|endswith("-arm64.tar.zst"))|"\(.name) \(.digest)"'
```

## gVisor

`roles/gvisor_node` installs [gVisor](https://gvisor.dev) (`runsc`) on Pi
workers that set `gvisor_node_enabled: true` in their host vars (none today).
Pods that ask for the `gvisor` RuntimeClass (in homelab-infra) run on
gVisor's user-space kernel, so a kernel exploit in a CI job hits gVisor, not
the node's kernel. Unlike Kata there is no VM with a fixed memory size: a
sandbox uses what its job uses, and the node can reclaim it.

**Paused** (biwbass/homelab-infra#388): the 4K-page kernel it needs has
39-bit virtual addresses, and Cilium's Envoy assumes 48, so `cilium-envoy`
crash-loops on it (`MmapAligned() failed`). Labelling the node
`cilium.io/no-schedule=true` keeps Envoy off it, at the cost of Cilium's L7
policies, Ingress and Gateway API there. The role doesn't set that label.

What the role does:

- **Kernel:** sets `kernel=kernel8.img` in `/boot/firmware/config.txt`. The
  Pi 5's default kernel (`kernel_2712.img`) uses 16K pages, and runsc can't
  start sandboxes on 16K-page arm64 hosts (google/gvisor#18503).
  `kernel8.img` is the generic arm64 kernel with 4K pages, from the same
  `linux-image-rpi-v8` package, and is a little slower. The change takes
  effect at the next boot; the role never reboots a node.
- **Install:** downloads the pinned release tarball (`gvisor_version` and its
  sha512 in `inventory/group_vars/all.yml`) and unpacks `runsc`,
  `containerd-shim-runsc-v1` and `gvisor-bin/` into `/usr/local/bin`, as
  gVisor's install docs do. A marker file per version makes reruns do
  nothing.
- **containerd:** adds the `runsc` runtime in
  `/etc/containerd/conf.d/50-gvisor.toml`, with runsc's flags in
  `/etc/containerd/runsc.toml` (`gvisor_node_runsc_flags`: raw and packet
  sockets inside the sandbox, which Docker in gVisor needs). Restarts
  containerd; running containers keep running.
- **Label:** labels the Node `homelab/gvisor=true`, which the RuntimeClass
  selects on, but only once the node runs the 4K kernel. On a 16K kernel the
  label is removed.

First run on a node, then the reboot:

```bash
ansible-playbook -i inventory/hosts.yml main.yml --limit pi5-gpio --check --diff
ansible-playbook -i inventory/hosts.yml main.yml --limit pi5-gpio
kubectl drain gpio.k8s.internal --ignore-daemonsets --delete-emptydir-data
# reboot the node, wait for it to be Ready, then:
kubectl uncordon gpio.k8s.internal
ansible-playbook -i inventory/hosts.yml main.yml --limit pi5-gpio
```

The second run labels the node. Check the kernel with `getconf PAGESIZE`
(4096).

**Rolling back.** Turning the role off undoes nothing on the node. To return
to the 16K kernel, set `gvisor_node_enabled: false` first, so a later run
doesn't bring the 4K setting back, then:

```bash
kubectl drain gpio.k8s.internal --ignore-daemonsets --delete-emptydir-data
# on the node:
sudo sed -i '/^kernel=kernel8.img$/d' /boot/firmware/config.txt
sudo reboot
# once it is Ready again, check `getconf PAGESIZE` prints 16384, then:
kubectl label node gpio.k8s.internal homelab/gvisor- cilium.io/no-schedule-
kubectl uncordon gpio.k8s.internal
```

Remove the labels only after the reboot: Envoy can't start on the 4K kernel.
runsc and its containerd runtime stay installed, unused.

**Bumping `gvisor_version`:** releases are named by date. Drain the node
first, and take the checksum from the release:

```bash
curl -fsSL https://storage.googleapis.com/gvisor/releases/release/<version>/aarch64/gvisor.tar.zstd.sha512
```

## Container Registry Mirrors

Points containerd on every node at the in-cluster pull-through caches, so image
pulls are served from the LAN instead of re-fetched from Docker Hub, ghcr.io,
quay.io and registry.k8s.io each time. The caches themselves are Kubernetes
workloads managed in the `homelab-infra` repo under `apps/registry-cache/`;
this repo only configures the client side.

Applied by the `k8s_common` role (`tasks/registry_mirrors.yml`), so it runs as
part of the normal `main.yml` — no separate playbook.

| Upstream | Mirror |
|---|---|
| `docker.io` | `dockerhub-cache.jordanthomas.site` |
| `ghcr.io` | `ghcr-cache.jordanthomas.site` |
| `quay.io` | `quay-cache.jordanthomas.site` |
| `registry.k8s.io` | `k8s-cache.jordanthomas.site` |

The mapping lives in `roles/k8s_common/defaults/main.yml` as
`k8s_common_registry_mirrors` and can be overridden per host or group.

### How it works

Two pieces have to line up:

1. `config.toml` must set `config_path = "/etc/containerd/certs.d"`. This is
   done in `tasks/containerd.yml` by rewriting the empty value that
   `containerd config default` emits.
2. Each mirrored registry gets
   `/etc/containerd/certs.d/<upstream>/hosts.toml`.

The directory name must be the registry host **as it appears in an image
reference** — `docker.io`, not `registry-1.docker.io`. A directory named after
the endpoint is simply never consulted, and it fails silently: pulls keep
working, they just never hit the cache.

Files under `certs.d/` are re-read on every pull, so changing a mirror needs no
containerd restart. Changing `config_path` does, and that task notifies the
`Restart containerd` handler.

### The fallback is the point

Each `hosts.toml` names the upstream as `server` and the cache as a `[host]`
entry. containerd tries `[host]` entries first and falls back to `server`:

```toml
server = "https://registry-1.docker.io"

[host."https://dockerhub-cache.jordanthomas.site"]
  capabilities = ["pull", "resolve"]
```

So a cache that is down, full, or unreachable because internal DNS is not
answering degrades pulls to their normal speed rather than making pods
unschedulable. It is also what lets a cold boot work at all, since the caches
cannot serve their own images before they are running.

`push` is deliberately absent from `capabilities` — these are read-only
proxies.

### Two containerd majors

Every node runs 2.x once ml is switched, but the role still handles 1.7, for
a Pi rolled back to Debian's package:

| Node | containerd | Registry stanza |
|---|---|---|
| every node | 2.x | `plugins.'io.containerd.cri.v1.images'.registry` |
| a Pi rolled back to Debian's `containerd` | 1.7.24 | `plugins."io.containerd.grpc.v1.cri".registry` |

See [containerd source per distribution](#containerd-source-per-distribution)
for which package each node runs.

The `hosts.toml` format is identical across both. What differs is more than
the stanza name and the quoting (`""` on 1.7, `''` on 2.x) — **on 2.x the
registry table is not the key that governs mirroring at all**:

```toml
[plugins.'io.containerd.cri.v1.images']
  use_local_image_pull = false        # pulls are DELEGATED to the transfer service

[plugins.'io.containerd.cri.v1.images'.registry]
  config_path = '/etc/containerd/certs.d:/etc/docker/certs.d'
                                      # already correct out of the box —
                                      # and unused for pulls while the above is false

[plugins.'io.containerd.transfer.v1.local']
  config_path = ''                    # ← the one that actually matters
```

Because `use_local_image_pull` defaults to `false`, the CRI plugin hands pulls
to the transfer service, which reads its *own* `config_path`. Ubuntu ships the
registry path already populated, so a check that looks only there reports
everything healthy while every pull bypasses the cache.

This was not theoretical. The control plane pulled a fresh image with the
registry path correct, DNS resolving and HTTPS to the cache working — and the
cache logged **zero** requests. It had been taking the upstream fallback
silently.

So the role populates *every* empty `config_path`. The value only ever means
"where do I find registry `hosts.toml` files", so pointing whichever component
performs the pull at the same directory is exactly the intent. The task is
anchored on the `config_path` key exactly, so it cannot touch
`plugin_config_path`, and matches empty values only, so it stays idempotent.

Because that is a regex against a generated file, `registry_mirrors.yml` ends
by running `containerd config dump` and asserting the path is actually in
containerd's resolved configuration. Without that check a regex that stopped
matching would be invisible — pulls would still succeed, just never cached.

### Verifying

Use `crictl`, **not** `ctr`:

```bash
sudo crictl pull docker.io/library/busybox:1.36
```

Then check the cache logged it, from a machine with cluster access:

```bash
kubectl -n registry-cache logs deploy/dockerhub --tail=20
```

A hit looks like this — note the User-Agent, which is containerd on the node
rather than a browser or curl, and the `?ns=docker.io` namespace hint that
containerd appends when it is talking to a mirror:

```
"HEAD /v2/library/busybox/manifests/1.36?ns=docker.io" 200 0 "" "containerd/1.7.24~ds1"
```

### Why crictl and not ctr

`ctr` does **not** read `/etc/containerd/certs.d`. It is a low-level debug
client that bypasses the CRI plugin, and the mirror configuration belongs to
that plugin — so a plain `ctr images pull` goes straight to the upstream
registry and the cache logs nothing.

That makes it precisely the wrong tool for this check: the pull succeeds, the
cache looks idle, and the obvious conclusion is that the mirrors are broken
when they are fine. Verified on this cluster — same image, same node, one
command through each path:

| command | cache hit |
|---|---|
| `ctr images pull ...` | **no** |
| `ctr images pull --hosts-dir /etc/containerd/certs.d ...` | yes |
| `crictl pull ...` | yes |

`crictl` is the right check because it goes through the CRI plugin, which is
the same path the kubelet uses — so it tests what actually matters. Reach for
`ctr` only with an explicit `--hosts-dir`.

### Known gap: dind runners

The ARC runners run Docker-in-Docker, and the inner `dockerd` does **not** use
containerd's mirrors — it has its own registry configuration. The
`gha-runner-scale-set` chart hardcodes that container (fixed image, args and
mounts, and its `non-runner-non-dind-containers` helper filters out any
user-supplied container named `dind`), so there is no values hook to add a
`--registry-mirror`.

Node-level pulls — including the runner and dind images themselves — are still
cached. Only `docker pull` / `docker build` *inside* a job bypasses the cache.
For builds, configure the mirror on buildx instead, per workflow:

```yaml
- uses: docker/setup-buildx-action@v3
  with:
    buildkitd-config-inline: |
      [registry."docker.io"]
        mirrors = ["dockerhub-cache.jordanthomas.site"]
```

## Argo CD Repository Access

Argo CD clones `homelab-infra` over **https as a dedicated, read-only GitHub
App**, not anonymously. That is what allows the repository to be private. It
replaced an SSH deploy key, which has since been deleted along with its
`homelab-infra-repo` Secret. The `biwbass` org can turn deploy keys off for
every repository at once, and that happened when the repository was
transferred in.
homelab-infra's `docs/argocd-github-app.md` has the full design.

The App holds exactly **Contents: read** and **Metadata: read**, on selected
repositories only. It is deliberately not ARC's App. Argo CD signs a JWT with
the App's private key and exchanges it for a one-hour installation token by
itself, so nothing needs rotating by hand. The App's client secret is no use
here: it only works in the browser sign-in flow, not for installation tokens.

The credential lives in **OpenBao**, at `secret/argocd/github-app`, under the
keys `github_app_id`, `github_app_installation_id` and
`github_app_private_key`. It never goes into ansible-vault or git. It reaches
the cluster in two ways:

- **In a running cluster**, an ExternalSecret in homelab-infra's
  `apps/argocd-config` keeps the `biwbass-github-app-creds` Secret in sync from
  OpenBao.
- **On a fresh cluster**, that ExternalSecret can't exist yet, because Argo CD
  needs this credential to apply anything from homelab-infra. So
  `roles/k8s_control_plane/tasks/argocd.yml` reads the secret with `bao` on the
  machine running Ansible, and applies the same Secret **before** root-app.
  Applied the other way round, root-app lands, fails to clone, and the cluster
  sits in a broken GitOps state. Once ESO syncs, the ExternalSecret takes the
  Secret over.

Before running the control-plane role:

```bash
export BAO_ADDR=https://openbao.jordanthomas.site:8200
bao login -method=oidc
```

On a full rebuild Dex isn't running yet, so OIDC login fails. Generate a root
token from the recovery key (`bao operator generate-root`), use it for the run,
then revoke it.

Things that are easy to miss:

- The Secret is a **`repo-creds`** template with
  `url: https://github.com/biwbass`. Argo CD matches it by URL prefix, so a
  second private repository needs only the App installed on it.
- It needs **two** labels: `argocd.argoproj.io/secret-type: repo-creds`, and
  `app.kubernetes.io/part-of: argocd`. Without the second, Argo CD's settings
  informer can't see it, and the failure looks like a bad credential rather
  than a missing label.
- **root-app.yaml is rendered locally**, not fetched from
  `raw.githubusercontent.com`. That URL only resolves while the repository is
  public.
- A `repository` Secret whose `url` matches a repoURL **exactly** takes
  precedence over a `repo-creds` match. Don't add one for an https
  `homelab-infra` URL, or it will shadow the App credential.

## MLX Inference Host (pi.dev)

An Apple-Silicon Mac (`pi.dev`, the `inference` group) serves an
OpenAI-compatible inference API to the cluster.
`playbooks/mlx-inference.yml` installs `mlx-openai-server` into a uv-managed
virtualenv under `/opt/mlx-openai-server`, runs it from a launchd daemon, and
verifies it before finishing.

```bash
ansible-playbook -i inventory/hosts.yml playbooks/mlx-inference.yml \
  -e mlx_model_path=mlx-community/Qwen3-30B-A3B-Instruct-2507-8bit
```

`mlx_model_path` has no default — set it here or in
`inventory/group_vars/inference.yml`. Not in `main.yml`: it is the only macOS
host, it is not always online, and it is not a Kubernetes node.

### Why not `mlx_lm.server`

`mlx_lm.server` chooses its tool-call parser by sniffing the model's chat
template, and it does not recognise the non-Coder Qwen 3 templates
([ml-explore/mlx-lm#1293](https://github.com/ml-explore/mlx-lm/issues/1293)).
The model still emits a tool call, but the server leaves it in
`choices[].message.content` as raw text instead of parsing it into a structured
`tool_calls` array — so a client that dispatches on `tool_calls` sees nothing
and the call silently never runs.

`mlx-openai-server` takes an explicit `--tool-call-parser` /
`--reasoning-parser` (`qwen3_coder` / `qwen3_moe` here), so the parse no longer
depends on template detection. The playbook's last step sends a real tool-call
request and asserts the response comes back as `tool_calls`, not `content` —
re-running the playbook is the regression test.

### launchd, not a terminal

The daemon definition lives at
`/Library/LaunchDaemons/site.jordanthomas.mlx-openai-server.plist` (templated
from `playbooks/templates/mlx-openai-server.plist.j2`). It runs as the login
user — Homebrew, the venv and the Hugging Face cache all belong to them, and
Metal is reachable from a daemon on Apple Silicon (macOS 14+) as long as it
runs as a real user — with `RunAtLoad`, `KeepAlive` and `ProcessType Interactive`
so the OS does not throttle it as background work. Logs land in
`/opt/mlx-openai-server/logs/`.

### Still done by hand

Two items from the original change are not automatable from Ansible and are
tracked in the issue:

- **OPNsense perimeter.** `pfctl -sr` on the firewall, confirm nothing permits
  `bridge0 → ixl0` (should already be covered by the Kubernetes-LAN ↔
  Personal-LAN default-deny).
- **Shared-secret header on the server.** Deferred — `mlx-openai-server` has no
  built-in API-key auth, and access is currently scoped cluster-side by
  NetworkPolicy in `homelab-infra`.

## Headless Control-Plane VM (QEMU)

The control-plane VM runs on the mini under plain QEMU, supervised by a
boot-time LaunchDaemon from `playbooks/vm-runner.yml`, so it starts with nobody
logged in. Homebrew QEMU with `-accel hvf` runs as a normal user, keeps the VM's
MAC and the `enp0s1` NIC name, and a QMP `system_powerdown` makes the guest shut
down cleanly. It replaced a UTM VM, which needed a logged-in desktop; UTM was
retired in #109.

| Piece | What it is |
|---|---|
| `socket_vmnet` bridged daemon | the only root piece: owns the vmnet interface on `en0` and exposes a unix socket |
| `_vmrunner` | hidden, no-login service user that owns the VM files and runs QEMU |
| `/opt/vm-runner/bin/vm-runner` | root-owned supervisor script |
| `local.homelab.vm-runner` | boot-time LaunchDaemon that runs it as `_vmrunner` |

**Start:** preflight, wait for `en0` to have an address, restart `socket_vmnet`
and wait for its fresh socket, then QEMU through `socket_vmnet_client`. Once the
guest answers ping and the API is ready, `vm-ctl uncordon` releases the nodes
the last shutdown cordoned. The restart is there because, after a reboot,
`socket_vmnet` can hang while setting up vmnet (its log stops at `Using network
interface "en0"`) with its socket file still in place, and a VM started on it
has no network. Restarting it is the runner's only sudo right
(`/etc/sudoers.d/vm-runner`). The runner reaches the guest by IP, resolved when
the playbook runs (`vm_guest_ip` overrides it), so DNS is not needed at boot.
**No network anyway:** if the guest reaches its serial login prompt but still
does not answer ping 120 s later, the runner powers it off and exits 1, and
launchd starts it again. A guest that is only slow to boot (no login prompt yet)
is left alone. After three such starts in a row it stops and logs
`NOT STARTING`; fix the cause, then
`sudo rm /opt/vm-runner/controlplane/net-failures` and kickstart it.
**Not ready yet** (`en0` without an address, `socket_vmnet` not back): exits 1,
and launchd tries again every 30 s. Problems a person has to fix (missing VM
files, another QEMU for the VM running) log `NOT STARTING` and stay off.
**Stop** (SIGTERM from launchd at restart or shutdown): `vm-ctl cordon`, `vm-ctl
snapshot` (verified etcd snapshot shipped to the NAS), then the virtual power
button (ACPI) and a wait for the guest to power itself off. It takes about two
minutes, because kube-apiserver does not exit on SIGTERM promptly, so the stop
timeout is 240 s and launchd's `ExitTimeOut` is 300 s.

### Prerequisites

- `brew install qemu`
- `socket_vmnet` from a **root-owned** prefix, not Homebrew's build (its README
  warns that admin-group users can replace a binary root runs). Verify the
  release before installing it:
  ```bash
  VERSION="$(curl -fsSL https://api.github.com/repos/lima-vm/socket_vmnet/releases/latest | jq -r .tag_name)"
  FILE="socket_vmnet-${VERSION:1}-$(uname -m).tar.gz"
  curl -OSL "https://github.com/lima-vm/socket_vmnet/releases/download/${VERSION}/${FILE}"
  gh attestation verify --owner=lima-vm "${FILE}"
  sudo tar Cxzvf / "${FILE}" opt/socket_vmnet
  SERVICE_ID=io.github.lima-vm.socket_vmnet.bridged.en0
  sudo cp /opt/socket_vmnet/share/doc/socket_vmnet/launchd/$SERVICE_ID.plist /Library/LaunchDaemons/
  sudo launchctl bootstrap system /Library/LaunchDaemons/$SERVICE_ID.plist
  ```
  The socket appears as `/var/run/socket_vmnet.bridged.en0`, mode `0660`, group
  `staff`; the log is `/var/log/socket_vmnet/bridged.en0.stderr`.
- The VM's identity (`vm_mac`, `vm_uuid`, `vm_disk_serial`, `vm_machine`) in
  `inventory/group_vars/vm_host.yml` stays as it is: the MAC pins the DHCP
  lease, and the guest's NIC name and disk depend on the rest.

### Install

```bash
# 1. Install only. Nothing starts. Creates the user, directories, runner key and daemon.
ansible-playbook -i inventory/hosts.yml playbooks/vm-runner.yml -K
# 2. Authorize the runner's key as the restricted vm-ctl user on the control plane.
ansible-playbook -i inventory/hosts.yml playbooks/vm-ctl-access.yml
```

On a fresh install, put the VM's files in `/opt/vm-runner/controlplane` before
loading the daemon: `disk.qcow2`, `efi_vars.fd` and the matching
`edk2-aarch64-code.fd`, owned by `_vmrunner:staff`, with the disk and EFI
variables `0600`. Copy them from a stopped VM only, never one that is running.
Then load it and watch it start:

```bash
ansible-playbook -i inventory/hosts.yml playbooks/vm-runner.yml -K -e vm_runner_load=true
sudo tail -f /opt/vm-runner/controlplane/runner.log
```

### Why a separate `vm-ctl` user

The runner needs four things from the control plane: take an etcd snapshot, power
the guest off, cordon/uncordon nodes, and ask whether the API is ready. Giving it
the admin login would make anyone who gets into the Mac a root user on the
control plane, so `playbooks/vm-ctl-access.yml` does this instead:

- `vm-ctl` has no usable password, and its key is restricted with
  `restrict,command=…`: no pty, no forwarding, and sshd runs one script whatever
  the client asks for. That script compares the requested command, as a whole
  string, to a fixed list (`vm_ctl_verbs` in `group_vars/all.yml`): `ping`,
  `snapshot`, `poweroff`, `ready`, `nodes`, `cordon`, `uncordon`.
- Each verb is one fixed action in a root-owned script, and
  `/etc/sudoers.d/90-vm-ctl` lets `vm-ctl` run exactly that script with exactly
  those verbs. There is no `sudo kubectl`.
- `authorized_keys` is root-owned, so `vm-ctl` cannot loosen its own limits.
- Only the runner's key is authorized. With it stolen, the worst case is an
  outage (power off or cordon the control plane), not reading Secrets or
  changing workloads.

To add a verb, add it to `vm_ctl_verbs`, give it a branch in
`playbooks/templates/vm-ctl-root.sh.j2`, and re-run `vm-ctl-access.yml`.

### Changing the VM's memory or CPUs

`vm_memory_mb` and `vm_cpus` in `inventory/group_vars/vm_host.yml` are QEMU
arguments, so they apply only when QEMU starts. A reboot inside the guest keeps
the old values. The playbook rewrites the script but does not restart the VM
(the plist is unchanged), so stop and start it yourself:

```bash
ansible-playbook -i inventory/hosts.yml playbooks/vm-runner.yml -K -e vm_runner_load=true
sudo launchctl kill TERM system/local.homelab.vm-runner   # cordon, snapshot, ACPI; ~2 min
sudo launchctl kickstart system/local.homelab.vm-runner
sudo grep 'starting QEMU' /opt/vm-runner/controlplane/runner.log | tail -1   # shows the new MB
```

The API is down for a few minutes while it restarts; running pods are not
affected. Then check `kubectl get node control-plane.k8s.internal -o
jsonpath='{.status.allocatable.memory}'`. The kubelet reservations are fixed
amounts, so allocatable grows by the whole increase.

### Day to day

```bash
sudo launchctl kill TERM system/local.homelab.vm-runner   # graceful stop (cordon, snapshot, ACPI)
sudo launchctl kickstart system/local.homelab.vm-runner   # start it again
sudo tail -f /opt/vm-runner/controlplane/runner.log      # supervisor
sudo tail -f /opt/vm-runner/controlplane/serial.log      # guest firmware/serial output
```

The runner's directory is `0700`, so reading its logs needs `sudo`. A clean guest
poweroff, or a stop as above, exits 0 and stays off; launchd only restarts the
job if QEMU or the supervisor fails. Rerunning the playbook with
`vm_runner_load=true` only reloads the daemon (a full graceful stop and start)
when its plist changed; a changed script takes effect at the next start. Stop it before upgrading
Homebrew's QEMU, and check `qemu-system-aarch64 -machine help` still lists the
pinned `vm_machine` afterwards.

### What it cannot do

- **FileVault on the Mac.** After a power cut or an unplanned reboot the Mac waits
  at the FileVault unlock screen and nothing runs, daemons included, until
  someone unlocks it. A restart that skips the unlock screen (an authenticated
  restart, as macOS updates are expected to use) boots straight to the login
  window, and system daemons start from there without a login. Whether a given
  update restart is authenticated is something to confirm on the first update.
- **The socket is open to the `staff` group.** Every normal local account is in
  `staff`, so any of them can join `en0` at layer 2. Tighten it with a dedicated
  group if `socket_vmnet --help` offers one.
- **Only the start is watched for network loss.** If `socket_vmnet` dies while
  the VM is running, nothing notices; stop and start the runner (its start
  restarts `socket_vmnet` too).
- **The guest's IP is fixed at install time.** It comes from the DHCP lease the
  MAC pins; if that ever moves, rerun the playbook or set `vm_guest_ip`.
- **The shutdown is best effort at a system shutdown**: macOS can cut a daemon's
  `ExitTimeOut` short. During an update restart the Mac can't reach the guest
  over SSH, so the runner logs `cannot reach the guest` and skips the cordon.
  The guest's own shutdown hook still takes a snapshot (see [Snapshot at
  shutdown](#snapshot-at-shutdown)). The 6-hourly timer is the backstop.

## OpenBao

`playbooks/openbao.yml` runs [OpenBao](https://openbao.org/), the secrets
server, natively on the Mac that hosts the control-plane VM. It is outside the
cluster so a cluster rebuild cannot take the secrets with it. This is the first
phase of [homelab-infra#90](https://github.com/biwbass/homelab-infra/issues/90);
nothing in the cluster reads from it yet. It is not in `main.yml`.

### Prerequisites

- Homebrew. The playbook installs OpenBao if it is missing.
- A certificate and key on the Mac that cover `openbao_hostname`:
  `fullchain.pem` and `key.pem` in `openbao_tls_cert_dir`
  (`inventory/group_vars/vm_host.yml`).
- A DNS override pointing `openbao_hostname` at the Mac.

### Install

```bash
ansible-playbook -i inventory/hosts.yml playbooks/openbao.yml -K
```

It also turns system and disk sleep off.

### Back up the seal key, then initialise

OpenBao unseals itself with `/opt/openbao/seal/seal.key`, which the playbook
generates once. **Without that key the data cannot be recovered**, so copy it to
the NAS or a password manager before storing anything.

Then, once, on the Mac:

```bash
BAO_ADDR=https://openbao.jordanthomas.site:8200 /opt/openbao/bin/bao operator init
```

It prints the recovery keys and the initial root token. Put them in a password
manager; they are not saved anywhere else.

### Check it

```bash
BAO_ADDR=https://openbao.jordanthomas.site:8200 /opt/openbao/bin/bao status
```

`Sealed` should be `false`, including after a reboot.

**FileVault limits that last part.** After a power cut or an unplanned reboot
the Mac waits at the unlock screen and no daemon runs until someone unlocks it,
as for the [headless VM](#headless-control-plane-vm-qemu).

Logs, including the audit log, are in `/opt/openbao/logs` (needs `sudo`).
Renewed certificates are picked up automatically. After `brew upgrade openbao`,
rerun the playbook to install the new binary.

### Backups

`playbooks/openbao-backup.yml` snapshots OpenBao every 6 hours and copies each
snapshot to the NAS over NFS, keeping 3 on the Mac and 28 (a week) on the NAS.

Before the first run:

- Apply homelab-infra's `openbao/`, which creates the `snapshot` AppRole.
- In DSM, add an NFS permission for the Mac on the `homelab-backups` shared folder, like
  the control plane's.
- `bao login -method=oidc` on the machine running Ansible. The playbook uses it
  once, to give the Mac a credential that can only read snapshots.
- The Xcode Command Line Tools (`xcode-select --install`), to build the
  snapshot runner below.

```bash
ansible-playbook -i inventory/hosts.yml playbooks/openbao-backup.yml -K
```

Each run takes a snapshot **through launchd**, exactly as the schedule does,
and fails if it does not reach the NAS. Scheduled runs log to
`/opt/openbao/logs/snapshot.log`.

#### Full Disk Access for the snapshot runner

macOS's privacy controls block a background job from writing to a network
volume unless the job has Full Disk Access. Until 2026-12-11 every scheduled
copy failed this way with `cp: … Operation not permitted`. The playbook's own
test had passed only because it ran the script over ssh, which already had
access.

launchd therefore starts `/opt/openbao/bin/snapshot-runner`, a small program
the playbook compiles on the Mac, which runs the snapshot script as a child
and waits for it. Only the runner gets the grant. Granting `/bin/bash` instead
would cover every shell script on the Mac.

**After the first run, and after any run that rebuilds the runner** (the
playbook says so), grant it once:

1. System Settings → Privacy & Security → Full Disk Access → **+**.
2. Press ⌘⇧G, enter `/opt/openbao/bin/snapshot-runner`, and add it. Make sure
   it is switched on.
3. Re-run the playbook. Its launchd test must now pass.

The grant is tied to that exact build, which is why the runner is only rebuilt
when its source (`playbooks/templates/openbao-snapshot-runner.c.j2`) changes.

#### Restoring

A snapshot is only readable with the **seal key** that was in use when it was
taken. On a rebuilt Mac:

1. Put the saved key back before installing, so the playbook does not make a new
   one:
   ```bash
   sudo mkdir -p /opt/openbao/seal
   echo '<base64 from the password manager>' | base64 -d | sudo tee /opt/openbao/seal/seal.key >/dev/null
   ```
2. Run `playbooks/openbao.yml`, then `bao operator init` on the empty server.
3. With the new root token it prints:
   `bao operator raft snapshot restore -force <file>.snap`
4. Log in as before. The restored data replaces the new keys and token.

##### Rehearsing

`scripts/openbao-restore-test.sh <file>.snap` restores a snapshot into a
throwaway OpenBao on your own machine and deletes it afterwards. It asks for the
seal key, then optionally the recovery keys to list the secret names. The real
server is not touched. It needs `bao` and `jq`, and your sudo password: the
restored data only starts if it can write its audit log under
`/opt/openbao/logs`, so the script creates that folder and removes it again.
Run it somewhere other than the Mac hosting OpenBao.

It checks the snapshot and the keys, not the rebuild steps above, which have not
been rehearsed.

## What Gets Configured

### System Setup
- Git version control system
- Colord user permissions for graphical applications (Raspberry Pi workers)

### Remote Access
- xRDP server for remote desktop connections (Raspberry Pi workers)
- User added to ssl-cert group for certificate access (Raspberry Pi workers)

### Development Environment
- Oh-My-ZSH shell framework (control plane + workers)

### Container Runtime
- containerd registry mirrors pointing at the in-cluster pull-through caches
  (control plane + workers) — see [Container Registry Mirrors](#container-registry-mirrors)

## Dependencies

- **Ansible Collections**:
  - `community.general` (>= 7.0.0) — also provides the `homebrew` and `launchd`
    modules used by `playbooks/mlx-inference.yml`
  - `kubernetes.core` (>= 3.0.0) — used by `playbooks/argocd-dex-sso.yml`;
    also requires the `python3-kubernetes` apt package on the control-plane
    host (installed automatically by that playbook)

## Project Structure

```
.
├── main.yml                      # Main playbook orchestrating all configurations
├── requirements.yml              # Ansible collection dependencies
├── inventory/
│   ├── hosts.yml                 # control_plane / workers (raspberry_pi, gpu, laptop) / ml / inference groups
│   ├── group_vars/               # cluster-wide + per-group version pins, VIP, CIDR
│   ├── host_vars/                # per-worker vars (e.g. ML workload labeling)
│   └── vault/                    # ansible-vault-encrypted secrets, passed explicitly (not auto-loaded; gitignored by default, encrypted files committed with git add -f)
├── roles/
│   ├── k8s_common/                # swap, kernel modules, containerd, registry mirrors, kubeadm/kubelet/kubectl
│   ├── k8s_control_plane/         # kube-vip, kubeadm init, Cilium CNI, ArgoCD install + server.insecure
│   └── k8s_worker/                # kubeadm join
├── files/
│   └── 45-allow-colord.pkla     # Polkit policy for Colord
├── docs/
│   └── adr/                      # design decisions (e.g. 0001: GPU worker sleep and wake)
└── playbooks/
    ├── passwordless-sudo.yml      # One-time: grants NOPASSWD sudo so -K isn't needed on later runs
    ├── claude-readonly-access.yml # Read-only SSH user + view-only kubeconfig for Claude Code
    ├── raspberry-pi-motd.yml     # Raspberry Pi worker MOTD
    ├── control-plane-motd.yml    # Control-plane MOTD
    ├── laptop.yml                # Laptops as servers: ignore the lid, never sleep
    ├── oh-my-zsh.yml            # ZSH shell setup
    ├── machine-learning.yml      # ML tools and libraries
    ├── mlx-inference.yml         # mlx-openai-server on pi.dev as a launchd daemon (run on demand, not via main.yml)
    ├── vm-ctl-access.yml         # Restricted vm-ctl user on the control plane (fixed verbs only), authorizing the runner's key; run after vm-runner.yml
    ├── vm-runner.yml             # Headless QEMU runner for the control-plane VM: service user, boot-time LaunchDaemon (run on demand, not via main.yml)
    ├── argocd-dex-sso.yml        # Patches argocd-cm/argocd-secret for Dex SSO (run on demand, not via main.yml)
    ├── apiserver-oidc.yml        # Whose sign-in tokens kube-apiserver accepts (run on demand; the first run restarts it)
    ├── etcd-encryption-at-rest.yml # Encrypts Secrets at rest in etcd (run on demand, not via main.yml)
    ├── etcd-snapshot-backup.yml  # Installs the verified-snapshot systemd timer (safe to run, no API outage)
    ├── control-plane-metrics-endpoints.yml # Exposes kube-cm/scheduler/etcd/kube-proxy metrics off loopback for Prometheus (run on demand, not via main.yml)
    ├── kubernetes-upgrade.yml    # One-minor kubeadm upgrade: apply, drain, kubelet, uncordon, verify (brief API outage; run per minor)
    ├── os-patch.yml              # Rolling apt dist-upgrade + reboot where needed, one node at a time with a drain (held packages untouched)
    ├── build-autoinstall-iso.yml # Ubuntu autoinstall seed ISO for the control-plane VM
    ├── files/                    # kube-apiserver manifest patchers (encryption, sign-in); kubeadm-config/kube-proxy metrics patcher
    ├── tasks/                    # shared task files (node name from kubelet cert; per-node upgrade; per-node OS patch; metrics endpoints; apiserver sign-in config)
    └── templates/                # user-data / meta-data / EncryptionConfiguration / AuthenticationConfiguration / mlx launchd plist templates
```

## License

MIT

## Contributing

Contributions are welcome! Please feel free to submit a Pull Request.
