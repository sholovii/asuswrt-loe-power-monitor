#!/bin/sh
# Tests for the LOE schedule logic. No router and no network needed:
# replies come from tests/fixtures, the clock is fixed with PM_NOW and
# Telegram messages are collected in a file.
#
#   busybox ash tests/run.sh      (the shell the router uses)
#   sh tests/run.sh

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
mkdir "$WORK/base" "$WORK/tmp" "$WORK/mock"
export TZ=Europe/Kyiv PM_BASE_DIR="$WORK/base" PM_TMP_DIR="$WORK/tmp" PM_LOE_MOCK_DIR="$WORK/mock" PM_SOURCE_ONLY=1
. "$HERE/../power-monitor.sh"

LOE_GROUP=5.2; BOT_TOKEN=x; CHAT_ID=y
SENT="$WORK/sent"; : > "$SENT"
tg_send() { echo "$1" >> "$SENT"; return 0; }
logger() { :; }

at() { PM_NOW=$(date -d "2026-11-$1" +%s); export PM_NOW; }
mock() { cp "$HERE/fixtures/$1.json" "$WORK/mock/238"; cp "$HERE/fixtures/$2.json" "$WORK/mock/256"; }
poll() { rm -f "$WORK/tmp/power-monitor.loe.last"; loe_poll; }
power() { echo "$1 $PM_NOW" > "$WORK/base/state"; }

FAILED=0
# expect COUNT TEXT: the messages sent since the previous check contain TEXT in COUNT of them
expect() {
    got=$(grep -c -- "$2" "$SENT")
    if [ "$got" = "$1" ]; then echo "ok    $3"; else echo "FAIL  $3 (want $1 x '$2', got $got)"; sed 's/^/        | /' "$SENT"; FAILED=1; fi
    : > "$SENT"
}

at "26 07:30"; power on
mock tomorrow_empty tomorrow_empty; poll; loe_remind
expect 0 . "no schedule published: silence"

at "26 07:40"; mock today_a tomorrow_empty; poll
expect 1 "08:00–10:00 (2 год), 13:30–17:00 (3 год 30 хв)" "new schedule for today"

at "26 07:44"; loe_remind
expect 0 . "16 minutes before: nothing yet"
at "26 07:45"; loe_remind; loe_remind
expect 1 "Через 15 хв, о 08:00, відключення за графіком на 2 год" "15 minutes before the outage, sent once"
at "26 07:59"; loe_remind
expect 1 "Через 1 хв, о 08:00" "1 minute before the outage"

at "26 09:45"; power off; loe_remind
expect 1 "Через 15 хв, о 10:00, світло мають увімкнути. Світло буде 3 год 30 хв, до 13:30" "15 minutes before power is back"

at "26 09:50"; rm "$WORK/mock/238"; poll; poll; poll
expect 0 . "LOE site down: silence"
at "26 13:15"; loe_remind
expect 1 "о 13:30, відключення за графіком на 3 год 30 хв" "site still down: reminders from the cached schedule"

at "26 14:00"; mock today_b tomorrow_a; poll
[ "$(grep -c 'було 13:30–17:00, стало 13:30–18:30 (5 год){nl}➕ додано 20:30–24:00' "$SENT")" = 1 ] && echo "ok    change alert: resized and added" || { echo "FAIL  change alert"; FAILED=1; }
expect 1 "Графік на завтра, 27.11 (група 5.2): 00:00–02:00 (2 год), 09:00–11:00 (2 год)" "schedule for tomorrow"
poll
expect 0 . "same schedule again: silence"

at "26 18:15"; power on; loe_remind
expect 0 . "power is already on: no 'back soon' reminder"
at "26 20:15"; loe_remind
expect 1 "о 20:30, відключення за графіком на 5 год 30 хв (до 02:00)" "outage over midnight is one outage"
at "26 23:45"; power off; loe_remind
expect 0 . "no 'back at midnight' reminder inside a merged outage"
at "27 01:45"; loe_remind
expect 1 "о 02:00, світло мають увімкнути. Світло буде 7 год, до 09:00" "after midnight the schedule carries over"

LOE_GROUP=3.2
[ "$(loe_parse < "$HERE/fixtures/today_a.json")" = "26.11.2026 - 06:10" ] && echo "ok    group with no outages" || { echo "FAIL  group with no outages"; FAILED=1; }
LOE_GROUP=9.9
case "$(loe_parse < "$HERE/fixtures/today_a.json")" in ERR*) echo "ok    unknown group is an error, not 'no outages'" ;; *) echo "FAIL  unknown group"; FAILED=1 ;; esac

rm -rf "$WORK"
[ "$FAILED" = 0 ] && echo "All tests passed" || { echo "Some tests failed"; exit 1; }
