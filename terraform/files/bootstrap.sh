#!/usr/bin/env bash
#
# First boot of the server: install Docker, create the settings of the app, start it.
# cloud-init calls this script. Its output is in /var/log/cloud-init-output.log.
#
# Usage: bootstrap.sh <environment> <log level> <image>

set -euo pipefail

environment=$1
log_level=$2
image=$3

dnf install -y docker openssl procps-ng util-linux
systemctl enable --now docker

# Port 80 is open to the internet, so /metrics needs a token. It is generated here and
# never leaves the server, so it is not in Terraform state or in user data.
umask 077
cat >/etc/hello-devops/app.env <<ENV
APP_ENV=$environment
LOG_LEVEL=$log_level
METRICS_TOKEN=$(openssl rand -hex 32)
ENV

systemctl daemon-reload
systemctl enable --now system-health.timer

/usr/local/bin/deploy.sh "$image"
