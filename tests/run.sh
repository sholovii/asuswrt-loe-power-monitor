#!/bin/sh
# Tests for the LOE schedule logic. No router and no network needed:
# replies come from tests/fixtures, the clock is fixed with PM_NOW and
# Telegram messages are collected in a file.
#
#   busybox ash tests/run.sh      (the shell the router uses)
#   sh tests/run.sh

HERE=$(cd "$(dirname "$0")" && pwd)
# the router's busybox has no mktemp
WORK=$(mktemp -d 2>/dev/null) || { WORK="${TMPDIR:-/tmp}/power-monitor-tests.$$"; mkdir "$WORK" || exit 1; }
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
expect 0 . "power is already off: no 'outage soon' reminder"
at "26 13:29"; power on; loe_remind
expect 1 "Через 1 хв, о 13:30, відключення за графіком на 3 год 30 хв" "site still down: reminders from the cached schedule"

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

# "power went out" message: by the schedule or not (cached for 27.11: 00:00–02:00, 09:00–11:00)
is() { if [ "$1" = "$2" ]; then echo "ok    $3"; else echo "FAIL  $3 (want '$2', got '$1')"; FAILED=1; fi; }
at "27 08:20"; is "$(loe_tag "$PM_NOW")" "{nl}⚠️ Поза графіком" "40 minutes ahead of the schedule: unscheduled"
at "27 08:40"; is "$(loe_tag "$PM_NOW")" "{nl}📅 За графіком: 09:00–11:00" "20 minutes ahead: within the tolerance"
at "27 10:30"; is "$(loe_tag "$PM_NOW")" "{nl}📅 За графіком: 09:00–11:00" "inside a scheduled outage"
at "27 11:10"; is "$(loe_tag "$PM_NOW")" "{nl}⚠️ Поза графіком" "after the scheduled end: unscheduled"
echo "5 $((PM_NOW - 7200))" > "$WORK/tmp/power-monitor.loe.fails"
is "$(loe_tag "$PM_NOW")" "{nl}⚠️ Поза графіком (ЛОЕ не відповідає 2 год)" "unscheduled, with a note that the schedule is stale"
rm "$WORK/tmp/power-monitor.loe.fails"
at "28 12:00"; is "$(loe_tag "$PM_NOW")" "" "no schedule for the day: no verdict"
echo "28.11.2026 1200-1440 06:00" > "$WORK/base/loe.sched"
at "28 19:45"; is "$(loe_tag "$PM_NOW")" "{nl}📅 За графіком: 20:00–24:00" "outage until the end of the day"

UP=1; any_target_up() { [ "$UP" = 1 ]; }
at "28 19:30"; power on
at "28 19:40"; UP=0; check_once; check_once
expect 1 "Світло зникло о .*Було 10 хв{nl}📅 За графіком: 20:00–24:00" "the verdict is part of the 'power went out' message"

# quiet hours
QUIET_HOURS="23-7"
at "26 22:59"; is_quiet; is $? 1 "22:59 is not quiet"
at "26 23:00"; is_quiet; is $? 0 "23:00 is quiet"
case "$(tg_body 'a"b')" in '{"chat_id":"y","text":"a\"b","disable_notification":true}') echo "ok    quiet: sent without sound" ;; *) echo "FAIL  quiet body: $(tg_body 'a"b')"; FAILED=1 ;; esac
at "27 06:59"; is_quiet; is $? 0 "06:59 is quiet"
at "27 07:00"; is_quiet; is $? 1 "07:00 is not quiet"
is "$(tg_body hi)" '{"chat_id":"y","text":"hi"}' "daytime: sent with sound"
QUIET_HOURS="1-5"; at "27 03:00"; is_quiet; is $? 0 "window inside one day"
QUIET_HOURS=""; is_quiet; is $? 1 "empty QUIET_HOURS: never quiet"
QUIET_HOURS="night"; is_quiet 2>&1; is $? 1 "malformed QUIET_HOURS: never quiet"

# statistics: week and month boundaries
ep() { date -d "$1" +%s; }
on() { PM_NOW=$(ep "$1"); export PM_NOW; }
is "$(st_week_start "$(ep '2026-11-26 07:30')")" "$(ep '2026-11-23 00:00')" "a week starts on Monday"
is "$(st_month_start "$(ep '2026-11-26 07:30')")" "$(ep '2026-11-01 00:00')" "a month starts on the 1st"
is "$(st_week_start "$(ep '2026-10-25 12:00')")" "$(ep '2026-10-19 00:00')" "week start, asked on the day DST ends"
is "$(st_week_start "$(ep '2026-10-28 12:00')")" "$(ep '2026-10-26 00:00')" "week start right after DST ended"
is "$(st_month_start "$(ep '2026-03-29 23:30')")" "$(ep '2026-03-01 00:00')" "month start, asked on the day DST begins"
is "$(st_week_start "$(ep '2026-03-30 00:10')")" "$(ep '2026-03-30 00:00')" "Monday right after DST began"
is "$(st_count 1), $(st_count 3), $(st_count 5), $(st_count 12), $(st_count 22)" \
    "1 відключення, 3 відключення, 5 відключень, 12 відключень, 22 відключення" "plural forms"
