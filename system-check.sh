#!/usr/bin/env bash
#
# system-check.sh - report on updates and general system health.
#
# Report only: it never installs, removes or restarts anything, unless you ask for
# the daily timer with --schedule. It refreshes the apt package lists (using sudo)
# and the firmware update metadata, and keeps a small history in
# ~/.local/state/system-check to show what changed between runs.
#
# Usage: ./system-check.sh [option]
#   --quick       no sudo and no network: use the package lists already on disk,
#                 and skip the snap, firmware and internet checks
#   --notify      like --quick, plus a desktop notification if there are problems
#                 that were not there at the last --notify run
#   --schedule    run --notify every day with a systemd user timer
#   --unschedule  remove that timer
#   --help        show this help

set -uo pipefail
export LC_ALL=C

# Thresholds
DISK_WARN=80      # % used
DISK_CRIT=90
MEM_WARN=10       # % of RAM still available
TEMP_WARN=85      # degrees C
BATTERY_WARN=70   # % of original capacity
UPTIME_WARN=30    # days
WEAR_WARN=80      # % of the SSD's rated life used
FULL_WARN=60      # warn if a disk is on course to fill up within this many days

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/system-check"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

schedule() {
    local self
    self=$(realpath "$0")
    self=${self//%/%%}
    mkdir -p "$UNIT_DIR" || return
    cat > "$UNIT_DIR/system-check.service" <<EOF || return
[Unit]
Description=System health check

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash "$self" --notify
# Exit code 1 only means the check found something
SuccessExitStatus=1
EOF
    cat > "$UNIT_DIR/system-check.timer" <<EOF || return
[Unit]
Description=Daily system health check

[Timer]
OnCalendar=*-*-* 10:00
RandomizedDelaySec=5m
# Catch up after login if the computer was off at 10:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl --user daemon-reload &&
        systemctl --user enable --now system-check.timer || return
    echo "Scheduled daily at about 10:00. Reports: journalctl --user -u system-check"
    echo "If you move this script, run --schedule again."
}

unschedule() {
    if [[ ! -e "$UNIT_DIR/system-check.timer" ]]; then
        echo "Not scheduled."
        return
    fi
    systemctl --user disable --now system-check.timer
    rm -f "$UNIT_DIR/system-check.timer" "$UNIT_DIR/system-check.service"
    systemctl --user daemon-reload
    echo "Daily check removed."
}

QUICK=0
MODE=full
case "${1:-}" in
    "") ;;
    --quick) QUICK=1 MODE=quick ;;
    --notify) QUICK=1 MODE=notify ;;
    --schedule) schedule; exit ;;
    --unschedule) unschedule; exit ;;
    -h|--help) sed -n '3,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
esac

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    RED=$'\e[31m' GREEN=$'\e[32m' YELLOW=$'\e[33m' BOLD=$'\e[1m' RESET=$'\e[0m'
else
    RED='' GREEN='' YELLOW='' BOLD='' RESET=''
fi

ISSUES=()
ISSUE_KEYS=()     # identifies each issue between runs
METRICS=()        # "name<TAB>value", saved to the history
have()    { command -v "$1" >/dev/null 2>&1; }
section() { printf '\n%s== %s ==%s\n' "$BOLD" "$1" "$RESET"; }
ok()      { printf '  %s[ OK ]%s %s\n' "$GREEN" "$RESET" "$1"; }
info()    { printf '  [INFO] %s\n' "$1"; }
# The optional second argument is the issue's key. By default it is the message
# without its numbers, so "81% used" and "82% used" count as the same issue.
warn()    { printf '  %s[WARN]%s %s\n' "$YELLOW" "$RESET" "$1"; issue "$1" "warn:${2:-${1//[0-9]/}}"; }
crit()    { printf '  %s[CRIT]%s %s\n' "$RED" "$RESET" "$1"; issue "$1" "crit:${2:-${1//[0-9]/}}"; }
issue()   { ISSUES+=("$1"); ISSUE_KEYS+=("$2"); }
metric()  { METRICS+=("$1"$'\t'"$2"); }
indent()  { sed 's/^/         /'; }

check_system() {
    section "System"
    local days
    info "$(. /etc/os-release; echo "$PRETTY_NAME"), kernel $(uname -r)"
    days=$(awk '{print int($1 / 86400)}' /proc/uptime)
    if (( days >= UPTIME_WARN )); then
        warn "Up for $days days without a reboot"
    else
        info "$(uptime -p)"
    fi
    if [[ -e /var/run/reboot-required ]]; then
        warn "Reboot required to finish installing updates"
        [[ -r /var/run/reboot-required.pkgs ]] && sort -u /var/run/reboot-required.pkgs | indent
    else
        ok "No reboot required"
    fi
}

