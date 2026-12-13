#!/usr/bin/env bash
#
# Replace the running app container with a new image. If the new one does not become
# healthy, put the previous container back and exit with 1.
#
# Usage: deploy.sh <image>     deploy this image
#        deploy.sh previous    go back to the image that ran before the current one
#
# Runs on the EC2 instance, started by SSM. Also runs on any machine with Docker.

set -euo pipefail

# The instance writes its settings here at first boot. See terraform/files/bootstrap.sh.
config_file="${DEPLOY_CONFIG:-/etc/hello-devops/deploy.env}"
if [[ -f $config_file ]]; then
    # shellcheck source=/dev/null
    source "$config_file"
fi

name="${CONTAINER_NAME:-hello-devops}"
host_port="${HOST_PORT:-80}"
app_env_file="${APP_ENV_FILE:-/etc/hello-devops/app.env}"
state_dir="${STATE_DIR:-/var/lib/hello-devops}"
health_timeout="${HEALTH_TIMEOUT:-60}"
log_group="${LOG_GROUP:-}"
aws_region="${AWS_REGION:-}"

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

# Print the image that a container runs, or nothing when it does not exist.
image_of() { docker container inspect --format '{{.Config.Image}}' "$1" 2>/dev/null || true; }

start_container() { # image
    local options=(
        --name "$name"
        --detach
        --restart unless-stopped
        --publish "$host_port:8080"
        --read-only --cap-drop ALL --security-opt no-new-privileges
        --memory 256m --cpus 0.75
        --stop-timeout 25
    )
    if [[ -f $app_env_file ]]; then options+=(--env-file "$app_env_file"); fi
    if [[ -n $log_group ]]; then
        options+=(
            --log-driver awslogs
            --log-opt "awslogs-region=$aws_region"
            --log-opt "awslogs-group=$log_group"
            --log-opt "tag={{.Name}}/{{.ID}}"
        )
    fi
    docker run "${options[@]}" "$1" >/dev/null
}

# Poll /health through the published port, which is the path real users take.
wait_until_healthy() {
    local deadline=$((SECONDS + health_timeout))
    while ((SECONDS < deadline)); do
        if curl --silent --fail --max-time 2 --output /dev/null "http://127.0.0.1:$host_port/health"; then
            return 0
        fi
        # A container that keeps crashing will not recover, so do not wait for the timeout.
        if (($(docker container inspect --format '{{.RestartCount}}' "$name") >= 2)); then
            log "the container keeps crashing"
            return 1
        fi
        sleep 1
    done
    log "no healthy answer within ${health_timeout}s"
    return 1
}

restore_previous() {
    log "last log lines of the failed container:"
    docker logs --tail 20 "$name" 2>&1 || true
    docker rm --force "$name" >/dev/null 2>&1 || true
    if [[ -z $(image_of "$name-previous") ]]; then
        die "deployment failed, and there is no previous container to go back to"
    fi
    docker rename "$name-previous" "$name"
    docker start "$name" >/dev/null
    wait_until_healthy || die "deployment failed, and the previous version is not healthy either"
    die "deployment failed. Rolled back to $(image_of "$name")"
}

# Remember the replaced image for "deploy.sh previous", and delete the one that was
# remembered before it. Only that one image is removed: a general "docker image prune"
# could delete images that belong to something else on this machine.
record_previous() { # replaced-image new-image
    local file="$state_dir/previous_image" older=""
    if [[ -s $file ]]; then older=$(<"$file"); fi
    printf '%s\n' "$1" >"$file"
    if [[ -n $older && $older != "$1" && $older != "$2" ]]; then
        docker image rm "$older" >/dev/null 2>&1 || true
    fi
}

main() {
    (($# == 1)) || die "usage: ${0##*/} <image> | previous"
    local image=$1
    mkdir -p "$state_dir"

    # Two deployments at the same time would remove each other's containers.
    exec 9>"$state_dir/deploy.lock"
    flock --nonblock 9 || die "another deployment is running"

    if [[ $image == previous ]]; then
        [[ -s $state_dir/previous_image ]] || die "no previous image is recorded"
        image=$(<"$state_dir/previous_image")
    fi

    # An earlier run was interrupted between the two containers: put the old one back.
    if [[ -z $(image_of "$name") && -n $(image_of "$name-previous") ]]; then
        docker rename "$name-previous" "$name"
    fi

    # Pull first. If the registry is down, the running version is not touched.
    log "pulling $image"
    docker pull --quiet "$image" >/dev/null || docker image inspect "$image" >/dev/null 2>&1 ||
        die "cannot pull $image. Nothing was changed"

    local current
    current=$(image_of "$name")
    if [[ -n $current ]]; then
        log "stopping $current"
        docker rm --force "$name-previous" >/dev/null 2>&1 || true
        docker stop "$name" >/dev/null
        docker rename "$name" "$name-previous"
    fi

    log "starting $image"
    start_container "$image" || restore_previous
    wait_until_healthy || restore_previous

    docker rm "$name-previous" >/dev/null 2>&1 || true
    if [[ -n $current && $current != "$image" ]]; then record_previous "$current" "$image"; fi
    log "deployed $image"
}

main "$@"
