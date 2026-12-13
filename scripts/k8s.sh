#!/usr/bin/env bash
#
# Runs the app in a local Kubernetes cluster (kind).
#
#   scripts/k8s.sh up          create the cluster and deploy version 1.0.0
#   scripts/k8s.sh rollout     update to 2.0.0 under load, then undo it
#   scripts/k8s.sh broken      deploy an image that cannot start, then undo it
#   scripts/k8s.sh monitoring  install kube-prometheus-stack and the Helm chart
#   scripts/k8s.sh down        delete the cluster
#
# Needs docker, kind, kubectl, helm, curl and openssl.
# The cluster's access file is .kubeconfig in this repository. Your own ~/.kube/config
# is not changed. To use kubectl yourself: export KUBECONFIG="$PWD/.kubeconfig"

set -euo pipefail
cd "$(dirname "$0")/.."

readonly CLUSTER=devops-task NAMESPACE=hello-devops IMAGE=ghcr.io/faiaz111/devops-task
readonly URL=http://hello.localhost:8088/ HOST=hello.localhost
readonly METRICS_SERVER_VERSION=v0.9.1 TRAEFIK_CHART=42.4.1 PROMETHEUS_CHART=96.2.1
export KUBECONFIG="$PWD/.kubeconfig"

step() { printf '\n==> %s\n' "$*"; }
kubectl_app() { kubectl --namespace "$NAMESPACE" "$@"; }

# --resolve makes this work on systems where *.localhost has no DNS entry.
request() { curl --silent --max-time 5 --resolve "$HOST:8088:127.0.0.1" "$@" "$URL"; }

create_namespace() { kubectl create namespace "$1" --dry-run=client --output yaml | kubectl apply --filename -; }

create_secret() { # namespace name key
    # Generated here and stored only in the cluster, so it never reaches Git.
    kubectl --namespace "$1" get secret "$2" >/dev/null 2>&1 ||
        kubectl --namespace "$1" create secret generic "$2" --from-literal="$3=$(openssl rand -hex 24)" "${@:4}"
}

up() {
    step "Building two versions of the image"
    docker build --quiet --tag "$IMAGE:1.0.0" --build-arg APP_VERSION=1.0.0 .
    docker build --quiet --tag "$IMAGE:2.0.0" --build-arg APP_VERSION=2.0.0 .

    step "Creating the cluster"
    grep --quiet --line-regexp "$CLUSTER" <<<"$(kind get clusters 2>/dev/null)" ||
        kind create cluster --config k8s/kind/cluster.yaml --wait 120s
    # A broken kube-proxy does not stop the cluster from starting, but later nothing
    # inside it can reach a Service. Find that out now, with a useful message.
    kubectl --namespace kube-system rollout status daemonset/kube-proxy --timeout 60s || {
        echo "kube-proxy does not start. If its log says 'too many open files', run:" >&2
        echo "  sudo sysctl fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=524288" >&2
        return 1
    }
    kind load docker-image --name "$CLUSTER" "$IMAGE:1.0.0" "$IMAGE:2.0.0"

    step "Installing metrics-server, which the autoscaler needs"
    kubectl apply --filename "https://github.com/kubernetes-sigs/metrics-server/releases/download/$METRICS_SERVER_VERSION/components.yaml"
    # The kubelets of kind use certificates that metrics-server cannot verify.
    kubectl --namespace kube-system patch deployment metrics-server --type json --patch \
        '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'

    step "Installing the Traefik Ingress controller"
    helm upgrade --install traefik traefik --repo https://traefik.github.io/charts --version "$TRAEFIK_CHART" \
        --namespace traefik --create-namespace --wait --timeout 5m \
        --set service.spec.type=NodePort --set ports.web.nodePort=30080

    step "Deploying the app"
    kubectl apply --filename k8s/namespace.yaml
    create_secret "$NAMESPACE" hello-devops METRICS_TOKEN
    kubectl kustomize k8s | sed "s|$IMAGE:.*|$IMAGE:1.0.0|" | kubectl apply --filename -
    kubectl_app rollout status deployment/hello-devops --timeout 120s
    kubectl_app get pods,service,ingress,hpa --output wide
    wait_for_version 1.0.0
}

