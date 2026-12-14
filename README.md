# Scale-out Lab: why new pods don't take the load

> **Research question:** When a traffic spike makes the HPA scale out a JVM (Vert.x) service on Kubernetes, why don't the new pods take load off the old ones? Which fixes actually work, as shown by measurements?

Context: a common production symptom. *High traffic → CPU rises → HPA scales out, but traffic has already piled up on the old pods, so the new pods don't help.*
Theory: queueing (Erlang C). As utilization approaches 100%, waiting time grows non-linearly.

**Status:** M3 in progress: S2 done, and a server-side max connection age fixes the problem (see below). M2 done: S1 reproduces the problem. M1 done: callee/caller apps, Prometheus, k6 and the S0 runner work locally (kind) and in CI.

**First finding (S0, no scaling, 3 callee pods, 600 req/s):** requests are already heavily skewed across pods, while open connections are spread evenly.

| Where | Requests per pod | Skew | Open connections per pod |
|---|---|---:|---|
| local kind, run 1 | 5,807 / 12,913 / 254 | 200% | 10 / 5 / 8 |
| local kind, run 2 | 3,192 / 1,137 / 13,860 | 210% | 8 / 10 / 5 |
| GitHub runner | 541 / 11,975 / 6,382 | 182% | 9 / 7 / 7 |

The pod with the *fewest* connections can take the most requests, so connection count alone does not explain the skew.

**Cause (verified):** the Vert.x HTTP client pool does not spread requests across its connections.