check_apt() {
    section "APT packages"
    have apt-get || { info "apt not found, skipped"; return; }
    local list total security held broken

    if (( ! QUICK )); then
        echo "  Refreshing package lists (sudo may ask for your password)..."
        # Error-Mode=any: otherwise apt exits 0 even if a repository failed
        if ! sudo apt-get update -qq -o APT::Update::Error-Mode=any; then
            warn "Package lists did not fully refresh; results below may be out of date"
        fi
    fi

    if ! list=$(apt list --upgradable 2>/dev/null); then
        warn "Could not list upgradable packages"
    else
        list=$(grep '/' <<<"$list" || true)
        if [[ -z "$list" ]]; then
            ok "All packages up to date"
        else
            total=$(wc -l <<<"$list")
            security=$(grep -c -- '-security' <<<"$list" || true)
            warn "$total package update(s), $security from security: sudo apt upgrade" \
                "apt$( (( security > 0 )) && echo -security)"
            awk -F'[/ ]' '{print $1, $3}' <<<"$list" | head -n 15 | indent
            (( total > 15 )) && echo "... and $((total - 15)) more" | indent
        fi
    fi

    held=$(apt-mark showhold 2>/dev/null)
    [[ -n "$held" ]] && info "Held back: ${held//$'\n'/ }"
    broken=$(dpkg --audit 2>/dev/null)
    [[ -n "$broken" ]] && crit "Packages in a broken state: run 'sudo dpkg --audit'"
    check_orphans
}

# Installed packages that no configured repository offers never get updates, yet
# apt counts them as up to date. Upgrades leave many old libraries behind, so only
# the ones marked as manually installed are named.
check_orphans() {
    local all manual names
    all=$(apt list --installed 2>/dev/null | awk -F/ '/\[installed,local\]/ {print $1}' | sort -u)
    [[ -n "$all" ]] || return
    manual=$(comm -12 <(echo "$all") <(apt-mark showmanual 2>/dev/null | sed 's/:.*//' | sort -u) |
        grep -Ev '^(lib|linux-)')
    info "$(wc -l <<<"$all") installed package(s) get no updates: no repository offers them"
    if [[ -n "$manual" ]]; then
        names=${manual//$'\n'/ }
        echo "Installed by you: $names" | fold -s -w 90 | indent
    fi
    echo "Full list: apt list --installed | grep ,local" | indent
}

check_snap() {
    have snap || return
    section "Snap packages"
    local out
    if ! out=$(timeout 60 snap refresh --list 2>&1); then
        warn "Could not check snap updates: ${out%%$'\n'*}"
    elif [[ "$out" == *"up to date"* ]]; then
        ok "All snaps up to date"
    else
        warn "$(tail -n +2 <<<"$out" | wc -l) snap update(s): sudo snap refresh"
        tail -n +2 <<<"$out" | awk '{print $1, $2}' | indent
    fi
}

check_firmware() {
    have fwupdmgr || return
    section "Firmware"
    local out rc
    timeout 60 fwupdmgr refresh >/dev/null 2>&1 </dev/null
    out=$(timeout 60 fwupdmgr get-updates 2>&1 </dev/null)
    rc=$?
    case $rc in
        0) warn "Firmware update(s) available: fwupdmgr get-updates" ;;
        2) ok "No firmware updates available" ;;
        *) warn "Could not check firmware (exit $rc): $(tail -n 1 <<<"$out")" ;;
    esac
}

check_disk() {
    section "Disk space"
    local use avail mount itype msg used
    while read -r use avail mount; do
        use=${use%\%}
        [[ "$use" =~ ^[0-9]+$ ]] || continue
        msg="$mount: $use% used, $avail free"
        if   (( use >= DISK_CRIT )); then crit "$msg" "disk:$mount"
        elif (( use >= DISK_WARN )); then warn "$msg" "disk:$mount"
        else ok "$msg"; fi
        used=$(df -k --output=used "$mount" 2>/dev/null | tail -n 1 | tr -dc '0-9')
        [[ -n "$used" ]] && metric "disk:$mount" "$used"
    done < <(df -h -x tmpfs -x devtmpfs -x efivarfs -x squashfs -x overlay \
                --output=pcent,avail,target 2>/dev/null | tail -n +2)
    itype=$(df --output=ipcent / | tail -n 1 | tr -dc '0-9')
    [[ -n "$itype" ]] && (( itype >= DISK_WARN )) && warn "/: $itype% of inodes used"
}

