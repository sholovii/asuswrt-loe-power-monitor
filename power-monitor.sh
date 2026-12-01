#!/bin/sh
# power-monitor.sh — Telegram notifications when mains power goes out or comes back.
#
# How it works: the router (on a UPS) pings indicator devices that are powered
# from a line with no backup. If at least one replies, power is on. If none
# reply for several checks in a row, power is off.
#
# Commands:
#   power-monitor.sh run        one series of checks (called from cron every minute)
#   power-monitor.sh install    add the cron job (cru)
#   power-monitor.sh uninstall  remove the cron job
#   power-monitor.sh test       send a test message
#   power-monitor.sh status     show the current state
#   power-monitor.sh diag       print an environment and connectivity report
#   power-monitor.sh loe        fetch and show the LOE outage schedule for LOE_GROUP
#   power-monitor.sh stats      show the time without power this and last week / month
#   power-monitor.sh autostart  survive reboots: set up start from a USB drive (stock firmware)
#
# Compatible with busybox ash (stock ASUS firmware / Merlin).

# cron runs with a minimal environment: make sure curl, nvram etc. are found
export PATH="$PATH:/sbin:/bin:/usr/sbin:/usr/bin:/opt/sbin:/opt/bin"
[ -n "$HOME" ] || export HOME=/root

BASE_DIR="${PM_BASE_DIR:-$(cd "$(dirname "$0")" && pwd)}"
TMP_DIR="${PM_TMP_DIR:-/tmp}"
CONF="$BASE_DIR/power-monitor.conf"

STATE_FILE="$BASE_DIR/state"          # "on|off <epoch>" — written only when the state changes
QUEUE_FILE="$BASE_DIR/queue"          # unsent messages, one per line
FAIL_FILE="$TMP_DIR/power-monitor.fails"   # "<count> <epoch> <HH:MM>" of the first failed check
LOCK_DIR="$TMP_DIR/power-monitor.lock"
LOG_FILE="$TMP_DIR/power-monitor.log"      # own log, kept short (lost on reboot)
CRON_ID="power-monitor"

HIST_FILE="$BASE_DIR/history"         # "start <epoch>" (recording began), then "<off> <on>" per outage
STATS_SENT="$BASE_DIR/stats.sent"     # "<week start> <month start>" of the periods already reported

LOE_SCHED="$BASE_DIR/loe.sched"       # cached schedule: "DD.MM.YYYY INTERVALS STAMP" per day
LOE_SENT="$BASE_DIR/loe.sent"         # reminders already sent: "off|on <epoch> <minutes>"
LOE_LAST="$TMP_DIR/power-monitor.loe.last"    # epoch of the last fetch attempt
LOE_OK="$TMP_DIR/power-monitor.loe.ok"        # epoch of the last good reply
LOE_FAILS="$TMP_DIR/power-monitor.loe.fails"  # "<count> <epoch of the first failure>"

# --- defaults (overridden in power-monitor.conf) ---
BOT_TOKEN=""
CHAT_ID=""
TARGETS=""            # "MAC=IP MAC=IP" — MAC is used to look up the current IP, IP is the fallback
INTERVAL=30           # seconds between checks
CHECKS_PER_RUN=2      # checks per cron run (2 x 30 s = one minute)
FAIL_THRESHOLD=2      # consecutive failed checks that mean "power is off"
PING_COUNT=2          # packets per device per check
PING_TIMEOUT=2        # seconds to wait for a reply
BOOT_GRACE=180        # seconds after router boot with no checks (Wi-Fi is still coming up)
LEASES_FILE="/var/lib/misc/dnsmasq.leases"
CURL_OPTS=""          # extra curl options, if needed
SEND_METHODS="openssl curl"   # tried in order; stock ASUS curl does nothing when run from cron
TLS_VERIFY=1          # openssl: verify the server certificate when a CA bundle is found
QUIET_HOURS="23-7"    # "from-to" hours when messages arrive without sound; empty = always with sound
STATS_REPORTS="week month"   # reports on the time without power: Monday / the 1st; empty = off
STATS_HOUR=9          # hour of the day the reports go out

LOE_GROUP=""          # outage group, e.g. "3.2"; empty = schedule features off
LOE_WARN_OFF="15 1"   # minutes before a scheduled outage to send a reminder
LOE_WARN_ON="15"      # minutes before power is due back to send a reminder
LOE_TOLERANCE=30      # minutes an outage may begin ahead of the schedule and still count as scheduled
LOE_POLL=300          # seconds between schedule fetches
LOE_TIMEOUT=8         # seconds to wait for the LOE server
LOE_HOST="api.loe.lviv.ua"
LOE_ITEMS="238 256"   # menu item ids of "Today" and "Tomorrow"

[ -f "$CONF" ] && . "$CONF"

log() {
    logger -t power-monitor "$*" 2>/dev/null
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG_FILE"
    if [ "$(wc -l < "$LOG_FILE")" -gt 200 ]; then
        tail -n 100 "$LOG_FILE" > "$LOG_FILE.tmp" && mv "$LOG_FILE.tmp" "$LOG_FILE"
    fi
    [ -n "$PM_VERBOSE" ] && echo "$*"
    return 0
}

now() { echo "${PM_NOW:-$(date +%s)}"; }   # PM_NOW: fixed clock for tests

# 3725 -> "1 год 2 хв"
fmt_duration() {
    s=$1
    [ "$s" -lt 0 ] && s=0
    d=$((s / 86400)); h=$((s % 86400 / 3600)); m=$((s % 3600 / 60))
    out=""
    [ "$d" -gt 0 ] && out="$d д"
    [ "$h" -gt 0 ] && out="$out $h год"
    [ "$m" -gt 0 ] && out="$out $m хв"
    out=$(echo "$out" | sed 's/^ *//')
    [ -z "$out" ] && out="менше хвилини"
    echo "$out"
}

# Current IP of a device by MAC from the DHCP lease table; falls back to the IP from the config.
resolve_ip() {
    mac=$(echo "${1%%=*}" | tr 'A-Z' 'a-z')
    fallback="${1#*=}"
    ip=""
    if [ -f "$LEASES_FILE" ]; then
        ip=$(awk -v m="$mac" 'tolower($2) == m { print $3; exit }' "$LEASES_FILE")
    fi
    echo "${ip:-$fallback}"
}

# Pings all devices in parallel. Exit code 0 means at least one replied.
any_target_up() {
    rm -f "$TMP_DIR"/power-monitor.up.*
    n=0
    for t in $TARGETS; do
        n=$((n + 1))
        ip=$(resolve_ip "$t")
        ( ping -c "$PING_COUNT" -W "$PING_TIMEOUT" "$ip" >/dev/null 2>&1 \
            && : > "$TMP_DIR/power-monitor.up.$n" ) &
    done
    wait
    ls "$TMP_DIR"/power-monitor.up.* >/dev/null 2>&1
    rc=$?
    rm -f "$TMP_DIR"/power-monitor.up.*
    return $rc
}

