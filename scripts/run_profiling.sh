#!/usr/bin/env bash
# Runs on the VM (k3s): rebuilds every profiling table and plot from the
# deployed Kubernetes pipeline. Nothing is changed by hand: every
# variant / batch / replica / core setting is applied with kubectl from
# profiling/k8s_profile.py. Safe to re-run: finished points are skipped.
#
#   bash scripts/run_profiling.sh                    # all steps, in order
#   bash scripts/run_profiling.sh stages e2e plots   # only these steps
#
# Steps:
#   slices     build the dev/test slices (data/eval_slices/) if missing
#   registry   start MinIO, export ONNX / static INT8 / Faster R-CNN, register all variants
#   offline    test-slice accuracy for every detector x tracker + baseline + gold input
#   image      build the serving image and import it into k3s
#   deploy     apply k8s manifests (pipeline + Prometheus + Grafana) and restart the stages
#   preflight  ~10 min: every variant loads in a 1-core pod, answers, and is not CPU-throttled
#   calibrate  L0, SLO = 2 x L0, T0, target = 4 x T0  -> results/sla.json
#   stages     per-stage sweep                            -> results/profiling/stage_profile.csv
#   e2e        end-to-end configs at 1 x T0 and 4 x T0    -> results/profiling/end_to_end*.csv
#   plots      the three required plots                   -> results/plots/
#   restore    put the deployment back to the manifest defaults
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
PIPE="$ROOT/pipeline"
PY="${PYTHON:-$ROOT/.venv/bin/python3}"
export PYTHONPATH="$ROOT:$PIPE"
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
export MPLCONFIGDIR="${MPLCONFIGDIR:-$ROOT/results/.mpl}"
mkdir -p results/profiling results/plots "$MPLCONFIGDIR"

LOG="results/profiling/run_k8s_$(date +%Y%m%d_%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

STEPS=("$@")
if [[ ${#STEPS[@]} -eq 0 ]]; then
  STEPS=(slices registry offline image deploy preflight calibrate stages e2e plots restore)
fi
want() { local s; for s in "${STEPS[@]}"; do [[ "$s" == "$1" ]] && return 0; done; return 1; }
banner() { echo; echo "==== $(date '+%F %T')  $*"; }
NS=mot17

# deployment/kubernetes/pipeline.yaml as applied on THIS VM: MinIO at this VM's private IP (pods reach the
# docker-compose MinIO through it) and MOT17 mounted from this checkout.
apply_pipeline() {
  local ip
  ip="$(hostname -I | awk '{print $1}')"
  sed -e "s|value: \"[0-9.]*:19000\"|value: \"${ip}:19000\"|" \
      -e "s|path: .*/MOT17$|path: ${ROOT}/data/MOT17|" \
      deployment/kubernetes/pipeline.yaml | kubectl apply -f -
}

banner "steps: ${STEPS[*]}   log: $LOG"
FREE_GB=$(df --output=avail -BG / | tail -1 | tr -dc '0-9')
echo "free disk: ${FREE_GB} GB"
if (( FREE_GB < 4 )); then
  echo "less than 4 GB free on /; free space first (docker image prune -f)"; exit 1
fi

if want slices; then
  banner "slices"
  if [[ -d data/eval_slices/MOT17_test/train && -d data/eval_slices/MOT17_development/train ]]; then
    echo "slices already built"
  else
    (cd "$PIPE" && "$PY" build_slices.py)
  fi
fi

if want registry; then
  banner "registry (MinIO + variants)"
  docker compose up -d minio
  for _ in $(seq 1 30); do
    curl -sf http://127.0.0.1:19000/minio/health/live >/dev/null && break
    sleep 2
  done
  (cd "$PIPE" && "$PY" register_variants.py --device cpu)
fi

if want offline; then
  banner "offline accuracy on the test slice"
  (cd "$PIPE" && "$PY" offline_accuracy.py)
fi

if want image; then
  banner "serving image -> k3s"
  docker build -f services/Dockerfile -t mot17-serve:local .
  docker save mot17-serve:local | sudo k3s ctr images import -
fi

if want deploy; then
  banner "deploy"
  apply_pipeline
  sed -e "s|NODE_IP|$(hostname -I | awk '{print $1}')|g" deployment/kubernetes/monitoring.yaml | kubectl apply -f -
  kubectl -n "$NS" rollout restart deployment/prometheus deployment/grafana
  kubectl -n "$NS" rollout restart deployment/detect-640 deployment/evaluate deployment/gateway statefulset/track
  for w in deployment/detect-640 statefulset/track deployment/evaluate deployment/gateway; do
    kubectl -n "$NS" rollout status "$w" --timeout=600s
  done
  kubectl -n "$NS" get pods
fi

if want preflight; then
  banner "preflight (every variant in a 1-core pod)"
  "$PY" -m profiling.k8s_profile preflight
fi

if want calibrate; then
  banner "SLO calibration"
  "$PY" -m profiling.k8s_profile calibrate
fi

if want stages; then
  banner "per-stage sweep"
  "$PY" -m profiling.k8s_profile stages --resume
fi

if want e2e; then
  banner "end-to-end"
  "$PY" -m profiling.k8s_profile e2e --resume
fi

if want plots; then
  banner "plots"
  "$PY" -m profiling.k8s_plots --profile results/profiling --out results/plots \
    || echo "PLOTS FAILED (results are safe; re-run: bash scripts/run_profiling.sh plots)"
fi

if want restore; then
  banner "restore manifest defaults"
  # The sweep patched env / resources / replicas; recreate the two stages from the manifest.
  kubectl -n "$NS" delete deployment/detect deployment/detect-640 deployment/detect-1280 statefulset/track --ignore-not-found --wait=true
  apply_pipeline
  kubectl -n "$NS" rollout status deployment/detect-640 --timeout=600s
  kubectl -n "$NS" rollout status statefulset/track --timeout=600s
fi

banner "done"
echo "  SLO     results/sla.json"
echo "  stages  results/profiling/stage_profile.csv"
echo "  e2e     results/profiling/end_to_end.csv  (+ end_to_end_all_loads.csv, end_to_end_summary.json)"
echo "  plots   results/plots/"
echo "  offline results/accuracy/test_slice/"
echo "  log     $LOG"