# Drive health comes from the UDisks service, which needs neither sudo nor smartctl.
check_drives() {
    have busctl || return
    section "Drive health"
    local bus=org.freedesktop.UDisks2 path name out shown=0
    local supported enabled failing bad critical wear spare thresh errors
    while read -r path; do
        name=$(busctl get-property $bus "$path" $bus.Drive Model 2>/dev/null | cut -d'"' -f2)
        name=${name:-${path##*/}}

        if out=$(busctl get-property $bus "$path" $bus.NVMe.Controller \
                    SmartUpdated SmartCriticalWarning 2>/dev/null); then
            shown=1
            critical=$(sed -n '2s/^as [0-9]* *//p' <<<"$out")
            out=$(timeout 15 busctl call $bus "$path" $bus.NVMe.Controller \
                    SmartGetAttributes 'a{sv}' 0 2>/dev/null)
            wear=$(smart_value percent_used "$out")
            spare=$(smart_value avail_spare "$out")
            thresh=$(smart_value spare_thresh "$out")
            errors=$(smart_value media_errors "$out")
            if [[ -z "$wear" || -z "$spare" || -z "$thresh" || -z "$errors" ]]; then
                info "$name: health not reported"
                continue
            fi
            metric "wear:${path##*/}" "$wear"
            if [[ -n "$critical" ]]; then
                crit "$name: drive reports a critical problem ($critical); back up now" "drive-critical:$path"
            elif (( spare <= thresh )); then
                crit "$name: only $spare% spare blocks left; back up now" "drive-spare:$path"
            elif (( errors > 0 )); then
                # The count is part of the key, so an increase counts as new
                warn "$name: $errors media error(s) recorded" "drive-errors:$path:$errors"
            elif (( wear >= WEAR_WARN )); then
                warn "$name: $wear% of rated life used" "drive-wear:$path"
            else
                ok "$name: healthy, $wear% of rated life used, no media errors"
            fi

        elif out=$(busctl get-property $bus "$path" $bus.Drive.Ata SmartSupported \
                    SmartEnabled SmartFailing SmartNumBadSectors 2>/dev/null); then
            shown=1
            { read -r _ supported; read -r _ enabled; read -r _ failing; read -r _ bad; } <<<"$out"
            if [[ "$supported" != true || "$enabled" != true ]]; then
                info "$name: SMART not available or turned off"
            elif [[ "$failing" == true ]]; then
                crit "$name: drive reports it is failing; back up now" "drive-failing:$path"
            elif (( bad > 0 )); then
                warn "$name: $bad bad sector(s)" "drive-bad:$path:$bad"
            else
                ok "$name: healthy"
            fi
        fi
    done < <(busctl tree --list $bus 2>/dev/null | grep '^/org/freedesktop/UDisks2/drives/.')
    (( shown )) || info "No drive reports its health"
}

# Pull one number out of busctl's `"name" type value` output
smart_value() { grep -oP "\"$1\" [a-z] \K[0-9]+" <<<"$2"; }

check_resources() {
    section "Memory, load and temperature"
    local total avail pct load cores hottest=0 t f
    total=$(awk '/^MemTotal/ {print $2}' /proc/meminfo)
    avail=$(awk '/^MemAvailable/ {print $2}' /proc/meminfo)
    pct=$(( avail * 100 / total ))
    if (( pct < MEM_WARN )); then
        warn "Only $pct% of memory available"
        ps -eo comm,%mem --sort=-%mem | head -n 6 | indent
    else
        ok "Memory: $pct% available of $(( total / 1048576 )) GiB"
    fi

    read -r _ load _ < /proc/loadavg
    cores=$(nproc)
    if awk -v l="$load" -v c="$cores" 'BEGIN {exit !(l > c)}'; then
        warn "High load: $load over 5 min on $cores cores"
    else
        ok "Load: $load over 5 min on $cores cores"
    fi

    for f in /sys/class/thermal/thermal_zone*/temp; do
        t=$(cat "$f" 2>/dev/null) || continue
        [[ "$t" =~ ^[0-9]+$ ]] && (( t / 1000 > hottest )) && hottest=$(( t / 1000 ))
    done
    if (( hottest >= TEMP_WARN )); then
        warn "Hottest sensor: ${hottest}C"
    elif (( hottest > 0 )); then
        ok "Hottest sensor: ${hottest}C"
    fi
}

check_battery() {
    local b full design health msg shown=0
    for b in /sys/class/power_supply/BAT*; do
        [[ -d "$b" ]] || continue
        (( shown++ )) || section "Battery"
        full=$(cat "$b/energy_full" 2>/dev/null || cat "$b/charge_full" 2>/dev/null)
        design=$(cat "$b/energy_full_design" 2>/dev/null || cat "$b/charge_full_design" 2>/dev/null)
        if [[ ! "$full" =~ ^[0-9]+$ || ! "$design" =~ ^[1-9][0-9]*$ ]]; then
            info "${b##*/}: health not reported"
            continue
        fi
        health=$(( full * 100 / design ))
        metric "battery:${b##*/}" "$health"
        msg="${b##*/}: $health% of original capacity, charge $(cat "$b/capacity" 2>/dev/null)%"
        if (( health < BATTERY_WARN )); then warn "$msg" "battery:$b"; else ok "$msg"; fi
    done
}

# One crash logs many lines, and they are easily outnumbered by harmless errors, so
# look for crashes separately, over the whole boot.
check_kernel() {
    local log trace first module
    log=$(journalctl -b -k -q --no-pager -o cat 2>/dev/null)
    if [[ -z "$log" ]]; then
        info "Kernel log not readable, crash check skipped"
        return
    fi
    trace=$(sed -nE '/^(watchdog: )?BUG: |^kernel BUG at |^Oops: |^general protection fault|^Kernel panic/,$p' <<<"$log")
    if [[ -z "$trace" ]]; then
        ok "No kernel crashes this boot"
        return
    fi
    first=${trace%%$'\n'*}
    # The first module named in the call trace is the likely culprit
    module=$(sed -nE '/^Call Trace:/,/<\/TASK>|^---\[ end trace/s/.*\+0x[0-9a-f]+\/0x[0-9a-f]+ \[([A-Za-z0-9_]+).*/\1/p' <<<"$trace" | sed -n 1p)
    # Addresses differ on every boot, so leave them out of the key
    warn "Kernel crash this boot${module:+ (in $module)}: ${first:0:90}" \
        "kernel:$module:$(sed -E 's/\b(0x)?[0-9a-f]{8,}\b//g; s/[0-9]//g' <<<"$first")"
    echo "Details: journalctl -b -k | grep -A40 -E 'BUG|Oops|panic'" | indent
}

check_services() {
    section "Services and logs"
    local failed errors count unit
    if ! failed=$(systemctl --failed --no-legend --plain 2>/dev/null); then
        warn "Could not query systemd"
    elif [[ -n "$failed" ]]; then
        while read -r unit _; do
            warn "Failed service: $unit" "service:$unit"
        done <<<"$failed"
        echo "Details: systemctl status <name>" | indent
    else
        ok "No failed services"
    fi

    check_kernel

    errors=$(journalctl -b -p 3 --since "24 hours ago" -q --no-pager -o cat 2>/dev/null)
    if [[ -n "$errors" ]]; then
        count=$(wc -l <<<"$errors")
        info "$count error line(s) logged this boot in the last 24h; most frequent:"
        sort <<<"$errors" | uniq -c | sort -rn | head -n 3 | cut -c1-110 | indent
        echo "Full list: journalctl -b -p 3" | indent
    else
        ok "No errors logged in the last 24h"
    fi
}

check_security() {
    section "Security"
    if [[ -r /etc/ufw/ufw.conf ]]; then
        if grep -qi '^ENABLED=yes' /etc/ufw/ufw.conf; then
            ok "Firewall (ufw) enabled"
        else
            warn "Firewall (ufw) is off: sudo ufw enable"
        fi
    fi
    if have apt-config; then
        if apt-config dump APT::Periodic::Unattended-Upgrade 2>/dev/null | grep -q '"[1-9]'; then
            ok "Automatic security updates enabled"
        else
            warn "Automatic security updates are off"
        fi
    fi
    if have mokutil; then
        info "$(mokutil --sb-state 2>&1 | head -n 1)"
    fi
}

check_network() {
    section "Network"
    if timeout 5 getent hosts archive.ubuntu.com >/dev/null; then
        ok "DNS lookups work"
    else
        warn "DNS lookup failed; you may be offline"
    fi
}

# Print "time<TAB>value" for a metric: the newest sample at least $2 days old, or
# the oldest one there is.
past_sample() {
    [[ -r "$STATE_DIR/metrics.tsv" ]] || return
    awk -F'\t' -v k="$1" -v cut="$(( NOW - $2 * 86400 ))" '
        $2 == k && $1 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
            if ($1 <= cut || best == "") best = $1 "\t" $3
        }
        END { if (best != "") print best }' "$STATE_DIR/metrics.tsv"
}

period() {
    if (( $1 >= 86400 )); then echo "$(( $1 / 86400 )) day(s)"
    else echo "$(( $1 / 3600 )) hour(s)"; fi
}

check_changes() {
    section "Changes"
    local prev="$STATE_DIR/issues-$MODE" entry name value then_ old diff left days
    local key msg i found=0
    local -A before=() current=()
    NEW_ISSUES=()

    for entry in "${METRICS[@]}"; do
        IFS=$'\t' read -r name value <<<"$entry"
        IFS=$'\t' read -r then_ old < <(past_sample "$name" 7) || continue
        diff=$(( value - old ))
        case "$name" in
            disk:*)
                if (( diff >= 1048576 || diff <= -1048576 )); then
                    info "$(printf '%s: %+d GiB in %s' "${name#*:}" $(( diff / 1048576 )) "$(period $(( NOW - then_ )))")"
                    found=1
                fi
                # Growth over about a month, once there is a week of history
                IFS=$'\t' read -r then_ old < <(past_sample "$name" 30) || continue
                diff=$(( value - old ))
                if (( NOW - then_ >= 7 * 86400 && diff >= 1048576 )); then
                    left=$(df -k --output=avail "${name#*:}" 2>/dev/null | tail -n 1 | tr -dc '0-9')
                    days=$(( ${left:-0} * ((NOW - then_) / 86400) / diff ))
                    if [[ -n "$left" ]] && (( days < FULL_WARN )); then
                        warn "${name#*:}: on course to be full in about $days day(s)" "full:$name"
                    fi
                fi ;;
            battery:*|wear:*)
                if (( diff != 0 )); then
                    msg="${name#*:} capacity"
                    [[ "$name" == wear:* ]] && msg="SSD life used"
                    info "$msg: $old% -> $value% in $(period $(( NOW - then_ )))"
                    found=1
                fi ;;
        esac
    done

    if [[ -r "$prev" ]]; then
        while IFS=$'\t' read -r key msg; do
            [[ -n "$key" ]] && before[$key]=$msg
        done < "$prev"
    fi
    for i in "${!ISSUES[@]}"; do
        key=${ISSUE_KEYS[i]}
        current[$key]=1
        [[ -v before[$key] ]] || NEW_ISSUES+=("${ISSUES[i]}")
    done

    if [[ ! -e "$prev" ]]; then
        info "First run in this mode; later runs will show what changed"
        return
    fi
    for msg in "${NEW_ISSUES[@]}"; do info "New: $msg"; found=1; done
    for key in "${!before[@]}"; do
        [[ -v current[$key] ]] || { info "Gone: ${before[$key]}"; found=1; }
    done
    (( found )) || ok "Nothing changed since $(date -r "$prev" '+%Y-%m-%d %H:%M')"
}