# Escapes a string for use inside a JSON string literal.
json_escape() {
    # {nl} is the line-break marker: queue entries must stay on one line
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g; s/{nl}/\\n/g'
}

find_ca_bundle() {
    for f in /etc/ssl/certs/ca-certificates.crt /etc/ssl/cert.pem /rom/etc/ssl/cert.pem \
             /rom/etc/ssl/certs/ca-certificates.crt /opt/etc/ssl/certs/ca-certificates.crt; do
        [ -s "$f" ] && { echo "$f"; return 0; }
    done
    return 1
}

# True during QUIET_HOURS ("23-7" = from 23:00 to 07:00): messages are then sent without sound.
is_quiet() {
    case "$QUIET_HOURS" in
        *[!0-9-]*|*-*-*) return 1 ;;
        ?*-?*) ;;
        *) return 1 ;;
    esac
    q_h=$(date -d "@$(now)" +%H 2>/dev/null) || q_h=$(date +%H)
    q_h=${q_h#0}
    if [ "${QUIET_HOURS%-*}" -le "${QUIET_HOURS#*-}" ]; then
        [ "$q_h" -ge "${QUIET_HOURS%-*}" ] && [ "$q_h" -lt "${QUIET_HOURS#*-}" ]
    else
        [ "$q_h" -ge "${QUIET_HOURS%-*}" ] || [ "$q_h" -lt "${QUIET_HOURS#*-}" ]
    fi
}

# JSON body of a sendMessage call. UTF-8 goes as is, so no percent-encoding tools are needed.
tg_body() {
    tg_opt=""
    is_quiet && tg_opt=',"disable_notification":true'
    printf '{"chat_id":"%s","text":"%s"%s}' "$(json_escape "$CHAT_ID")" "$(json_escape "$1")" "$tg_opt"
}

send_curl() {
    c_opt=""
    is_quiet && c_opt="--data-urlencode disable_notification=true"
    curl -sS -m 15 $CURL_OPTS $c_opt \
        --data-urlencode "chat_id=$CHAT_ID" \
        --data-urlencode "text=$(printf '%s' "$1" | awk '{ gsub(/\{nl\}/, "\n"); printf "%s", $0 }')" \
        "https://api.telegram.org/bot$BOT_TOKEN/sendMessage" 2>&1
}

# Raw HTTPS request through openssl, for firmware where curl is restricted.
send_openssl() {
    body=$(tg_body "$1")
    len=$(printf '%s' "$body" | wc -c | tr -d ' ')
    vopts=""
    if [ "$TLS_VERIFY" = "1" ]; then
        ca=$(find_ca_bundle) && vopts="-CAfile $ca -verify_return_error"
    fi
    out="$TMP_DIR/power-monitor.http.out"
    printf 'POST /bot%s/sendMessage HTTP/1.1\r\nHost: api.telegram.org\r\nContent-Type: application/json\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s' \
        "$BOT_TOKEN" "$len" "$body" \
        | openssl s_client -quiet $vopts -connect api.telegram.org:443 \
            -servername api.telegram.org > "$out" 2> "$out.err" &
    pid=$!
    n=0
    # watchdog: the server closes the connection after replying; give up after 20 s
    while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 20 ]; do
        sleep 1
        n=$((n + 1))
    done
    kill "$pid" 2>/dev/null
    if [ -s "$out" ]; then
        cat "$out"
    else
        tail -n 2 "$out.err" 2>/dev/null
    fi
    rm -f "$out" "$out.err"
}

tg_send() {
    for method in $SEND_METHODS; do
        case "$method" in
            curl) resp=$(send_curl "$1") ;;
            openssl) resp=$(send_openssl "$1") ;;
            *) continue ;;
        esac
        case "$resp" in
            *'"ok":true'*) return 0 ;;
        esac
        # the token never reaches the log: only the server response is logged
        log "telegram: $method не надіслав: $(echo "$resp" | tr -d '\r' | tail -n 3 | tr '\n' ' ' | cut -c1-200)"
    done
    return 1
}

# Sends the queue in order; stops at the first failure and keeps the rest.
flush_queue() {
    [ -s "$QUEUE_FILE" ] || return 0
    rest="$TMP_DIR/power-monitor.queue.rest"
    : > "$rest"
    failed=0
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        if [ "$failed" -eq 0 ] && tg_send "$line"; then
            continue
        fi
        failed=1
        echo "$line" >> "$rest"
    done < "$QUEUE_FILE"
    if [ -s "$rest" ]; then
        cp "$rest" "$QUEUE_FILE"
    else
        rm -f "$QUEUE_FILE"
    fi
    rm -f "$rest"
}

notify() {
    log "$1"
    echo "$1" >> "$QUEUE_FILE"
    flush_queue
}

set_state() { echo "$1 $2" > "$STATE_FILE"; }

check_once() {
    ts=$(now)
    state=""; since=""
    [ -f "$STATE_FILE" ] && read -r state since < "$STATE_FILE"

    if any_target_up; then
        rm -f "$FAIL_FILE"
        if [ -z "$state" ]; then
            set_state on "$ts"
            log "початковий стан: світло є"
        elif [ "$state" = "off" ]; then
            set_state on "$ts"
            echo "$since $ts" >> "$HIST_FILE"
            notify "🟢 Світло зʼявилось о $(date +%H:%M). Не було $(fmt_duration $((ts - since)))"
        fi
    else
        fails=0; first_ts="$ts"; first_hm=$(date +%H:%M)
        [ -f "$FAIL_FILE" ] && read -r fails first_ts first_hm < "$FAIL_FILE"
        fails=$((fails + 1))
        echo "$fails $first_ts $first_hm" > "$FAIL_FILE"
        if [ "$fails" -ge "$FAIL_THRESHOLD" ]; then
            if [ -z "$state" ]; then
                set_state off "$first_ts"
                log "початковий стан: світла нема"
            elif [ "$state" = "on" ]; then
                set_state off "$first_ts"
                notify "🔴 Світло зникло о $first_hm. Було $(fmt_duration $((first_ts - since)))$(loe_tag "$first_ts")"
            fi
        fi
    fi
}

# ---------------------------------------------------------------------------
# LOE (Lvivoblenergo) hourly outage schedule: reminders and change alerts.
# Off unless LOE_GROUP is set in the config.
#
# Data: https://api.loe.lviv.ua/api/menu_items/<id> — the same JSON that
# poweron.loe.lviv.ua shows (items "Today" and "Tomorrow"), ~3 KB each.
# Only ASCII is matched (dates, times, the group number), so the parser does
# not care how the server escapes Cyrillic or HTML tags.
# ---------------------------------------------------------------------------

