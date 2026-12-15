# Troubleshooting

Field notes from incidents on this cluster: what broke, why, and the steps
that fixed it. The Proxmox host is not in the inventory and its changes are
made by hand (README, "Done by hand on Proxmox"), so the host-side steps
below are written for a human at the host's shell.

## GPU worker loses its GPU after Proxmox host BIOS maintenance

- **Date:** 2026-12-15
- **Affected:** `gpu.k8s.internal` (Proxmox VM 201) and the GPU workloads
  on it (`llm-inference`)

### Symptoms

After maintenance on the Proxmox host — a BIOS reset, with SR-IOV and the
unused onboard devices (HD audio, Bluetooth, Wi-Fi) disabled — the
passed-through 3080 Tis stopped showing up on the GPU worker. The node came
back without its `nvidia.com/gpu` capacity, so GPU workloads had nowhere
to run.

### Cause

Disabling or enabling PCI devices changes how the host enumerates the bus,
and the cards' PCI addresses shifted: both 3080 Tis enumerate at
`0000:07:00` and `0000:08:00` after the reset. VM 201 pinned the card by
address (`hostpci0: 0000:0c:00,pcie=1`, see README "GPU passthrough and
driver"), so Proxmox could no longer find the device where the VM config
said it would be.

The host-side vfio binding is not what breaks: `/etc/modprobe.d/vfio.conf`
binds the card by device ID (`ids=10de:2208,10de:1aef`), which follows the
card wherever it lands on the bus. Only the VM's config line needs
re-pointing.

### Diagnosis

On the Proxmox host:

1. Find the card's current address:

   ```bash
   lspci -nn | grep -i nvidia
   ```

2. Compare it with what the VM expects:

   ```bash
   qm config 201 | grep hostpci
   ```

   A mismatch between the two is this incident. Also grep the raw file:

   ```bash
   sudo grep hostpci /etc/pve/qemu-server/201.conf
   ```

   A hand edit can leave a duplicate or stale entry — during this incident
   the file kept an old `hostpci0: 0000:0c:00,pcie=1` line next to the new
   ones. `qm config` shows the parsed config the next start will use; the
   raw file can disagree with it.

3. If the VM refuses to start, the error names the address it could not
   find (`qm start 201`, or the task log in the web UI).

If the VM does start but the guest sees no GPU, check the binding and IOMMU
instead — a BIOS reset can toggle those too:

```bash
lspci -nnk -s <addr>   # expect: Kernel driver in use: vfio-pci
dmesg | grep -i -e iommu -e amd-vi
```

If the driver in use is `nouveau` or `snd_hda_intel`, the vfio binding did
not take: check `/etc/modprobe.d/vfio.conf`, `/etc/modules`, and the IOMMU
setting in BIOS.

### Fix

Re-point the VM at the cards' new addresses with `qm set`, keeping the
existing flags:

```bash
qm set 201 --hostpci0 0000:07:00,pcie=1 --hostpci1 0000:08:00,pcie=1
```

(GUI equivalent: VM 201 → Hardware → PCI Device → Edit.) `qm set` rewrites
the config file cleanly, so it also drops duplicate or stale `hostpci`
lines left by a hand edit. Only the VGA functions are passed through here;
the cards' HD-audio functions (`07:00.1`, `08:00.1`) stay bound to `vfio-pci`
on the host. Then start the VM and confirm inside the guest:

```bash
lspci -nn | grep -i nvidia
nvidia-smi
```

### Verify from the cluster

```bash
kubectl get node gpu.k8s.internal                             # Ready
kubectl describe node gpu.k8s.internal | grep -A6 Capacity    # nvidia.com/gpu: 2
kubectl -n gpu-operator get pods -o wide | grep gpu           # cuda validator
                                                              # Completed, device-plugin Running
```

Then a GPU pod (e.g. `llm-inference`) schedules and runs on the node.

### Aftercare

- The README "GPU passthrough and driver" section was updated to the new
  addresses alongside this entry.
- Clear the stale `hostpci0: 0000:0c:00,pcie=1` line out of
  `/etc/pve/qemu-server/201.conf` — the `qm set` above does this; verify
  with `qm config 201 | grep hostpci` afterwards. Until it is gone, every
  start re-parses a file with two `hostpci0` keys. The running VM is
  unaffected — the cleaned config applies on its next start, and gpu-power
  restarts this VM on its own.
- Note anything else about the host that changed during the maintenance.

### Lessons learned

- Any BIOS or hardware change on the Proxmox host can renumber PCI buses.
  Diff `lspci` against `qm config` for every passthrough VM before calling
  the maintenance done.
- Disable unused onboard devices in one pass, at build time. Each later
  change renumbers the bus and re-points the passthrough config.
- Prefer `qm set` over hand-editing `/etc/pve/qemu-server/*.conf`: a hand
  edit can leave duplicate keys, and which one wins is not obvious from the
  file. `qm config` after any change settles it.