is "$(st_pct 60 604800)" "менше 0,1%" "a tiny share is not shown as zero"

# statistics: reports
{
    echo "start $(ep '2026-10-01 00:00')"
    echo "$(ep '2026-11-18 10:00') $(ep '2026-11-18 13:00')"
    echo "$(ep '2026-11-23 08:00') $(ep '2026-11-23 10:00')"
    echo "$(ep '2026-11-25 13:30') $(ep '2026-11-25 17:40')"
    echo "$(ep '2026-11-29 22:00') $(ep '2026-11-30 01:00')"
} > "$WORK/base/history"
echo "on $(ep '2026-11-30 01:00')" > "$WORK/base/state"
: > "$SENT"
on "2026-11-30 08:59"; stats_report
expect 0 . "Monday before 09:00: no report yet"
on "2026-11-30 09:00"; stats_report; stats_report
expect 1 "📊 Тиждень 23.11–29.11: без світла 8 год 10 хв (4,9%){nl}3 відключення, найдовше 4 год 10 хв{nl}Тижнем раніше: 3 год (1,8%)" "weekly report, sent once"
on "2026-12-01 09:00"; stats_report
expect 1 "📊 Листопад: без світла 12 год 10 хв (1,7%){nl}4 відключення, найдовше 4 год 10 хв{nl}Місяцем раніше відключень не було" "monthly report"
on "2026-12-07 09:00"; stats_report
expect 1 "📊 Тиждень 30.11–06.12: без світла 1 год (0,6%){nl}1 відключення{nl}Тижнем раніше: 8 год 10 хв (4,9%)" "an outage over the week boundary is split"
on "2026-12-14 09:00"; stats_report
expect 0 . "a week without outages: no report"
echo "off $(ep '2026-12-20 20:00')" > "$WORK/base/state"
on "2026-12-21 09:00"; stats_report
expect 1 "📊 Тиждень 14.12–20.12: без світла 4 год (2,4%){nl}1 відключення{nl}Тижнем раніше відключень не було" "an outage still going on is counted"

# statistics: recording began in the middle of a week and of a month
rm "$WORK/base/stats.sent"
{ echo "start $(ep '2026-12-23 12:00')"; echo "$(ep '2026-12-24 10:00') $(ep '2026-12-24 11:00')"; } > "$WORK/base/history"
echo "on $(ep '2026-12-24 11:00')" > "$WORK/base/state"
on "2026-12-28 09:00"; stats_report
expect 1 "📊 Тиждень 23.12–27.12: без світла 1 год (0,9%){nl}1 відключення$" "first week: counted from the day recording began, no comparison"
on "2027-01-01 09:00"; stats_report
expect 1 "📊 Грудень (з 23.12): без світла 1 год (0,5%){nl}1 відключення$" "first month: the same"

echo "off $(ep '2027-01-02 08:00')" > "$WORK/base/state"
on "2027-01-02 10:00"; UP=1; check_once
expect 1 "Світло зʼявилось о .*Не було 2 год" "power is back"
is "$(tail -n 1 "$WORK/base/history")" "$(ep '2027-01-02 08:00') $(ep '2027-01-02 10:00')" "the outage is added to the history"
on "2027-01-04 12:00"
is "$(cmd_stats | sed -n 3p)" "Цей місяць (з 01.01): без світла 2 год (2,4%), 1 відключення" "stats command: the running month"
is "$(cmd_stats | sed -n 4p)" "📊 Тиждень 28.12–03.01: без світла 2 год (1,2%)" "stats command: last week"

LOE_GROUP=3.2
[ "$(loe_parse < "$HERE/fixtures/today_a.json")" = "26.11.2026 - 06:10" ] && echo "ok    group with no outages" || { echo "FAIL  group with no outages"; FAILED=1; }
LOE_GROUP=9.9
case "$(loe_parse < "$HERE/fixtures/today_a.json")" in ERR*) echo "ok    unknown group is an error, not 'no outages'" ;; *) echo "FAIL  unknown group"; FAILED=1 ;; esac

rm -rf "$WORK"
[ "$FAILED" = 0 ] && echo "All tests passed" || { echo "Some tests failed"; exit 1; }