loe_enabled() { [ -n "$LOE_GROUP" ]; }

# fmt_ts FORMAT EPOCH
fmt_ts() { date -d "@$2" "+$1"; }

# The schedule logic needs "date -d @epoch"; say so once if it is missing.
loe_ready() {
    [ "$(fmt_ts %s 0 2>/dev/null)" = "0" ] && return 0
    if [ ! -f "$TMP_DIR/power-monitor.loe.nodate" ]; then
        : > "$TMP_DIR/power-monitor.loe.nodate"
        log "ЛОЕ: date на цьому роутері не вміє -d @epoch, графіки вимкнено"
    fi
    return 1
}

# Epoch of local midnight of the day that contains $1.
loe_midnight() {
    set -- "$1" $(fmt_ts '%H %M %S' "$1")
    echo $(( $1 - ${2#0} * 3600 - ${3#0} * 60 - ${4#0} ))
}

# Sets L_NOW, midnights L_M0/L_M1 and date strings L_D0/L_D1 (today / tomorrow).
loe_days() {
    L_NOW=$(now)
    L_M0=$(loe_midnight "$L_NOW")
    L_M1=$(loe_midnight $((L_M0 + 93600)))      # +26 h lands in tomorrow even on DST days
    L_D0=$(fmt_ts %d.%m.%Y "$L_NOW")
    L_D1=$(fmt_ts %d.%m.%Y $((L_M1 + 43200)))
}

# Cached schedule of a date: prints "INTERVALS STAMP" or nothing.
# INTERVALS is "-" (no outages) or "480-600,810-1020" (minutes of the day).
loe_cached() {
    [ -f "$LOE_SCHED" ] || return 0
    awk -v d="$1" '$1 == d { print $2 " " $3; exit }' "$LOE_SCHED"
}

# Raw HTTPS GET through openssl (curl is unusable from cron on stock firmware).
# HTTP/1.0 keeps the server from chunking; a chunked reply is still handled.
loe_http_get() {
    l_out="$TMP_DIR/power-monitor.loe.http"
    l_vopts=""
    if [ "$TLS_VERIFY" = "1" ]; then
        l_ca=$(find_ca_bundle) && l_vopts="-CAfile $l_ca -verify_return_error"
    fi
    printf 'GET %s HTTP/1.0\r\nHost: %s\r\nAccept: application/ld+json\r\nUser-Agent: power-monitor\r\nConnection: close\r\n\r\n' \
        "$1" "$LOE_HOST" \
        | openssl s_client -quiet $l_vopts -connect "$LOE_HOST:443" \
            -servername "$LOE_HOST" > "$l_out" 2>/dev/null &
    l_pid=$!
    l_n=0
    while kill -0 "$l_pid" 2>/dev/null && [ "$l_n" -lt "$LOE_TIMEOUT" ]; do
        sleep 1
        l_n=$((l_n + 1))
    done
    kill "$l_pid" 2>/dev/null
    awk '
        NR == 1 { if ($2 != "200") { bad = 1; exit }; next }
        !body {
            l = $0; sub(/\r$/, "", l)
            if (l == "") { body = 1; next }
            if (tolower(l) ~ /^transfer-encoding:.*chunked/) ch = 1
            next
        }
        { sub(/\r$/, ""); if (ch) { c++; if (c % 2 == 1) next }; printf "%s", $0 }
        END { exit (bad || !body) }
    ' "$l_out"
    l_rc=$?
    rm -f "$l_out"
    return $l_rc
}

# Prints the JSON of one menu item. Fails unless the reply is complete.
loe_fetch() {
    if [ -n "$PM_LOE_MOCK_DIR" ]; then          # tests: read replies from files
        cat "$PM_LOE_MOCK_DIR/$1" 2>/dev/null
        return
    fi
    for l_method in $SEND_METHODS; do
        case "$l_method" in
            openssl) l_json=$(loe_http_get "/api/menu_items/$1") ;;
            curl) l_json=$(curl -sS -m "$LOE_TIMEOUT" $CURL_OPTS "https://$LOE_HOST/api/menu_items/$1" 2>/dev/null) ;;
            *) continue ;;
        esac
        case "$l_json" in
            *'"rawHtml"'*'}') printf '%s' "$l_json"; return 0 ;;
        esac
    done
    return 1
}

