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
passed-through 3080 Ti stopped showing up on the GPU worker. The node came
back without its `nvidia.com/gpu` capacity, so GPU workloads had nowhere
to run.

### Cause

Disabling or enabling PCI devices changes how the host enumerates the bus,
and the card's PCI address shifted. VM 201 pins the card by address
(`hostpci0: 0000:0c:00,pcie=1`, see README "GPU passthrough and driver"),
so Proxmox could no longer find the device where the VM config said it
would be.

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

   A mismatch between the two is this incident.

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

Re-point the VM at the card's new address, keeping the existing flags:

```bash
qm set 201 --hostpci0 0000:<new-bus>:00.0,pcie=1
```

(GUI equivalent: VM 201 → Hardware → PCI Device → Edit.) If the card's
audio function is also passed through, it moved with the card — update that
line too. Then start the VM and confirm inside the guest:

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

- Update the address in README "GPU passthrough and driver" so the doc
  matches what the host reports.
- Note anything else about the host that changed during the maintenance.

### Lessons learned

- Any BIOS or hardware change on the Proxmox host can renumber PCI buses.
  Diff `lspci` against `qm config` for every passthrough VM before calling
  the maintenance done.
- Disable unused onboard devices in one pass, at build time. Each later
  change renumbers the bus and re-points the passthrough config.
