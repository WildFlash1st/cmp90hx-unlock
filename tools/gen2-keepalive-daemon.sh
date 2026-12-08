#!/usr/bin/env bash
# ============================================================================
# gen2-keepalive-daemon.sh — удержание PCIe Gen2 (5 GT/s) на CMP 90HX.
#
# Почему прежний подход не работал (bench/gen2-keepalive.sh): он долбил retrain
# каждые 0.1 с, но retrain не поднимает скорость выше РЕКЛАМИРУЕМОЙ
# (max_link_speed). Когда GSP-RM откатывает конфиг, карта снова объявляет
# 2.5 GT/s — retrain бессилен, пока патченный модуль не перепишет late Gen2
# config (это происходит при загрузке модуля, при открытых XP3G/XVE масках).
# Плюс 0.1 с × systemd Restart = start-limit-hit.
#
# Лестница (каждая ступень только если предыдущая не помогла):
#   A. retrain        — setpci target speed + bridge retrain bit (дёшево)
#   B. reload модуля  — модуль заново пишет late Gen2 config; не поможет,
#                       если маски закрыты (тогда нужен полный apply)
#   C. full apply     — 27 reload-циклов на карту, ~10 мин; ТОЛЬКО при
#     (GEN2_AUTO_APPLY=1) и только на простое (нет CUDA-клиентов)
#
# Reload/apply никогда не выполняются при живых CUDA-клиентах. На каждую карту
# ведётся счётчик неудач: после GEN2_MAX_STRIKES попыток ступени B/C для неё
# отключаются (остаётся только retrain) — иначе упрямая карта (у нас 81:00.0)
# гоняла бы перезагрузку модуля бесконечно.
#
# Usage: gen2-keepalive-daemon.sh [--once|--status|--help]
# Env: GEN2_POLL=15 GEN2_ACT_COOLDOWN=120 GEN2_RELOAD_COOLDOWN=600
#      GEN2_APPLY_COOLDOWN=3600 GEN2_MAX_STRIKES=3 GEN2_AUTO_APPLY=0 GEN2_LOG=...
# ============================================================================
set -uo pipefail

DIR="/root/rejoin16"
TARGET="5.0 GT/s PCIe"
LOG="${GEN2_LOG:-/var/log/cmp90-gen2-keepalive.log}"
POLL="${GEN2_POLL:-15}"
ACT_COOLDOWN="${GEN2_ACT_COOLDOWN:-120}"
RELOAD_COOLDOWN="${GEN2_RELOAD_COOLDOWN:-600}"
APPLY_COOLDOWN="${GEN2_APPLY_COOLDOWN:-3600}"
MAX_STRIKES="${GEN2_MAX_STRIKES:-3}"
AUTO_APPLY="${GEN2_AUTO_APPLY:-0}"
LOCK="/run/cmp90-gen2-keepalive.lock"
STATE="/run/cmp90-gen2-keepalive.state"

ts() { date '+%Y-%m-%d %H:%M:%S'; }
log() { echo "$(ts) $*" | stdbuf -oL tee -a "$LOG" >/dev/null; }

cards()     { lspci -Dnn | awk '/10de:220d/ {print $1}'; }
cur_speed() { cat "/sys/bus/pci/devices/$1/current_link_speed" 2>/dev/null; }
max_speed() { cat "/sys/bus/pci/devices/$1/max_link_speed"     2>/dev/null; }
# Живой LnkCap из config space (1=2.5GT/s, 2=5GT/s). Sysfs max_link_speed —
# КЭШ ядра с момента boot-энумерации: когда модуль потом переписывает LnkCap,
# sysfs остаётся старым и демон раньше решал «рекламируют 2.5», хотя карта
# уже рекламировала 5.0 (находка 08.12.2026).
lnkcap_speed() {
    local v; v="$(setpci -s "$1" CAP_EXP+0c.l 2>/dev/null)" || { echo 0; return; }
    echo $(( 0x${v:-0} & 0xf ))
}
bridge_of() { basename "$(readlink -f "/sys/bus/pci/devices/$1/..")" 2>/dev/null; }
now()       { date +%s; }

