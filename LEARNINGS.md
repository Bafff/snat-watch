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

### AKS-managed Load Balancer

Make durable AKS egress changes through AKS configuration, not by manually
editing the managed Load Balancer. AKS reconciles its managed resources.

### Troubleshooting pods

The DaemonSet in this repository is privileged and uses `hostNetwork` so it can
read node conntrack through netlink. Deploy it only as a troubleshooting tool
and remove it when the investigation is complete.

Some clusters restrict privileged workloads to approved namespaces. If the
default `snat-watch` namespace is not allowed, change the namespace in the
manifest to an approved troubleshooting namespace.
