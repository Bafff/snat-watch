# Why identical workload consumes 20x more SNAT ports on one nodepool than another

**Environment:** production AKS cluster, 2 nodepools, same subnet/kernel/image, single LB outbound IP ·
**Date of investigation:** 2026-06-11 · **Status: mechanism confirmed**

*Names, IPs of the cluster, and application identifiers are anonymized; methodology, measurements,
and conclusions are reproduced verbatim from the internal report.*

## TL;DR

The workload is identical on both pools — byte-for-byte at the wire level. The difference is the
**Azure SLB dataplane on the host hardware underneath each VM SKU**:

- pool `d4asv7z1` = **Standard_D4as_v7** → Azure Boost hosts (VF NIC driver **`mana`**, DPU-offloaded SDN).
  These enforce the *documented* SLB behavior: a SNAT port closed by FIN is held **240 s** before release.
- pool `e2sv5` = **Standard_E2s_v5** → classic hosts (VF NIC driver **`mlx5_core`**, Mellanox ConnectX/VFP).
  These release SNAT ports **~15 s** after a clean close (the documented *RST* release timing) and
  aggressively reuse them.

Both pools churn ~2 new TLS connections/s/node to Azure Storage with identical, perfectly graceful
client-initiated FIN closes (zero RSTs). Steady-state `UsedSnatPorts` is therefore just
`churn_rate × hold_time`:

| pool | measured churn | implied hold | predicted | observed UsedSnatPorts |
|---|---|---|---|---|
| d4asv7z1 (mana) | 2.05 conn/s | 240 s (FIN hold, documented) | ~490 | **487–679** |
| e2sv5 (mlx5) | 2.07 conn/s | ~13 s | ~30 | **18–27** |

