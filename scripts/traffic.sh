#!/usr/bin/env bash
#
# Sends requests to the local app, so that the dashboards have something to show.
#
# Usage: scripts/traffic.sh [seconds] [percentage of errors]
#   scripts/traffic.sh 300        five minutes of normal traffic
#   scripts/traffic.sh 300 20     the same, with 20% errors (fires HighErrorRate)

set -euo pipefail

seconds="${1:-60}"
error_percent="${2:-0}"
url="http://localhost:${APP_HOST_PORT:-8080}"

curl --silent --fail --output /dev/null "$url/health" || { echo "The app does not answer on $url" >&2; exit 1; }
echo "Sending traffic to $url for $seconds seconds, $error_percent% errors"

end=$((SECONDS + seconds))
while ((SECONDS < end)); do
    if ((RANDOM % 100 < error_percent)); then
        path=/simulate/error
    elif ((RANDOM % 50 == 0)); then
        path="/simulate/slow?seconds=0.3"
    elif ((RANDOM % 25 == 0)); then
        path=/not-found
    else
        path=/
    fi
    curl --silent --max-time 5 --output /dev/null "$url$path" || true
    sleep 0.05
done
