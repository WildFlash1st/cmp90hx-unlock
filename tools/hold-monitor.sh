#!/usr/bin/env bash
# Монитор удержания Gen2: раз в 30с — LnkSta speed всех карт + счётчик resume-циклов.
set -u
DUR="${1:-1200}"   # секунд
OUT="${2:-/root/rejoin16/hold-monitor.log}"
GPUS="0000:02:00.0 0000:03:00.0 0000:04:00.0"
end=$(( $(date +%s) + DUR ))
echo "# hold-monitor start $(date '+%F %T') dur=${DUR}s" > "$OUT"
while [ "$(date +%s)" -lt "$end" ]; do
    line="$(date '+%H:%M:%S')"
    for g in $GPUS; do
        sp=$(( 0x$(setpci -s "$g" CAP_EXP+12.w 2>/dev/null || echo 0) & 0xf ))
        line+=" $( [ "$sp" -ge 2 ] && echo G2 || echo G1 )"
    done
    line+=" resumes=$(dmesg | grep -c 'REJOIN15: leaving' 2>/dev/null)"
    echo "$line" >> "$OUT"
    sleep 30
done
echo "# hold-monitor end $(date '+%F %T')" >> "$OUT"