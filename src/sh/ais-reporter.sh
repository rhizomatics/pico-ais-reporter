#!/bin/sh
# ais-reporter - broadcast an AIS Class B position report derived from the
# router's internal GPS, over UDP, to one or more AIS aggregators
# (MarineTraffic / VesselFinder / AISHub / ...).
#
# Intended to run as a single shot from cron every 15 minutes - there is no
# long-running daemon.
#
# GPS is read directly from the router's `gpsctl` utility - no NMEA
# forwarding setup needed.
#
# UDP sends use `socat` - the on-device BusyBox `nc` is TCP-only on this
# firmware and has no -u/-l/-w/-z options. A firmware upgrade can remove
# socat, so it is reinstalled with opkg when missing.
#
# Each run's outcome can go to a heartbeat URL (HEALTHCHECK_URL) and, on a
# Teltonika router, failures can be sent by SMS (ALERT_SMS).
#
# Logs to syslog (`logread -e ais-reporter`) and stderr.
#
# Config file: /etc/ais-reporter.conf (see ais-reporter.conf.example)
#
#   ais-reporter.sh               # send one report
#   ais-reporter.sh check-config  # validate the config and dependencies, sends nothing
#   ais-reporter.sh version

set -eu

# Stamped by tools/install-remote.sh.
VERSION=dev

if [ "${1:-}" = version ]; then
    echo "$VERSION"
    exit 0
fi

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
AWK_SCRIPT="$SCRIPT_DIR/ais-reporter.awk"
STATE_DIR=${AIS_REPORTER_STATE:-/tmp/ais-reporter}

CONFIG="${AIS_REPORTER_CONF:-/etc/ais-reporter.conf}"
# shellcheck source=/dev/null
[ -f "$CONFIG" ] && . "$CONFIG"

: "${MMSI:=}"
: "${TARGETS:=}"
: "${SUPPRESS_CHECK_HOST:=}"
: "${SUPPRESS_CHECK_PORT:=}"
: "${NO_FIX_ALERT_MIN:=60}"
: "${SOCAT_AUTO_INSTALL:=1}"
: "${HEALTHCHECK_URL:=}"
# Unset means "$HEALTHCHECK_URL/fail"; set but empty means failures aren't sent.
HEALTHCHECK_FAIL_URL=${HEALTHCHECK_FAIL_URL-${HEALTHCHECK_URL:+${HEALTHCHECK_URL%/}/fail}}
: "${ALERT_SMS:=}"
# RutOS drops syslog messages below warning, so routine lines go out as warnings.
: "${LOG_PRIORITY:=user.warn}"

log() {
    echo "ais-reporter: $*" >&2
    logger -p "$LOG_PRIORITY" -t ais-reporter -- "$*" 2>/dev/null || true
}

log_err() {
    echo "ais-reporter: $*" >&2
    logger -p user.err -t ais-reporter -- "$*" 2>/dev/null || true
}

now() { date +%s; }

# --- Alerting -------------------------------------------------------------

# POST a message to a URL with whatever HTTP client the host has.
http_post() {
    if command -v curl >/dev/null; then
        curl -fsS -m 15 --retry 2 -o /dev/null --data-raw "$2" "$1"
    elif command -v uclient-fetch >/dev/null; then
        uclient-fetch -q -T 15 -O /dev/null --post-data="$2" "$1"
    elif command -v wget >/dev/null; then
        wget -q -T 15 -O /dev/null --post-data="$2" "$1"
    else
        log "no curl, uclient-fetch or wget to reach the heartbeat URL"
        return 1
    fi
}

sms() {
    command -v gsmctl >/dev/null || { log "ALERT_SMS is set but there is no gsmctl to send it"; return 0; }
    for number in $ALERT_SMS; do
        gsmctl -S -s "$number ais-reporter: $1" >/dev/null 2>&1 || log "could not send SMS to $number"
    done
}

# Report this run's outcome and exit: `finish ok <message>` exits 0,
# `finish <fault> <message>` exits 1. A heartbeat is sent every run; an SMS
# only when the fault changes, and once on recovery, so a lasting fault
# doesn't text every 15 minutes however its message varies.
REPORTED=
finish() {
    REPORTED=1
    status=$1
    shift
    if [ "$status" = ok ]; then log "$*"; else log_err "$*"; fi
    url=$HEALTHCHECK_URL
    [ "$status" = ok ] || url=$HEALTHCHECK_FAIL_URL
    # The URL is a secret, so it isn't logged.
    [ -z "$url" ] || http_post "$url" "$VERSION: $*" || log "could not reach the heartbeat URL"
    if [ -n "$ALERT_SMS" ]; then
        alerted=$STATE_DIR/alerted
        if [ "$status" = ok ]; then
            if [ -e "$alerted" ]; then
                rm -f "$alerted"
                sms "recovered: $*"
            fi
        elif [ "$(cat "$alerted" 2>/dev/null)" != "$status" ]; then
            { mkdir -p "$STATE_DIR" && echo "$status" >"$alerted"; } 2>/dev/null ||
                log "could not record the alert in $STATE_DIR, so it may be sent again"
            sms "$*"
        fi
    fi
    if [ "$status" = ok ]; then exit 0; fi
    exit 1
}

