# CMP 90HX Unlock — Research Status

> Started: 2026-07-26 | GPU: CMP 90HX (GA102, PCI ID `10de:220d`) | Kernel: 6.12.95

## Current State — ✅ COMPUTE + PCIe GEN2 RESOLVED (2026-12-08)

**PCIe Gen2 root cause closed**: the rejoin16 module gate accepted the CLOSED
mask patterns `0xffffff8f/0xffffffcf` at `0x823800` as "open", so the late Gen2
config never propagated and every retrain settled at Gen1 (`status=0x1011`).
With fully open masks (`0xffffffff`) the card advertises `LnkCap=0x00453d02`.

**Minimal Gen2 apply = 2 masks** (`0x823800` + `0x88fe8`, after Wh1stle05),
~40 s/card after cold boot instead of the 27-cycle table (~9 min/card):
`tools/minimal-gen2.sh`. Multi-round userspace retrain (5 × RL re-assert)
trains the link in round 1 whenever the card advertises 5.0 GT/s.

Verified on the Z77-D3H rig (3× CMP 90HX, x1 PCH slots), 2026-12-08:
all three cards `gen.current=2`, cudabw HtoD/DtoH 0.2→0.4 GB/s (**2.00×**),
20-min hold test **98.3% Gen2** through ~400 canary GSP resume cycles.
Full write-up: `docs/GEN2_MINIMAL_MASKS_20261208.md`.

**Fuse frontier opened** (Aubrey3281/90hx-vfi scan tooling): all three cards
are fuse-limited to **50/84 SM (+34 = +68% compute potential)** — GPC0/1 and
their TPCs are fuse-disabled, not defective; NVDEC 0/2; GPU2 has 2 defective
lanes. Burn plan to 82–84 SM exists; blocker is the goldilocks window (no RIR
on GA102). Next: Pico voltage-glitch injector (RP2 connected to the rig),
porting the GA100 "slow-dip" auto-hunt methodology. Dumps:
`research/fuse-scan-20261208/`.

Compute unlock unchanged: rejoin15 stack, pp512 1770 t/s, all 9 fields full.

---

## State as of 2026-08-16 (historical) — COMPUTE UNLOCKED, PERSISTENT

**Primary stack: rejoin15 port on stock NVIDIA Open `610.43.03`** — the V67
exploit is inlined into the driver init path (patches from pearlfortune/
cmpunlocker v0.1.28 stockflow, vendored in `driver/patches/cmp90-rejoin15/`).
No systemd service, no bootstrap module: at every boot the driver swaps its
signature memdesc after `GFW_BOOT OK`, runs the V67 chain during the RM booter
load (PLM 0xffffff8f → 0xffffffff), writes SS0/SS1 itself, restores the stock
signature, triggers an official FLR and retries `nv_start_device` (rc=0).

```
check.sh: PASS DP=full FFMA=full FMLA16=full FMLA32=full IMLA0..4=full   (9/9 fields)
dmesg   : CMP90_PROD_STACK_SHIFT_PLM_V67: FEAT_PLM_before=0xffffff8f FEAT_PLM_after=0xffffffff
          CMP90_STOCKFLOW_REJOIN12: wrote full-speed selectors ss0_after=0x88888888 ss1_after=0x00000008
          CMP90_STOCKFLOW_REJOIN14: nv_start_device retry completed rc=0
```

**Benchmark (gemma-4-12B-it-QAT-Q4_0, pp512):**
| Metric | Throttled (610.43.03) | Unlocked (rejoin15/610.43.03) |
|--------|----------------------|------------------------------|
| pp512  | 224.10 t/s           | **1770.67 t/s (~7.9×)** |
| tg16   | —                    | 55.48 t/s |

PCIe stays **Gen1 x16** — hardware link cap of the card (LnkCap2: 2.5GT/s only),
re-confirmed on the rejoin15 stack (LnkSta 2.5GT/s, sysfs current=max=2.5GT/s,
`NVreg_EnablePCIeGen3=1` changes nothing). Not a driver issue.