- Source: Vert.x 4.5.10 uses a `LIFO_SELECTOR` ([4.x](https://github.com/eclipse-vertx/vert.x/blob/4.x/src/main/java/io/vertx/core/http/impl/SharedClientHttpStreamEndpoint.java)). Because `last` is never updated, it picks the *last available connection that has already received a response*. Vert.x 5 makes this explicit as `DEFAULT_SELECTOR`: "Select the last available connection that has already been used, otherwise the first available connection" ([master](https://github.com/eclipse-vertx/vert.x/blob/master/vertx-core/src/main/java/io/vertx/core/http/impl/SharedHttpClientConnectionGroup.java)). This is intended behaviour, not a bug.
- Measured (local kind, 2 runs × 30 s): on every callee pod, **one connection carries 71–95% of that pod's requests**. The pod that owns the caller's "favourite" connection is CPU-throttled in **32–71% of CFS periods**, versus 2–4% on the others.
- The client-side p99 (47–71 ms) is far above the handler p99 (2–10 ms), so most of the latency is queueing or throttling *before* the handler runs.

| run | callee pod | /work requests | connections used | busiest connection share | throttled periods |
|---|---|---:|---|---:|---:|
| 1 | …4jjtl | 12,522 | 5 of 6 | 87% | **32%** |
| 1 | …z2lpm | 5,194 | 10 of 11 | 87% | 4% |
| 1 | …z9dh6 | 238 | 5 of 6 | 71% | 3% |
| 2 | …ccpkj | 3,554 | 9 of 10 | 95% | 2% |
| 2 | …ctxhl | 1,332 | 9 of 10 | 72% | 2% |
| 2 | …k98bj | 12,879 | 2 of 3 | 73% | **71%** |

Implication for scale-out: a new pod only gets traffic if the caller's selector happens to prefer one of the new connections, so adding pods may barely help (to be measured in S1).

**S1 finding (spike 200 → 600 req/s, CPU HPA, 2 → max 6 callee pods of 250m):** the HPA works, and the new pods get **nothing**.

| metric | local kind | GitHub runner |
|---|---:|---:|
| spike start → HPA scales up | 29 s | 30 s |
| spike start → first new pod Ready | 32 s | 33 s |
| max desired replicas | 4 | 4 |
| **new pods' share of traffic**, last 60 s of spike (fair share 50%) | **0%** | **0%** |
| old pods: CPU-throttled periods | 99–100% | 100% |
| caller p99 during spike, max | 2,492 ms | 2,825 ms |

Mechanism (local run): during the spike the new pods hold **1 open connection each, which is the Prometheus scrape**. The old pods hold 10 + 12 = 22, which is the caller's whole `POOL_SIZE=20` plus 2 scrapes. The pool filled up with connections to the old pods before the spike. Once all 20 were busy, new requests **waited in the pool's queue** instead of opening new connections, so the client never asked kube-proxy for a pod again. Throughput stayed capped at the old pods' capacity (~490 req/s for 600 offered): k6 dropped 19.6k iterations, and p50 rose to 2 s.

This is H1 and H2 together, and it is entirely client-side: scaling the callee cannot help while the caller's pool is full and its wait queue is unbounded. Next: S2 (bounded connection lifetime) and S4 (bounded wait queue / admission control).

**S2 finding (same spike as S1, local kind, 1 run each):** raising the pool size does not help. A server-side max connection age does.

| scenario | change vs. S1 | max replicas | new pods' share, last 60 s of spike (fair) | caller p99, last 60 s of spike | old pods throttled |
|---|---|---:|---:|---:|---:|
| **S1** | none | 4 | **0%** (50%) | 2,222 ms | 97–100% |
| **S2-pool** | caller `POOL_SIZE` 20 → 200 | 4 | **0%** (50%) | 2,194 ms | 97–100% |
| **S2-age** | callee sends `Connection: close` once a connection is > 10 s old | 6 | **68%** (67%) | **44 ms** | 30–35% |

- **S2-pool:** 10 s into the spike the pool had already opened all 200 connections (99 + 103 incl. scrapes), all to the 2 old pods, about 20 s before the first new pod was Ready. A bigger pool just fills up faster.
- **S2-age:** connections are recycled every ~10 s, so kube-proxy keeps re-picking pods. The new pods get their fair share, the HPA can scale to 6, and p99 drops from ~2.2 s to ~44 ms once the new pods are up. Max p99 over the whole spike stays ~2.5 s, because the first ~30 s (before any new pod is Ready) still queue. That part is H3, scale-up latency.
- Vert.x 4.5's client has no max-connection-lifetime option (only `keepAliveTimeout`, which never fires on busy connections), so the fix lives on the server. That also means it works without changing any client.
- ⚠️ Single run per scenario so far; re-run with `runs=5` before treating the numbers as final.

## How to run

```bash
# local (needs Java 21, Maven, Docker, kind, kubectl, jq)
mvn -q -f apps/pom.xml package
kind create cluster --name lab
docker build -t scale-out-lab:dev apps && kind load docker-image scale-out-lab:dev --name lab
kubectl apply -f k8s/base
RUNS=1 DURATION=30s scripts/run-scenario.sh      # writes results/<date>-s0/summary.md
SCENARIO=s1 RUNS=1 scripts/run-scenario.sh       # spike + HPA, ~6 min; installs metrics-server
SCENARIO=s2-age RUNS=1 scripts/run-scenario.sh   # any k8s/overlays/<name> works the same way
```

CI ([scenario.yml](.github/workflows/scenario.yml)): every push runs a smoke test (1 run × 30 s, ~3–4 min). For real measurements, run the workflow manually (default 5 runs × 60 s).
---

## 1. Hypotheses

| # | Hypothesis | Measurable prediction |
|---|---|---|
| **H1** | **Connection pinning.** kube-proxy balances *per connection*, and the caller's keep-alive pool already holds connections to the old pods. | After scale-out, RPS per pod is heavily skewed: old pods ≫ new pods |
| **H2** | **Unbounded queues** on old pods. Requests already queued cannot move to new pods. | RPS is even, but old-pod p99 stays high, and event-loop delay and the pending queue grow |
| **H3** | **Scaling too late.** CPU is a lagging signal, and the HPA chain is long. | `spike start → new pod serving` takes longer than the window in which the spike does damage |
| **H4** | **Cold JIT.** New pods become Ready fast but stay slow for the first N seconds. | New-pod p99 is high for the first 10–60 s, then converges |
| **H5** | **CPU throttling** (cgroup limit) slows old pods before CPU "hits 100%". | `container_cpu_cfs_throttled_periods_total` rises together with p99 |

Each scenario below is meant to **confirm or refute** a hypothesis. None of them is a demo.

---

## 2. Topology

```mermaid
flowchart LR
    LG[k6<br/>open model<br/>constant-arrival-rate] --> CALLER
    subgraph K8s["kind cluster"]
        CALLER[caller<br/>Vert.x WebClient<br/>= gateway stand-in] -->|keep-alive pool| SVC[Service<br/>kube-proxy]
        SVC --> P1[callee pod 1]
        SVC --> P2[callee pod 2]
        SVC -.->|after scale-out| PN[new callee pod N]
        HPA[HPA] -.->|scale| PN
        PROM[(Prometheus)] -.-> P1 & P2 & PN & CALLER
    end
    PROM --> G[Grafana / CSV export]
```

- **callee:** a Vert.x HTTP server with a tunable CPU cost per request (`WORK_US` = µs of CPU per request), so the capacity of each pod is controlled.
- **caller:** a Vert.x `WebClient` with a connection pool. This is where pinning happens, as in a real gateway or service-to-service call.
- **The load generator must be open-model** (k6 `constant-arrival-rate`, or wrk2). Closed-model tools such as wrk and ab back off when the server slows down, which hides the queue (*coordinated omission*).

---

## 3. Required metrics

| Group | Metric | Source |
|---|---|---|
| Load distribution | RPS **per pod**, open connections **per pod** | Micrometer (Vert.x metrics) |
| Latency | p50/p99 **per pod** (server-side histogram), plus client-side p99 (k6) | Micrometer, k6 |
| Queueing | event-loop delay, caller-pool pending requests, in-flight requests | Vert.x metrics |
| CPU | usage, **throttled periods** | cAdvisor |
| Scale timeline | timestamps for: spike start, HPA desired-replicas change, pod Ready, first request served by a new pod | k8s events, logs |
| Errors | 5xx, timeouts, connection refused | k6, caller |

⚠️ Exact Vert.x/Micrometer metric names depend on the version used, so they are not fixed here yet.

### 3b. Kernel layer: eBPF

eBPF runs in the **node's kernel**, not inside the pod. It is deployed as a privileged DaemonSet and filtered by cgroup or pod.
Its role is **independent verification** of the app metrics. The app can mismeasure, and it cannot see queueing that happens before a request reaches app code.

| Hypothesis | What the kernel can tell us | Tool |
|---|---|---|
| H1 pinning | Which TCP connections go to which pod, how long they live, how many bytes they carry | `tcplife`, `tcpconnect`/`tcpaccept` |
| H2 queueing | Whether requests are stuck **before reaching the app**: accept-queue overflow, backlog | `nstat` (`TcpExtListenOverflows`), `ss -lnt` (Recv-Q). These are not eBPF, but they are required alongside it. |
| H2/H5 | How long event-loop threads wait for a CPU (run-queue latency), and off-CPU time | `runqlat`, `offcputime` |
| H5 throttling | Whether throttling coincides with p99 spikes | cgroup `cpu.stat` (`nr_throttled`), plus per-cgroup `runqlat` |
| Network | Retransmits, drops | `tcpretrans`, `tcpdrop` |

**Deployment (pick one):**
- **Inspektor Gadget** (`kubectl gadget ...`): ready-made eBPF gadgets with pod and namespace metadata. This is the default. ⚠️ *Gadget names changed between versions, so check the docs for the installed version.*
- **bpftrace / BCC** on the node: the most flexible option. Filtering by cgroup is done manually.
- **Parca / Pyroscope (eBPF agent):** continuous cluster-wide CPU profiling (optional, M4+).

**Limits:**
- Java JIT frames show up **without symbols** in eBPF stacks unless a perf map is available. Use **async-profiler** for JVM CPU profiling, and eBPF for kernel, scheduler, and TCP.
- **eBPF needs a real Linux kernel with BTF.** kind on Docker Desktop (macOS) uses the VM's kernel, which may lack it. The main runs therefore use **GitHub Actions** (Ubuntu runner), where BTF is verified in M0.
- Overhead: per-packet or per-syscall tracing under high load can distort results. Use eBPF in separate diagnostic runs, and turn it off for the main measurement runs.
- The runner itself is noisy (the runner agent alone made ~5.5k syscalls in 5 s in M0), so always filter by the pod's cgroup.

---

## 4. Scenarios

For each scenario: **≥ 5 runs**, reporting the median and the range (min–max). No conclusions are drawn from a single run.

| ID | Scenario | Change vs. baseline | Tests | "Fixed" criterion |
|---|---|---|---|---|
| **S0** | Steady baseline | N fixed pods, even load, no scaling | Is the distribution even *without* scaling? | RPS skew per pod < 10% |
| **S1** | Spike + CPU-based HPA | 3× load for 5 min, default keep-alive pool | H1, H3 | None. This scenario reproduces the problem. |
| **S2** | Bounded connection lifetime | Caller pool: short keep-alive timeout or max lifetime ⚠️ *option names depend on the version* | H1 | New pods reach ≥ 80% of old-pod RPS within X s |
| **S3** | L7 load balancing | Envoy between caller and callee, `LEAST_REQUEST` | H1 | Same as S2, plus Envoy's latency overhead |
| **S4** | Admission control | Callee caps in-flight requests and returns a fast 503 above the cap. Caller caps its wait queue. | H2 | Old-pod p99 is bounded, and 503s are retried on other pods |
| **S5** | Leading-signal scaling | HPA on RPS or in-flight requests (prometheus-adapter or KEDA), plus an aggressive `behavior.scaleUp` | H3 | Shorter time from spike to new pod serving |
| **S6** | JIT warm-up | Compare new-pod p99 in the first 60 s; try warm-up requests before reporting Ready | H4 | First-60 s p99 close to steady state |
| **S7** | CPU limit vs. no limit | Same as S1, with the CPU limit removed or raised | H5 | Throttling gone; measure how much p99 changes |
| **S8** | Best combination | The winning fixes from S2–S7 combined | All | vs. S1: system p99, errors, recovery time |

### Future scenarios (after S1–S8, which use raw Kubernetes with no mesh)

| ID | Scenario | Prediction |
|---|---|---|
| **S-grpc** | caller → callee over gRPC (HTTP/2, one long-lived connection per channel). Compare: (a) ClusterIP + default `pick_first`; (b) (a) + server `maxConnectionAge`; (c) headless Service + `round_robin` (+ `maxConnectionAge`, since the DNS resolver does not poll) | (a) each caller is pinned to one pod and new pods get ~nothing; (b) new pods get traffic within one connection age; (c) close to even |
| **S3-istio** | Istio sidecar (minimal profile), S0 + S1 again. Check the port is detected as HTTP/gRPC, not TCP (`istioctl proxy-config cluster`) | Skew mostly gone (per-request L7 balancing, endpoints pushed via EDS); H3 (HPA lag) and H5 (throttling) remain; possible cold-JIT flood on new pods without slow start (`warmupDurationSecs`). ⚠️ Ambient mode without a waypoint is L4 only, so the skew would return. ⚠️ The runner may be tight on CPU with istiod plus sidecars. |

---

## 5. Repo layout

```
scale-out-lab/
├── README.md              # question, headline results, how to run
├── apps/                  # one Vert.x jar/image; ROLE=callee (tunable WORK_US) or ROLE=caller (pooled HttpClient)
├── k8s/
│   ├── base/              # Deployment, Service, HPA
│   └── overlays/          # s1..s8 (kustomize)
├── load/                  # k6 scripts (open model)
├── observability/         # Prometheus, Grafana dashboard
├── scripts/
│   ├── run-scenario.sh    # run one scenario × N times, collect results
│   └── export.sh          # Prometheus → CSV
├── results/<date>-<scenario>/  # raw CSV + summary.md
└── analysis/              # scripts that chart the CSVs
```

---

## 6. Milestones

| M | Work | Output | Estimate |
|---|---|---|---|
| **M0** ✅ | Lab environment: a cluster, eBPF, and a runner check | Runner verified: 4 vCPU / 16 GB, BTF, bpftrace, kind | 1–2 sessions |
| **M1** ✅ | callee + caller + Prometheus + k6 + S0 | Measurement setup works. S0 is **not** even (~200% skew), see Status | 1–2 sessions |
| **M2** ✅ | S1 reproduces the problem | Charts of RPS per pod and p99 per pod around the scale-out | 1–2 sessions |
| **M3** | S2–S4 (connections + queueing) | Comparison table vs. S1 | 2–3 sessions |
| **M4** | S5–S7 (scale signal, JIT, throttling) | Comparison table | 2–3 sessions |
| **M5** | S8 + write-up | Article, charts, and the study's limitations | 1–2 sessions |

**Stop rule:** if M2 cannot reproduce the problem, stop and document why. That is also a result.

---

## 7. Known limitations (to state in the write-up)

- The lab is not production: a single machine, loopback networking, and no real service mesh or ingress.
- kind on macOS runs inside a Docker VM, so CPU and throttling behaviour differ from bare Linux. Re-run S7 on Linux.
- GitHub-hosted runners are shared machines (noisy neighbours), so variance is higher than on dedicated hardware. Always do multiple runs and report ranges.
- The repo reproduces **mechanisms** only. It contains no data or configuration from any production system.