# stdin: item JSON. stdout: "DD.MM.YYYY INTERVALS HH:MM" | "EMPTY" | "ERR reason".
loe_parse() {
    awk -v g="$LOE_GROUP" '
    function cut_at(s, mark,   p) { p = index(s, mark); return p ? substr(s, 1, p - 1) : s }
    { buf = buf $0 }
    END {
        p = index(buf, "\"rawHtml\":\"")
        if (!p) { print "ERR no-rawHtml"; exit }
        raw = substr(buf, p + 11)
        gsub(/\\"/, "", raw)
        raw = cut_at(raw, "\"")
        if (raw == "") { print "EMPTY"; exit }
        if (!match(raw, /[0-9][0-9]\.[0-9][0-9]\.[0-9][0-9][0-9][0-9]/)) { print "EMPTY"; exit }
        day = substr(raw, RSTART, RLENGTH)
        stamp = "-"
        if (match(raw, /[0-9][0-9]:[0-9][0-9] [0-9][0-9]\.[0-9][0-9]\./)) stamp = substr(raw, RSTART, 5)
        p = index(raw, " " g ". ")
        if (!p) { print "ERR no-group-" g; exit }
        seg = substr(raw, p + length(g) + 3)
        seg = cut_at(seg, "\\n"); seg = cut_at(seg, "<"); seg = cut_at(seg, "\\u003C"); seg = cut_at(seg, "\\u003c")
        n = 0
        while (match(seg, /[0-9][0-9]:[0-9][0-9]/)) {
            t[++n] = substr(seg, RSTART, 2) * 60 + substr(seg, RSTART + 3, 2)
            seg = substr(seg, RSTART + RLENGTH)
        }
        if (n % 2) { print "ERR odd-times"; exit }
        iv = ""
        for (k = 1; k <= n; k += 2) {
            if (t[k] >= t[k + 1] || t[k + 1] > 1440) { print "ERR bad-range"; exit }
            if (iv != "") iv = iv ","
            iv = iv t[k] "-" t[k + 1]
        }
        print day, (iv == "" ? "-" : iv), stamp
    }'
}

LOE_AWK_LIB='
function hm(x) { return sprintf("%02d:%02d", int(x / 60), x % 60) }
function dur(x,   hh, mm, r) {
    hh = int(x / 60); mm = x % 60; r = ""
    if (hh) r = hh " год"
    if (mm && r != "") r = r " "
    if (mm) r = r mm " хв"
    return r
}
function rng(a, b) { return hm(a) "–" hm(b) }
# Loads "a-b,c-d" into S[]/E[], skipping intervals that ended by minute "cut".
function load(str, S, E, cut,   k, c, q, parts, ab) {
    c = 0
    if (str == "" || str == "-") return 0
    k = split(str, parts, ",")
    for (q = 1; q <= k; q++) {
        split(parts[q], ab, "-")
        if (ab[2] + 0 <= cut) continue
        c++; S[c] = ab[1] + 0; E[c] = ab[2] + 0
    }
    return c
}
function add(x) { if (out != "") out = out "{nl}"; out = out x }
'

# loe_list INTERVALS [CUT] -> "08:00–10:00 (2 год), 13:30–17:00 (3 год 30 хв)"
loe_list() {
    awk -v iv="$1" -v cut="${2:--1}" "$LOE_AWK_LIB"'
    BEGIN {
        n = load(iv, S, E, cut)
        for (i = 1; i <= n; i++) printf "%s%s (%s)", (i > 1 ? ", " : ""), rng(S[i], E[i]), dur(E[i] - S[i])
    }'
}

# loe_diff OLD NEW CUT -> lines (joined with {nl}) describing what changed.
loe_diff() {
    awk -v o="$1" -v nw="$2" -v cut="${3:--1}" "$LOE_AWK_LIB"'
    BEGIN {
        no = load(o, OS, OE, cut); nn = load(nw, NS, NE, cut); out = ""
        for (i = 1; i <= no; i++) for (j = 1; j <= nn; j++)
            if (OS[i] == NS[j] && OE[i] == NE[j]) { om[i] = 1; nm[j] = 1 }
        for (j = 1; j <= nn; j++) {
            if (nm[j]) continue
            hit = 0
            for (i = 1; i <= no; i++) {
                if (om[i] || ou[i]) continue
                if (OS[i] < NE[j] && NS[j] < OE[i]) { hit = i; break }
            }
            if (hit) {
                ou[hit] = 1
                add("✏️ було " rng(OS[hit], OE[hit]) ", стало " rng(NS[j], NE[j]) " (" dur(NE[j] - NS[j]) ")")
            } else {
                add("➕ додано " rng(NS[j], NE[j]) " (" dur(NE[j] - NS[j]) ")")
            }
        }
        for (i = 1; i <= no; i++) if (!om[i] && !ou[i]) add("➖ скасовано " rng(OS[i], OE[i]))
        printf "%s", out
    }'
}

# The LOE site being down is normal: log it (first failure, then hourly), never notify.
loe_fail() {
    l_c=0; l_first=$(now)
    [ -f "$LOE_FAILS" ] && read -r l_c l_first < "$LOE_FAILS"
    l_c=$((l_c + 1))
    echo "$l_c $l_first" > "$LOE_FAILS"
    if [ "$l_c" -eq 1 ] || [ $((l_c % 12)) -eq 0 ]; then
        log "ЛОЕ: $1; невдалих спроб поспіль: $l_c, працюю за збереженим графіком"
    fi
    return 0
}

loe_ok() {
    if [ -f "$LOE_FAILS" ]; then
        read -r l_c l_first < "$LOE_FAILS"
        log "ЛОЕ знову відповідає (не відповідав $(fmt_duration $(( $(now) - l_first ))))"
        rm -f "$LOE_FAILS"
    fi
    now > "$LOE_OK"
}

# Compares freshly parsed lines ("DATE INTERVALS STAMP" in file $1) with the cache,
# sends change alerts and updates the cache. A date missing from the reply keeps
# its cached schedule: only an explicit new schedule can change or cancel outages.
loe_apply() {
    loe_days
    l_next="$TMP_DIR/power-monitor.loe.sched"
    : > "$l_next"
    l_today_has=0
    for l_off in 0 1; do
        if [ "$l_off" = 0 ]; then
            l_date=$L_D0; l_cut=$(( (L_NOW - L_M0) / 60 )); l_label="сьогодні"
        else
            l_date=$L_D1; l_cut=-1; l_label="завтра, ${L_D1%.*}"
        fi
        l_old=$(loe_cached "$l_date")
        l_new=$(awk -v d="$l_date" '$1 == d { print $2 " " $3; exit }' "$1")
        [ -z "$l_new" ] && l_new=$l_old
        [ -z "$l_new" ] && continue
        echo "$l_date $l_new" >> "$l_next"
        l_niv=${l_new%% *}; l_stamp=${l_new#* }; l_oiv=${l_old%% *}
        [ "$l_off" = 0 ] && [ "$l_niv" != "-" ] && l_today_has=1
        if [ -z "$l_old" ]; then
            l_txt=$(loe_list "$l_niv" "$l_cut")
            if [ -n "$l_txt" ]; then
                notify "📅 Графік на $l_label (група $LOE_GROUP): $l_txt"
            elif [ "$l_off" = 1 ] && [ "$l_today_has" = 1 ]; then
                notify "📅 Графік на $l_label (група $LOE_GROUP): відключень не заплановано"
            fi
        elif [ "$l_oiv" != "$l_niv" ]; then
            l_txt=$(loe_diff "$l_oiv" "$l_niv" "$l_cut")
            if [ -n "$l_txt" ]; then
                l_all=$(loe_list "$l_niv" "$l_cut")
                [ -z "$l_all" ] && l_all="відключень більше немає"
                l_when=""
                [ "$l_stamp" != "-" ] && l_when=" (станом на $l_stamp)"
                notify "🔄 Графік на $l_label змінено$l_when:{nl}$l_txt{nl}Тепер: $l_all"
            fi
        fi
    done
    # jffs is written only when the schedule really changed
    if [ "$(cat "$l_next")" != "$(cat "$LOE_SCHED" 2>/dev/null)" ]; then
        cp "$l_next" "$LOE_SCHED"
    fi
    rm -f "$l_next"
}

# Fetches the schedule every LOE_POLL seconds.
loe_poll() {
    l_ts=$(now); l_last=0
    [ -f "$LOE_LAST" ] && read -r l_last < "$LOE_LAST"
    [ $((l_ts - l_last)) -ge $((LOE_POLL - 20)) ] || return 0
    echo "$l_ts" > "$LOE_LAST"
    l_fresh="$TMP_DIR/power-monitor.loe.new"
    : > "$l_fresh"
    for l_id in $LOE_ITEMS; do
        if ! l_body=$(loe_fetch "$l_id"); then
            loe_fail "немає відповіді (item $l_id)"
            rm -f "$l_fresh"
            return 0
        fi
        l_res=$(printf '%s' "$l_body" | loe_parse)
        case "$l_res" in
            EMPTY) ;;
            ERR*|"")
                loe_fail "не розібрав відповідь (item $l_id): $l_res"
                rm -f "$l_fresh"
                return 0
                ;;
            *) echo "$l_res" >> "$l_fresh" ;;
        esac
    done
    loe_ok
    loe_apply "$l_fresh"
    rm -f "$l_fresh"
}