Per Microsoft's [outbound connectivity troubleshooting doc](https://learn.microsoft.com/en-us/azure/load-balancer/troubleshoot-outbound-connection)
and [community analysis of SLB SNAT behavior](https://msazure.club/azure-load-balancer-snat-behavior-explained/):
FIN-closed flows release their SNAT port after **240 s**, RST-closed flows after **15 s**.
The v7/Boost dataplane implements the 240 s contract; the v5/classic dataplane releases early.
**d4as is the "correct" (documented) behavior; e2s is the favorable anomaly.**

This also reframes two earlier puzzles:

- The "anomalously slow drain" after the exhaustion incident the day before (1024→660 over an hour)
  was not a drain at all — ~530–680 **is the steady state** that 2 conn/s × 240 s sustains on the
  v7 pool.
- "UsedSnatPorts climbing +3.5/min" was fluctuation around that churn equilibrium, not a leak.

## Evidence

### 1. Asymmetry re-confirmed same-minute (2026-06-11 ~07:40 UTC)

Azure `UsedSnatPorts` (Maximum, TCP) per backend IP vs node conntrack (snat-watch DaemonSet):

| node | pool | worker replicas | conntrack public-dst entries | UsedSnatPorts |
|---|---|---|---|---|
| 10.224.0.4 | d4as | 2 | ~201 (177 TW / 22 EST) | **508** |
| 10.224.0.5 | d4as | 3 | ~270 | **526** |
| 10.224.0.11 | d4as | 3 + 1 | — | **681** |
| 10.224.0.6 | e2s | 3 | — | **23** |
| 10.224.0.8 | e2s | 1 | ~97 (84 TW / 13 EST) | **18** |
| 10.224.0.10 | e2s | 3 | ~341 (298 TW / 38 EST) | **27** |

Per-replica conntrack behavior is *identical* across pools (`max_endpoint` = 83 flows to the
storage endpoint per replica on both). Node-side, nothing distinguishes the pools:
TIME_WAIT-dominated conntrack (full 4-way close), same sysctls
(`tcp_tw_reuse=2`, `ip_local_port_range 32768–60999`, `nf_conntrack_tcp_timeout_time_wait=120`),
same kernel 5.15.0-1110-azure, same subnet, same single egress IP.

### 2. The decisive test: simultaneous 5-min tcpdump teardown comparison

310 s capture of all SYN/FIN/RST packets to the storage endpoints on one node per pool
(2026-06-11 07:46–07:51 UTC, eth0, via the existing privileged netshoot pods):

| | d4as 10.224.0.5 | e2s 10.224.0.10 |
|---|---|---|
| new connections (SYN) | 637 (2.05/s) | 643 (2.07/s) |
| client FIN / server FIN | 637 / 637 | 642 / 642 |
| client RST / server RST | **0** / 1 | **0** / 0 |
| distinct source ports | 636 | 634 |
| dominant per-flow pattern | `SYN → clientFIN → serverFIN` (634/636) | identical (625/634) |

Flow lifetime ~15 ms (TLS connect → one request → client closes). **Teardown is graceful,
client-initiated, and identical on both pools. The "unclean teardown on d4as" hypothesis is
REJECTED.** Conversely, e2s flows do NOT end in RST — yet their ports release at RST speed,
proving the release-speed difference lives in the Azure dataplane, not in the traffic.

With ~640 distinct source ports consumed in 5 minutes on the e2s node while its UsedSnatPorts
never exceeded ~27, the classic dataplane demonstrably frees/reuses each port within seconds of
the FIN exchange.

### 3. Hardware discriminator

The only variable left standing is the VM SKU generation, confirmed at the NIC level:

```
d4asv7z1 (Standard_D4as_v7):  ethtool -i <VF> → driver: mana       (Azure Boost / DPU SDN)
e2sv5    (Standard_E2s_v5):   ethtool -i <VF> → driver: mlx5_core  (Mellanox ConnectX / VFP)
```

Same synthetic NIC (`hv_netvsc`) on both; the accelerated-networking VF reveals the host platform.

### 4. Rejected hypotheses

| hypothesis | verdict | evidence |
|---|---|---|
| Unclean teardown (RST/abandoned) on d4as | **rejected** | tcpdump: 0 client RSTs, 100% clean FIN closes on both pools |
| CPU throttling distorting close behavior | **rejected** | worker has *no CPU limit* (request 10m) → CFS throttling impossible; pods use ~5 millicores; nodes 15–50% busy |
| CPU-count-dependent connection behavior (4 vs 2 vCPU) | **rejected** | wire-identical rates/patterns: 2.05 vs 2.07 conn/s, same port spread |
| Different workload mix / job routing per pool | **rejected** | per-replica flow counts identical; public-dst conntrack nearly identical (245 vs 249 TW to storage) |
| Node sysctl / kernel / image differences | **rejected** | same kernel, same node image version, same sysctls |
| Slow Azure "drain" anomaly after exhaustion | **reinterpreted** | 660 ≈ steady state (churn × 240 s), not residue |

### 5. Side finding

A second "unidentified PaaS" destination IP from the original investigation turned out to be
**the cluster's own inbound LB frontend IP**. The e2s capture showed the node answering *as*
that IP to public clients (floating-IP/DSR inbound). Worker flows to it were
pod→own-cluster-frontend hairpins, not third-party traffic. Detection step: compare hot
conntrack destinations against `az network public-ip list` of the node resource group.

## Why the exhaustion incident happened

At the previous allocation of 1024 ports/node, the v7 pool's *idle* steady state was already
~500–650 ports (2 conn/s × 240 s). A burst (syn_sent 0→38, connection-rate spike) needed only
~1.5–2 extra conn/s sustained for ~4 minutes to push allocation over 1024 →
~1,100 SnatConnectionCount failures. The e2s pool, with the same burst, would have stayed under
~100 ports. At 2048 ports/node there is ~3x headroom over steady state on v7 nodes — but
a burst of ~6 conn/s/node for 4 minutes would exhaust it again.

## Fix recommendations

1. **Application (root cause, highest value): reuse connections to Azure Storage.**
   The worker builds a fresh blob `ContainerClient` (new ~15 ms TLS connection) for every 2 s
   control-state poll and every 5 s heartbeat (~0.7 conn/s per replica, ~10 conn/s cluster-wide).
   Sharing one long-lived client per container per process collapses this to a handful of
   persistent connections per pod, making SNAT usage ≈ concurrent connections (single digits)
   regardless of host dataplane. *(Concrete file-level fix in the code-audit section below.)*

2. **Scheduling mitigation (zero-code, immediate):** keep the SNAT-churny workload on the
   non-Boost pool (or any non-Boost SKU) via nodeSelector/affinity — or, inversely, accept v7
   steady-state math when capacity-planning: `ports_needed ≈ churn_rate × 240 s + concurrent`.

3. **Capacity guardrail:** keep 2048 ports/node while any v7-pool node hosts the
   worker; alert at `UsedSnatPorts > 1400` (≈70%) per backend IP.

4. **Azure support case (optional, for confirmation):** the per-SKU release-timing difference is
   undocumented. Data package: this report; the two tcpdump captures
   (`captures/2026-06-11-{d4as-node5,e2s-node10}-storage-finsynrst.txt`, 07:46–07:51 UTC); per-backend-IP
   `UsedSnatPorts` series; the LB resource ID; the outbound rule config (2048 ports, 30 min idle,
   TCP reset on); VMSS instance IDs for one node per pool + `ethtool -i` output. Ask: "is the
   240 s post-FIN SNAT hold expected to differ between Azure Boost (MANA) and classic (mlx5/VFP)
   hosts behind the same Standard LB?"

## Code audit

### Source verification

The deployed image was traced via its CI build ID to the application repository (a different repo
than initially assumed — the first candidate turned out to be a single-commit prototype with no
Dockerfile or pipeline). The audit below was done read-only at exactly the deployed commit.

### What the worker actually does (Python 3.12, asyncio, azure-storage SDKs)

Runtime: `python:3.12-slim`, aiohttp 3.13.3, azure-storage-blob 12.28.0, azure-storage-queue
12.15.0. The queue consumer and HTTP API callbacks correctly use **shared long-lived clients**.
The churn comes from two paths that build a **brand-new `ContainerClient` (new TCP+TLS) per
request, then immediately close it**:

- Control-state poll, **every 2 s** per replica: the consumer loop awaits a `polling_enabled()`
  check that constructs `async with ContainerClient.from_connection_string(...)` per call.
- Heartbeat, **every 5 s** per replica: the status store does the same per `save()`.
- Same per-call pattern for artifact uploads and job config fetches — burst sources during jobs.

Steady state: 0.5 + 0.2 ≈ **0.7 new TLS conn/s per replica**, ~2.1/s per 3-replica node —
matching the measured 2.05–2.07 conn/s exactly. Flow lifetime ~15 ms. Because each request gets a
fresh client there is **zero TLS session or connection reuse** on this path.

- **No CPU-count-dependent connection behavior exists in the code** (no `cpu_count`, no pool
  sizing, fixed job-slot concurrency); torch/JAX library thread pools do scale with node CPUs, but
  the captures prove wire behavior is identical on both pools, so this is irrelevant to SNAT.
- "Event-loop starvation delaying closes (RST)" was a candidate code-side mechanism —
  **refuted by the captures**: zero client RSTs on either pool; all closes graceful.
- Connections end via `async with` → aiohttp session close → TLS close_notify → FIN: exactly the
  clean teardown observed on the wire.

### Code fix (concrete)

The blob-backed store classes **already accept an injectable shared `container` client**; only the
bootstrap builders fail to pass one, forcing the per-call path. The fix:

1. Build one `ContainerClient` per container per process at bootstrap (mirroring what the queue
   runtime already does), inject it, close it at shutdown. → SNAT usage drops from
   ~530/node (v7) to roughly the concurrent-connection count (single digits).
2. Cache the control state (10–30 s TTL) instead of a blob GET every 2 s; consider heartbeat
   5 s → 30 s (adjusting the staleness threshold accordingly).
3. Hygiene (non-SNAT): move blocking model inference off the event loop via `asyncio.to_thread`;
   set `OMP_NUM_THREADS=1` / `torch.set_num_threads(1)`; give the worker a realistic CPU request
   instead of 10m.

## Sources

- [Troubleshoot Azure Load Balancer outbound connectivity issues — Microsoft Learn](https://learn.microsoft.com/en-us/azure/load-balancer/troubleshoot-outbound-connection)
- [Azure load balancer SNAT behavior explained — msazure.club](https://msazure.club/azure-load-balancer-snat-behavior-explained/)
- [Load Balancer TCP Reset and idle timeout — Microsoft Learn](https://learn.microsoft.com/en-us/azure/load-balancer/load-balancer-tcp-reset)
- [Outbound rules Azure Load Balancer — Microsoft Learn](https://learn.microsoft.com/en-us/azure/load-balancer/outbound-rules)