# --- состояние: "<key> <value>" (ключи reload@BDF / apply@BDF / strikes@BDF) --
state_get() { [[ -f "$STATE" ]] && awk -v k="$1" '$1==k{print $2; found=1} END{if(!found) print 0}' "$STATE" || echo 0; }
state_set() {
    local t; t="$(mktemp)"
    { [[ -f "$STATE" ]] && grep -v "^$1 " "$STATE"; echo "$1 $2"; } > "$t"
    mv "$t" "$STATE"
}

# Повторяющиеся сообщения — в лог не чаще раза в <сек> на один и тот же ключ
# (ключ меняется вместе с состоянием линков, поэтому смена видна сразу).
log_throttled() {
    local key="$1" iv="$2"; shift 2
    local t; t="$(now)"
    (( t - $(state_get "log@$key") < iv )) && return 0
    state_set "log@$key" "$t"
    log "$@"
}

degraded_cards() {
    local bdf
    for bdf in $(cards); do
        [[ "$(cur_speed "$bdf")" == "$TARGET" ]] || echo "$bdf"
    done
}

# Карты, которым retrain вообще может помочь: только те, что уже рекламируют
# 5 GT/s (живой LnkCap). Ниже рекламируемого максимума retrain не поднимет —
# там нужен reload/apply, поэтому дёргать линк бессмысленно.
retrainable_cards() {
    local bdf
    for bdf in $(cards); do
        [[ "$(cur_speed "$bdf")" == "$TARGET" ]] && continue
        [[ "$(lnkcap_speed "$bdf")" -ge 2 ]] && echo "$bdf"
    done
}

#_CUDA-клиенты = процессы с CUDA-контекстом. Фанни-фолбэк через fuser УБРАН
# 08.12.2026: канарейка (опрос nvidia-smi каждые 5с) ловилась как «клиент»
# почти постоянно, и демон часами писал «линки не трогаем», хотя нагружения не было.
cuda_busy() {
    local apps
    apps="$(nvidia-smi --query-compute-apps=pid --format=csv,noheader 2>/dev/null | tr -d ' ')"
    [[ -n "$apps" ]] && return 0
    return 1
}