wait_for_version() {
    local attempt
    for attempt in {1..30}; do
        if [[ $(request) == *"\"version\":\"$1\""* ]]; then
            echo "$URL answers with version $1"
            return 0
        fi
        sleep 1
    done
    echo "No answer with version $1 after $attempt attempts" >&2
    return 1
}

# Send requests during "$@", and report every answer that was not a 200.
under_load() {
    local results load_pid
    results=$(mktemp)
    (
        trap 'exit 0' TERM
        while true; do
            request --output /dev/null --write-out '%{http_code}\n' >>"$results" || true
            sleep 0.02
        done
    ) &
    load_pid=$!
    "$@"
    sleep 3
    kill "$load_pid"
    wait "$load_pid" || true
    echo "Requests during the change, by status code:"
    sort "$results" | uniq --count
    if grep --quiet --invert-match '^200$' "$results"; then
        echo "FAIL: some requests failed"
        rm -f "$results"
        return 1
    fi
    echo "PASS: no failed requests"
    rm -f "$results"
}

update_to() {
    kubectl_app set image deployment/hello-devops "app=$IMAGE:$1"
    kubectl_app annotate deployment/hello-devops --overwrite "kubernetes.io/change-cause=version $1"
    kubectl_app rollout status deployment/hello-devops --timeout 180s
}

undo() {
    kubectl_app rollout undo deployment/hello-devops
    kubectl_app rollout status deployment/hello-devops --timeout 180s
}

rollout() {
    step "Rolling update from 1.0.0 to 2.0.0, under load"
    under_load update_to 2.0.0
    wait_for_version 2.0.0
    kubectl_app rollout history deployment/hello-devops

    step "Rollback with kubectl rollout undo, under load"
    under_load undo
    wait_for_version 1.0.0
}

broken() {
    step "Deploying an image tag that does not exist"
    kubectl_app set image deployment/hello-devops "app=$IMAGE:does-not-exist"
    kubectl_app rollout status deployment/hello-devops --timeout 25s || echo "The rollout is stuck, as expected"
    kubectl_app get pods
    step "The old pods still answer"
    request
    echo
    step "Rollback"
    undo
    kubectl_app get pods
}

monitoring() {
    step "Installing kube-prometheus-stack"
    create_namespace monitoring
    create_secret monitoring grafana-admin password --from-literal=user=admin
    helm upgrade --install monitoring kube-prometheus-stack \
        --repo https://prometheus-community.github.io/helm-charts --version "$PROMETHEUS_CHART" \
        --namespace monitoring --values k8s/monitoring/kube-prometheus-stack.yaml --wait --timeout 10m

    step "Installing the Helm chart of the app with monitoring turned on"
    create_namespace hello-helm
    create_secret hello-helm hello-devops METRICS_TOKEN
    helm upgrade --install hello helm/hello-devops --namespace hello-helm --wait --timeout 3m \
        --set image.tag=1.0.0 --set monitoring.enabled=true --set ingress.host=hello-helm.localhost
    cat <<'HELP'

Open Grafana on http://localhost:3001 (user: admin):
  export KUBECONFIG="$PWD/.kubeconfig"
  kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.password}' | base64 -d; echo
  kubectl -n monitoring port-forward service/monitoring-grafana 3001:80
HELP
}

down() {
    kind delete cluster --name "$CLUSTER"
    rm -f "$KUBECONFIG"
}

case "${1:-}" in
    up | rollout | broken | monitoring | down) "$1" ;;
    *)
        sed -n '3,14s/^# \{0,1\}//p' "$0"
        exit 1
        ;;
esac
