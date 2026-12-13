# ADR 0004: Case fans on the GPU host follow the GPU temperature in VM 201

- **Status:** Proposed
- **Date:** 2026-12-13
- **Builds on:** [ADR 0001](0001-gpu-worker-sleep-wake.md) (VM sleep and
  wake) and [ADR 0003](0003-gpu-host-power-off-wake-on-lan.md) (host
  power-off)
- **Waits on:** the replacement motherboard (biwbass/homelab-infra#126)

## Context

The 3080 Ti, and later a second one, is passed through to VM 201 with vfio.
Only the VM's driver can read its temperature. The Proxmox host can't: to the
host the card is a vfio device with no hwmon sensor. The case fans are on the
host's motherboard, so the BIOS fan curves follow the CPU and the chipset,
not the GPU. Under a long GPU load with an idle CPU, the case fans stay slow
while the cards dump up to 280 W each (README, "GPU power limit") into the
case.

What is already true:

- **The replacement board is an ASUS ROG Crosshair VIII Hero (X570).** Its
  Super I/O is a Nuvoton NCT6798D. The kernel's `nct6775` driver lists
  "ROG CROSSHAIR VIII HERO" among the ASUS boards it reaches through ASUS
  WMI, so it works without `acpi_enforce_resources=lax`.
- **`qemu-guest-agent` is active in VM 201** (ADR 0001, "The VM"), and
  `nvidia-smi` is installed there by `roles/gpu_node`.
- **The cards protect themselves.** Their own fans and thermal throttling run
  in the card's firmware, whatever the case fans do. The case fans add
  airflow; they are not the only protection. This sets how much the failure
  handling below has to get right.
- **The host is out of the repo.** It isn't in the inventory and Claude has
  no access to it, so everything here is done by hand on the host.

## Decision summary

| Question | Decision |
|---|---|
| Where fan control runs | On the Proxmox host. Only it can write the fan PWM registers. |
| How the host learns the GPU temperature | `qm guest exec 201 -- nvidia-smi ...` through the QEMU guest agent, every 5s. The hottest card wins. |
| What drives the fans | [fan2go](https://github.com/markusressel/fan2go), with a `cmd` sensor for the GPU and a `hwmon` sensor (`k10temp` Tctl) for the CPU. Each case fan follows the `maximum` of a CPU curve and a GPU curve. |
| Which fans | The chassis headers only. `CPU_FAN` and the pump headers stay on the BIOS curve. |
| VM stopped or asleep | Report 30 °C: the GPU is idle, so the CPU curve drives the fans. |
| VM booting (no reading in its first 5 minutes) | Report 45 °C: the driver isn't loaded yet and the GPU is idle. |
| VM running, no reading after that | Report 75 °C: the fans speed up, since something is wrong and the GPU may be busy. |
| `qm` itself fails, or the script hangs | No value. fan2go marks the sensor stale and sets those fans to full (`onSensorFailure: max`). |
| fan2go stops | It restores each fan's previous mode, the BIOS curve (`controlMode.onExit: restore`, the default). |

## Options considered

**The GPU temperature from Prometheus.** The DCGM exporter already exports
`DCGM_FI_DEV_GPU_TEMP_CELSIUS`. But the reading is at least one scrape
interval old, and the host's fans would then depend on the cluster network,
Prometheus and its credentials staying up. Rejected.

**Scraping the DCGM exporter directly from the host.** It runs as a pod with
a ClusterIP Service. The host would need a NodePort or a hostPort opened for
it, and the reading would still need the cluster up. Rejected.

**A small agent in the VM that pushes the temperature to the host.** It
needs a channel (virtio-serial, or an HTTP listener on the host) and a unit
to look after on both sides. The guest agent is already that channel.
Rejected.

**A thermistor on the board's `T_SENSOR` header, near the cards' exhaust,
driving the BIOS curve.** No software at all, and it works while Linux is
down. But it measures air, not the GPU, and lags behind it. It is the
fallback if the software path proves unreliable.

**`fancontrol` (lm-sensors).** It takes only hwmon inputs, so the GPU reading
would need a fake hwmon device. fan2go takes a command as a sensor, and has
`maximum` curves and per-fan failure handling built in. Rejected.

## How it works

`/usr/local/sbin/vm-gpu-temp` (below) prints the hottest card's
temperature in millidegrees, which is what fan2go wants from a `cmd`
sensor. It asks `qm status 201 --verbose` first, so a stopped VM costs one
quick call and no guest-agent timeout.

`qm guest exec` runs `nvidia-smi` as root inside the VM and prints JSON with
the output in `out-data`. The script reads only numbers from it and clamps
them to 0–120 °C, so a guest can't feed it anything else. The host already
trusts the VM's root, so this adds no new trust.

fan2go polls every 5s. Each poll is two `qm` calls of about half a second
each, mostly Perl start-up. That is far below what a host with one guest
notices.

### Curves

Starting points, to be tuned once the new board is in:

| Curve | 1% (fan minimum) | 40% | 100% |
|---|---|---|---|
| CPU (5800X Tctl) | 50 °C | 70 °C | 85 °C |
| GPU (hottest card) | 45 °C | 60 °C | 75 °C |

At 280 W the card peaked at 65 °C serving Qwen3.6-35B-A3B (README, "GPU
power limit"), which falls in the middle of the GPU curve. Two cards stacked
in adjacent slots will run hotter than one. The GPU curve's top is set below
the card's own throttle point so the case fans reach full speed first.

## Steps on the Proxmox host

Run as root, after the new board is in and #126's checklist is done.

### 1. BIOS

- **Q-Fan Control:** leave it on for `CPU_FAN` and the pump headers.
- **Chassis fan headers:** set each to **PWM mode** for 4-pin fans (DC mode
  for 3-pin ones). fan2go takes over the speed in Linux, and the BIOS curve
  applies whenever fan2go isn't running.

### 2. The fan controller in Linux

Check the board name matches the driver's list, load the driver, and make it
load on every boot:

```bash
cat /sys/class/dmi/id/board_name
```

```bash
modprobe nct6775 && echo nct6775 > /etc/modules-load.d/nct6775.conf
```

```bash
dmesg | grep -i nct6775
```

Expect `ROG CROSSHAIR VIII HERO` (or the WI-FI variant), and
`nct6775: Found NCT6798D or compatible chip at 0x2e:0x290`. The driver
prints the same line whether it reached the chip through ASUS WMI or
directly. What matters is that there's no ACPI resource conflict:

```bash
dmesg | grep -iE 'nct67|conflict'
```

Then `sensors` should list an
`nct6798-isa-*` chip with `fan1`…`fan7` and a `k10temp-pci-*` chip with
`Tctl`.

### 3. Install fan2go

From the [latest release](https://github.com/markusressel/fan2go/releases)
(0.16.0 at the time of writing), download `fan2go-linux-amd64`. It is a
plain binary, not a package, so `apt` won't take it. If the release lists a
checksum for it, compare it with `sha256sum fan2go-linux-amd64`. Then
install it and make its directories:

```bash
install -m 0755 fan2go-linux-amd64 /usr/local/bin/fan2go
```

```bash
install -d -m 0755 /etc/fan2go /var/lib/fan2go
```

```bash
fan2go --version
```

With no package, there's no systemd unit either. Write
`/etc/systemd/system/fan2go.service` (this follows the one in fan2go's
README, with the binary's path changed):

```ini
[Unit]
Description=fan2go: case fans follow the CPU and VM 201's GPUs (ADR 0004)
After=lm-sensors.service

[Service]
ExecStart=/usr/local/bin/fan2go -c /etc/fan2go/fan2go.yaml --no-style
Restart=always
RestartSec=1s

[Install]
WantedBy=multi-user.target
```

```bash
systemctl daemon-reload
```

Don't enable it yet: that is step 7, once the config exists.

The README calls for lm-sensors too:

```bash
apt install lm-sensors
```

### 4. Find the chassis fans

```bash
fan2go detect
```

It lists each controller's fan channels with their current RPM. Note the
channel numbers of the chassis fans: unplug one or watch the RPM change in
the BIOS if it isn't clear which is which. It also lists the `k10temp`
sensor's channel for `Tctl`, normally 1.

### 5. The GPU temperature script

`/usr/local/sbin/vm-gpu-temp`, mode `0755`:

```bash
#!/bin/bash
# Prints the hottest GPU in VM 201, in millidegrees Celsius, for fan2go.
# Design: bootstrap-device docs/adr/0004-case-fans-follow-gpu-temperature.md
set -u -o pipefail

VMID=201
STOPPED_MC=30000   # VM off: the GPU is idle, let the CPU curve decide
BOOTING_MC=45000   # VM up for under BOOT_GRACE s with no reading yet
UNKNOWN_MC=75000   # VM up, no reading: run the fans fast
BOOT_GRACE=300

# No status at all is a failure: exit non-zero, and fan2go treats the
# sensor as stale (onSensorFailure: max).
status=$(qm status "$VMID" --verbose) || exit 1

if ! grep -qx 'status: running' <<<"$status"; then
  echo "$STOPPED_MC"
  exit 0
fi

uptime=$(awk '$1 == "uptime:" { print $2 }' <<<"$status")

# out-data holds one line per card. Keep only whole numbers in a sane range.
temp=$(qm guest exec "$VMID" --timeout 3 -- \
         nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits \
       2>/dev/null |
       perl -MJSON::PP -0777 -ne '
         my $r = eval { decode_json($_) } or exit;
         exit if ($r->{exitcode} // 1) != 0;
         my $max;
         for (split /\n/, $r->{"out-data"} // "") {
           s/\s+//g;
           next unless /^\d{1,3}$/ && $_ <= 120;
           $max = $_ if !defined $max || $_ > $max;
         }
         print $max if defined $max;
       ')

if [ -n "$temp" ]; then
  echo $(( temp * 1000 ))
elif [ "${uptime:-0}" -lt "$BOOT_GRACE" ]; then
  echo "$BOOTING_MC"
else
  echo "$UNKNOWN_MC"
fi
```

Check it in each state. With the VM stopped, expect `30000`. Just after
`qm start 201`, expect `45000`. Once the VM is up, expect the card's
temperature times 1000. It should match `nvidia-smi` in the VM.

```bash
/usr/local/sbin/vm-gpu-temp
```

### 6. fan2go's config

`/etc/fan2go/fan2go.yaml`. The channels are this board's, from step 4.
The header table below the config says which is which.

```yaml
# Case fans follow the hotter of the CPU and VM 201's GPUs.
# Design: bootstrap-device docs/adr/0004-case-fans-follow-gpu-temperature.md
dbPath: /var/lib/fan2go/fan2go.db

# Each GPU poll is two qm calls; 5s is plenty for case fans. A sensor with no
# reading for 10 polls (50s) is stale.
tempSensorPollingRate: 5s

sensors:
  - id: cpu_tctl
    hwmon:
      platform: k10temp
      channel: 1
  - id: vm_gpu
    cmd:
      exec: /usr/local/sbin/vm-gpu-temp
      args: []
      timeout: 10s

curves:
  - id: cpu_curve
    linear:
      sensor: cpu_tctl
      steps:
        - 50: 1%
        - 70: 40%
        - 85: 100%
      hysteresis:
        down: 3
  - id: gpu_curve
    linear:
      sensor: vm_gpu
      steps:
        - 45: 1%
        - 60: 40%
        - 75: 100%
      hysteresis:
        down: 3
  - id: case_curve
    function:
      type: maximum
      curves:
        - cpu_curve
        - gpu_curve

fans:
  # CHA_FAN1. Its tach works, so fan2go measures it on the first run.
  - id: cha_fan1
    hwmon:
      platform: nct6798
      rpmChannel: 2
      pwmChannel: 2
    neverStop: true
    curve: case_curve
    onSensorFailure: max

  # CHA_FAN2: the case's Nexus+ 2 hub. It reports the RPM of its first
  # socket only, so that socket must hold a fan (see below).
  - id: cha_fan2
    hwmon:
      platform: nct6798
      rpmChannel: 3
      pwmChannel: 3
    neverStop: true
    curve: case_curve
    onSensorFailure: max
```

**The board's headers, as `fan2go detect` numbers them** (seen
2026-12-13: only channels 1 and 2 report RPM, the chassis channels 2–4
share the BIOS's idle duty of 89, and 5–7 sit at 255):

| Channel | Header | Here |
|---|---|---|
| 1 | CPU_FAN | the CPU cooler, left on the BIOS curve |
| 2 | CHA_FAN1 | case fan, with RPM |
| 3 | CHA_FAN2 | the Meshify 2's Nexus+ 2 fan hub (RPM of its first socket) |
| 4 | CHA_FAN3 | empty |
| 5–7 | H_AMP, W_PUMP+, AIO_PUMP | empty |

`CPU_OPT` shows only through `asusec`, which reads but can't set speeds. The
board drives it from the CPU_FAN signal, so a fan on it follows the CPU.

**The fan hub on CHA_FAN2 needs a fan in its first socket.** The Meshify 2
ships a Nexus+ 2 hub behind the motherboard tray. It takes SATA power from the
PSU and one PWM lead to a board header, and every fan on it follows that
header. It reports the RPM of its first socket only: the one next to the SATA
and motherboard cables. Fractal's support pages say that socket needs a fan.

On 2026-12-13 the first socket was empty. CHA_FAN2 read 0 RPM, though the
fans on the hub spun and followed the temperature. The config above assumes
a fan has moved into the first socket.

- **Do that at the next power-off, before step 7.** Don't swap fans while
  the host is running.
- **After the move,** `sensors | grep '^fan3'` must show an RPM.
- **If it still reads 0,** give `cha_fan2` a fixed floor before starting
  fan2go, since its analysis can't measure a fan with no RPM: `minPwm: 89`
  (the BIOS's idle duty for the chassis headers, which these fans are known
  to run at), `startPwm: 110`, and `sanityCheck: { fanStalled: { enabled:
  false } }`.

Then validate it:

```bash
fan2go config validate
```

The field names follow fan2go 0.16.0's example config. If `validate` rejects
one, go by the example config shipped with the installed version.

### 7. Run it

First check that the hub's first socket now holds a fan, and that `fan3`
reads an RPM (step 6). On its first start, fan2go measures each fan. It
stops and ramps the fans one at a time to learn their PWM-to-RPM curve. Do
this with the VM stopped and the host idle.

```bash
systemctl enable --now fan2go
```

```bash
journalctl -u fan2go -f
```

### 8. Check it under load

With the VM awake, run a long GPU job (the llama-server benchmark from the
README's "GPU power limit" section is enough). Watch `sensors` on the host:
the chassis fan RPM should rise as the card warms, with the CPU idle. Then
stop the VM and check that the fans fall back to the CPU curve within a
minute.

Check the failure path too. Stop the guest agent in the VM for a minute:

```bash
systemctl stop qemu-guest-agent
```

The script should print `75000`, and the fans should speed up. Start the
agent again afterwards.

## Consequences

- **The host has one more hand-made piece.** A rebuild of the host must
  redo steps 2–7. The script and the config are in this ADR, so nothing is
  lost but the time.
- **A second card needs no change.** The script takes the hottest card.
- **Host power-off (ADR 0003) is unaffected.** When the host is off the fans
  are off. On shutdown fan2go hands the fans back to the BIOS.
- **fan2go's first run stops each chassis fan for a short while.** It
  learns each fan's curve once and keeps it in `dbPath`. A fan swap needs
  that entry deleted so fan2go measures it again.
- **The guest agent becomes load-bearing for cooling.** It already is for
  shutdown (ADR 0001). If it hangs while the VM runs, the fans run fast,
  which is noisy but safe.
