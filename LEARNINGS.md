# SNAT Troubleshooting Notes

These notes summarize reusable AKS and Azure Load Balancer SNAT troubleshooting
patterns. They intentionally avoid environment-specific service names, cluster
names, secrets, tenant IDs, subscription IDs, and private incident details.

## Core Concepts

### Azure metrics prove exhaustion

Use Azure Load Balancer metrics for the exhaustion verdict:

- `UsedSnatPorts` shows consumed SNAT ports.
- `AllocatedSnatPorts` shows the per-backend allocation.
- `SnatConnectionCount` with failed states indicates outbound allocation
  failures during the sampled window.

Always split by backend node IP when diagnosing AKS nodes. A cluster aggregate
can look healthy while one backend node is exhausted.

### Conntrack attributes current sources

Node conntrack is useful for live attribution:

- source pod or node IPs
- destination public endpoints
- TCP states such as `ESTABLISHED`, `TIME_WAIT`, and `SYN_SENT`
- concentration to one destination IP and port

Conntrack does not prove Azure-side exhaustion by itself. Azure can hold SNAT
mappings after local conntrack entries disappear, so conntrack can undercount
`UsedSnatPorts`.

Conntrack entries include both an original tuple and a reply tuple. For outbound
attribution, parse the original tuple only. Otherwise inbound traffic to a pod
can be misread as if the pod opened outbound connections back to the caller.

### Same destination IP and port is the risky shape

For TCP outbound SNAT through Azure Load Balancer, connections to the same
destination IP and destination port require distinct SNAT ports while they are
simultaneously active. Broad fan-out to different destinations is usually less
dangerous than heavy concurrency or churn to one public endpoint.

The most important live signal is therefore not only "how many connections",
but also "how many connections to the same `dst_ip:dst_port` from this node".

### Internal traffic is not public SNAT

Connections to pod IPs, service cluster IPs, node private IPs, RFC1918 ranges,
link-local addresses, and Azure platform IP `168.63.129.16` do not consume
public Load Balancer SNAT ports.

Probe failures are not SNAT evidence by themselves. To connect a probe failure
to SNAT, verify that the pod is on a backend node with Azure SNAT failures and
that the application shows outbound failures at the same time.

### SNAT port release time depends on host hardware generation

How long Azure holds a SNAT port after a flow closes is not one number — it
depends on the physical host generation under the VM, discoverable via the
accelerated-networking VF driver (`ethtool -i` on the VF interface):

- Azure Boost hosts (driver `mana`, newer VM sizes such as v7 generation)
  enforce the documented **240 s hold after a clean FIN close**.
- Classic Mellanox/VFP hosts (driver `mlx5_core`, e.g. v5 generation) release
  FIN-closed ports after roughly **15 s** — far better than documented.

Identical workloads on the two generations differ ~16-20x in `UsedSnatPorts`.
Steady-state usage on documented-behavior hosts:

```
ports_needed ≈ new_connections_per_second × 240 s + concurrent ESTABLISHED
```

Consequences: capacity planning calibrated on older-generation observations
silently breaks on newer hardware; a mixed-pool cluster shows wildly different
per-node usage for the same workload — that is not an application bug. Verify
teardown with tcpdump (FIN vs RST counts) before blaming the app: a
FIN-closing app can still exhaust ports purely through churn × hold time.

### A hot "public" destination can be your own load balancer

When ranking top destinations from conntrack, check whether a hot public IP is
one of the cluster's own inbound LB frontend IPs. Pods calling the cluster's
own public ingress consume outbound SNAT ports like any external call. The
fix list already says "use in-cluster endpoints for internal RPC" — the
detection step is comparing top dst IPs against `az network public-ip list`
of the cluster's node resource group.

## Application Patterns

High-risk application behavior:

- creating a new HTTP or database client per unit of work
- missing keepalive or connection pooling
- aggressive retries without backoff
- unbounded per-host concurrency
- high-volume internal RPC routed through public ingress
- crash loops or repeated restarts that recreate outbound sessions

Preferred fixes:

1. Reuse clients and enable keepalive.
2. Use bounded connection pools.
3. Cap per-host concurrency for hot destinations.
4. Route high-volume internal traffic through in-cluster or private endpoints.
5. Spread egress-heavy replicas across nodes.
6. Add egress headroom with NAT Gateway or explicit Load Balancer outbound
   ports when application fixes are not enough.

