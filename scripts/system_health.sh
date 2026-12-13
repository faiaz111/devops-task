#!/usr/bin/env bash
#
# Check CPU, memory, disk and load on a Linux server, and append the result to a log.
# Run with --help for usage.

set -euo pipefail
set -E # run the ERR trap below for failures inside functions too
export LC_ALL=C # keep number formats and command output the same on every server

readonly EXIT_OK=0 EXIT_WARNING=1 EXIT_CRITICAL=2 EXIT_ERROR=3

# ---- Defaults ----
cpu_limit=90
mem_limit=85
disk_limit=80
log_file="health_log.txt"
max_size_kb=1024
keep_files=5
json=false
quiet=false
webhook_url="${HEALTH_WEBHOOK_URL:-}"

status=$EXIT_OK
alerts=()
temp_files=()

usage() {
    cat <<HELP
Usage: ${0##*/} [options]

Checks CPU, memory, disk and load, prints a report and appends it to a log file.

Options:
  --cpu PERCENT        CPU usage threshold (default: $cpu_limit)
  --mem PERCENT        Memory usage threshold (default: $mem_limit)
  --disk PERCENT       Disk usage threshold, for every filesystem (default: $disk_limit)
  --json               Print and log one line of JSON instead of text
  --log-file PATH      Log file (default: ./$log_file)
  --max-size-kb N      Rotate the log when it is larger than this (default: $max_size_kb)
  --keep N             Number of rotated logs to keep (default: $keep_files)
  --quiet              Write to the log only, print nothing but errors
  -h, --help           Show this help

A value at or above its threshold is a warning. It is critical once it is at least
halfway between the threshold and 100. With --disk 80, critical starts at 90.

Exit codes:
  0  healthy
  1  at least one warning
  2  at least one critical value
  3  the check itself failed (wrong option, log file not writable, ...)

Environment:
  HEALTH_WEBHOOK_URL   Slack or Discord webhook that receives warnings (optional)

Example:
  ${0##*/} --disk 80 --cpu 90 --mem 85 --json
HELP
}

die() {
    printf '[ERROR] %s\n' "$*" >&2
    exit "$EXIT_ERROR"
}

# shellcheck disable=SC2329 # called by the EXIT trap
cleanup() {
    if ((${#temp_files[@]})); then
        rm -f -- "${temp_files[@]}"
    fi
}
trap cleanup EXIT
# Without this, an unexpected failure would exit with 1 and look like a warning.
trap 'die "unexpected failure on line $LINENO"' ERR

require_number() { # option value min max
    [[ $2 =~ ^[0-9]{1,9}$ ]] || die "$1 needs a whole number, got '$2'"
    local number=$((10#$2)) # 10# stops bash from reading 08 as an octal number
    ((number >= $3 && number <= $4)) || die "$1 must be between $3 and $4, got '$2'"
}

parse_args() {
    while (($#)); do
        case $1 in
            --cpu | --mem | --disk | --log-file | --max-size-kb | --keep)
                (($# >= 2)) || die "$1 needs a value"
                ;;&
            --cpu) require_number "$1" "$2" 0 100; cpu_limit=$((10#$2)); shift 2 ;;
            --mem) require_number "$1" "$2" 0 100; mem_limit=$((10#$2)); shift 2 ;;
            --disk) require_number "$1" "$2" 0 100; disk_limit=$((10#$2)); shift 2 ;;
            --max-size-kb) require_number "$1" "$2" 1 999999999; max_size_kb=$((10#$2)); shift 2 ;;
            --keep) require_number "$1" "$2" 1 100; keep_files=$((10#$2)); shift 2 ;;
            --log-file) [[ -n $2 ]] || die "--log-file needs a path"; log_file=$2; shift 2 ;;
            --json) json=true; shift ;;
            --quiet) quiet=true; shift ;;
            -h | --help) usage; exit "$EXIT_OK" ;;
            *) die "unknown option '$1' (see --help)" ;;
        esac
    done
}

# ---- Collect ----

# Print "<busy> <total>" CPU ticks since boot. Fields 5 and 6 are idle and iowait.
# Guest time (fields 10 and 11) is already part of user time, so it is not added again.
read_cpu_ticks() {
    awk '/^cpu / { total = 0; for (i = 2; i <= 9; i++) total += $i; print total - $5 - $6, total }' /proc/stat
}

# The counters in /proc/stat only grow, so usage is the change between two readings.
cpu_usage() {
    local busy1 total1 busy2 total2
    read -r busy1 total1 < <(read_cpu_ticks)
    sleep 1
    read -r busy2 total2 < <(read_cpu_ticks)
    local total=$((total2 - total1))
    if ((total <= 0)); then echo 0; else echo $((100 * (busy2 - busy1) / total)); fi
}

# MemAvailable is the kernel's estimate of what programs can still use. MemFree would
# count the disk cache as used and raise false alarms.
memory_usage() {
    awk '/^MemTotal:/ { total = $2 } /^MemAvailable:/ { available = $2 }
         END { if (!total) exit 1; printf "%d\n", 100 * (total - available) / total }' /proc/meminfo
}

# Print "<percent> <mount point>" for every real filesystem. Memory-backed ones are
# skipped, and so are read-only images such as snaps, which are always 100% full.
disk_usage() {
    local output
    # df also returns an error when a single mount cannot be read. Use what it did return.
    output=$(df -P -x tmpfs -x devtmpfs -x squashfs -x erofs -x overlay -x efivarfs -x iso9660 2>/dev/null) || true
    [[ -n $output ]] || return 1
    # A mount point may contain spaces, so print everything from field 6 on.
    awk 'NR > 1 && $5 ~ /%$/ { use = $5; sub(/%/, "", use); $1 = $2 = $3 = $4 = $5 = ""; sub(/^ +/, ""); print use, $0 }' <<<"$output"
}

# Print "<pid> <user> <mem%> <command>" for the five largest processes. awk reads all
# of its input, while "head" would stop early and make ps fail under pipefail.
top_processes() {
    ps -eo pid=,user=,pmem=,comm= --sort=-pmem | awk 'NR <= 5'
}

# ---- Evaluate ----

# Compare a value with its limit, and remember the worst result seen so far.
evaluate() { # name value limit
    local critical=$(($3 + (100 - $3) / 2))
    if (($2 >= critical)); then
        alerts+=("[WARNING] $1 usage is critical: $2% (critical from $critical%)")
        status=$EXIT_CRITICAL
    elif (($2 >= $3)); then
        alerts+=("[WARNING] $1 usage is high: $2% (threshold $3%)")
        ((status >= EXIT_WARNING)) || status=$EXIT_WARNING
    fi
}

# ---- Report ----

status_name() {
    case $status in
        "$EXIT_OK") echo healthy ;;
        "$EXIT_WARNING") echo warning ;;
        *) echo critical ;;
    esac
}

json_string() {
    local text=$1
    text=${text//\\/\\\\}
    text=${text//\"/\\\"}
    text=${text//[[:cntrl:]]/ }
    printf '"%s"' "$text"
}

# Join the arguments with commas.
join() {
    local IFS=,
    echo "$*"
}

report_json() {
    local line percent mount pid user share command
    local disk_items=() process_items=() alert_items=()
    for line in "${disks[@]}"; do
        read -r percent mount <<<"$line"
        disk_items+=("{\"mount\":$(json_string "$mount"),\"used_percent\":$percent}")
    done
    for line in "${processes[@]}"; do
        read -r pid user share command <<<"$line"
        process_items+=("{\"pid\":$pid,\"user\":$(json_string "$user"),\"mem_percent\":$share,\"command\":$(json_string "$command")}")
    done
    for line in ${alerts[@]+"${alerts[@]}"}; do
        alert_items+=("$(json_string "$line")")
    done
    printf '{"timestamp":"%s","host":%s,"status":"%s","cpu_percent":%d,"mem_percent":%d,"load":[%s],"disks":[%s],"top_processes":[%s],"alerts":[%s]}\n' \
        "$timestamp" "$(json_string "$host")" "$(status_name)" "$cpu" "$mem" "${load// /,}" \
        "$(join ${disk_items[@]+"${disk_items[@]}"})" \
        "$(join ${process_items[@]+"${process_items[@]}"})" \
        "$(join ${alert_items[@]+"${alert_items[@]}"})"
}

report_text() {
    local line percent mount
    printf '===== %s  %s  status=%s =====\n' "$timestamp" "$host" "$(status_name)"
    printf 'CPU:    %s%%\nMemory: %s%%\nLoad:   %s (1, 5 and 15 minutes, %s CPUs)\n' "$cpu" "$mem" "$load" "$(nproc)"
    echo 'Disk:'
    for line in "${disks[@]}"; do
        read -r percent mount <<<"$line"
        printf '  %3s%%  %s\n' "$percent" "$mount"
    done
    echo 'Top 5 processes by memory (pid, user, mem%, command):'
    printf '  %s\n' "${processes[@]}"
    if ((${#alerts[@]})); then
        printf '%s\n' "${alerts[@]}"
    fi
}

# ---- Log file ----

# health_log.txt -> .1 -> .2 ... and the oldest file is overwritten.
rotate_log() {
    [[ -f $log_file ]] || return 0
    local size
    size=$(stat -c %s -- "$log_file")
    ((size >= max_size_kb * 1024)) || return 0
    local i
    for ((i = keep_files - 1; i >= 1; i--)); do
        if [[ -f $log_file.$i ]]; then
            mv -f -- "$log_file.$i" "$log_file.$((i + 1))"
        fi
    done
    mv -f -- "$log_file" "$log_file.1"
}

write_log() { # report
    # The lock stops two runs from rotating the file at the same time.
    exec 9>>"$log_file.lock" || die "cannot write to $log_file.lock"
    flock -w 10 9 || die "another run holds the lock on $log_file"
    rotate_log
    printf '%s\n' "$1" >>"$log_file" || die "cannot write to $log_file"
    exec 9>&-
}

# ---- Webhook ----

# A failed notification is reported, but it does not change the result of the check.
send_webhook() {
    if [[ -z $webhook_url ]] || ((status == EXIT_OK)); then return 0; fi
    local text key=text config
    text=$(printf '%s: ' "$host"; printf '%s  ' "${alerts[@]}")
    if [[ $webhook_url == *discord* ]]; then key=content; fi # Discord uses another field name
    # The URL is a secret. A config file keeps it out of the process list.
    config=$(mktemp)
    temp_files+=("$config")
    printf 'url = "%s"\n' "$webhook_url" >"$config"
    curl --silent --show-error --fail --max-time 10 --output /dev/null --config "$config" \
        --header 'Content-Type: application/json' --data "{\"$key\":$(json_string "$text")}" ||
        printf '[ERROR] could not send the webhook message\n' >&2
}

main() {
    parse_args "$@"

    timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    host=$(uname -n)
    cpu=$(cpu_usage)
    mem=$(memory_usage)
    load=$(cut -d ' ' -f 1-3 /proc/loadavg)
    mapfile -t disks < <(disk_usage)
    mapfile -t processes < <(top_processes)
    # A failure inside < <(...) is not seen by "set -e", so check the results.
    ((${#disks[@]})) || die "df returned no filesystems"
    ((${#processes[@]})) || die "ps returned no processes"

    evaluate CPU "$cpu" "$cpu_limit"
    evaluate Memory "$mem" "$mem_limit"
    local line percent mount
    for line in "${disks[@]}"; do
        read -r percent mount <<<"$line"
        evaluate "Disk $mount" "$percent" "$disk_limit"
    done

    local report
    if $json; then report=$(report_json); else report=$(report_text); fi

    $quiet || printf '%s\n' "$report"
    write_log "$report"
    send_webhook
    exit "$status"
}

main "$@"
