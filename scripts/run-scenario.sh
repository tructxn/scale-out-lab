#!/usr/bin/env bash
# Run one scenario RUNS times against the current kube context; write results/<date>-<scenario>/.
# Each run restarts callee and caller so connection pools start fresh.
#   s0: steady load, fixed replicas         (RATE, DURATION)
#   s1 and later: base -> 3x spike -> base, CPU HPA, one k8s/overlays/<scenario> each
#                (BASE_RATE, SPIKE_RATE, BASE_SECONDS, SPIKE_SECONDS, TAIL_SECONDS)
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh

SCENARIO=${SCENARIO:-s0}
RUNS=${RUNS:-1}
OUT=results/$(date -u +%Y%m%d)-$SCENARIO
mkdir -p "$OUT"

MANIFESTS=k8s/base
[ -d "k8s/overlays/$SCENARIO" ] && MANIFESTS=k8s/overlays/$SCENARIO
[ "$SCENARIO" != s0 ] && ensure_metrics_server
kubectl apply -k "$MANIFESTS" >/dev/null
kubectl rollout status deploy/prometheus --timeout=300s >/dev/null
kubectl create configmap k6-script --from-file=load/ --dry-run=client -o yaml | kubectl apply -f - >/dev/null
start_port_forward

run_s0() {
  local i=$1 rate=${RATE:-600} duration=${DURATION:-30s}
  echo "== s0 run $i/$RUNS (rate=$rate duration=$duration)"
  kubectl rollout restart deploy/callee deploy/caller >/dev/null
  wait_apps_ready
  local pods; pods=$(callee_pods_json)

  run_k6 constant.js "RATE=$rate" "DURATION=$duration"
  sleep 10 # one more scrape after the load stops
  kubectl logs job/k6 > "$OUT/run-$i-k6.txt"
  local window=$((K6_END - K6_START + 10)) at=$((K6_END + 10))

  prom_query "sum by (pod) (increase(callee_request_seconds_count[${window}s]))" "$at" > "$OUT/run-$i-requests.json"
  # Peak during the run, so connections closed at the end still count.
  prom_query "max by (pod) (max_over_time(callee_open_connections[${window}s]))" "$at" > "$OUT/run-$i-connections.json"
  prom_query "histogram_quantile(0.99, sum by (pod, le) (rate(callee_request_seconds_bucket[${window}s])))" "$at" > "$OUT/run-$i-p99.json"

  per_pod() { jq -r --argjson pods "$pods" --arg scale "$2" \
    '[.data.result[] | select(.metric.pod as $p | $pods | index($p)) | (.value[1] | tonumber * ($scale | tonumber))] | map(round) | join(" / ")' "$1"; }
  local counts conns p99s skew k6p99
  counts=$(per_pod "$OUT/run-$i-requests.json" 1)
  conns=$(per_pod "$OUT/run-$i-connections.json" 1)
  p99s=$(per_pod "$OUT/run-$i-p99.json" 1000)
  skew=$(jq -r --argjson pods "$pods" \
    '[.data.result[] | select(.metric.pod as $p | $pods | index($p)) | .value[1] | tonumber]
     | if length == 0 then "n/a" else ((max - min) / (add / length) * 100 | round | tostring + "%") end' \
    "$OUT/run-$i-requests.json")
  k6p99=$(grep -m1 'http_req_duration' "$OUT/run-$i-k6.txt" | grep -o 'p(99)=[^ ]*' | cut -d= -f2 || echo n/a)

  echo "| $i | $counts | $skew | $conns | $p99s | ${k6p99:-n/a} |" | tee -a "$OUT/table.md"

  # Per-pod detail: how concentrated traffic is on individual connections, and CPU throttling.
  prom_query "callee_connection_requests" "$at" > "$OUT/run-$i-per-connection.json"
  prom_query "sum by (pod) (increase(callee_cpu_throttled_periods_total[${window}s])) / sum by (pod) (increase(callee_cpu_periods_total[${window}s]))" "$at" > "$OUT/run-$i-throttled-ratio.json"
  jq -r --argjson pods "$pods" --slurpfile thr "$OUT/run-$i-throttled-ratio.json" --arg run "$i" '
    ($thr[0].data.result | map({key: .metric.pod, value: (.value[1] | tonumber)}) | from_entries) as $t
    | [.data.result[] | select(.metric.pod as $p | $pods | index($p)) | {pod: .metric.pod, n: (.value[1] | tonumber)}]
    | group_by(.pod)[]
    | (map(.n) | sort | reverse) as $c
    | ($c | add) as $sum
    | "| \($run) | \(.[0].pod) | \($sum) | \($c | map(select(. > 0)) | length) of \($c | length) | "
      + (if $sum > 0 then ($c[0] / $sum * 100 | round | tostring) + "%" else "n/a" end)
      + " | " + (($t[.[0].pod] // null) | if . == null then "n/a" else (. * 100 | round | tostring) + "%" end) + " |"
  ' "$OUT/run-$i-per-connection.json" >> "$OUT/detail.md"
}

finish_s0() {
  {
    echo "| run | requests per callee pod | skew (max-min)/mean | open connections per pod | handler p99 per pod (ms) | k6 p99 |"
    echo "|---|---|---:|---|---|---|"
    cat "$OUT/table.md"
    echo
    echo "| run | callee pod | /work requests | connections used | busiest connection share | throttled periods |"
    echo "|---|---|---:|---|---:|---:|"
    cat "$OUT/detail.md"
  } > "$OUT/summary.md"
  rm -f "$OUT/table.md" "$OUT/detail.md"
}

run_spike() {
  local i=$1 dir="$OUT/run-$i"
  local base=${BASE_RATE:-200} spike=${SPIKE_RATE:-600} base_s=${BASE_SECONDS:-60} spike_s=${SPIKE_SECONDS:-180} tail_s=${TAIL_SECONDS:-30}
  mkdir -p "$dir"
  echo "== $SCENARIO run $i/$RUNS (base=$base spike=$spike ${base_s}s/${spike_s}s/${tail_s}s)"

  # Reset to the starting shape: HPA gone, 2 callee pods, fresh pools, then the HPA back.
  kubectl delete hpa callee --ignore-not-found >/dev/null
  kubectl scale deploy/callee --replicas=2 >/dev/null
  kubectl rollout restart deploy/callee deploy/caller >/dev/null
  wait_apps_ready
  kubectl apply -k "$MANIFESTS" >/dev/null
  # Do not start until the HPA can see CPU, or its warm-up would count as reaction time.
  for _ in $(seq 1 60); do
    [ -n "$(kubectl get hpa callee -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2>/dev/null)" ] && break
    sleep 3
  done

  # Timeline: HPA desired/current replicas and Ready callee pods, every 2 s.
  ( while true; do
      printf '%s,%s,%s\n' "$(date +%s)" \
        "$(kubectl get hpa callee -o jsonpath='{.status.desiredReplicas},{.status.currentReplicas}' 2>/dev/null)" \
        "$(kubectl get pods -l app=callee -o json | jq '[.items[] | select(.metadata.deletionTimestamp == null)
            | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length')"
      sleep 2
    done ) > "$dir/timeline.csv" &
  TL=$!

  run_k6 spike.js "BASE_RATE=$base" "SPIKE_RATE=$spike" "BASE_SECONDS=$base_s" "SPIKE_SECONDS=$spike_s" "TAIL_SECONDS=$tail_s"
  sleep 10
  kill $TL 2>/dev/null || true
  TL=

  kubectl logs job/k6 > "$dir/k6.txt"
  kubectl get pods -l app=callee -o json > "$dir/pods.json"
  printf '{"k6_start": %s, "k6_end": %s, "base_s": %s, "spike_s": %s, "tail_s": %s}\n' \
    "$K6_START" "$K6_END" "$base_s" "$spike_s" "$tail_s" > "$dir/meta.json"
  local from=$((K6_START - 10)) to=$((K6_END + 10))
  prom_range "sum by (pod) (rate(callee_request_seconds_count[15s]))" "$from" "$to" > "$dir/rps.json"
  prom_range "histogram_quantile(0.99, sum by (le) (rate(caller_request_seconds_bucket[15s])))" "$from" "$to" > "$dir/caller-p99.json"
  prom_range "sum by (pod) (rate(callee_cpu_throttled_periods_total[15s])) / sum by (pod) (rate(callee_cpu_periods_total[15s]))" "$from" "$to" > "$dir/throttled.json"

  python3 analysis/s1_summary.py "$dir" | tee "$dir/summary.md"
}

for i in $(seq 1 "$RUNS"); do
  if [ "$SCENARIO" = s0 ]; then run_s0 "$i"; else run_spike "$i"; fi
done
if [ "$SCENARIO" = s0 ]; then finish_s0; else cat "$OUT"/run-*/summary.md > "$OUT/summary.md"; fi
cat "$OUT/summary.md"
echo "Results: $OUT"