# Anything that stops the script without going through finish (a gpsctl
# failure under set -e, say) still raises an alert.
# shellcheck disable=SC2329 # run by the EXIT trap
on_exit() {
    rc=$?
    [ "$rc" = 0 ] || [ -n "$REPORTED" ] || finish unexpected "stopped unexpectedly (exit $rc)"
}

# --- Config -------------------------------------------------------------

is_port() {
    case $1 in '' | *[!0-9]*) return 1 ;; esac
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# A host name or IPv4 address, nothing socat could read as an option.
is_host() {
    case $1 in '' | -* | *[!A-Za-z0-9.-]*) return 1 ;; esac
}

validate_config() {
    ok=0
    case $MMSI in
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
        *) log "MMSI must be 9 digits, got '$MMSI'"; ok=1 ;;
    esac
    [ -n "$TARGETS" ] || { log "TARGETS must be set, e.g. \"1.2.3.4:5321 5.6.7.8:12345\""; ok=1; }
    for t in $TARGETS; do
        case $t in
            *:*) if is_host "${t%:*}" && is_port "${t##*:}"; then continue; fi ;;
        esac
        log "target '$t' is not host:port"
        ok=1
    done
    if [ -n "$SUPPRESS_CHECK_HOST" ]; then
        is_host "$SUPPRESS_CHECK_HOST" || { log "SUPPRESS_CHECK_HOST '$SUPPRESS_CHECK_HOST' is not a host name or address"; ok=1; }
    fi
    if [ -n "$SUPPRESS_CHECK_PORT" ]; then
        is_port "$SUPPRESS_CHECK_PORT" || { log "SUPPRESS_CHECK_PORT '$SUPPRESS_CHECK_PORT' is not a port number"; ok=1; }
        [ -n "$SUPPRESS_CHECK_HOST" ] || log "SUPPRESS_CHECK_PORT is set without SUPPRESS_CHECK_HOST, so it does nothing"
    fi
    case $NO_FIX_ALERT_MIN in
        '' | *[!0-9]*) log "NO_FIX_ALERT_MIN must be a number of minutes, got '$NO_FIX_ALERT_MIN'"; ok=1 ;;
    esac
    for number in $ALERT_SMS; do
        case ${number#+} in
            '' | *[!0-9]*) log "ALERT_SMS '$number' is not a phone number"; ok=1 ;;
        esac
    done
    for url in "$HEALTHCHECK_URL" "$HEALTHCHECK_FAIL_URL"; do
        case $url in
            '' | http://* | https://*) ;;
            *) log "heartbeat URLs must start with http:// or https://"; ok=1; break ;;
        esac
    done
    return $ok
}

encode() {
    awk -v mmsi="$MMSI" \
        -v lat="$1" -v lon="$2" -v sog="$3" -v cog="$4" -v sec="$5" \
        -f "$AWK_SCRIPT" </dev/null
}

check_config() {
    validate_config || ok=1
    [ -z "${NAV_STATUS:-}" ] || log "NAV_STATUS is no longer used: Class B position reports carry no navigational status"
    for tool in socat gpsctl; do
        command -v "$tool" >/dev/null || { log "$tool is not installed"; ok=1; }
    done
    [ -z "$ALERT_SMS" ] || command -v gsmctl >/dev/null || { log "ALERT_SMS is set but gsmctl is not installed"; ok=1; }
    if [ -n "$HEALTHCHECK_URL$HEALTHCHECK_FAIL_URL" ]; then
        command -v curl >/dev/null || command -v uclient-fetch >/dev/null || command -v wget >/dev/null ||
            { log "a heartbeat URL is set but there is no curl, uclient-fetch or wget"; ok=1; }
    fi
    encode 55.77 -4.85 0 0 0 2>/dev/null | grep -q '^!AIVDM,' || { log "could not encode with $AWK_SCRIPT"; ok=1; }
    return $ok
}

if [ "${1:-}" = check-config ]; then
    check_config && log "$VERSION: $CONFIG OK"
    exit
fi

trap on_exit EXIT

validate_config || finish config "$CONFIG is not valid, run ais-reporter.sh check-config"

# --- socat --------------------------------------------------------------
# A firmware upgrade can remove socat while keeping this script, its config and
# its cron job. Reinstall it. After a failed attempt, wait 2 hours before the
# next, so a failing opkg doesn't download package lists over cellular every run.
ensure_socat() {
    command -v socat >/dev/null && return 0
    [ "$SOCAT_AUTO_INSTALL" = 1 ] || { log "socat is missing, and SOCAT_AUTO_INSTALL is off"; return 1; }
    command -v opkg >/dev/null || { log "socat is missing, and there is no opkg to install it"; return 1; }
    failed=$STATE_DIR/opkg-failed
    last=$(cat "$failed" 2>/dev/null || echo 0)
    case $last in '' | *[!0-9]*) last=0 ;; esac
    ago=$(($(now) - last))
    if [ "$ago" -lt 7200 ]; then
        log "socat is missing; opkg failed $((ago / 60)) minutes ago, so not trying again until 2 hours have passed"
        return 1
    fi
    log "socat is missing, installing it with opkg"
    if out=$({ opkg update && opkg install socat; } 2>&1) && command -v socat >/dev/null; then
        rm -f "$failed"
        log "installed socat"
        return 0
    fi
    log "opkg could not install socat: $(echo "$out" | tail -n 1)"
    mkdir -p "$STATE_DIR"
    now >"$failed"
    return 1
}

