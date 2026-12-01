#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2026 Mirantis, Inc.
# SPDX-License-Identifier: Apache-2.0

# Kubernetes AI Conformance suite (kubernetes-sigs/ai-conformance) against the
# cluster described by a cluster.env. See README.md and ../README.md.

set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/common.sh
. "$HERE/../../lib/common.sh"

print_usage() {
  cat <<USAGE
Usage: $0 --cluster-env FILE --out DIR [--suite-sha SHA] [--cache DIR]
       $0 --fetch-only --cache DIR [--suite-sha SHA]

--fetch-only downloads everything the run needs from the network (suite source,
Go modules, gotestsum, release manifests, Helm charts) into the cache, with
retries, and exits; run.sh calls it before provisioning so a download failure
costs no cluster. A run with --cache reuses the cache and installs only from it.

Ensures a GPU is allocatable on every node in GPU_NODES (installs the NVIDIA GPU
Operator only if it is not), installs the test prerequisites (cert-manager,
Kubeflow Trainer, Kueue, Gateway API + agentgateway, kube-prometheus-stack,
prometheus-adapter), runs the suite and writes
  DIR/submission/{junit.xml,results.json,e2e.log}
  DIR/debug/{suite.json,suite-args.txt,helm-values/,cluster-state/}

Environment: GPU_READY_TIMEOUT seconds to wait for nvidia.com/gpu (default 1200)
             SUITE_TIMEOUT go test -timeout (default 75m, as the suite's README advises)
USAGE
}

CLUSTER_ENV=''
OUT=''
SUITE_SHA_OVERRIDE=''
CACHE=''
FETCH_ONLY=n

while [ $# -gt 0 ]; do
  case "$1" in
  --cluster-env) CLUSTER_ENV=$2; shift 2 ;;
  --out) OUT=$2; shift 2 ;;
  --suite-sha) SUITE_SHA_OVERRIDE=$2; shift 2 ;;
  --cache) CACHE=$2; shift 2 ;;
  --fetch-only) FETCH_ONLY=y; shift ;;
  -h | --help) print_usage; exit 0 ;;
  *) echo "Unknown argument: $1" >&2; print_usage >&2; exit 2 ;;
  esac
done

require_tools helm go jq git curl
load_versions
[ -z "$SUITE_SHA_OVERRIDE" ] || SUITE_SHA=$SUITE_SHA_OVERRIDE
WORK=$(mktemp -d)
CACHE=${CACHE:-$WORK/cache}
mkdir -p "$CACHE"
CACHE=$(cd "$CACHE" && pwd)

if [ "$FETCH_ONLY" = n ]; then
  [ -n "$CLUSTER_ENV" ] && [ -f "$CLUSTER_ENV" ] || die '--cluster-env FILE is required' 2
  [ -n "$OUT" ] || die '--out DIR is required' 2
  require_tools kubectl
  # shellcheck source=/dev/null
  . "$CLUSTER_ENV"
  : "${KUBECONFIG:?cluster.env must set KUBECONFIG}"
  : "${GPU_NODE:?cluster.env must set GPU_NODE for the ai suite}"
  # Optional keys: every GPU node (default: GPU_NODE alone) and a sandboxed RuntimeClass.
  read -r -a GPU_NODE_LIST <<<"${GPU_NODES:-$GPU_NODE}"
  SANDBOX_RUNTIME_CLASS=${SANDBOX_RUNTIME_CLASS:-}
  export KUBECONFIG
fi

GPU_READY_TIMEOUT=${GPU_READY_TIMEOUT:-1200}
SUITE_TIMEOUT=${SUITE_TIMEOUT:-75m}
GANG_NAMESPACE=ai-conformance-gang-scheduling
GANG_QUEUE=e2e-lq
GATEWAY_CLASS=agentgateway-clusterip
HPA_METRIC=ai_conformance_hpa_queue_depth
SUBMISSION="$OUT/submission"
DEBUG="$OUT/debug"
GPU_OPERATOR_STATE=''
SUITE_RC=''
SUITE_ARGS=()

[ "$FETCH_ONLY" = y ] || mkdir -p "$SUBMISSION" "$DEBUG"

