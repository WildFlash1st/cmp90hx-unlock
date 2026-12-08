#!/usr/bin/env bash
# Минимальный Gen2-apply по находкам Wh1stle05/cmp90hx (docs/PCIE-GEN2-FINDINGS.md):
# для Gen2 достаточно двух масок: 0x823800 (FEAT_OVR_ECC_PLM) + 0x88fe8 (XVE для PRIV_MISC_1/LTSSM).
# Machine-local: requires /root/rejoin16 (run-gen2-apply.sh + bench/rejoin16-cycle.sh
# from the jdowning100/cmpunlocker rejoin16 stack) and 10de:220d cards.
# 0xffffff8f/0xffffffcf — ЗАКРЫТЫЕ паттерны; нужна ровно 0xffffffff (readback-проверка).
# После открытия — один reload модуля: late Gen2 config пройдёт, линк тренируется изнутри.
# Usage: minimal-gen2.sh [bdf ...]   (по умолчанию все 10de:220d)
set -uo pipefail
DIR="/root/rejoin16"
CYCLE="$DIR/bench/rejoin16-cycle.sh"
ART="$DIR/90hx/artifacts/610.43.03-6.12.95+deb12-amd64-rejoin16-pcie-jtag-plm"
MASKS="0x00823800 0x00088fe8"
TS="$(date +%Y%m%d-%H%M%S)"
LOG="$DIR/minimal-gen2-$TS.log"

say() { echo "minimal-gen2: $*" | stdbuf -oL tee -a "$LOG"; }

mapfile -t BDFS < <(lspci -Dnn | awk '/10de:220d/ {print $1}')
[[ ${#BDFS[@]} -gt 0 ]] || { say "нет карт"; exit 1; }
if [[ $# -gt 0 ]]; then BDFS=("$@"); fi
say "карты: ${BDFS[*]}"

# Канарейц/демон держат /dev/nvidia* — мешают выгрузке модуля в циклах
systemctl stop prl-canary cmp90-gen2-keepalive 2>/dev/null

# 1. Открыть маски (с readback-проверкой и повторами — первая запись часто NO-EFFECT)
for bdf in "${BDFS[@]}"; do
    for addr in $MASKS; do
        ok=0
        for try in 1 2 3 4 5 6; do
            out="$(CMP90_ARTIFACT="$ART" CMP90_BDF="$bdf" bash "$CYCLE" "$addr" 0xffffffff 2>&1)"
            # успех = readback=0xffffffff и вердикт драйвера OK (не NO-EFFECT)
            if echo "$out" | grep -qE 'readback=0xffffffff polls=[0-9]+ OK'; then ok=1; break; fi
            sleep 1
        done
        if [[ $ok == 1 ]]; then
            say "$bdf $addr открыта (try $try)"
        else
            say "$bdf $addr FAIL: ${out: -200}"
        fi
    done
done

# 2. Один reload модуля — late Gen2 config + retrain на каждой карте
say "reload nvidia-стека..."
systemctl stop prl-canary cmp90-gen2-keepalive 2>/dev/null
for try in 1 2 3; do
    modprobe -r nvidia_uvm nvidia_drm nvidia_modeset nvidia 2>/dev/null
    sleep 1
    lsmod | grep -q '^nvidia ' || break
done
lsmod | grep -q '^nvidia ' && { say "FATAL: nvidia не выгрузился"; exit 1; }
modprobe nvidia || { say "FATAL: modprobe nvidia упал"; exit 1; }
sleep 5

# 3. Верификация
for bdf in "${BDFS[@]}"; do
    cur="$(cat /sys/bus/pci/devices/$bdf/current_link_speed 2>/dev/null)"
    lnkcap="$(setpci -s "$bdf" CAP_EXP+0c.l 2>/dev/null)"
    lnksta="$(setpci -s "$bdf" CAP_EXP+12.w 2>/dev/null)"
    say "$bdf cur=$cur LnkCap=$lnkcap LnkSta=$lnksta"
done
nvidia-smi --query-gpu=pci.bus_id,pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current --format=csv,noheader | tee -a "$LOG"
dmesg | grep -i 'CMP90 Gen2\|REJOIN16' | tail -6 | tee -a "$LOG"
systemctl start prl-canary cmp90-gen2-keepalive 2>/dev/null
say "done (лог: $LOG)"