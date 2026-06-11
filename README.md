# snat-watch

`snat-watch` is a small AKS troubleshooting helper for Azure Load Balancer SNAT
investigations. It combines Azure metrics for the exhaustion verdict with a
privileged DaemonSet for live per-node conntrack attribution.

The repository is designed to stay generic. Do not commit cluster names,
subscription IDs, tenant IDs, private service names, secrets, or incident
specific data.

## What Proves SNAT Exhaustion

Azure Load Balancer metrics are the source of truth:

- `UsedSnatPorts` split by backend node IP shows per-node pressure.
- `AllocatedSnatPorts` split by backend node IP shows the node allocation.
- `SnatConnectionCount` with failed states shows outbound allocation failures.

The DaemonSet does not prove exhaustion by itself. It reads node conntrack and
helps identify pods currently creating outbound TCP churn on a node. Azure can
still hold SNAT mappings after node conntrack entries disappear, so conntrack
can undercount Azure `UsedSnatPorts`.

## Quick Azure Check

The helper script wraps the Azure metric checks from Microsoft guidance:

```bash
SUB=<subscription-id> AKS_RG=<aks-resource-group> AKS=<aks-name> \
  scripts/azure-lb-snat-metrics.sh
```

It prints:

- AKS outbound profile
- managed Load Balancer ID
- `UsedSnatPorts` by backend IP
- `AllocatedSnatPorts` by backend IP
- failed or pending `SnatConnectionCount` by backend IP

You can also run the commands manually. Set local shell variables first:

```bash
SUB=<subscription-id>
AKS_RG=<aks-resource-group>
AKS=<aks-name>
```

Inspect AKS outbound configuration:

```bash
az aks show --subscription "$SUB" -g "$AKS_RG" -n "$AKS" \
  --query '{
    outboundType: networkProfile.outboundType,
    allocatedOutboundPorts: networkProfile.loadBalancerProfile.allocatedOutboundPorts,
    idleTimeoutMin: networkProfile.loadBalancerProfile.idleTimeoutInMinutes,
    managedOutboundIPs: networkProfile.loadBalancerProfile.managedOutboundIPs.count,
    effectiveOutboundIPs: networkProfile.loadBalancerProfile.effectiveOutboundIPs[].id,
    nodeResourceGroup: nodeResourceGroup
  }'
```

Find the managed Load Balancer:

```bash
NRG=$(az aks show --subscription "$SUB" -g "$AKS_RG" -n "$AKS" \
  --query nodeResourceGroup -o tsv)

LBID=$(az network lb show --subscription "$SUB" -g "$NRG" -n kubernetes \
  --query id -o tsv)
```

Use a portable UTC start time:

```bash
START=$(python3 - <<'PY'
from datetime import datetime, timezone, timedelta
print((datetime.now(timezone.utc) - timedelta(minutes=30)).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)
```

Per-node TCP usage:

```bash
az monitor metrics list --subscription "$SUB" --resource "$LBID" \
  --metric UsedSnatPorts \
  --filter "BackendIPAddress eq '*' and ProtocolType eq 'TCP'" \
  --aggregation Maximum --interval PT1M --start-time "$START" -o json |
jq -r '
  .value[0].timeseries[]
  | {
      dims: (.metadatavalues | map({(.name.value): .value}) | add),
      used: ([.data[].maximum] | map(select(. != null)) | last)
    }
  | select(.used != null)
  | [.dims.BackendIPAddress, .dims.ProtocolType, .used]
  | @tsv'
```

Per-node failures:

```bash
az monitor metrics list --subscription "$SUB" --resource "$LBID" \
  --metric SnatConnectionCount \
  --filter "BackendIPAddress eq '*' and ConnectionState eq '*'" \
  --aggregation Total --interval PT1M --start-time "$START" -o json |
jq -r '
  .value[0].timeseries[]
  | {
      dims: (.metadatavalues | map({(.name.value): .value}) | add),
      total: ([.data[].total] | map(select(. != null)) | add // 0)
    }
  | select(.dims.ConnectionState != "Successful" and .total > 0)
  | [.dims.BackendIPAddress, .dims.ConnectionState, .total]
  | @tsv'
```

Interpretation:

- Failed SNAT connections on a backend IP indicate active outbound allocation
  failures during the sampled window.
- `UsedSnatPorts` close to `AllocatedSnatPorts` indicates high risk.
- If Azure usage is high but local conntrack is low, suspect Azure-side held
  mappings from churn, idle flows, or closing flows.

## Live Conntrack Attribution

Deploy the DaemonSet only when you need live attribution. It is privileged and
uses `hostNetwork` so it can read node conntrack via netlink.

