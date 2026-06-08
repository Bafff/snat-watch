#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  scripts/map-pod-ip.sh <pod-ip>
  KUBE_CONTEXT=<context> scripts/map-pod-ip.sh <pod-ip>

Requires:
  kubectl, jq
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if [[ $# -ne 1 ]]; then
  usage >&2
  exit 1
fi

for bin in kubectl jq; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "missing required command: $bin" >&2
    exit 1
  fi
done

IP="$1"
KUBE_CONTEXT="${KUBE_CONTEXT:-}"

kubectl_args=()
if [[ -n "$KUBE_CONTEXT" ]]; then
  kubectl_args+=(--context "$KUBE_CONTEXT")
fi

kubectl "${kubectl_args[@]}" get pods -A -o json |
  jq -r --arg ip "$IP" '
    .items[]
    | select(
        .status.podIP == $ip
        or ((.status.podIPs // []) | any(.ip == $ip))
      )
    | [
        .metadata.namespace,
        .metadata.name,
        .status.podIP,
        .spec.nodeName,
        (.metadata.labels["app.kubernetes.io/name"] // .metadata.labels.app // "-")
      ]
    | @tsv'