**Stack:** `sudo ./install.sh --profile=cmp90-rejoin15` builds 610.43.03 +
rejoin14/15 patches + kernel-6.12 compat fixes from source and installs to
`/lib/modules/$(uname -r)/updates/cmpunlocker/` (userspace + GSP firmware
`/lib/firmware/nvidia/610.43.03/gsp_ga10x.bin` must be present). Rollback:
`sudo ./remove.sh --yes` → stock driver; the previous bendy2/580.159.03 stack
is backed up at `/root/backup-nvidia-580.159.03-modules/` (modules + userspace +
service unit).

**History:** the previous stack (bendy2 V67 on stock `580.159.03`, unlock at
every boot by `cmp90hx-persistent.service`, pp512 1824 t/s) worked identically;
rejoin15 replaces it because the unlock is baked into the driver (no service).
The 610.43.03 rejoin trick: inject the signature AFTER GFW boot, accept
"PLM open = success" even when the booter returns non-OK, then rejoin the stock
init flow (FLR + retry).

**History note:** earlier 610.x attempts failed because the payload was injected
pre-GFW (boot-time FWSEC/WPR-meta checks reject it); the rejoin trick moves the
injection to post-GFW (after `GFW_BOOT OK`), which is why 610.43.03 works now.
The 610.57.04 port (PR #2) is unnecessary. The HFMA2 Tier 3a software bypass
(llama.cpp fork) is superseded.

---

## Prior Research Summary

## What Works

- [x] Kernel 6.12 port (13 iterations, all API incompatibilities fixed)
- [x] PCI ID `10de:220d` support added (`install.sh`, `constants.yaml`, patches)
- [x] DRM/modeset/peermem excluded (not needed for compute)
- [x] `nvidia.ko` + `nvidia-uvm.ko` build and load stably
- [x] Safe-mode: GPU boots stock, all registers readable

## What We Know

### GSP Falcon Registers (GA102)
From NVIDIA's own `dev_gsp.h`:

| Register | BAR0 Offset | Description |
|----------|-------------|-------------|
| MAILBOX0 | `0x110040` | Falcon internal mailbox 0 |
| MAILBOX1 | `0x110044` | Falcon internal mailbox 1 |
| ENGINE | `0x1103c0` | Falcon engine reset |
| HOST_MBOX(0) | `0x110804` | Host-to-Falcon mailbox |

### GSP Firmware Structure (610.x)
- Outer ELF: `gsp_ga10x.bin` (84 MB)
- Section `.fwimage` at offset `0x40` — flat RISC-V binary (no inner ELF)
- Section `.fwsignature_ga10x` at offset `0x505e06e` (4096 bytes)
- Section `.fwversion` at offset `0x5053064`
- 12 `.fwsignature_*` sections, each 4KB

### Signature Format
```
Header (20 bytes): 01 00 02 00 c8 08 00 00 0c 00 00 00 01 01 00 00 00 02 00 00
  sigSize = 0x08c8 = 2248 bytes (matches sec2/sig.bin)
  offset  = 0x0c = 12 (start of signature data)
```

### PLM State (stock)
```
FEAT:       0xffffff8f (locked, some bits open)
FBPA:       0xffffff0f (locked, more bits open)
WPR:        0x0004cb8f
WPR_CFG:    0x0004cb8f
PCIE_FUSE:  0x002aaaaa
```

### Unlock Target Values
```
SS0:        0x16122002 → 0x88888888
SS1:        0x00000006 → 0x00000008
PCIE_FUSE:  0x002aaaaa → 0x00000000
```

## What We Tried

| Approach | Result | Why Failed |
|----------|--------|------------|
| Kernel module PLM via Falcon (610.x) | `status=0xffff` | ROP shellcode offsets are GA100-specific |
| d3dx9 ROP via dm.bin (610.x) | `status=0xffff` | ROP gadgets point to 580.x booter code |
| d3dx9 ROP + 580.x firmware (610.x driver) | Driver crash | Firmware format incompatible with 610.x parser |
| Direct BAR0 writes from host | Writes ignored | PLM protection active |
| GPU reset + BAR0 writes | Writes ignored | Falcon re-locks PLM during init |

## Key Repositories

| Repo | Description |
|------|-------------|
| `bendy2/cmp90hx` | **The working V67 exploit** for stock 580.159.03 + persistent service (our current unlock stack) |
| `loss-and-quick` (PR #2) | 610.x port, gadget analysis, tools, English translations |
| `Rhonstin/llama-cpp-cmp90hx` | llama.cpp patches — CMP 90HX decode +66% |
| `jonpry` (Zenodo) | Original paper "A Canary in the Crypto Mine" |
| `d3dx9/cmpunlocker` | Python implementation — Falcon emulator + ROP chain |
| `amoghmunikote/cmpunlocker` | Upstream fork — kernel module approach (610.x port) |
| `WildFlash1st/cmp90hx-unlock` | This repository — full research history (GSP audit, 25 driver iterations, issue-rate characterization, kernel 6.12 port) |

## Credits

- **bendy2** — V67 exploit + direct-compute patch for 580.159.03 (`github.com/bendy2/cmp90hx`), the key that finally opened PLM
- **loss-and-quick** — 610.57.04 port, ROP gadget analysis, `lw_catalog_610.py` / `compare_op32.py` / `extract_ucode.py`, documentation and English translations (merged PR #2)
- **Rhonstin** — llama.cpp CMP 90HX patches (decode +66%) and prefill findings
- **jonpry** — "A Canary in the Crypto Mine" (original debug-booter overflow disclosure)
- **d3dx9** — Python Falcon emulator
- **WildFlash1st** — this project: GSP Falcon attack surface audit (v3–v28), SM issue-rate characterization (V2/V1 comparison), kernel 6.12.95 driver port, HFMA2 Tier 3a research, 580.159.03 kernel-compat fixes for 6.12.95

## Remaining Work / Roadmap

### 1. PCIe Gen3 unlock — CONCLUSIVE: Gen1 is HARDWARE-LOCKED (2026-08-15)
The card's PCIe link is **Gen1 x16** (`LnkCap2: 2.5GT/s only`, `LnkSta: 2.5GT/s x16`).
The root port (Xeon E3-1200 v3, 00:01.0) is Gen3 (8GT/s) capable — the bottleneck is
the card itself. Four independent tests prove the Gen1 cap cannot be changed by any
software/firmware path:

| Test | Result |
|------|--------|
| `PCIE_FUSE_OVR` (0x00823810)=0 with **PLM open** | rejected — readback stays 0x002aaaaa |
| `LINK_CONTROL` (0x0008c000)=3 with PLM open | rejected — readback stays 0x2 |
| **RTX 3080 VBIOS flashed** (Manli, device-ID swap works) | `LnkCap2` STILL 2.5GT/s; GSP hangs at memory training (BCT incompatible) |
| Capability registers in **compute-unlocked state** (PLM open, SS0/SS1 written) | `LnkCap/LnkCap2` STILL 2.5GT/s only |
| **FEAT_OVR block probe** (0x08/0x0C/0x18 = 0xFFFFFFFF, PLM open) | 0x0C = SS0 mirror (RO), 0x18 = 0, **0x08 writable** (0x00100282→0x03900bbb, function unknown) — LnkCap2 STILL 2.5GT/s |

Community data (Habr "Тёмные лошадки ИИ", CMP 90HX teardown): the ×4→×16 lane mod
(24 missing AC-coupling caps 0402) works on some CMP PCBs, **but the link stays
PCIe 1.1** even after the mod — Gen1 is baked deeper than the lanes. Device ID
(220D) is also strap-set (unchanged by the 3080 VBIOS). The `PCIE_CFG` strap on
GA102 PG132 is documented as LOW/HIGH POWER selection, not a link-gen selector.

**Conclusion:** PCIe Gen1 is a hardware (strap/fuse/PHY) characteristic of the CMP
90HX. The only remaining avenue is physical strap/PCB analysis (photos of the bare
PCB around the GA102 package + PCIe connector, compared against PG132 schematics),
with no community evidence that it yields Gen3. The unlock (pp512 224→1824 t/s) is
not PCIe-bound and remains fully effective at Gen1.


### 2. Memory upgrade: 10 GB → 20 GB VRAM (open question)
CMP 90HX ships 10 GB GDDR6X (320-bit bus, 8 Gbit modules). Proposal:
- **Hardware:** reball/replace the 10× 8 Gbit modules with **16 Gbit (2 GB) GDDR6X**
  modules → 20 GB on the same 320-bit bus (same chip count, no PCB change in theory)
- **Software:** unlock the 20 GB geometry in driver/VBIOS via FBPA/CFG1/LMR-style
  overrides (the same mechanism the CMP 170HX 8→64 GB path uses), plus training-table
  verification for the new density
- Open questions: 16 Gbit GDDR6X availability/board layout, thermal design, VBIOS
  training tables, memory controller support for the density (needs investigation)

### 3. Graphics (PGRAPH2) — BLOCKED (2026-08-16)

Compute is fully unlocked, but 3D/graphics stay gated. **Full analysis:**
[research/GRAPHICS_UNLOCK_ANALYSIS.md](research/GRAPHICS_UNLOCK_ANALYSIS.md)

**Root cause:** `FEAT_READOUT_0 @ 0x823814` bit8=0 (eFuse, read-only).
Unlike SS0/SS1 (compute), there is **no FEAT_OVR override register** for graphics.

| Register | Compute | Graphics |
|----------|---------|----------|
| Disable | SS0/SS1 @ 0x82381C/820 | FEAT_READOUT_0 @ 0x823814 |
| Override | ✅ FEAT_OVR_SM_SPD | ❌ None exists |
| Type | Writable (PLM open) | eFuse (R/O hardware) |

GSP-RM firmware reads bit8 and skips PGRAPH init if 0 → 7177 registers return
0xBADFxxxx (power-gated). Nouveau is not viable (requires GSP-RM for Ampere).

**Possible paths (all high difficulty):**
1. GSP-RM firmware RE + patch (blocked by PKC/RSA-3K)
2. Undiscovered override register (0x823808 writable but unknown function)
3. Manual PGRAPH init (7177+ registers from RTX dump — impractical)

## Build System

### Safe-mode (GPU works)
```bash
# Builds automatically in safe mode (exploit disabled)
cd /home/it/cmpunlocker-master && ./install.sh --profile=cmp90
```

### Exploit mode
```bash
# Create dmem.bin first, then build (dmem.bin presence disables safe-mode)
mkdir -p /lib/firmware/nvidia/ga102/gsp/
# Create 63KB ROP payload
python3 d3dx9/build_payload.py > /lib/firmware/nvidia/ga102/gsp/dmem.bin
./install.sh --profile=cmp90
```

### After ANY module change
```bash
# Cold reboot required (Falcon hangs otherwise)
shutdown -h now   # then power on manually
```

## Quick Recovery

After a failed exploit attempt (GPU shows `No devices were found`):
```bash
rm -f /lib/firmware/nvidia/ga102/gsp/dmem.bin
cd /home/it/cmpunlocker-master && ./install.sh --profile=cmp90
# COLD REBOOT
```

## File Locations

| File | Purpose |
|------|---------|
| `/home/it/cmpunlocker-master/` | Main project |
| `/home/it/cmpunlocker-master/driver/build.sh` | Build script with all 6.12 fixes |
| `/home/it/cmpunlocker-master/driver/patches/cmp90/0007-*.patch` | CMP90 kernel patch |
| `/home/it/GA102.rom` | GPU VBIOS dump (976 KB) |
| `/home/it/rtx3000/` | Memory channel disabler + BIOSes |
| `/lib/firmware/nvidia/610.43.03/gsp_ga10x.bin` | Active GSP firmware |
| `/lib/firmware/nvidia/ga102/gsp/dmem.bin` | ROP payload (when present) |
| `/lib/modules/*/updates/cmpunlocker/` | Installed patched modules |
| `/tmp/d3dx9-cmpunlocker/` | d3dx9 Python exploit tool |
| `/tmp/nvidia-580.run` | 580.105.08 driver installer |
| `/tmp/nv580_extract/` | Extracted 580.x driver |

## VBIOS Cross-Flash Experiment

See [docs/VBIOS_EXPERIMENT.md](docs/VBIOS_EXPERIMENT.md) — RTX 3080 VBIOS flashed, Device ID substitution works, GSP hangs at memory training.

## Rhonstin's Critical Findings (2026-07-29)

Forked at [Rhonstin/cmp90hx-unlock](https://github.com/Rhonstin/cmp90hx-unlock). Key results:

- ❌ ROP via BooterLoad/ucode09/GSP: all DEAD (0 indirect calls, no copy loops, PLM hardcoded)
- ✅ NEW VECTOR: meta_knob — driver hooks for WPR meta swap before FWSEC
- ✅ NEW VECTOR: other ucodes (not 0x09) — may have indirect calls
- ✅ Correct mailbox: PGSP (0x110040)

## Next Steps

1. Analyze other Falcon ucodes for exploitable characteristics
2. Collaborate with Rhonstin — merge tools + hardware test capability
3. Frankenstein VBIOS — transplant CMP memory timings into RTX 3080 VBIOS

## Log Files

- `/home/it/cmpunlocker-master/logs/install_*.log`

**PCIe Gen2 breakthrough direction (2026-08-15 evening):** the CMP 170HX (GA100)
recipe (abobasixseven/unlock-cmp-170hx) shows Gen2 IS reachable via a combined
PLM+override sequence, NOT straps/VBIOS. Fingerprint on GA102 confirmed the SAME
register addresses work (XVE base 0x88000 matches): OPT_GEN23=0x1 (Gen2/3 disable
set), CYA_0 bit2=1 (DIS_G2), LINK_CONFIG_0 MAX_RATE=Gen1, all PLMs closed.
Driver writes (GPU_REG_WR32 with PLM open): CYA_0 bit2 cleared ✓, PRIV_MISC_1
bits 11,13 set ✓, but OPT_GEN23/LINK_CTRL_2/VSEC rejected — they need the SEC2
Booter CSB write path (extend the V67 ROP payload in the signature area, like
the GA100 recipe's combined 22-register sequence).

**Gen2 booter-path test (2026-08-15 late):** parameterized the V67 payload
(value/regaddr fields) and ran a second kgspExecuteBooterLoad writing
OPT_GEN23=0 via the SEC2 booter (CSB path). Result: booter executed
(status=0x65) but OPT_GEN23 stayed 0x1 — matches the GA100 doc's
"OPT_GEN23/VSEC permanently locked at SEC2 level" symptom (other registers
CYA0/PRIV_MISC_1 write fine). Ambiguity: payload parameterization may have
broken the ROP chain — distinguishing test = write a known-writable register
(SS0) via the same booter path. If SS0 changes, OPT_GEN23 is SEC2-locked and
Gen2 is impossible in software (like the affected CMP 170HX revisions).

**Gen2 distinguishing test (2026-08-15 late):** wrote SS0=0x5 via the same
parameterized second booter execution — SS0 stayed 0x88888888. The second
kgspExecuteBooterLoad does NOT run the payload chain (booter state after V67
prevents re-execution, "WPR2 already up"), OR the chain operand mechanism
differs from the naive (value@0xf948, reg@0xf960) model. Conclusion: the GA100
recipe's "combined 22-register sequence" must run in ONE payload execution —
the bytecode interpreter (jump table @0xe00, write handler @0xe4e) processes
multiple commands per payload. Full decode of the command format is required
for any booter-path (CSB) register write — multi-hour RE. Gen2 remains
unreachable in this session; the register map + CSB boundary are documented.

**Gen2 two-pair test (2026-08-15 late):** single payload with TWO (value, reg)
pairs (PLM + OPT_GEN23 at 0xf9f0/0xf9f8): PLM opened, OPT_GEN23 ignored —
the chain is exactly 18 words (0xf948-0xf9ec) and performs ONE write; 0x81ee
is the terminator. Single-write CSB mechanism fully confirmed + parameterized
(value@0xf948, regaddr@0xf960; SS0=5 test proved it). Multi-write requires
decoding the ROP chain register flow (overflow setup in the booter) — deep RE.

**CSB-write breakthrough + Gen2 final verdict (2026-08-15 night):**
- The V67 payload chain is BLOCK-CONSTRAINED to the FEAT_OVR block:
  registers are addressed as 0x823800 + (low byte of the 0xf960 operand).
  Explains all earlier "CSB-protected" failures: OPT_GEN23 (0x82057c) and
  LINK_CTRL2 (0x880a8) writes actually targeted 0x82387c/0x8238a8.
- **CSB CAN write what the driver cannot within the block: PCIE_FUSE
  (0x00823810) went 0x002aaaaa → 0x00000000 via the V67 chain** (driver
  write was rejected before).
- PCIE_FUSE=0 did NOT open the gates for OPT_GEN23/LINK_CTRL2/VSEC (still
  reject BAR0 writes) and did NOT change LnkCap2.
- **Gen2 final verdict:** unlike the CMP 170HX (whose PHY advertised Gen2
  with only a signaling disable via OPT_GEN23), the CMP 90HX advertises
  LnkCap2 = 2.5GT/s ONLY — the Gen1 PHY capability is fused. Link training
  cannot exceed the advertised capability regardless of any override
  register. Gen2 is not achievable in software on this card.

**PCIE_FUSE restore control test (2026-08-16):** restored PCIE_FUSE to stock
0x002aaaaa via the CSB path (proving the CSB write primitive works both ways:
0x002aaaaa -> 0 -> 0x002aaaaa). nvidia-smi pcie.link.gen.max stayed 2 with the
stock value — **gen.max=2 is a STATIC driver value, NOT a PCIE_FUSE effect**
(the user's hypothesis is disproven; gen.max was 2 before any PCIe experiments).
Combined with the FUSE0test (PCIE_FUSE=0 does not unlock OPT_GEN23/LINK_CTRL2/
VSEC) and LnkCap2=2.5GT/s: **Gen2 is definitively not achievable in software
on this card.**

**Final Gen2 verdict (2026-08-16 night) — every known software avenue is closed:**

On the investigated Manli CMP 90HX **no software method was found** to move the
PCIe PHY/training above Gen1. Changing VBIOS, host config-space mirror,
LINK_CONFIG, PCIE_FUSE, CSB/V67 protected writes and related Gen2 registers
does not lead to Gen2 training. Findings:

1. **Config space is EMULATED and read paths disagree:** raw dword reads
   (od/setpci/lspci -xxx, kernel) see `LnkCap=0x11010140`, `LnkSta=0`,
   `LnkCap2=0`, `LnkCtl2=0x00070813` (Target Link Speed=3=8GT/s!); `lspci -vvv`
   (pciutils prints LnkCap2 only when non-zero) sees LnkCap2=0x1, LnkSta
   2.5GT/s x16, TLS=0. Kernel `max_link_speed` uses the raw values. Mechanism
   unresolved; the lspci path synthesizes "beautiful" values.
2. **nvidia-smi gen.max=2 comes from RM** (NV2080_CTRL_BUS_INFO
   PCIE_LINK_CAP_GEN), NOT from config space.
3. **XVE 0x88000 is a byte-exact mirror of the PCIe config-space capability
   block** (0x78..0xFF): 0x8807c=DevCap=0x112c8de1, 0x88088=LnkCap,
   0x8809c=LnkCtl2=0x00070813, 0x880a0=LnkSta2=0x400. **The mirror is
   host-writable**: 0x88088 (LnkCap) via GPU_REG_WR32 changed the raw config
   LnkCap to 0x11010143 (Gen3). LnkCap2 mirror (0x88098) is badf (unreadable).
   Documented separately: `docs/XVE_CONFIG_MIRROR.md`.
4. **Advertising Gen3 does NOT move the link** (stays Gen1 after FLR retrain):
   PHY training follows internal registers, not the config-space advertisement.
5. **OPT_GEN23 (0x82057c) = 1 (Gen2/3 disable) is hardware-protected — ALL
   write paths rejected:** GPU_REG_WR32 (RM honors PLM), rm_reg ioctl (RM),
   and **the SEC2 CSB chain itself** (GEN23_CSB test: fresh-boot first V67
   writing 0 to 0x82057c; status=0x65 but OPT_GEN23 readback stays 1).
6. **kflcnReset + repeated V67 does NOT re-run the chain** (chain executes
   once per cold boot; st=0x65 only means "booter launched").
7. **rm_reg (NV2080_CTRL_GPU_REG_OPS ioctl, `research/rm_reg.c`) gives live
   BAR0 read/write** via the loaded driver (reads always work; writes honor
   PLM). Compiled at `research/rm_reg`.
8. Reusable assets: capstone installed; `d3dx9/cmpunlocker` and
   `bendy2/cmp90hx` cloned to `/root/` (GA100 emulator + ROP tools); GA102
   booter image is AES-encrypted (unknown key; IMEM/DMEM host reads return
   badf). Clean bootstrap source backup: `/root/cmp90hx-kernel_gsp.c.clean.bak`.
9. One reboot trashed `nvidia.ko.bootstrap` to 0 bytes (cause unknown, one-off;
   backups now kept in /root).

**Verdict (experimental): no software method was found on this card to move the
PCIe PHY/training above Gen1.** OPT_GEN23 is protected from every tested write
path (RM, rm_reg, SEC2 CSB); the PHY advertises and trains 2.5GT/s regardless
of config-space overrides. A new hardware-independent finding would be needed
to revisit this.

---

## 2026-08-22 — GEN3ADV campaign: PCIe Gen2+ front closed via XP3G PLM discovery

Full write-up: `docs/GEN3ADV_XP3G_RESEARCH.md`. Highlights:

1. **XVE mirror map corrected** (was shifted one dword): LnkCap=`0x88084`,
   LnkCtl/Sta=`0x88088`, LnkCap2=`0x880a4`, LnkCtl2=`0x880a8`. The Aug-16
   "advertise Gen3" experiment wrote Link *Control*, not Capabilities.
2. With FEAT PLM open, host writes: LnkCap / LnkCap2 / LnkCtl2 **rejected**;
   LnkCtl `0x88088` writable (toggle control ✓); CYA `0x8C2C0` bit2 clear
   sticks; link policy `0x8C040`/rate `0x8C1C0` rejected (XP3G-gated).
3. **XP3G privilege domain found on GA102 at the same address as TU102:
   `0x8E1B0 = 0xFFFFFF8F` (locked).** Host write rejected; SEC2-falcon write
   via the signature-swap pipeline also rejected (V5, pre-FLR readback).
4. xrip/cmp50hx-unlock recipe (TU102) transferred end-to-end: link-policy
   registers `0x8841C/0x88610/0x8C2C0/0x8C040/0x8C1C0`, LTSSM kick `0x8872C=6`,
   host retrain. On GA102 everything behind XP3G PLM is unreachable — on
   TU102 the same signature mechanism opens it. Difference = die fuses.
5. Five instrumented builds (GEN3ADV-V1…V5): payload retargeting of the V67
   single-write chain (value@0xf948, addr@0xf960), one-shot poison gate,
   pre-FLR readback instrumentation, warm trigger via SS0/SS1 clearing with
   the driver unloaded (never clear SS while GSP is live — RmInitAdapter
   4/4 failure), batch register sweeper (`research/xve_sweep.c`, all 350
   XVE WR-map registers in one EXEC_REG_OPS ioctl).
6. Cold-boot GFW_BOOT hangs observed 2/2 on custom builds; warm FLR-cycle
   reloads are reliable. Recovery: FLR + known-good module
   (`/root/backup-nvidia-610.43.03-modules/nvidia.ko.rejoin15-working`).

**Verdict (final, evidence matrix across host±PLM, SEC2-falcon, all register
classes): no software path raises PCIe above Gen1 on this sample. The XP3G
PLM lock and the 2.5GT/s-only vector are fuse-derived. Re-test any other 90HX
sample by reading `0x8E1B0` first.** Machine restored: normal rejoin15 module,
PLM open, SS0/SS1 full, compute unlock active.
