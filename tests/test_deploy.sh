#!/usr/bin/env bash
#
# End-to-end test of scripts/deploy.sh with real containers: a good release, a broken
# release that must roll back by itself, and a manual rollback.
#
# Usage: tests/test_deploy.sh <image of the app>

set -euo pipefail

image="${1:?usage: $0 <image>}"
deploy="$(dirname "$0")/../scripts/deploy.sh"
work=$(mktemp -d)

export CONTAINER_NAME=deploy-test HOST_PORT=18099 HEALTH_TIMEOUT=20
export STATE_DIR="$work" APP_ENV_FILE="$work/app.env" DEPLOY_CONFIG=/dev/null
echo "APP_ENV=test" >"$APP_ENV_FILE"

# Removes only what this test created.
# shellcheck disable=SC2329 # called by the EXIT trap
cleanup() {
    docker rm --force "$CONTAINER_NAME" "$CONTAINER_NAME-previous" >/dev/null 2>&1 || true
    docker image rm deploy-test:v1 deploy-test:v2 deploy-test:broken >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

# Make small variants of the real image instead of building it three times.
variant() { printf 'FROM %s\nENV %s\n' "$image" "$2" | docker build --quiet --tag "deploy-test:$1" - >/dev/null; }
variant v1 APP_VERSION=1.0.0
variant v2 APP_VERSION=2.0.0
variant broken LOG_LEVEL=INVALID # the app refuses to start with this value

expect_version() {
    local body
    body=$(curl --silent --fail "http://127.0.0.1:$HOST_PORT/")
    [[ $body == *"\"version\":\"$1\""* ]] || { echo "FAIL: expected version $1, got $body"; exit 1; }
    echo "PASS: version $1 is serving"
}

echo "== first deployment"
"$deploy" deploy-test:v1
expect_version 1.0.0

echo "== second deployment"
"$deploy" deploy-test:v2
expect_version 2.0.0

echo "== broken release"
if "$deploy" deploy-test:broken; then echo "FAIL: a broken release was accepted"; exit 1; fi
expect_version 2.0.0

echo "== image that does not exist"
if "$deploy" deploy-test:missing; then echo "FAIL: a missing image was accepted"; exit 1; fi
expect_version 2.0.0

echo "== manual rollback"
"$deploy" previous
expect_version 1.0.0
