#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  SUB=<subscription-id> AKS_RG=<aks-resource-group> AKS=<aks-name> \
    scripts/azure-lb-snat-metrics.sh

Optional:
  MINUTES=30                 Lookback window.
  PROTOCOL=TCP               ProtocolType metric filter.
  LB_NAME=kubernetes         AKS-managed Load Balancer name.

Requires:
  az, jq, python3
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

for bin in az jq python3; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "missing required command: $bin" >&2
    exit 1
  fi
done

: "${SUB:?set SUB=<subscription-id>}"
: "${AKS_RG:?set AKS_RG=<aks-resource-group>}"
: "${AKS:?set AKS=<aks-name>}"

MINUTES="${MINUTES:-30}"
PROTOCOL="${PROTOCOL:-TCP}"
LB_NAME="${LB_NAME:-kubernetes}"

START="$(
  MINUTES="$MINUTES" python3 - <<'PY'
from datetime import datetime, timezone, timedelta
import os

minutes = int(os.environ["MINUTES"])
print((datetime.now(timezone.utc) - timedelta(minutes=minutes)).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)"

echo "# AKS outbound profile"
az aks show --subscription "$SUB" -g "$AKS_RG" -n "$AKS" \
  --query '{
    outboundType: networkProfile.outboundType,
    allocatedOutboundPorts: networkProfile.loadBalancerProfile.allocatedOutboundPorts,
    idleTimeoutMin: networkProfile.loadBalancerProfile.idleTimeoutInMinutes,
    managedOutboundIPs: networkProfile.loadBalancerProfile.managedOutboundIPs.count,
    effectiveOutboundIPs: networkProfile.loadBalancerProfile.effectiveOutboundIPs[].id,
    nodeResourceGroup: nodeResourceGroup
  }' \
  -o json

NRG="$(az aks show --subscription "$SUB" -g "$AKS_RG" -n "$AKS" --query nodeResourceGroup -o tsv)"
LBID="$(az network lb show --subscription "$SUB" -g "$NRG" -n "$LB_NAME" --query id -o tsv)"

echo
echo "# Load Balancer"
echo "$LBID"

metric_table() {
  local metric="$1"
  local aggregation="$2"
  local value_expr="$3"
  local filter="${4:-}"

  local args=(
    az monitor metrics list
    --subscription "$SUB"
    --resource "$LBID"
    --metric "$metric"
    --aggregation "$aggregation"
    --interval PT1M
    --start-time "$START"
    -o json
  )

  if [[ -n "$filter" ]]; then
    args+=(--filter "$filter")
  fi

  "${args[@]}" | jq -r --arg value_expr "$value_expr" '
    def dims:
      (.metadatavalues // [])
      | map({(.name.value): .value})
      | add // {};

    .value[0].timeseries[]
    | {
        dims: dims,
        value:
          (if $value_expr == "maximum" then
            ([.data[].maximum] | map(select(. != null)) | last)
          elif $value_expr == "average" then
            ([.data[].average] | map(select(. != null)) | last)
          else
            ([.data[].total] | map(select(. != null)) | add // 0)
          end)
      }
    | select(.value != null)
    | [
        (.dims.BackendIPAddress // .dims.BackendIP // "-"),
        (.dims.ProtocolType // "-"),
        (.dims.ConnectionState // "-"),
        .value
      ]
    | @tsv'
}

echo
echo "# Used SNAT ports by backend IP"
echo -e "backend_ip\tprotocol\tstate\tused"
metric_table "UsedSnatPorts" "Maximum" "maximum" \
  "BackendIPAddress eq '*' and ProtocolType eq '$PROTOCOL'"

echo
echo "# Allocated SNAT ports by backend IP"
echo -e "backend_ip\tprotocol\tstate\tallocated"
metric_table "AllocatedSnatPorts" "Average" "average" \
  "BackendIPAddress eq '*' and ProtocolType eq '$PROTOCOL'"

echo
echo "# Failed or pending SNAT connections by backend IP"
echo -e "backend_ip\tprotocol\tstate\ttotal"
metric_table "SnatConnectionCount" "Total" "total" \
  "BackendIPAddress eq '*' and ConnectionState eq '*'" |
  awk '$3 != "Successful" && $4 > 0'