# Today's and tomorrow's cached outages as "start end" epoch lines, merged
# across midnight. Needs loe_days to have been called.
loe_intervals() {
    for l_off in 0 1; do
        if [ "$l_off" = 0 ]; then
            l_base=$L_M0; l_iv=$(loe_cached "$L_D0")
        else
            l_base=$L_M1; l_iv=$(loe_cached "$L_D1")
        fi
        l_iv=${l_iv%% *}
        case "$l_iv" in ""|-) continue ;; esac
        echo "$l_iv" | tr ',' '\n' | while IFS=- read -r l_a l_b; do
            echo "$((l_base + l_a * 60)) $((l_base + l_b * 60))"
        done
    done | awk '
        NR == 1 { s = $1; e = $2; next }
        $1 <= e { if ($2 > e) e = $2; next }
        { print s, e; s = $1; e = $2 }
        END { if (NR) print s, e }'
}

# loe_due off|on EDGE_EPOCH -> the nearest reminder (minutes) that is due and
# not sent yet; marks every due reminder for this edge as sent.
loe_due() {
    case "$1" in off) l_leads=$LOE_WARN_OFF ;; *) l_leads=$LOE_WARN_ON ;; esac
    l_pick=""
    for l_lead in $l_leads; do
        [ "$L_NOW" -ge $(( $2 - l_lead * 60 )) ] || continue
        grep -q "^$1 $2 $l_lead\$" "$LOE_SENT" 2>/dev/null && continue
        echo "$1 $2 $l_lead" >> "$LOE_SENT"
        if [ -z "$l_pick" ] || [ "$l_lead" -lt "$l_pick" ]; then l_pick=$l_lead; fi
    done
    echo "$l_pick"
}

# Reminders before a scheduled outage and before power is due back.
loe_remind() {
    loe_days
    l_list="$TMP_DIR/power-monitor.loe.iv"
    # each line: start end next_start (0 = no further outage known)
    loe_intervals | awk '
        { if (NR > 1) print ps, pe, $1; ps = $1; pe = $2 }
        END { if (NR) print ps, pe, 0 }' > "$l_list"
    if [ ! -s "$l_list" ]; then
        rm -f "$l_list"
        return 0
    fi
    if [ -f "$LOE_SENT" ] && [ "$(wc -l < "$LOE_SENT")" -gt 60 ]; then
        awk -v min=$((L_NOW - 86400)) '$2 > min' "$LOE_SENT" > "$LOE_SENT.tmp" && mv "$LOE_SENT.tmp" "$LOE_SENT"
    fi
    l_state=""
    [ -f "$STATE_FILE" ] && read -r l_state l_since < "$STATE_FILE"
    l_tomorrow=0
    [ -n "$(loe_cached "$L_D1")" ] && l_tomorrow=1
    while read -r l_s l_e l_nx; do
        if [ "$L_NOW" -lt "$l_s" ]; then
            l_hit=$(loe_due off "$l_s")
            [ -n "$l_hit" ] || continue
            if [ "$l_state" = "off" ]; then
                log "ЛОЕ: нагадування про відключення о $(fmt_ts %H:%M "$l_s") пропущено, світла і так немає"
                continue
            fi
            l_left=$(( (l_s - L_NOW + 59) / 60 ))
            l_tail="до $(fmt_ts %H:%M "$l_e")"
            if [ "$l_e" -eq "$L_M1" ] && [ "$l_tomorrow" = 0 ]; then
                l_tail="до кінця доби, графіка на завтра ще немає"
            fi
            notify "⏰ Через $l_left хв, о $(fmt_ts %H:%M "$l_s"), відключення за графіком на $(fmt_duration $((l_e - l_s))) ($l_tail)"
        elif [ "$L_NOW" -lt "$l_e" ]; then
            l_hit=$(loe_due on "$l_e")
            [ -n "$l_hit" ] || continue
            if [ "$l_state" = "on" ]; then
                log "ЛОЕ: нагадування про включення о $(fmt_ts %H:%M "$l_e") пропущено, світло і так є"
                continue
            fi
            l_left=$(( (l_e - L_NOW + 59) / 60 ))
            if [ "$l_nx" -gt 0 ]; then
                l_tail="Світло буде $(fmt_duration $((l_nx - l_e))), до $(fmt_ts %H:%M "$l_nx")"
            elif [ "$l_tomorrow" = 1 ]; then
                l_tail="Далі за графіком відключень немає"
            elif [ "$l_e" -eq "$L_M1" ]; then
                l_tail="Графіка на завтра ще немає"
            else
                l_tail="Сьогодні відключень більше немає"
            fi
            notify "💡 Через $l_left хв, о $(fmt_ts %H:%M "$l_e"), світло мають увімкнути. $l_tail"
        fi
    done < "$l_list"
    rm -f "$l_list"
}

# loe_tag EPOCH -> second line of the "power went out" message: does the outage
# that began at EPOCH match the schedule? Real switching drifts from the
# published times, so an outage may begin up to LOE_TOLERANCE minutes early.
# Prints nothing when today's schedule is unknown.
loe_tag() {
    loe_enabled && loe_ready || return 0
    loe_days
    [ -n "$(loe_cached "$L_D0")" ] || return 0
    l_hit=$(loe_intervals | awk -v t="$1" -v tol="$(( ${LOE_TOLERANCE:-0} * 60 ))" '
        t >= $1 - tol && t < $2 { print $1, $2; exit }')
    if [ -n "$l_hit" ]; then
        l_s=${l_hit%% *}; l_e=${l_hit#* }
        l_end=$(fmt_ts %H:%M "$l_e")
        [ "$l_e" -eq "$L_M1" ] && l_end="24:00"
        printf '%s' "{nl}📅 За графіком: $(fmt_ts %H:%M "$l_s")–$l_end"
        return 0
    fi
    # a cached schedule that could not be refreshed may be out of date: say so
    l_note=""
    if [ -f "$LOE_FAILS" ]; then
        read -r l_c l_first < "$LOE_FAILS"
        [ $((L_NOW - l_first)) -ge 1800 ] && l_note=" (ЛОЕ не відповідає $(fmt_duration $((L_NOW - l_first))))"
    fi
    printf '%s' "{nl}⚠️ Поза графіком$l_note"
}

# Manual check over SSH: fetch, parse and show, without touching the cache.
cmd_loe() {
    if ! loe_enabled; then
        echo "LOE_GROUP не задано у $CONF — графіки вимкнено"
        return 1
    fi
    loe_ready || { echo "date не вміє -d @epoch — графіки не працюватимуть"; return 1; }
    loe_days
    echo "Група $LOE_GROUP, сьогодні $L_D0, завтра $L_D1"
    for l_id in $LOE_ITEMS; do
        if l_body=$(loe_fetch "$l_id"); then
            l_res=$(printf '%s' "$l_body" | loe_parse)
            case "$l_res" in
                EMPTY) echo "  item $l_id: графіка немає" ;;
                ERR*|"") echo "  item $l_id: не розібрав ($l_res)" ;;
                *) set -- $l_res
                   l_txt=$(loe_list "$2"); echo "  item $l_id: $1, станом на $3: ${l_txt:-відключень немає}" ;;
            esac
        else
            echo "  item $l_id: немає відповіді від $LOE_HOST"
        fi
    done
    loe_status
}