collect_suite_state() {
  local dir="$DEBUG/cluster-state"
  mkdir -p "$dir"
  local k="kubectl --request-timeout=30s"
  $k -n gpu-operator get pods -o wide >"$dir/gpu-operator-pods.txt" 2>&1 || true
  $k get clusterqueue,localqueue,resourceflavor -A >"$dir/kueue-objects.txt" 2>&1 || true
  $k -n "$GANG_NAMESPACE" get jobs,pods -o wide >"$dir/gang-namespace.txt" 2>&1 || true
  $k get runtimeclass,gatewayclass >"$dir/classes.txt" 2>&1 || true
  $k get apiservice v1beta1.custom.metrics.k8s.io >"$dir/custom-metrics-apiservice.txt" 2>&1 || true
  local ns
  for ns in cert-manager kubeflow-system kueue-system agentgateway-system monitoring; do
    $k -n "$ns" get pods -o wide >"$dir/$ns-pods.txt" 2>&1 || true
  done
  # Driver, toolkit, device plugin and validator logs: the only way to explain a
  # GPU that never became (or stopped being) allocatable once the VMs are gone.
  local pod
  mkdir -p "$dir/gpu-operator-logs"
  for pod in $($k -n gpu-operator get pods -o name 2>/dev/null | grep -E 'driver|toolkit|device-plugin|validator|gpu-operator-[a-z0-9]+-' ); do
    $k -n gpu-operator describe "$pod" >"$dir/gpu-operator-logs/${pod#pod/}.describe.txt" 2>&1 || true
    $k -n gpu-operator logs "$pod" --all-containers --tail=500 >"$dir/gpu-operator-logs/${pod#pod/}.log" 2>&1 || true
    $k -n gpu-operator logs "$pod" --all-containers --previous --tail=200 >"$dir/gpu-operator-logs/${pod#pod/}.previous.log" 2>/dev/null || rm -f "$dir/gpu-operator-logs/${pod#pod/}.previous.log"
  done
}

on_exit() {
  local rc=$1
  trap - EXIT
  set +e
  stage_abort "$rc"
  [ "$FETCH_ONLY" = y ] || collect_suite_state
  rm -rf "$WORK"
  exit "$rc"
}
trap 'on_exit $?' EXIT

# gpu_capacity_is_one — every GPU node has exactly one allocatable nvidia.com/gpu
gpu_capacity_is_one() {
  local node
  for node in "${GPU_NODE_LIST[@]}"; do
    [ "$(kubectl get node "$node" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}' 2>/dev/null)" = 1 ] || return 1
  done
}

# The validator pod only becomes Ready once driver, toolkit, device plugin and a
# CUDA workload have all been checked on the node; one per GPU node.
gpu_validator_ready() {
  local ready
  ready=$(kubectl -n gpu-operator get pods -l app=nvidia-operator-validator \
    -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null | grep -c True)
  [ "$ready" -ge "${#GPU_NODE_LIST[@]}" ]
}

# gpu_stable [validator] — allocatable can flap while the driver pod restarts;
# require it to hold for 30 s. With "validator", also require the operator's
# validator pod to stay Ready (only meaningful when this suite installed the operator).
gpu_stable() {
  local i
  for i in 1 2 3; do
    gpu_capacity_is_one || return 1
    [ "${1:-}" != validator ] || gpu_validator_ready || return 1
    [ "$i" -eq 3 ] || sleep 15
  done
}

ensure_gpu() {
  if gpu_capacity_is_one; then
    GPU_OPERATOR_STATE=preexisting
    log "nvidia.com/gpu already allocatable on ${GPU_NODE_LIST[*]}; skipping GPU Operator install"
    gpu_stable || die "nvidia.com/gpu on ${GPU_NODE_LIST[*]} is allocatable but not stable"
    return 0
  fi
  GPU_OPERATOR_STATE=installed
  mkdir -p "$DEBUG/helm-values"
  cp "$HERE/manifests/gpu-operator-values.yaml" "$DEBUG/helm-values/"
  helm_install gpu-operator "$CACHE/charts/gpu-operator" -n gpu-operator --create-namespace \
    -f "$HERE/manifests/gpu-operator-values.yaml"
  wait_for "$GPU_READY_TIMEOUT" gpu_capacity_is_one
  wait_for 300 gpu_validator_ready
  gpu_stable validator || die "nvidia.com/gpu on ${GPU_NODE_LIST[*]} did not stay allocatable for 30 s after the validator reported Ready"
  kubectl -n gpu-operator get pods -o wide
}

# ---------- downloads ----------
# Everything fetched from the network happens here, with retries, so that a
# transient download error (GitHub release assets have returned HTTP 618 to CI
# runners) fails the run before any cluster exists, not halfway through it.

