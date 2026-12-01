# asuswrt-loe-power-monitor

Telegram alerts about mains power for a home in Ukraine, running entirely on a stock ASUS router. No server, no Home Assistant, no custom firmware.

[Українською](README.uk.md)

- **Power went out / came back.** The router sits on a UPS and pings devices that are on a line without backup. When they all go silent, the power is out.
- **Outage schedule reminders (Lviv region).** Reads the Lvivoblenergo hourly outage schedule and warns before a scheduled outage, before power is due back, and when the schedule changes.

One POSIX shell script, about 900 lines, written for busybox `ash`. Notification texts are in Ukrainian.

```
🔴 Світло зникло о 17:02. Було 6 год 14 хв
🟢 Світло зʼявилось о 20:05. Не було 3 год 3 хв
📅 Графік на сьогодні (група 5.2): 08:00–10:00 (2 год), 13:30–17:00 (3 год 30 хв)
⏰ Через 15 хв, о 08:00, відключення за графіком на 2 год (до 10:00)
💡 Через 15 хв, о 10:00, світло мають увімкнути. Світло буде 3 год 30 хв, до 13:30
🔄 Графік на сьогодні змінено (станом на 14:02):
   ✏️ було 13:30–17:00, стало 13:30–18:30 (5 год)
   ➕ додано 20:30–24:00 (3 год 30 хв)
```

## Tested on

ASUS RT-AX58U **V2**, stock firmware 3.0.0.4.388_25210. It should work on other ASUS routers with stock firmware or Asuswrt-Merlin, but nothing else has been tried.

## What you need

- An ASUS router powered from a UPS or power bank, with SSH enabled (Administration → System → Enable SSH: LAN only).
- One or more Wi-Fi or wired devices that lose power together with the mains: a smart plug, a thermostat, a TV box. Give them fixed IPs in the router's DHCP settings.
- A Telegram bot (create one with @BotFather) added as an admin to your channel.
- A USB flash drive, any size, if the script should survive router reboots on stock firmware.

## Install

On your computer:

```sh
cp power-monitor.conf.example power-monitor.conf   # then fill in BOT_TOKEN, CHAT_ID, TARGETS
ssh admin@192.168.50.1 "mkdir -p /jffs/power-monitor"
ssh admin@192.168.50.1 "cat > /jffs/power-monitor/power-monitor.sh" < power-monitor.sh
ssh admin@192.168.50.1 "cat > /jffs/power-monitor/power-monitor.conf" < power-monitor.conf
```

On the router:

```sh
cd /jffs/power-monitor
chmod +x power-monitor.sh && chmod 600 power-monitor.conf
./power-monitor.sh test       # a test message should arrive in the channel
./power-monitor.sh install    # adds the cron job
./power-monitor.sh status
```

`power-monitor.conf` holds the bot token. It is in `.gitignore`; keep it out of any repository.

## Commands

| Command | What it does |
|---|---|
| `run` | One series of checks. Cron calls this every minute. |
| `install` / `uninstall` | Add or remove the cron job. |
| `test` | Send a test message. |
| `status` | Current power state, indicator devices, cached outage schedule. |
| `diag` | Environment and connectivity report, for debugging. |
| `loe` | Fetch and show the outage schedule for your group. Changes nothing. |
| `autostart` | Set up start after reboot through a USB drive (stock firmware). |

## How power detection works

Every minute cron starts the script, which pings all `TARGETS` twice, 30 seconds apart. If at least one device replies, the power is on. If none reply for `FAIL_THRESHOLD` checks in a row, the power is off. Each message includes how long the previous state lasted.

Devices are found by MAC address in the DHCP lease table, so a changed IP does not break anything. If Telegram is unreachable, messages wait in a queue and go out later.

## Outage schedule (Lvivoblenergo)

Set your group in `power-monitor.conf`, for example `LOE_GROUP="3.2"`, and check with `./power-monitor.sh loe`.

- **Source.** `https://api.loe.lviv.ua/api/menu_items/238` (today) and `/256` (tomorrow): the same data poweron.loe.lviv.ua shows, about 3 KB per request, fetched every 5 minutes. The combined list endpoint also returns the whole archive (1.7 MB), so the script avoids it.
- **Reminders.** 15 and 1 minute before an outage, 15 minutes before power is due back (`LOE_WARN_OFF`, `LOE_WARN_ON`). An outage that crosses midnight counts as one.
- **Changes.** Added, cancelled and resized outages are reported; for today only the ones that have not ended yet.
- **Site down.** Nothing is sent. The script logs it and keeps reminding from the last schedule it saw.
- **No schedule.** Nothing is sent. An empty reply never cancels a schedule already seen; only a newly published schedule does.
- **Power already on.** The "power is due back" reminder is skipped when the indicator devices show the power is on anyway.

The parser matches only digits (date, times, group number), so it does not depend on how the server escapes Cyrillic or HTML. This is an unofficial reader of a public page and can break if Lvivoblenergo changes the format. If the item ids change, set `LOE_ITEMS`.

## Surviving reboots on stock firmware

Stock ASUS firmware has no hook for user scripts at boot, and cron jobs added with `cru` are lost on reboot. Newer firmware also ignores the old `script_usbmount` NVRAM trick. What still works is the Download Master app mechanism: when a USB drive is mounted, the firmware starts every "app" it finds in `asusware.arm` on that drive.

Plug in a USB drive and run:

```sh
/jffs/power-monitor/power-monitor.sh autostart
```

This creates a tiny fake app on the drive:

```
asusware.arm/
├── .asusrouter                          must exist; not executed
├── etc/ipkg.conf
├── etc/init.d/S50power-monitor          called with "start": re-adds the cron job
└── lib/ipkg/info/power-monitor.control  "Enabled: yes"
```

To test without rebooting: run `power-monitor.sh uninstall`, pull the drive out, plug it back in, wait a minute, then check `cru l`. Calls are logged to `/tmp/power-monitor.autostart.log`. The drive has to stay in the router.

On Asuswrt-Merlin none of this is needed: call `power-monitor.sh install` from `/jffs/scripts/services-start`.

## Stock firmware quirks found along the way

- **`curl` and `wget` do nothing when started from cron.** They exit with code 0 and empty output, though they work in an SSH session. The script therefore talks HTTPS through `openssl s_client` with a hand-written request, and verifies the certificate against `/etc/ssl/certs/ca-certificates.crt`.
- **Files written to a FAT drive can end up empty** if the drive is pulled out before `sync`.
- **No `hexdump`, `od`, `id`;** `logread` does not work. The script keeps its own short log in `/tmp/power-monitor.log`.
- **`scp` may be missing.** `ssh host "cat > file" < file` always works.
- **Long pasted heredocs get mangled** in the SSH terminal; one-line `printf '%s\n' ... > file` is safer.

## Tests

The schedule logic has tests that need neither a router nor a network:

```sh
busybox ash tests/run.sh
```

## Disclaimer

A personal project, shared as is. It works for me; I do not promise support.

## License

MIT