loe_status() {
    loe_enabled || return 0
    loe_ready || return 0
    loe_days
    for l_date in "$L_D0" "$L_D1"; do
        l_c=$(loe_cached "$l_date")
        if [ -z "$l_c" ]; then
            echo "Графік ЛОЕ на $l_date: немає"
        else
            l_txt=$(loe_list "${l_c%% *}")
            echo "Графік ЛОЕ на $l_date (група $LOE_GROUP): ${l_txt:-відключень немає}"
        fi
    done
    if [ -f "$LOE_OK" ]; then
        read -r l_last < "$LOE_OK"
        echo "ЛОЕ востаннє відповів $(fmt_duration $(( L_NOW - l_last ))) тому"
    fi
    if [ -f "$LOE_FAILS" ]; then
        read -r l_c l_first < "$LOE_FAILS"
        echo "ЛОЕ не відповідає вже $(fmt_duration $(( L_NOW - l_first ))) (спроб: $l_c)"
    fi
}

# ---------------------------------------------------------------------------
# Statistics: how much of a week and of a month passed without power.
#
# Every outage that ended is one "<off> <on>" line (epochs) in the history
# file, about 30 KB a year. Its first line, "start <epoch>", says since when
# outages are recorded, so a period that began earlier is reported from there.
# ---------------------------------------------------------------------------

stats_ready() { [ "$(fmt_ts %s 0 2>/dev/null)" = "0" ]; }

hist_init() { [ -f "$HIST_FILE" ] || echo "start $(now)" > "$HIST_FILE"; }

hist_start() { awk '$1 == "start" { print $2; exit }' "$HIST_FILE" 2>/dev/null; }

# Monday 00:00 of the week / the 1st 00:00 of the month that contains $1.
# Stepping from noon to noon keeps both exact across DST changes, which never
# fall on a Monday or on the 1st.
st_week_start() {
    set -- "$(loe_midnight "$1")" "$(fmt_ts %w "$1")"
    loe_midnight $(( $1 + 43200 - ($2 + 6) % 7 * 86400 ))
}
st_month_start() {
    set -- "$(loe_midnight "$1")" "$(fmt_ts %d "$1")"
    loe_midnight $(( $1 + 43200 - (${2#0} - 1) * 86400 ))
}

# st_sum A B -> "TOTAL COUNT LONGEST": seconds without power inside [A, B),
# the outage that is still going on included.
st_sum() {
    {
        [ -f "$HIST_FILE" ] && cat "$HIST_FILE"
        [ -f "$STATE_FILE" ] && read -r s_state s_since < "$STATE_FILE" \
            && [ "$s_state" = "off" ] && echo "$s_since $(now)"
    } | awk -v a="$1" -v b="$2" '
        $1 == "start" || NF < 2 { next }
        {
            s = ($1 < a) ? a : $1; e = ($2 > b) ? b : $2; d = e - s
            if (d > 0) { tot += d; n++; if (d > mx) mx = d }
        }
        END { printf "%d %d %d\n", tot, n, mx }'
}

# 112800 -> "31 год 20 хв". Hours are not folded into days: easier to compare.
st_dur() {
    set -- $(( $1 / 3600 )) $(( $1 % 3600 / 60 ))
    if [ "$1" -gt 0 ] && [ "$2" -gt 0 ]; then echo "$1 год $2 хв"
    elif [ "$1" -gt 0 ]; then echo "$1 год"
    elif [ "$2" -gt 0 ]; then echo "$2 хв"
    else echo "менше хвилини"
    fi
}

# st_pct PART WHOLE -> "18,7%". awk, because the shell may only have 32-bit arithmetic.
st_pct() {
    awk -v p="$1" -v w="$2" 'BEGIN {
        x = int(p * 1000 / w + 0.5)
        if (x == 0) print "менше 0,1%"; else printf "%d,%d%%\n", int(x / 10), x % 10
    }'
}

# 1 -> "1 відключення", 5 -> "5 відключень"
st_count() {
    case "$1" in
        *1[1-4]) echo "$1 відключень" ;;
        *[1-4]) echo "$1 відключення" ;;
        *) echo "$1 відключень" ;;
    esac
}

st_month_name() {
    case "$1" in
        01) echo "Січень" ;; 02) echo "Лютий" ;; 03) echo "Березень" ;; 04) echo "Квітень" ;;
        05) echo "Травень" ;; 06) echo "Червень" ;; 07) echo "Липень" ;; 08) echo "Серпень" ;;
        09) echo "Вересень" ;; 10) echo "Жовтень" ;; 11) echo "Листопад" ;; *) echo "Грудень" ;;
    esac
}

# stats_text week|month A B -> report on the outages inside [A, B) and how the
# period before it compares. Prints nothing if there were no outages or no records.
stats_text() {
    s_a=$2; s_b=$3
    s_from=$(hist_start)
    [ -n "$s_from" ] || return 0
    s_ea=$s_a
    [ "$s_from" -gt "$s_ea" ] && s_ea=$s_from
    [ "$s_ea" -lt "$s_b" ] || return 0
    set -- "$1" $(st_sum "$s_ea" "$s_b")        # kind total count longest
    [ "$3" -gt 0 ] || return 0
    if [ "$1" = "week" ]; then
        s_label="Тиждень $(fmt_ts %d.%m "$s_ea")–$(fmt_ts %d.%m $((s_b - 43200)))"
        s_pa=$(st_week_start $((s_a - 43200))); s_prev="Тижнем раніше"
    else
        s_label=$(st_month_name "$(fmt_ts %m "$s_a")")
        [ "$s_ea" -gt "$s_a" ] && s_label="$s_label (з $(fmt_ts %d.%m "$s_ea"))"
        s_pa=$(st_month_start $((s_a - 43200))); s_prev="Місяцем раніше"
    fi
    s_out="📊 $s_label: без світла $(st_dur "$2") ($(st_pct "$2" $((s_b - s_ea))))"
    s_line=$(st_count "$3")
    [ "$3" -gt 1 ] && s_line="$s_line, найдовше $(st_dur "$4")"
    s_out="$s_out{nl}$s_line"
    # compare only with a period that was recorded from its first day
    if [ "$s_from" -le "$s_pa" ]; then
        set -- $(st_sum "$s_pa" "$s_a")
        if [ "$2" -gt 0 ]; then
            s_out="$s_out{nl}$s_prev: $(st_dur "$1") ($(st_pct "$1" $((s_a - s_pa))))"
        else
            s_out="$s_out{nl}$s_prev відключень не було"
        fi
    fi
    printf '%s' "$s_out"
}