```bash
kubectl --context <ctx> apply -f snat-watch-daemonset.yaml
kubectl --context <ctx> -n snat-watch rollout status ds/snat-watch
kubectl --context <ctx> -n snat-watch logs -l app=snat-watch --prefix --since=10m
```

When a node crosses the local thresholds, logs include `SNAT_BURST` with:

- top source pod or node IPs
- top destination endpoints
- top source-to-destination endpoint pairs
- TCP state distribution

Map source IP to pod:

```bash
KUBE_CONTEXT=<ctx> scripts/map-pod-ip.sh <source-ip>
```

Cleanup:

```bash
kubectl --context <ctx> -n snat-watch delete ds snat-watch
kubectl --context <ctx> delete ns snat-watch
```

## Validating Outbound Configuration Changes

`snat-update-test.yaml` deploys a single pod with two probes for use while
changing Load Balancer outbound settings (for example raising
`allocatedOutboundPorts` via `az aks update --load-balancer-outbound-ports`):

- a fresh outbound connection every second, which exercises new SNAT
  allocations
- one long-lived keep-alive connection, which detects resets of existing flows

Flow:

```bash
kubectl --context <ctx> apply -f snat-update-test.yaml
kubectl --context <ctx> -n snat-update-test wait --for=condition=Ready pod/snat-update-test

# 1. Baseline for a few minutes WITHOUT changing anything. Expect zero
#    "NEW FAIL" lines and note the natural "LL closed" rate.
kubectl --context <ctx> -n snat-update-test logs snat-update-test | grep -c '^NEW ok'
kubectl --context <ctx> -n snat-update-test logs snat-update-test | grep -E 'FAIL|LL'

# 2. Apply the outbound change while the pod keeps running, then compare the
#    update window against the baseline.

# 3. Cleanup.
kubectl --context <ctx> delete ns snat-update-test
```

Increasing the per-node allocation is an in-place update of the outbound rule:
no Load Balancer recreation, no egress IP change, no node operations. Existing
flows survive. Decreasing the allocation or removing outbound IPs is the
disruptive direction; avoid it under load.

## Reading The Pattern

High confidence SNAT exhaustion:

- Azure `SnatConnectionCount` reports failed outbound connections for a backend
  node.
- Azure `UsedSnatPorts` for that backend is near its allocation.
- Symptoms are outbound connection failures or timeouts from pods on that node.

High confidence culprit:

- The noisy pod is on the same backend node that Azure reports as hot.
- It has many public `ESTABLISHED`, `TIME_WAIT`, or `SYN_SENT` entries.
- Connections concentrate on one public `dst_ip:dst_port`.
- The `ESTABLISHED_SOURCE_TO_DEST` burst section identifies active public flows.
- The `TIME_WAIT_SOURCE_TO_DEST` burst section identifies short-lived churn.
- Moving, scaling, or throttling the pod changes the hot node or lowers Azure
  `UsedSnatPorts`.

Not enough evidence:

- A liveness or readiness probe to a pod IP times out.
- A pod has short-lived private connections only.
- A pod is noisy on a different node than the backend IP with SNAT failures.
- Conntrack has churn, but Azure failed SNAT count is zero and used ports have
  clear headroom.

## Common Fixes

Prefer root-cause fixes first:

1. Reuse HTTP clients and enable keepalive or connection pooling.
2. Cap per-host concurrency for workloads calling a small set of public
   endpoints.
3. Use in-cluster or private endpoints for high-volume internal RPC.
4. Spread egress-heavy replicas across nodes with hard topology constraints
   where scheduling capacity allows it.
5. Add egress headroom with NAT Gateway or explicit AKS Load Balancer outbound
   port settings.
6. Review retry behavior and use backoff.
7. Tune outbound idle timeout only after validating application keepalive
   behavior.

Make durable AKS-managed egress changes through AKS configuration, not by
editing the managed Load Balancer directly.

## References

- AKS Standard Load Balancer outbound ports:
  https://learn.microsoft.com/azure/aks/configure-load-balancer-standard
- AKS SNAT exhaustion troubleshooting:
  https://learn.microsoft.com/troubleshoot/azure/azure-kubernetes/connectivity/snat-port-exhaustion
- Azure Load Balancer SNAT and port reuse:
  https://learn.microsoft.com/azure/load-balancer/load-balancer-outbound-connections
- Azure Load Balancer diagnostics:
  https://learn.microsoft.com/azure/load-balancer/load-balancer-standard-diagnostics
- Azure NAT Gateway SNAT:
  https://learn.microsoft.com/azure/nat-gateway/nat-gateway-snat