fetch_file() { # URL FILE
  [ -s "$2" ] || curl --proto '=https' --tlsv1.2 --retry 5 --retry-all-errors --retry-delay 10 -sSfLo "$2" "$1"
}

# Each attempt starts in an empty directory, so a partial download never blocks the next.
pull_chart() { # REF VERSION REPO NAME
  local tmp="$WORK/pull-$4"
  rm -rf "$tmp" && mkdir -p "$tmp"
  helm pull "$1" --version "$2" ${3:+--repo "$3"} --untar --untardir "$tmp" && mv "$tmp/$4" "$CACHE/charts/$4"
}

fetch_chart() { # CHART_REF VERSION [REPO_URL] — unpacked into $CACHE/charts/<name>
  local name=${1##*/}
  [ -d "$CACHE/charts/$name" ] || retry 5 20 pull_chart "$1" "$2" "${3:-}" "$name"
}

clone_suite() { # DIR
  rm -rf "$1.tmp"
  git clone -q https://github.com/kubernetes-sigs/ai-conformance "$1.tmp" && mv "$1.tmp" "$1"
}

fetch_suite() {
  local dir="$CACHE/ai-conformance"
  [ -d "$dir/.git" ] || retry 5 20 clone_suite "$dir"
  git -C "$dir" checkout -q "$SUITE_SHA"
  # Compiling the test binary downloads every module the run needs.
  (cd "$dir" && retry 5 20 go test -c -o /dev/null ./test)
  [ -x "$CACHE/bin/gotestsum" ] || GOBIN="$CACHE/bin" retry 5 20 go install "gotest.tools/gotestsum@$GOTESTSUM_VERSION"
}

fetch_deps() {
  mkdir -p "$CACHE/manifests" "$CACHE/charts"
  fetch_suite
  fetch_file "https://github.com/cert-manager/cert-manager/releases/download/$CERT_MANAGER_VERSION/cert-manager.yaml" "$CACHE/manifests/cert-manager.yaml"
  fetch_file "https://github.com/kubernetes-sigs/kueue/releases/download/$KUEUE_VERSION/manifests.yaml" "$CACHE/manifests/kueue.yaml"
  fetch_file "https://github.com/kubernetes-sigs/gateway-api/releases/download/$GATEWAY_API_VERSION/standard-install.yaml" "$CACHE/manifests/gateway-api.yaml"
  fetch_chart gpu-operator "$GPU_OPERATOR_VERSION" https://helm.ngc.nvidia.com/nvidia
  fetch_chart oci://ghcr.io/kubeflow/charts/kubeflow-trainer "$KUBEFLOW_TRAINER_VERSION"
  fetch_chart oci://cr.agentgateway.dev/charts/agentgateway-crds "$AGENTGATEWAY_VERSION"
  fetch_chart oci://cr.agentgateway.dev/charts/agentgateway "$AGENTGATEWAY_VERSION"
  fetch_chart kube-prometheus-stack "$KUBE_PROMETHEUS_STACK_VERSION" https://prometheus-community.github.io/helm-charts
  fetch_chart prometheus-adapter "$PROMETHEUS_ADAPTER_VERSION" https://prometheus-community.github.io/helm-charts
  du -sh "$CACHE/manifests" "$CACHE/charts"/*
}

# apply_manifest NAME — kubectl apply --server-side a manifest fetched into the cache
apply_manifest() {
  kubectl apply --server-side --force-conflicts -f "$CACHE/manifests/$1.yaml" >/dev/null
}

# helm_install RELEASE CHART_DIR ARGS... — helm upgrade --install from the cache,
# logging one status line.
helm_install() {
  local release=$1
  helm upgrade --install "$@" -o json | jq -r --arg r "$release" '$r + " " + .info.status'
}

# Prerequisites of the newer tests, as in the suite's test/e2e/setup.d. Each one
# adds the go test flags that enable its test to SUITE_ARGS.

install_cert_manager() {
  apply_manifest cert-manager
  kubectl -n cert-manager rollout status deployment cert-manager-webhook --timeout=5m
}

# TestRobustCRDControllerOperation (its -operator default is kubeflow-trainer).
# Installed before Kueue: if Kueue starts before the TrainJob CRD exists, its
# TrainJob webhook rejects every TrainJob (see the suite's 40-kubeflow-trainer.sh).
install_kubeflow_trainer() {
  helm_install kubeflow-trainer "$CACHE/charts/kubeflow-trainer" -n kubeflow-system --create-namespace \
    --set runtimes.defaultEnabled=true --wait --timeout 10m
  kubectl get crd trainjobs.trainer.kubeflow.org >/dev/null
  kubectl get clustertrainingruntime torch-distributed >/dev/null
}

kueue_active() {
  kubectl get clusterqueue e2e-cq -o jsonpath='{.status.conditions[?(@.type=="Active")].status}' 2>/dev/null | grep -q True
}

install_kueue() {
  apply_manifest kueue
  kubectl -n kueue-system rollout status deployment kueue-controller-manager --timeout=5m
  wait_for 120 kubectl apply -f "$HERE/manifests/kueue-objects.yaml"
  wait_for 120 kueue_active
  SUITE_ARGS+=(-gang-scheduler-name=kueue -gang-scheduler-namespace="$GANG_NAMESPACE"
    -gang-job-labels="kueue.x-k8s.io/queue-name=$GANG_QUEUE")
}

gateway_class_accepted() {
  kubectl wait --for=condition=Accepted "gatewayclass/$GATEWAY_CLASS" --timeout=10s >/dev/null 2>&1
}

# TestGatewayAPIInference.
install_gateway() {
  apply_manifest gateway-api
  helm_install agentgateway-crds "$CACHE/charts/agentgateway-crds" -n agentgateway-system --create-namespace
  helm_install agentgateway "$CACHE/charts/agentgateway" -n agentgateway-system --wait --timeout 10m
  wait_for 120 kubectl apply -f "$HERE/manifests/gateway-class.yaml"
  wait_for 300 gateway_class_accepted
  SUITE_ARGS+=(-gateway-api-class="$GATEWAY_CLASS")
}

# TestAIServiceMetrics, and with two or more GPUs TestHPAAutoscaling (it holds
# two accelerators at once).
install_monitoring() {
  local gpus
  mkdir -p "$DEBUG/helm-values"
  cp "$HERE/manifests/kube-prometheus-stack-values.yaml" "$HERE/manifests/prometheus-adapter-values.yaml" "$DEBUG/helm-values/"
  helm_install kube-prometheus-stack "$CACHE/charts/kube-prometheus-stack" -n monitoring --create-namespace \
    -f "$HERE/manifests/kube-prometheus-stack-values.yaml" --wait --timeout 10m
  kubectl -n monitoring wait --for=condition=Available prometheus --all --timeout=5m
  SUITE_ARGS+=(-service-metrics-prometheus-service=monitoring/prometheus-operated:9090
    -service-metrics-scrape-labels=release=kube-prometheus-stack)
  kubectl apply -f "$HERE/manifests/hpa-podmonitor.yaml"
  helm_install prometheus-adapter "$CACHE/charts/prometheus-adapter" -n monitoring \
    -f "$HERE/manifests/prometheus-adapter-values.yaml" --wait --timeout 10m
  kubectl wait apiservice/v1beta1.custom.metrics.k8s.io --for=condition=Available --timeout=5m
  gpus=$(kubectl get nodes -o json | jq '[.items[].status.allocatable["nvidia.com/gpu"] // "0" | tonumber] | add')
  if [ "$gpus" -ge 2 ]; then
    SUITE_ARGS+=(-hpa-custom-metric-name="$HPA_METRIC")
  else
    log "only $gpus allocatable nvidia.com/gpu; TestHPAAutoscaling needs 2 and will be skipped"
  fi
}

# TestAcceleratorPerformanceMetrics: the DCGM exporter the GPU Operator deploys.
# TestWorkloadSandboxing: the RuntimeClass the provisioner set up, if any.
discover_exporters() {
  local svc
  svc=$(kubectl get svc -A -l app=nvidia-dcgm-exporter -o json | jq -r '.items[0] // empty | "\(.metadata.namespace) \(.metadata.name)"')
  if [ -n "$svc" ]; then
    SUITE_ARGS+=(-accelerator-metrics-namespace="${svc% *}" -accelerator-metrics-service-name="${svc#* }")
  else
    log "no DCGM exporter Service (label app=nvidia-dcgm-exporter); TestAcceleratorPerformanceMetrics will be skipped"
  fi
  if [ -n "$SANDBOX_RUNTIME_CLASS" ]; then
    kubectl get runtimeclass "$SANDBOX_RUNTIME_CLASS" >/dev/null || die "RuntimeClass $SANDBOX_RUNTIME_CLASS from cluster.env does not exist"
    SUITE_ARGS+=(-sandbox-runtime-class="$SANDBOX_RUNTIME_CLASS")
  fi
}

run_suite() {
  SUITE_SHA=$(git -C "$CACHE/ai-conformance" rev-parse HEAD)
  # -autoscaler-node-pool-label is left unset: the autoscaling test is skipped.
  printf '%s\n' "${SUITE_ARGS[@]}" >"$DEBUG/suite-args.txt"
  (
    cd "$CACHE/ai-conformance"
    "$CACHE/bin/gotestsum" \
      --junitfile "$SUBMISSION/junit.xml" --jsonfile "$SUBMISSION/results.json" --format standard-verbose -- \
      ./test -v -timeout "$SUITE_TIMEOUT" \
      -kubeconfig="$KUBECONFIG" \
      -accelerator-type=nvidia \
      -allocation-mode=auto \
      "${SUITE_ARGS[@]}" \
      2>&1 | tee "$SUBMISSION/e2e.log" | { grep -E '^(=== RUN|--- (PASS|FAIL|SKIP)|PASS|FAIL|ok|DONE)' || true; }
    exit "${PIPESTATUS[0]}"
  ) || SUITE_RC=$?
  SUITE_RC=${SUITE_RC:-0}
  return "$SUITE_RC"
}

write_suite_json() {
  local driver tests
  driver=$(kubectl -n gpu-operator exec ds/nvidia-driver-daemonset -- \
    nvidia-smi --query-gpu=driver_version,name --format=csv,noheader 2>/dev/null || echo 'unknown,unknown')
  tests='{}'
  if [ -f "$SUBMISSION/e2e.log" ]; then
    tests=$({ grep -E '^--- (PASS|FAIL|SKIP): Test[A-Za-z]+ ' "$SUBMISSION/e2e.log" || true; } |
      awk '{sub(":", "", $2); print $3 "\t" $2}' | sort -u |
      jq -R -n '[inputs | split("\t") | {key: .[0], value: .[1]}] | from_entries')
  fi
  jq -n \
    --arg suite "$SUITE_SHA" \
    --arg gpu_state "$GPU_OPERATOR_STATE" --arg gpu_operator "$GPU_OPERATOR_VERSION" \
    --arg kueue "$KUEUE_VERSION" --arg gotestsum "$GOTESTSUM_VERSION" \
    --argjson prerequisites "$(jq -n --arg cert_manager "$CERT_MANAGER_VERSION" \
      --arg kubeflow_trainer "$KUBEFLOW_TRAINER_VERSION" --arg gateway_api "$GATEWAY_API_VERSION" \
      --arg agentgateway "$AGENTGATEWAY_VERSION" --arg kube_prometheus_stack "$KUBE_PROMETHEUS_STACK_VERSION" \
      --arg prometheus_adapter "$PROMETHEUS_ADAPTER_VERSION" '$ARGS.named')" \
    --argjson args "$(jq -n '$ARGS.positional' --args -- "${SUITE_ARGS[@]}")" \
    --arg sandbox "$SANDBOX_RUNTIME_CLASS" --argjson gpu_nodes "${#GPU_NODE_LIST[@]}" \
    --arg driver "${driver%%,*}" --arg gpu "$(echo "${driver#*,}" | xargs)" \
    --argjson rc "${SUITE_RC:-1}" --argjson tests "$tests" \
    '{
      program: "k8s-ai-conformance",
      suite: {repo: "https://github.com/kubernetes-sigs/ai-conformance", sha: $suite},
      gpu_operator: {state: $gpu_state, chart: $gpu_operator}, kueue: $kueue, gotestsum: $gotestsum,
      prerequisites: $prerequisites, suite_args: $args,
      nvidia_driver: $driver, gpu: $gpu, gpu_nodes: $gpu_nodes, allocation_mode: "device-plugin",
      sandbox_runtime_class: (if $sandbox == "" then null else $sandbox end),
      exit_code: $rc, tests: $tests
    }' >"$DEBUG/suite.json"
  cat "$DEBUG/suite.json"
}

stage ai-fetch fetch_deps
[ "$FETCH_ONLY" = n ] || exit 0
stage ai-ensure-gpu ensure_gpu
stage ai-cert-manager install_cert_manager
stage ai-kubeflow-trainer install_kubeflow_trainer
stage ai-kueue install_kueue
stage ai-gateway install_gateway
stage ai-monitoring install_monitoring
stage ai-discover discover_exporters
stage ai-suite run_suite || true
stage ai-suite-json write_suite_json
[ "$SUITE_RC" -eq 0 ] || exit 1