# Last week's report goes out on Monday and last month's on the 1st, at
# STATS_HOUR; later if the router was down then. A period without outages
# produces no message.
stats_report() {
    [ -n "$STATS_REPORTS" ] || return 0
    stats_ready || return 0
    s_now=$(now); s_done_w=0; s_done_m=0; s_new=0
    [ -f "$STATS_SENT" ] && read -r s_done_w s_done_m < "$STATS_SENT"
    s_w=$(st_week_start "$s_now"); s_m=$(st_month_start "$s_now")
    case " $STATS_REPORTS " in *" week "*)
        if [ "${s_done_w:-0}" -lt "$s_w" ] && [ "$s_now" -ge $((s_w + STATS_HOUR * 3600)) ]; then
            s_txt=$(stats_text week "$(st_week_start $((s_w - 43200)))" "$s_w")
            [ -n "$s_txt" ] && notify "$s_txt"
            s_done_w=$s_w; s_new=1
        fi ;;
    esac
    case " $STATS_REPORTS " in *" month "*)
        if [ "${s_done_m:-0}" -lt "$s_m" ] && [ "$s_now" -ge $((s_m + STATS_HOUR * 3600)) ]; then
            s_txt=$(stats_text month "$(st_month_start $((s_m - 43200)))" "$s_m")
            [ -n "$s_txt" ] && notify "$s_txt"
            s_done_m=$s_m; s_new=1
        fi ;;
    esac
    [ "$s_new" = 1 ] && echo "${s_done_w:-0} ${s_done_m:-0}" > "$STATS_SENT"
    return 0
}

# stats_line LABEL A: the period from A until now, in one line.
stats_line() {
    s_ea=$2
    [ "$s_from" -gt "$s_ea" ] && s_ea=$s_from
    set -- "$1" $(st_sum "$s_ea" "$s_now")
    if [ "$3" -gt 0 ]; then
        echo "$1 (з $(fmt_ts %d.%m "$s_ea")): без світла $(st_dur "$2") ($(st_pct "$2" $((s_now - s_ea)))), $(st_count "$3")"
    else
        echo "$1 (з $(fmt_ts %d.%m "$s_ea")): відключень не було"
    fi
}

# Manual check over SSH: the running week and month, then the reports for the last full ones.
cmd_stats() {
    stats_ready || { echo "date не вміє -d @epoch — статистика не працюватиме"; return 1; }
    s_from=$(hist_start)
    if [ -z "$s_from" ]; then
        echo "Історії відключень ще немає: вона ведеться з першого запуску з планувальника"
        return 0
    fi
    s_now=$(now); s_w=$(st_week_start "$s_now"); s_m=$(st_month_start "$s_now")
    echo "Відключення записуються з $(fmt_ts '%d.%m.%Y %H:%M' "$s_from")"
    stats_line "Цей тиждень" "$s_w"
    stats_line "Цей місяць" "$s_m"
    for s_kind in week month; do
        if [ "$s_kind" = "week" ]; then
            s_txt=$(stats_text week "$(st_week_start $((s_w - 43200)))" "$s_w"); s_name="Минулий тиждень"
        else
            s_txt=$(stats_text month "$(st_month_start $((s_m - 43200)))" "$s_m"); s_name="Минулий місяць"
        fi
        if [ -n "$s_txt" ]; then
            printf '%s\n' "$s_txt" | awk '{ gsub(/\{nl\}/, "\n"); print }'
        else
            echo "$s_name: відключень не записано"
        fi
    done
}

# The router clock may not be synced yet right after boot — wait until it is.
clock_ready() {
    command -v nvram >/dev/null 2>&1 || return 0
    [ "$(nvram get ntp_ready 2>/dev/null)" = "1" ]
}

boot_grace_passed() {
    [ -r /proc/uptime ] || return 0
    up=$(cut -d. -f1 /proc/uptime)
    [ "$up" -ge "$BOOT_GRACE" ]
}

acquire_lock() {
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        echo $$ > "$LOCK_DIR/pid"
        return 0
    fi
    oldpid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then
        return 1
    fi
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" 2>/dev/null || return 1
    echo $$ > "$LOCK_DIR/pid"
}

require_config() {
    if [ -z "$BOT_TOKEN" ] || [ -z "$CHAT_ID" ] || [ -z "$TARGETS" ]; then
        echo "Заповніть BOT_TOKEN, CHAT_ID і TARGETS у $CONF" >&2
        exit 1
    fi
}

cmd_run() {
    require_config
    acquire_lock || exit 0
    trap 'rm -rf "$LOCK_DIR"' EXIT
    trap 'exit 1' INT TERM
    if ! clock_ready || ! boot_grace_passed; then
        exit 0
    fi
    # reminders first: cron starts the run at :00, so they go out on the minute
    loe_enabled && loe_ready && loe_remind
    hist_init
    stats_report
    i=1
    while [ "$i" -le "$CHECKS_PER_RUN" ]; do
        check_once
        [ "$i" -lt "$CHECKS_PER_RUN" ] && sleep "$INTERVAL"
        i=$((i + 1))
    done
    loe_enabled && loe_ready && loe_poll
    flush_queue
}

cmd_status() {
    if [ -f "$STATE_FILE" ]; then
        read -r state since < "$STATE_FILE"
        case "$state" in
            on)  echo "Світло є вже $(fmt_duration $(( $(now) - since )))" ;;
            off) echo "Світла нема вже $(fmt_duration $(( $(now) - since )))" ;;
        esac
    else
        echo "Стан ще не визначено (скрипт не запускався)"
    fi
    for t in $TARGETS; do
        ip=$(resolve_ip "$t")
        if ping -c 1 -W "$PING_TIMEOUT" "$ip" >/dev/null 2>&1; then r="відповідає"; else r="мовчить"; fi
        echo "  ${t%%=*} ($ip): $r"
    done
    if [ -s "$QUEUE_FILE" ]; then
        echo "У черзі невідправлених: $(wc -l < "$QUEUE_FILE")"
    fi
    loe_status
}