save_history() {
    local entry i
    if ! mkdir -p "$STATE_DIR" 2>/dev/null || [[ ! -w "$STATE_DIR" ]]; then
        info "Could not save history in $STATE_DIR"
        return
    fi
    for entry in "${METRICS[@]}"; do
        printf '%s\t%s\n' "$NOW" "$entry"
    done >> "$STATE_DIR/metrics.tsv"
    for i in "${!ISSUES[@]}"; do
        printf '%s\t%s\n' "${ISSUE_KEYS[i]}" "${ISSUES[i]}"
    done > "$STATE_DIR/issues-$MODE"
}

notify() {
    (( ${#NEW_ISSUES[@]} )) || return 0
    local body
    body=$(printf '%s\n' "${NEW_ISSUES[@]}" | sed 's/&/\&amp;/g; s/</\&lt;/g')
    timeout 15 notify-send -a "System check" -i dialog-warning \
        "System check: ${#NEW_ISSUES[@]} new problem(s)" "$body"
}

NOW=$(date +%s)
printf '%sSystem check: %s%s\n' "$BOLD" "$(date '+%Y-%m-%d %H:%M')" "$RESET"
check_system
(( QUICK )) || check_network
check_apt
if (( ! QUICK )); then
    check_snap
    check_firmware
fi
check_disk
check_drives
check_resources
check_battery
check_services
check_security
check_changes

if [[ $MODE == notify ]] && ! notify; then
    # Leave the history alone, so the next run tries again
    echo "Could not show the desktop notification" >&2
    exit 3
fi
save_history

section "Summary"
if (( ${#ISSUES[@]} == 0 )); then
    ok "Nothing needs attention"
    exit 0
fi
printf '  %s%d item(s) need attention:%s\n' "$YELLOW" "${#ISSUES[@]}" "$RESET"
printf '   - %s\n' "${ISSUES[@]}"
exit 1
