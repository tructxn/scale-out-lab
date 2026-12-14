"""Summarise one S1 run directory (written by scripts/run-scenario.sh) as Markdown.

Answers: how long until the HPA reacted and new pods were Ready, and once they were,
did they actually take a fair share of the traffic?
"""
import csv
import json
import sys
from datetime import datetime
from statistics import mean

WINDOW_S = 60  # judge the end state on the last minute of the spike


def ts(iso):
    return datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp()


def series(path):
    """Prometheus query_range JSON -> {pod or 'all': [(t, v)]}, NaN samples dropped."""
    with open(path) as f:
        data = json.load(f)
    out = {}
    for r in data["data"]["result"]:
        points = [(float(t), float(v)) for t, v in r["values"] if v not in ("NaN", "+Inf", "-Inf")]
        out[r["metric"].get("pod", "all")] = points
    return out


def window_mean(points, start, end):
    vals = [v for t, v in points if start <= t <= end]
    return mean(vals) if vals else None


def summarize(run_dir):
    with open(f"{run_dir}/meta.json") as f:
        meta = json.load(f)
    spike_start = meta["k6_start"] + meta["base_s"]
    spike_end = spike_start + meta["spike_s"]
    win_start = spike_end - WINDOW_S

    with open(f"{run_dir}/pods.json") as f:
        pods = json.load(f)["items"]
    created = {p["metadata"]["name"]: ts(p["metadata"]["creationTimestamp"]) for p in pods}
    ready = {}
    for p in pods:
        for c in p["status"].get("conditions", []):
            if c["type"] == "Ready" and c["status"] == "True":
                ready[p["metadata"]["name"]] = ts(c["lastTransitionTime"])
    new_pods = {n for n, t in created.items() if t >= spike_start}

    scale_up_at = None
    with open(f"{run_dir}/timeline.csv") as f:
        rows = [r for r in csv.reader(f) if len(r) == 4 and r[1]]
    initial = int(rows[0][1]) if rows else None
    for t, desired, _current, _ready in rows:
        if float(t) >= spike_start and initial is not None and int(desired) > initial:
            scale_up_at = float(t)
            break
    max_desired = max((int(r[1]) for r in rows), default=None)
    new_ready = [ready[n] for n in new_pods if n in ready]

    rps = series(f"{run_dir}/rps.json")
    throttled = series(f"{run_dir}/throttled.json")
    per_pod = {}
    for pod, points in rps.items():
        if pod in created:
            per_pod[pod] = window_mean(points, win_start, spike_end) or 0.0
    total = sum(per_pod.values())
    new_rps = sum(v for p, v in per_pod.items() if p in new_pods)
    serving = [p for p in per_pod if p in ready and ready[p] <= win_start]
    fair_new = len([p for p in serving if p in new_pods]) / len(serving) if serving else None

    p99 = series(f"{run_dir}/caller-p99.json").get("all", [])
    spike_p99 = [v for t, v in p99 if spike_start <= t <= spike_end]
    end_p99 = [v for t, v in p99 if win_start <= t <= spike_end]

    def secs(t):
        return f"{t - spike_start:.0f} s" if t is not None else "n/a"

    def ms(x):
        return f"{x * 1000:.0f} ms" if x is not None else "n/a"

    def pct(x):
        return f"{x * 100:.0f}%" if x is not None else "n/a"

    lines = [
        f"### {run_dir}",
        "",
        "| metric | value |",
        "|---|---:|",
        f"| spike start → HPA scales up | {secs(scale_up_at)} |",
        f"| spike start → first new pod Ready | {secs(min(new_ready) if new_ready else None)} |",
        f"| max desired replicas | {max_desired if max_desired is not None else 'n/a'} |",
        f"| new pods' share of traffic, last {WINDOW_S} s of spike | {pct(new_rps / total if total else None)} |",
        f"| fair share for new pods (new / serving pods) | {pct(fair_new)} |",
        f"| caller p99 during spike, max | {ms(max(spike_p99) if spike_p99 else None)} |",
        f"| caller p99, last {WINDOW_S} s of spike, mean | {ms(mean(end_p99) if end_p99 else None)} |",
        "",
        f"| callee pod | new? | req/s, last {WINDOW_S} s of spike | throttled periods |",
        "|---|---|---:|---:|",
    ]
    for pod in sorted(per_pod, key=lambda p: created[p]):
        thr = window_mean(throttled.get(pod, []), win_start, spike_end)
        lines.append(f"| {pod} | {'yes' if pod in new_pods else 'no'} | {per_pod[pod]:.0f} | {pct(thr)} |")
    return "\n".join(lines) + "\n"


if __name__ == "__main__":
    print(summarize(sys.argv[1]))
