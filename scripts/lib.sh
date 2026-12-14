# Shared helpers for run-scenario.sh. Expects the current kube context to be the lab cluster.

prom_query() { curl -sf --data-urlencode "query=$1" --data-urlencode "time=$2" localhost:9090/api/v1/query; }
prom_range() {
  curl -sf --data-urlencode "query=$1" --data-urlencode "start=$2" --data-urlencode "end=$3" \
    --data-urlencode "step=${4:-5}" localhost:9090/api/v1/query_range
}

start_port_forward() {
  kubectl port-forward svc/prometheus 9090:9090 >/dev/null 2>&1 &
  PF=$!
  trap 'kill $PF 2>/dev/null || true; [ -n "${TL:-}" ] && kill $TL 2>/dev/null || true' EXIT
  for _ in $(seq 1 30); do curl -sf localhost:9090/-/ready >/dev/null && return; sleep 1; done
  echo "prometheus port-forward not ready" >&2
  return 1
}

# metrics-server is needed by the HPA; kind does not ship it.
ensure_metrics_server() {
  kubectl -n kube-system get deploy metrics-server >/dev/null 2>&1 && return
  kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/download/v0.7.2/components.yaml >/dev/null
  # kind kubelets use self-signed certs.
  kubectl -n kube-system patch deploy metrics-server --type=json \
    -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]' >/dev/null
  kubectl -n kube-system rollout status deploy/metrics-server --timeout=180s >/dev/null
}

wait_apps_ready() {
  kubectl rollout status deploy/callee --timeout=180s >/dev/null
  kubectl rollout status deploy/caller --timeout=180s >/dev/null
  # Terminating pods can linger; wait until only the new ones exist.
  kubectl wait --for=delete pod -l app=callee --field-selector=status.phase!=Running --timeout=120s >/dev/null 2>&1 || true
  sleep 15 # let Prometheus discover and scrape the new pods
}

callee_pods_json() {
  kubectl get pods -l app=callee -o json \
    | jq -c '[.items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running") | .metadata.name]'
}

# run_k6 <script.js> [NAME=value ...]; sets K6_START and K6_END (epoch seconds).
run_k6() {
  local script=$1 env_yaml="" kv
  shift
  for kv in "$@"; do env_yaml+="            - { name: ${kv%%=*}, value: \"${kv#*=}\" }"$'\n'; done
  kubectl delete job k6 --ignore-not-found >/dev/null
  kubectl create -f - >/dev/null <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: k6
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: k6
          image: grafana/k6:0.52.0
          imagePullPolicy: IfNotPresent
          args: [run, --quiet, /scripts/$script]
          env:
$env_yaml          resources:
            requests: { cpu: 500m, memory: 256Mi }
            limits: { cpu: "1", memory: 1Gi }
          volumeMounts:
            - { name: scripts, mountPath: /scripts }
      volumes:
        - name: scripts
          configMap: { name: k6-script }
YAML
  kubectl wait --for=condition=Ready pod -l job-name=k6 --timeout=120s >/dev/null
  K6_START=$(date +%s)
  kubectl wait --for=condition=complete job/k6 --timeout=1200s >/dev/null
  K6_END=$(date +%s)
}
