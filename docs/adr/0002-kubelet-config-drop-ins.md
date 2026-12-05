# ADR 0002: Node-specific kubelet settings live in drop-ins

- **Status:** Accepted
- **Date:** 2026-11-30
- **Issue:** #65 (found while turning on graceful node shutdown)

## Context

`playbooks/kubelet-reservations.yml` merged resource reservations into
`/var/lib/kubelet/config.yaml` with a Python patcher. On 2026-11-30 the control
plane and both Pis turned out to have **no reservations**: allocatable was about
100Mi below capacity, the state the playbook was written to fix after a global
OOM. Their `config.yaml` was last written on 2026-08-28, the day of the
1.31→1.36 upgrade, and the patcher's `.pre-reservations` backups were still
there.

`kubeadm upgrade node` (and `upgrade apply`) regenerates
`/var/lib/kubelet/config.yaml` from the cluster's `kubelet-config` ConfigMap,
dropping every key added after the join. The GPU worker still had its
reservations only because it joined after the upgrade. Graceful node shutdown
for the GPU worker (#65) was about to be added the same way, and would have
been lost on the next upgrade too.

## Options

1. **Re-apply after upgrades.** Have `playbooks/tasks/upgrade-node.yml` re-run
   the patcher after `kubeadm upgrade`, as it already restores the etcd
   encryption flag. Small, but every future kubelet setting also has to be
   added to the upgrade path. A setting from a role's defaults (such as
   `gpu_node`'s grace periods) is not visible there. Forgetting one fails
   silently, as this did.
2. **Put the settings in the `kubelet-config` ConfigMap.** kubeadm would then
   write them back itself. But it is one ConfigMap for every node, and these
   settings differ by node (the GPU worker has its own reservations and is
   the only one with graceful shutdown).
3. **KubeletConfiguration drop-ins.** The kubelet's `--config-dir` reads
   `*.conf` files from a directory, in lexical order, over `config.yaml`
   ([Kubelet configuration directory](https://kubernetes.io/docs/tasks/administer-cluster/kubelet-config-file/)).
   kubeadm never writes there.

## Decision

Option 3. Node-specific kubelet settings live in
`/etc/kubernetes/kubelet.conf.d` (`kubelet_config_dir` in
`inventory/group_vars/all.yml`), one file per concern and one writer per file:

| File | Writer |
|---|---|
| `50-reservations.conf` | `playbooks/kubelet-reservations.yml` |
| `60-graceful-shutdown.conf` | `roles/gpu_node` (`gpu` group) |

`--config-dir` goes in `KUBELET_EXTRA_ARGS` in `/etc/default/kubelet`, which
kubeadm's `10-kubeadm.conf` sources and kubeadm never writes. That file already
has two writers that never run on the same node at the same stage:
`roles/k8s_worker` before the join, and `kubelet-reservations.yml` after it.
Both now write the flag, on every node, whether or not it has drop-ins.

`config.yaml` is left to kubeadm. The Python patcher is gone. Keys it merged
into `config.yaml` on the GPU worker stay there until the next upgrade removes
them, and the drop-ins override them in the meantime.

## Consequences

- Reservations and graceful shutdown survive `kubeadm upgrade`. No step is
  needed in the upgrade playbook.
- Every drop-in is a plain file from `ansible.builtin.copy`, so a second run
  reports `changed=0` without a merge script.
- A drop-in is silently ignored if `--config-dir` is missing.
  `roles/gpu_node` asserts the flag is in `/etc/default/kubelet` before
  writing its drop-in, and checks the result: the kubelet must hold a shutdown
  inhibitor lock. `kubelet-reservations.yml` still asserts that allocatable is
  well below capacity.
- A drop-in the kubelet cannot parse stops it from starting. Both writers
  restart the kubelet one node at a time and wait for the Node to be Ready.
- Rollout order: run `kubelet-reservations.yml` (which writes the flag) before
  `main.yml` on an already-joined GPU worker. The role's assert enforces this.
