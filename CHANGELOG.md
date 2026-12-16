
# 0.2.0 - 2026-12-16

## ✨ Enhancements
### Auto install `socat`
- After a firmware upgrade removes `socat`, `ais-reporter.sh` reinstalls it with `opkg` on its next run. After a failed attempt it waits 2 hours before trying again.
  - Set `SOCAT_AUTO_INSTALL=0` to turn this off.
### Alerting
- A GPS fix missing for `NO_FIX_ALERT_MIN` minutes (default 60) counts as a failure.
- A fix whose GPS time (`gpsctl -e`) hasn't moved for a minute or more of system time is treated as stale: the run is skipped and counts as no fix. Only differences in the system clock are used, so it needn't be set.
#### SMS
- On a router with `gsmctl`, such as Teltonika, configure `ALERT_SMS` to text failures and recoveries through, once per fault.
#### Health Check URLs
- Configure `HEALTHCHECK_URL` which gets a POST after every run that worked
- Configure a failure URL (`HEALTHCHECK_URL/fail` by default, or `HEALTHCHECK_FAIL_URL`) after every failed one, for a healthchecks.io, Uptime Kuma or Home Assistant monitor.
### Installation
- `tools/install-remote.sh` says when `REMOTE` isn't set and the default `root@192.168.1.1` is used, and how to set it, including in a git-ignored `mise.local.toml`.

## 🔧 Changes
### AIS Class
- Reports are now AIS Type 18 (Class B position report), not Type 1 (Class A), assuming the boat has a Class B transponder and matching the Signal K `aisreporter` plugin.
  - `NAV_STATUS` is no longer used, as Type 18 has no navigational status. `check-config` points this out when it's set.
### Syslog
- Logs go to syslog (`logread -e ais-reporter`) as well as stderr
  - Routine lines at `user.warn`, since routers usually drops anything less severe (`LOG_PRIORITY` changes this)
  - Failures at `user.err`.
  - `tools/install-remote.sh` changes an existing cron line from `>> /var/log/ais-reporter.log` to `>/dev/null`, keeping its schedule, and removes the old log, which grew in RAM until a reboot.
### Config Validation
- The config is validated on every run, not only by `check-config`, including `SUPPRESS_CHECK_HOST`/`SUPPRESS_CHECK_PORT`. Target hosts may only contain letters, digits, `.` and `-`, so nothing in the config can be read as a `socat` option.
- `tools/install-remote.sh` keeps its SSH control socket in a private temporary directory, and doesn't reconnect, and so ask for a password, to clean up after a dropped connection.

## 🐛 Fixes

- A GPS position that was empty, not a number, out of range or 0,0 was sent, so a fix lost between `gpsctl` reads could report the boat at 0,0. Such a run is now skipped, and counts as no fix.
- Sentences are now sent with a `\r\n` line ending. Previously the `\n` was lost and each datagram ended in a bare `\r`.
- The suppression port check now times out connecting after 2 seconds. Previously, with the suppression host's packets dropped, it could wait for the kernel's TCP timeout of around 2 minutes.
- A negative course was encoded as an invalid value over 360°, and a missing one as 0°. A missing speed is now sent as "not available", not 0 knots, and a timestamp outside 0-59 seconds as "not available".

# 0.1.0 - 2026-10-30

First versioned release.

## ✨ Enhancements

- `tools/install-remote.sh` installs or upgrades `ais-reporter` on an OpenWrt/RutOS host, replacing the manual `scp` and cron steps in the README. The `REMOTE` environment variable selects the host.
  - The new scripts are checked against the host's config before the old ones are replaced, so a bad upload or config leaves the old install running.
  - An existing `/etc/ais-reporter.conf` is kept. The example config is only copied when there is none, and the cron job isn't added until that copy has been edited and the script run again.
  - `socat` is installed if it's missing, and an existing cron job keeps its schedule.
- `ais-reporter.sh version` prints the installed version, which `tools/install-remote.sh` stamps from `git describe`.
- `ais-reporter.sh check-config` validates the config and dependencies without sending anything.

## 🔧 Changes

- Scripts now install to `/usr/local/bin`. `tools/install-remote.sh` moves an existing install from wherever its cron job points, and updates its `/etc/sysupgrade.conf` entries. Only the old `ais-reporter.sh` and `ais-reporter.awk` are removed, so anything else in the old directory stays.
- A symlinked `/etc/ais-reporter.conf`, which the README used to suggest, is replaced with a real file, as `sysupgrade` keeps a symlink but not its target.
- `MMSI` is blank in the example config, so an unedited copy sends nothing rather than reporting positions for a placeholder MMSI. Existing configs aren't affected.

## 🐛 Fixes

- `ais-reporter` can now be kept across RutOS firmware upgrades. Previously an upgrade could remove the install: the README's `/etc/sysupgrade.conf` list had the wrong config path (`/etc/ais-reporter.sh`), and only covered scripts installed in `/usr/local/home/user`. `tools/install-remote.sh` lists all the files and warns if `sysupgrade -l` doesn't report them. Existing installs need to run the script once to be registered, and firmware upgrades need "keep settings" on. This has not yet been confirmed across a real upgrade, so keep your own copy of `/etc/ais-reporter.conf`.
- `ais-reporter.sh` now logs a clear error and exits non-zero when `socat` is missing. Previously every send failed separately, and a suppression port check could never succeed. A firmware upgrade can remove `socat`, so run `tools/install-remote.sh` after upgrading to restore it.
