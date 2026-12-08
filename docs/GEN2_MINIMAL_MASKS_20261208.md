# PCIe Gen2 on CMP 90HX — root cause closed, minimal 2-mask apply (2026-12-08)

Status: **Gen2 solved end-to-end on all three rig cards** (Z77-D3H, x1 PCH slots).
DMA verified at exactly 2.00× Gen1; link holds through GSP resume churn.
This document closes the "Gen2 does not stick" problem that was open since 2026-09-26.

## 1. Root cause: the masks were never open

The rejoin16 module gate (`nv_cmp90hx_gen2_config` in `kernel-open/nvidia/nv.c`)
accepts `0xffffffff`, `0xffffffcf` **and** `0xffffff8f` at `0x823800` as "open".
The last two are **closed patterns** (RO-zero families) on this silicon sample —
our own `run-gen2-apply.sh` preflight already knew this ("0xffffff8f/0xffffffcf
are CLOSED patterns on this sample") while the module gate did not.

Consequence of the too-lenient gate: after every module reload the late Gen2
config (PRIV_MISC_1 `0x8841c`, LTSSM `0x8872c`, LINK_CONFIG_0 `0x8c040`) was
written but **did not propagate** — the card kept advertising 2.5 GT/s
(`LnkCap = 0x00453d01`), so any retrain settled back at Gen1
(`status=0x1011`). With fully open masks (`0xffffffff` exactly) the same writes
propagate (`LnkCap = 0x00453d02` — the August PUC value) and the link trains.

Observed all day 2026-12-08: reload → config write → `LnkCap` stays `...01` →
retrain fails; after the mask table runs → `LnkCap` flips to `...02` → Gen2.

## 2. Minimal mask set: 2 of 34

Credit: **Wh1stle05/cmp90hx** (`docs/PCIE-GEN2-FINDINGS.md`, Sep 2026 —
ordered-list method, link checked after every reload cycle on clean cards).

Required for Gen2:

| Mask | Register | Why |
|------|----------|-----|
| `0x00823800` | FEAT_OVR_ECC_PLM | module gate + FEAT privilege |
| `0x00088fe8` | XVE privilege | covers PRIV_MISC_1 `0x8841c` and LTSSM override `0x8872c` |

**Not required for Gen2:** all XP3G masks (`0x8e1b0`–`0x8e1f0`), all OPTB masks
(`0x8200d0`–`0x8200f4`), the other XVE masks (`0x88fec/f0/f4/f8`, `0x88ab4`),
`0x823b04` (GFX clock-bin select only).

Cold-boot apply drops from ~9 min/card (27-cycle table) to **~40 s/card**
(2 Booter writes with readback verification — the first write to a fresh mask
often reports NO-EFFECT, the identical second write lands; retry loop needed).
Script: `tools/minimal-gen2.sh` (this repo). Verified 2026-12-08 on 3× CMP 90HX:
both masks opened on try 1 for every card.

## 3. Retrain: multi-round, and who wins the race

The in-module single RL-toggle (rejoin16 original) loses the race against
GSP-RM link management on most reloads (`CMP90 Gen2: retrain completed without
Gen2 link (status=0x1011)`). Wh1stle05's patch `0017` fixes this in-module
(5 rounds × re-assert RL + 4 s poll).

On this rig the equivalent userspace loop **succeeds in round 1** whenever the
card advertises 5.0 GT/s (masks open, config propagated) — including while the
flight-recorder canary polls every 5 s:

```
setpci -s <gpu> CAP_EXP+30.w=0x0002        # LNKCTL2 target 5 GT/s (gpu+bridge)
for round in 1..5:
    ctl=$(setpci -s <bridge> CAP_EXP+10.w) # LNKCTL
    setpci -s <bridge> CAP_EXP+10.w=$(( ctl | 0x20 ))   # re-assert RL
    poll LnkSta (CAP_EXP+12.w, bits 3:0 >= 2) up to 4 s
```

Important: retrain only helps **above the advertised maximum**. After a cold
boot (masks re-locked) the card advertises 2.5 again → run `minimal-gen2.sh`
first, retrain second.

## 4. Which indicators lie

| Source | Value on 2026-12-08 | Truth |
|--------|--------------------|-------|
| `nvidia-smi pcie.link.gen.max` | 2 | RM cache, can read 2 while LnkCap advertises 2.5 |
| sysfs `max_link_speed` | 2.5 GT/s | kernel boot-time cache; stale after the module rewrites LnkCap |
| `setpci CAP_EXP+0c.l` bits 3:0 | 1 → 2 after apply | **live LnkCap advertisement** (1=2.5, 2=5 GT/s) |
| `setpci CAP_EXP+12.w` bits 3:0 | 1 → 2 after retrain | **live LnkSta current speed** |
| sysfs `current_link_speed` | tracks LnkSta | live (fine to use) |

The keepalive daemon was fixed accordingly (`tools/gen2-keepalive-daemon.sh`):
live LnkCap for the "retrainable" decision, 5-round retrain, and `cuda_busy`
without the fuser fallback (the canary's 5 s `nvidia-smi` polls masqueraded as
"CUDA clients" for hours, blocking every recovery step).

## 5. Results (2026-12-08, Z77-D3H, 3× CMP 90HX in x1 PCH slots)

- Full apply (GPU1) then minimal apply (GPU0/GPU2): **all three cards Gen2 x1**,
  `nvidia-smi gen.current=2`, `LnkCap=0x00453d02`, AER ce/ue = 0.
- `cudabw` (256 MiB × 30 pinned copies): HtoD/DtoH **0.2 → 0.4 GB/s = 2.00×**
  on every card (x1 slot ceiling; on X99 x16 the August figure was 6.6 GB/s).
- Hold test, 20 min, canary resume churn (~400 GSP re-init cycles):
  **118/120 card-samples at Gen2 = 98.3%**. The only dip (2 samples, <30 s)
  coincided with a module reload window; recovery was automatic.
- After cold boot masks re-lock → `tools/minimal-gen2.sh` (~2 min for 3 cards)
  restores everything; warm reboot keeps masks with luck, the script checks
  and only re-opens what is missing.

## 6. Fuse frontier (next project): 50/84 SM

Read-only fuse scan of all three cards with the Aubrey3281/90hx-vfi tooling
(`scripts/scan/ga102_capability.py`; needs a driver-unload window — resource0
mmap is blocked while nvidia.ko is loaded on kernel 6.12). Dumps:
`research/fuse-scan-20261208/`.

| Unit | Now | Fuse-max | Gain | Note |
|------|----:|---------:|-----:|------|
| SM   | 50  | 84       | +34  | GPC0+GPC1 fully disabled (`GPC_DISABLE=0x3`), all TPCs of GPC0/1 (`0x3F`), TPC0 of GPC2–6 (`0x1`) — **fuse-disabled, not defective** |
| PES  | 15/21 | 21     | +6   | |
| ROP  | 10/14 | 14     | +4   | |
| L2   | 20/48 | 48     | +28  | runtime L2 still reads 2.5 MiB (GSP/VBIOS-limited per Wh1stle05 L2-FINDINGS) |
| NVDEC| 0/2 | 2        | +2   | both decode engines fuse-disabled |
| LTC  | 10/12 | 12     | +2   | |

GPU2 (04:00.0) additionally carries 2 defective SM lanes (fuse-open 82).

Burn plan exists (90hx-vfi `docs/90hx-ga102-fuse-rescan.md` §5): stage 1 =
8 spare rows (0x14D–0x154, row 0x14D first as write-path validation) → 82 SM;
stage 3 → 84 SM but needs PCIe coupling capacitors soldered first (bit144 may
be PCIe-class). **Blocker:** GA102 has no RIR — every FF change needs a fresh
*goldilocks window* (DSOV→0 via NVVDD voltage glitch). 90hx-vfi spent 5000
NVVDD shots + 276 PERST# + 150 FB-injection shots without reaching it; the
GA100 lab (darkmaniac7/cmp170hx-8gb-vfi-tools) reached the window with a Pico
injector and "slow-dip" auto-hunt (7 cards, 70→122 SM, Nov 2026). Next step:
port that hunt methodology to GA102 with the 90hx-vfi Pico 2 injector
firmware; a Raspberry Pi (RP2 Boot, `2e8a:0003`) is now connected to the rig.

## 7. Repro / recovery runbook

```bash
# after cold boot (masks re-locked), miner stopped:
bash /root/rejoin16/minimal-gen2.sh            # ~40 s/card, all 10de:220d
# verify:
nvidia-smi --query-gpu=pci.bus_id,pcie.link.gen.current --format=csv
# expect gen.current=2; if a card lags:
#   multi-round retrain (§3) — works whenever LnkCap advertises 5.0
# full 27-cycle table (also opens XP3G/OPTB, sets GFXSEL=0x4 full gfx):
CMP90_BDF=<bdf> bash /root/rejoin16/run-gen2-apply.sh
```