ensure_socat || finish socat "socat is not installed and could not be reinstalled; run tools/install-remote.sh"

# --- 1. Suppression check ---------------------------------------------
# If a defined host (e.g. the SignalK server or NMEA-Ethernet bridge) is
# reachable, assume it is already the vessel's live AIS source and stay
# silent - this script is only meant to cover the gap when nav electronics
# are switched off.
if [ -n "$SUPPRESS_CHECK_HOST" ]; then
    if [ -n "$SUPPRESS_CHECK_PORT" ]; then
        if socat -t2 /dev/null "TCP:$SUPPRESS_CHECK_HOST:$SUPPRESS_CHECK_PORT,connect-timeout=2" 2>/dev/null; then
            finish ok "$SUPPRESS_CHECK_HOST:$SUPPRESS_CHECK_PORT reachable, staying silent"
        fi
    elif ping -c 1 -W 2 "$SUPPRESS_CHECK_HOST" >/dev/null 2>&1; then
        finish ok "$SUPPRESS_CHECK_HOST reachable, staying silent"
    fi
fi

# --- 2. Read GPS fix directly from gpsctl -------------------------------
# No usable fix is normal for a while after power-up, so it only counts as a
# failure once it has lasted NO_FIX_ALERT_MIN minutes.
no_fix() {
    mkdir -p "$STATE_DIR"
    since=$(cat "$STATE_DIR/no-fix-since" 2>/dev/null || true)
    case $since in
        '' | *[!0-9]*) since=$(now); echo "$since" >"$STATE_DIR/no-fix-since" ;;
    esac
    mins=$((($(now) - since) / 60))
    if [ "$NO_FIX_ALERT_MIN" -gt 0 ] && [ "$mins" -ge "$NO_FIX_ALERT_MIN" ]; then
        finish no-fix "$1 for $mins minutes"
    fi
    finish ok "$1, skipping"
}

FIX_STATUS=$(gpsctl -s 2>/dev/null || echo 0)
[ "$FIX_STATUS" = 1 ] || no_fix "no GPS fix (gpsctl -s = '$FIX_STATUS')"

LAT=$(gpsctl -i 2>/dev/null || true)
LON=$(gpsctl -x 2>/dev/null || true)
SOG=$(gpsctl -S 2>/dev/null || true)
COG=$(gpsctl -r 2>/dev/null || true)
# UTC date and time of the fix, e.g. "2026-12-16 15:01:43".
GPS_TIME=$(gpsctl -e 2>/dev/null || true)
SEC=$(echo "$GPS_TIME" | awk -F'[: ]' '{print $NF}')

# A fix that stops updating can leave gpsctl -s at 1, repeating the last
# position. If the GPS time hasn't moved while the system clock has moved on a
# minute or more since it was last seen to change, the fix is stale. Only
# differences in the system clock count, so it needn't be set.
mkdir -p "$STATE_DIR"
seen=$(cat "$STATE_DIR/gps-time" 2>/dev/null || true)
seen_at=${seen%% *}
if [ -n "$GPS_TIME" ] && [ "$GPS_TIME" = "${seen#* }" ]; then
    case $seen_at in
        '' | *[!0-9]*) ;;
        *) [ $(($(now) - seen_at)) -lt 60 ] || no_fix "GPS time stuck at $GPS_TIME" ;;
    esac
else
    echo "$(now) $GPS_TIME" >"$STATE_DIR/gps-time"
fi

# --- 3. Encode the AIS sentence -----------------------------------------
# The encoder refuses an unusable position, such as one read just as the fix was lost.
if ! SENTENCE=$(encode "$LAT" "$LON" "$SOG" "$COG" "$SEC" 2>&1); then
    no_fix "no usable GPS position ($SENTENCE)"
fi
rm -f "$STATE_DIR/no-fix-since"

# --- 4. Send to every configured target ---------------------------------
sent=0
total=0
for t in $TARGETS; do
    total=$((total + 1))
    host=${t%:*}
    port=${t##*:}
    if printf '%s\r\n' "$SENTENCE" | socat -t2 - "UDP-DATAGRAM:$host:$port" 2>/dev/null; then
        sent=$((sent + 1))
    else
        log "failed to send to $host:$port"
    fi
done

[ "$sent" = "$total" ] || finish send "sent to only $sent/$total target(s): $SENTENCE"
finish ok "sent $SENTENCE to $sent/$total target(s)"