## Azure CLI Gotchas

These behaviors produce silently wrong conclusions:

1. **Multi-day windows without `--end-time` are silently truncated.** A 7- or
   30-day query at `PT1H` with only `--start-time` can return exactly one
   bucket per series (timestamp = window start) with no warning. Any
   max/sum computed from it is garbage — an exhaustion episode with thousands
   of failed connections can read as "zero failures". Always pass both
   `--start-time` and `--end-time`, keep each request to roughly 200 buckets
   per series (chunk longer ranges), and sanity-check the length of the
   returned data array before trusting aggregates.
2. **The last 2-3 minutes are null.** Query a wider window and take the last
   non-null value.
3. **Never combine `or` and `and` in one `--filter`.** Operator precedence
   silently truncates the returned series. Use one filter per dimension value
   or separate queries.
4. **Dimension name casing varies** between request and response metadata
   (`BackendIPAddress` vs `backendipaddress`). Lowercase before matching.
5. **`az ... | grep -v WARNING; echo $?` reports grep's exit code**, not az's.
   Use `${PIPESTATUS[0]}` (bash) or drop the pipe when the exit code matters.

## Changing Outbound Configuration Safely

### Validation is against MAXIMUM node count, not current

AKS validates `allocatedOutboundPorts × maxNodes ≤ 64000 × outboundIPs` where
`maxNodes` = sum of autoscaler `maxCount` across pools plus a surge buffer
(~1 node per pool). Error: `InvalidLoadBalancerProfileAllocatedOutboundPorts`.
Two consequences: the "accept now, break at scale-up later" time bomb cannot
be configured; and raising ports on a single IP may require lowering pool
`maxCount` or adding an outbound IP.

### Increase is safe, decrease is disruptive

Raising ports, adding managed outbound IPs, and removing a just-added IP were
all validated as zero-impact under a live connectivity test (see the
two-phase procedure with `snat-update-test.yaml` in the README): in-place
outbound rule update, no LB recreation, no node operations, egress IP
unchanged, existing flows survive — including a long-lived connection across
the whole operation. Decreasing allocation or removing in-use IPs kills flows.

### Managed outbound IP scale-down removes the newest IP (empirical)

Scaling `--load-balancer-managed-outbound-ip-count` down deletes the
most-recently-added managed PIP and preserves the original. Verified twice
(dev experiment, then prod) on the same day/region. **Not contractual** — for
a one-off rollback test it on a dev cluster the same day; never bet an
ACL-pinned egress IP on it without that check. A deleted managed PIP's
address is unrecoverable.

### Manual edits to the managed LB do not survive

Portal-level tricks (unchecking a frontend IP on the outbound rule, PIP
"Dissociate") either fail outright (a frontend referenced by an outbound rule
cannot be dissociated) or are reverted by the next AKS reconcile — which may
recreate the managed IP with a *different* address, making things worse. The
only durable lever is the AKS profile via `az aks update`.

## AKS Operational Notes

### Load Balancer allocation

AKS clusters using `outboundType=loadBalancer` and automatic outbound port
allocation can receive a relatively small per-node SNAT allocation. The exact
value depends on the Load Balancer frontend IP count, backend pool size, and
whether outbound ports are explicitly configured.

Do not hardcode one allocation value for every cluster. Query the AKS profile
and Azure Load Balancer metrics.

### Per-node attribution

With Load Balancer outbound SNAT, exhaustion is per backend node. A pod can
consume only the SNAT allocation of the node where it runs.

Do not blame a noisy pod on node A for SNAT failures reported on node B unless
you also see the pod move or scale in a way that changes the hot node.

### NAT Gateway changes the model

Azure NAT Gateway dynamically allocates SNAT ports at subnet scope. It has a
different attribution and mitigation model than Load Balancer outbound SNAT.

### Troubleshooting pods

The DaemonSet in this repository is privileged and uses `hostNetwork` so it can
read node conntrack through netlink. Deploy it only as a troubleshooting tool
and remove it when the investigation is complete.

Some clusters restrict privileged workloads to approved namespaces. If the
default `snat-watch` namespace is not allowed, change the namespace in the
manifest to an approved troubleshooting namespace.