# Многораундовый retrain (стиль патча 0017 Wh1stle05/cmp90hx): одиночный
# toggle RL проигрывает гонку с GSP-RM; 5 раундов × (re-toggle + 4с опрос).
# Работает только когда карта рекламирует 5 GT/s (живой LnkCap >= 2).
retrain_card() {
    local bdf="$1" up lnkctl newctl i round sta sp
    up="$(bridge_of "$bdf")"
    [[ -n "$up" ]] || { log "retrain ${bdf}: upstream bridge не найден"; return 1; }
    setpci -s "$bdf" CAP_EXP+30.w=0x0002 2>/dev/null
    setpci -s "$up"  CAP_EXP+30.w=0x0002 2>/dev/null
    for round in 1 2 3 4 5; do
        lnkctl="$(setpci -s "$up" CAP_EXP+10.w 2>/dev/null)" || return 1
        printf -v newctl '0x%04x' $(( 16#$lnkctl | 0x20 ))
        setpci -s "$up" CAP_EXP+10.w="$newctl" 2>/dev/null
        for i in $(seq 1 40); do
            sleep 0.1
            sta="$(setpci -s "$bdf" CAP_EXP+12.w 2>/dev/null)" || return 1
            sp=$(( 0x$sta & 0xf ))
            if (( sp >= 2 )); then
                log "retrain ${bdf} (${up}) -> Gen2 (round $round)"
                return 0
            fi
        done
    done
    log "retrain ${bdf} (${up}) -> Gen1 после 5 раундов (LnkSta=${sta:-?})"
    return 1
}

retrain_all_degraded() {
    local bdf ok=0
    for bdf in $(degraded_cards); do retrain_card "$bdf" && ok=$((ok+1)); done
    echo "$ok"
}

# --- ступень B --------------------------------------------------------------
reload_modules() {
    log "reload: выгружаю nvidia-стек"
    modprobe -r nvidia_drm nvidia_modeset nvidia_uvm nvidia_peermem nvidia 2>/dev/null
    sleep 2
    if lsmod | grep '^nvidia ' >/dev/null; then
        log "reload: модуль держится (CUDA-клиент?) — отмена"
        return 1
    fi
    modprobe nvidia || { log "reload: modprobe nvidia FAILED"; return 1; }
    sleep 2
    nvidia-smi --query-gpu=name --format=csv,noheader >/dev/null 2>&1
    modprobe nvidia-uvm 2>/dev/null
    sleep 1
    log "reload: готово (модуль переписал late Gen2 config)"
}

# --- ступень C --------------------------------------------------------------
full_apply() {
    local bdf="$1" out
    log "apply: полный rejoin16 apply для ${bdf} (~10 мин, 27 циклов)"
    out="$(CMP90_BDF="$bdf" CMP90_SKIP_PREFLIGHT=1 timeout 1800 bash "$DIR/run-gen2-apply.sh" 2>&1)"
    echo "$out" | tail -3 | while read -r l; do log "  | $l"; done
    [[ "$(cur_speed "$bdf")" == "$TARGET" ]]
}

# --- основной разбор деградации --------------------------------------------
handle_degraded() {
    local bdf t reload_ok left rt

    # Пока на картах есть живой CUDA-клиент (майнинг/LLM) — линки не трогаем вообще,
    # даже «дешёвый» retrain: дёргать PCIe под нагрузкой 250 Вт на карту — ровно тот
    # сценарий, от которого риг замерзает молча (30.09.2026, дважды, без единой строки
    # в журнале). Майнингу Gen2 не нужен (pearlhash ~5 МБ/с на карту), LLM его не удержит.
    if cuda_busy; then
        log_throttled cuda-busy 1800 \
            "линк не на Gen2 ($(report)), есть CUDA-клиенты (майнер/LLM) — линки не трогаем вообще (ни retrain, ни reload/apply)"
        return
    fi

    # A. retrain — только для карт, которые рекламируют 5 GT/s (живой LnkCap):
    # остальным retrain не поможет, и дёргать линк каждые 2 минуты смысла нет.
    rt="$(retrainable_cards)"
    if [[ -n "$rt" ]]; then
        for bdf in $rt; do retrain_card "$bdf" >/dev/null; done
    else
        log_throttled "retrain-useless-$(report | tr ' ' '_')" 3600 \
            "retrain бессилен (живой LnkCap=2.5 GT/s — late Gen2 config не доехал) — нужен apply; минимум = 2 маски (0x823800+0x88fe8) через minimal-gen2.sh ~40с/карту"
    fi
    left="$(degraded_cards)"
    [[ -z "$left" ]] && { log "OK после retrain: $(report)"; return; }

    # B. reload модуля (с cooldown и лимитом попыток на карту)
    for bdf in $left; do
        local strikes; strikes="$(state_get "strikes@$bdf")"
        if (( strikes >= MAX_STRIKES )); then
            log_throttled "strikes-$bdf" 86400 \
                "${bdf}: ступени B/C отключены (${strikes} неудач) — LnkCap=$(lnkcap_speed "$bdf") (живой), нужен ручной прогон minimal-gen2.sh или gen2-apply-all-cards.sh"
            continue
        fi
        t="$(now)"
        if (( t - $(state_get "reload@$bdf") < RELOAD_COOLDOWN )); then
            log "${bdf}: reload в cooldown"
            continue
        fi
        state_set "reload@$bdf" "$t"
        if (( $(lnkcap_speed "$bdf") >= 2 )); then
            log "${bdf}: рекламирует 5 GT/s, но линк $(cur_speed "$bdf") — пробую retrain после reload"
        fi
        if reload_modules; then
            retrain_all_degraded >/dev/null
        fi
        if [[ "$(cur_speed "$bdf")" == "$TARGET" ]]; then
            state_set "strikes@$bdf" 0
            log "${bdf}: восстановлен через reload+retrain"
        else
            state_set "strikes@$bdf" "$(( strikes + 1 ))"
            log "${bdf}: reload не помог (живой LnkCap=$(lnkcap_speed "$bdf"), sysfs max=$(max_speed "$bdf"))"
            break   # модуль только что перезагружен; остальные карты — следующим кругом
        fi
    done

    left="$(degraded_cards)"
    [[ -z "$left" ]] && { log "OK: $(report)"; return; }

    # C. полный apply — только по явному разрешению
    for bdf in $left; do
        (( $(state_get "strikes@$bdf") >= MAX_STRIKES )) && continue
        if [[ "$AUTO_APPLY" != "1" ]]; then
            log "${bdf}: маски закрыты, авто-apply выключен (GEN2_AUTO_APPLY=0) — нужен ручной прогон"
            continue
        fi
        t="$(now)"
        if (( t - $(state_get "apply@$bdf") < APPLY_COOLDOWN )); then
            log "${bdf}: apply в cooldown"
            continue
        fi
        state_set "apply@$bdf" "$t"
        if full_apply "$bdf"; then
            state_set "strikes@$bdf" 0
            log "${bdf}: восстановлен через apply"
        else
            state_set "strikes@$bdf" "$(( $(state_get "strikes@$bdf") + 1 ))"
        fi
    done
} 9>"$LOCK"

report() {
    local bdf line=""
    for bdf in $(cards); do line+=" ${bdf#0000:}=$(cur_speed "$bdf" | cut -d' ' -f1)"; done
    echo "${line# }"
}

status_mode() {
    declare -A IDX
    local idx bus d b f norm
    while IFS=', ' read -r idx bus; do
        bus="${bus//[[:space:]]/}"
        IFS=: read -r d b f <<< "$bus"
        norm="0000:${b}:${f}"
        IDX["$norm"]="$idx"
    done < <(nvidia-smi --query-gpu=index,pci.bus_id --format=csv,noheader 2>/dev/null)

    printf '%-14s %-15s %-15s %-10s %-8s %s\n' BDF cur sysfs-max lnkcap-live gpu strikes
    for bdf in $(cards); do
        printf '%-14s %-15s %-15s %-8s %-8s %s\n' "$bdf" \
            "$(cur_speed "$bdf")" "$(max_speed "$bdf")" \
            "$(lnkcap_speed "$bdf")" \
            "cuda:${IDX[$bdf]:-?}" "$(state_get "strikes@$bdf")"
    done
    nvidia-smi --query-gpu=index,pci.bus_id,pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current --format=csv 2>/dev/null
    echo "--- состояние (reload/apply timestamps, strikes) ---"
    [[ -f "$STATE" ]] && cat "$STATE" || echo "(нет состояния)"
}

case "${1:-}" in
    --help|-h) sed -n '2,30p' "$0"; exit 0 ;;
    --status)  status_mode; exit 0 ;;
    --once)    handle_degraded; echo "done: $(report)"; exit 0 ;;
esac

log "=== keepalive start (poll=${POLL}s, auto-apply=${AUTO_APPLY}, max-strikes=${MAX_STRIKES}) cards: $(cards | tr '\n' ' ')==="
while :; do
    if [[ -z "$(degraded_cards)" ]]; then
        # карта здорова -> сбрасываем счётчик неудач (в т.ч. после ручного apply)
        for bdf in $(cards); do
            [[ "$(state_get "strikes@$bdf")" != "0" ]] && state_set "strikes@$bdf" 0
        done
        sleep "$POLL"
        continue
    fi
    # деградация должна подтвердиться двумя проверками подряд: во время
    # GSP-инициализации линк мигает Gen1→Gen2 сам, дёргать его вредно
    sleep "$POLL"
    [[ -z "$(degraded_cards)" ]] && continue
    log_throttled "link-$(report | tr ' ' '_')" 1800 "линк не на Gen2: $(report)"
    handle_degraded
    log_throttled "after-$(report | tr ' ' '_')" 1800 "после попытки: $(report)"
    sleep "$ACT_COOLDOWN"
done
