#!/usr/bin/env bash
#
# Checks the running monitoring stack from end to end, only through Grafana: that is the
# only service with a port on the host. Used by the pipeline, and useful after a change.
#
# Usage: scripts/check-stack.sh        (reads .env; needs curl and jq)

set -euo pipefail
cd "$(dirname "$0")/.."

# shellcheck source=/dev/null
source .env
app="http://localhost:${APP_HOST_PORT:-8080}"
grafana="http://localhost:${GRAFANA_HOST_PORT:-3000}"
failures=0

api() { # path [curl options]
    local path=$1
    shift
    # The password goes through a pipe, so it is not visible in the process list.
    curl --silent --fail --max-time 10 --config <(printf 'user = "%s:%s"\n' "$GRAFANA_ADMIN_USER" "$GRAFANA_ADMIN_PASSWORD") \
        "$@" "$grafana$path"
}
prometheus() { api "/api/datasources/proxy/uid/prometheus/api/v1/query" --get --data-urlencode "query=$1"; }
loki() { api "/api/datasources/proxy/uid/loki/loki/api/v1/query_range" --get --data-urlencode "query=$1" --data limit=5; }

# Repeat a check until it succeeds, because new data needs a few seconds to arrive.
check() { # description command...
    local description=$1 attempt
    shift
    for attempt in {1..30}; do
        if "$@" >/dev/null 2>&1; then
            echo "PASS  $description"
            return 0
        fi
        sleep 3
    done
    echo "FAIL  $description (after $attempt attempts)"
    failures=$((failures + 1))
}

has_results() { jq --exit-status '.data.result | length > 0'; }
target_is_up() { prometheus "up{job=\"$1\"} == 1" | has_results; }
query_has_data() { prometheus "$1" | has_results; }
logs_exist() { loki "$1" | has_results; }
dashboard_exists() { api "/api/dashboards/uid/$1"; }
trace_exists() {
    local trace
    trace=$(loki '{service="app"} | trace_id != ""' | jq --raw-output '[.data.result[].stream.trace_id][0]')
    api "/api/datasources/proxy/uid/tempo/api/traces/$trace"
}

APP_HOST_PORT="${APP_HOST_PORT:-8080}" scripts/traffic.sh 20 20

echo "== Prometheus targets"
for job in app node cadvisor prometheus alertmanager loki tempo alloy; do
    check "$job is scraped" target_is_up "$job"
done

echo "== Logs and traces"
check "error logs can be selected by label" logs_exist '{service="app", level="error"}'
check "requests can be filtered by path" logs_exist '{service="app"} | path="/simulate/error" | status="500"'
check "logs of other containers arrive" logs_exist '{service="grafana"}'
check "the trace of a log line is in Tempo" trace_exists

echo "== Dashboards: every Prometheus query returns data"
for file in monitoring/grafana/dashboards/*.json; do
    check "$(basename "$file") is provisioned" dashboard_exists "$(jq --raw-output .uid "$file")"
    while IFS=$'\t' read -r title query; do
        check "$(basename "$file" .json): $title" query_has_data "$query"
    done < <(jq --raw-output '.panels[] | select(.datasource.type == "prometheus") | .title as $t | .targets[] | [$t, .expr] | @tsv' "$file" | sed 's/\\\\/\\/g')
done

echo "== Network: only the app and Grafana are reachable from the host"
published=$(docker compose ps --format '{{.Service}} {{.Ports}}' | awk '/->/ { print $1 }' | sort | xargs)
if [[ $published == "app grafana" ]]; then
    echo "PASS  published ports: $published"
else
    echo "FAIL  published ports: $published"
    failures=$((failures + 1))
fi

# The app must still answer after all of this.
curl --silent --fail --output /dev/null "$app/health"
((failures == 0)) || { echo "$failures checks failed"; exit 1; }
echo "All checks passed"