# Environment and connectivity report, to compare a cron run with an interactive one.
cmd_diag() {
    echo "date: $(date)"
    if [ -t 0 ]; then echo "stdin: tty"; else echo "stdin: not a tty"; fi
    echo "ppid: $PPID ($(tr '\0' ' ' < /proc/$PPID/cmdline 2>/dev/null | tr '\n' ' ' | cut -c1-80))"
    echo "PATH=$PATH"
    echo "env names: $(env | cut -d= -f1 | tr '\n' ' ')"
    echo "tools: $(which curl wget openssl nc sed wc awk 2>&1 | tr '\n' ' ')"
    echo "curl version: $(curl --version 2>&1 | head -n 1)"
    echo "curl version (login-like env): $(USER=admin LOGNAME=admin SHELL=/bin/sh TERM=xterm curl --version 2>&1 | head -n 1)"
    code=$(curl -sS -m 10 -o /dev/null -w '%{http_code}' https://api.telegram.org 2>"$TMP_DIR/power-monitor.diag.err")
    echo "curl https: exit=$? http_code=$code stderr=$(cat "$TMP_DIR/power-monitor.diag.err")"
    echo "wget https: bytes=$(wget -q -T 10 -O - https://core.telegram.org 2>"$TMP_DIR/power-monitor.diag.err" | wc -c) stderr=$(head -n 1 "$TMP_DIR/power-monitor.diag.err")"
    rm -f "$TMP_DIR/power-monitor.diag.err"
    echo "json_escape: $(json_escape 'quote:" backslash:\ emoji:✅')"
    echo "date -d @0: $(date -d @0 '+%Y-%m-%d %H:%M' 2>&1)"
    echo "openssl version: $(openssl version 2>&1)"
    ca=$(find_ca_bundle)
    echo "ca bundle: ${ca:-not found}"
    echo "openssl tls: $(echo | openssl s_client ${ca:+-CAfile $ca} -connect api.telegram.org:443 -servername api.telegram.org 2>&1 | grep -i 'verify return code' | head -n 1)"
    echo "openssl http: $(printf 'GET / HTTP/1.1\r\nHost: api.telegram.org\r\nConnection: close\r\n\r\n' | openssl s_client -quiet -connect api.telegram.org:443 -servername api.telegram.org 2>/dev/null | head -n 1 | tr -d '\r')"
}

# Autostart after a router reboot on stock firmware. The firmware has no boot
# hook for user scripts, but when a USB drive is mounted it starts the "apps"
# it finds in <drive>/asusware.arm (the Download Master mechanism): for every
# lib/ipkg/info/<name>.control with "Enabled: yes" it runs
# etc/init.d/S??<name> start. This creates such a fake app; its only job is to
# re-add the cron job. Verified on RT-AX58U V2, firmware 3.0.0.4.388_25210.
cmd_autostart() {
    a_usb="${1:-$PM_USB_PATH}"
    if [ -z "$a_usb" ]; then
        a_usb=$(awk '$2 ~ /^\/tmp\/mnt\// && $2 != "/tmp/mnt/defaults" { print $2; exit }' /proc/mounts 2>/dev/null)
    fi
    if [ -z "$a_usb" ] || [ ! -d "$a_usb" ]; then
        echo "Не бачу змонтованої флешки в /tmp/mnt. Перевірте: mount | grep /tmp/mnt" >&2
        return 1
    fi
    if ! : > "$a_usb/.power-monitor.test" 2>/dev/null; then
        echo "На $a_usb не можна писати (файлова система лише для читання?)" >&2
        return 1
    fi
    rm -f "$a_usb/.power-monitor.test"
    a_dir=$(nvram get apps_install_folder 2>/dev/null)
    [ -n "$a_dir" ] || a_dir="asusware.arm"
    a_app="$a_usb/$a_dir"
    if [ -d "$a_app" ] && [ ! -f "$a_app/etc/init.d/S50power-monitor" ]; then
        echo "На флешці вже є $a_dir (Download Master або інший додаток) — не чіпаю. Приберіть папку і повторіть." >&2
        return 1
    fi
    mkdir -p "$a_app/etc/init.d" "$a_app/lib/ipkg/info" "$a_app/lib/ipkg/lists" || return 1
    echo "dest /opt/ /" > "$a_app/etc/ipkg.conf"
    printf 'Package: power-monitor\nArchitecture: arm\nVersion: 1.0.0.0\nEnabled: yes\n' \
        > "$a_app/lib/ipkg/info/power-monitor.control"
    # the firmware only checks that this file exists
    : > "$a_app/.asusrouter"
    cat > "$a_app/etc/init.d/S50power-monitor" <<INIT
#!/bin/sh
# Started by the router when this USB drive is mounted: re-adds the cron job.
echo "\$(date '+%Y-%m-%d %H:%M:%S') S50power-monitor \$*" >> /tmp/power-monitor.autostart.log
[ "\$1" = "start" ] || exit 0
(
    sleep 30
    "$BASE_DIR/power-monitor.sh" install
    logger -t power-monitor "autostart: cron job added"
) > /dev/null 2>&1 &
INIT
    chmod +x "$a_app/etc/init.d/S50power-monitor" "$a_app/.asusrouter" 2>/dev/null
    # without this the files can end up empty if the drive is pulled out right away
    sync
    echo "Готово: $a_app"
    echo "Не виймайте флешку: завдання cron відновлюється при її монтуванні під час старту роутера."
    echo "Виклики пишуться в /tmp/power-monitor.autostart.log"
}

# tests source the script to call its functions directly
[ -n "$PM_SOURCE_ONLY" ] && return 0

case "${1:-run}" in
    run) cmd_run ;;
    loe) cmd_loe ;;
    stats) cmd_stats ;;
    autostart) cmd_autostart "$2" ;;
    diag) cmd_diag ;;
    status) cmd_status ;;
    test)
        require_config
        if tg_send "✅ Моніторинг світла: тестове повідомлення"; then
            echo "Надіслано"
        else
            echo "Не вдалося надіслати — деталі: cat $LOG_FILE" >&2
            exit 1
        fi
        ;;
    install)
        require_config
        cru a "$CRON_ID" "* * * * * $BASE_DIR/power-monitor.sh run"
        echo "Додано в cron. Перевірка: cru l"
        ;;
    uninstall)
        cru d "$CRON_ID"
        echo "Прибрано з cron"
        ;;
    *)
        echo "Використання: $0 {run|install|uninstall|test|status|diag|loe|stats|autostart}" >&2
        exit 1
        ;;
esac
