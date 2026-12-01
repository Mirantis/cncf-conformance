# suite/ai

Kubernetes AI Conformance, tested with [kubernetes-sigs/ai-conformance](https://github.com/kubernetes-sigs/ai-conformance) at the commit pinned in `versions.env`.

Stages:

0. Fetch (`--fetch-only`, run by `run.sh` before provisioning; skipped for anything already in the cache): the suite source at `SUITE_SHA` and its Go modules, gotestsum, the cert-manager, Kueue and Gateway API release manifests, and the Helm charts (GPU Operator, Kubeflow Trainer, agentgateway, kube-prometheus-stack, prometheus-adapter) unpacked into the cache. Each download is retried (`retry` in `lib/common.sh`, `curl --retry`); GitHub release downloads from CI runners do fail transiently (HTTP 618 has been seen). Nothing after this stage downloads a manifest or a chart.
1. Ensure a GPU: skip when `nvidia.com/gpu` is already allocatable on every node in `GPU_NODES` (default: `GPU_NODE`), otherwise install the NVIDIA GPU Operator with `manifests/gpu-operator-values.yaml` and wait for capacity.
2. Install the prerequisites of the suite's tests, as its own [`test/e2e/setup.d`](https://github.com/kubernetes-sigs/ai-conformance/tree/main/test/e2e/setup.d) does, at the versions pinned in `versions.env`:

   | Component | Test | Flags passed |
   |---|---|---|
   | cert-manager | (webhook certificates for the components below) | |
   | Kubeflow Trainer, before Kueue | `TestRobustCRDControllerOperation` | (its default `-operator=kubeflow-trainer`) |
   | Kueue + `manifests/kueue-objects.yaml` | `TestGangScheduling` | `-gang-scheduler-name`, `-gang-scheduler-namespace`, `-gang-job-labels` |
   | Gateway API CRDs, agentgateway + `manifests/gateway-class.yaml` (ClusterIP Gateways) | `TestGatewayAPIInference` | `-gateway-api-class` |
   | kube-prometheus-stack (`manifests/kube-prometheus-stack-values.yaml`) | `TestAIServiceMetrics` | `-service-metrics-prometheus-service`, `-service-metrics-scrape-labels` |
   | prometheus-adapter (`manifests/prometheus-adapter-values.yaml`) + `manifests/hpa-podmonitor.yaml` | `TestHPAAutoscaling`, only with two or more allocatable GPUs | `-hpa-custom-metric-name` |
   | the GPU Operator's DCGM exporter (found by label `app=nvidia-dcgm-exporter`) | `TestAcceleratorPerformanceMetrics` | `-accelerator-metrics-namespace`, `-accelerator-metrics-service-name` |
   | the provisioner's `SANDBOX_RUNTIME_CLASS`, if set | `TestWorkloadSandboxing` | `-sandbox-runtime-class` |

3. Run the suite with gotestsum: `-accelerator-type=nvidia -allocation-mode=auto -timeout 75m` plus the flags above (written to `debug/suite-args.txt`); the autoscaler node pool label stays unset.
4. Collect `junit.xml`, `results.json`, `e2e.log` into `submission/`; driver, component versions and flags into `debug/suite.json`.

Expected results on k0s (two T4 workers, gVisor): `TestSecureAcceleratorAccess`, `TestAcceleratorDriverRuntimeManagement`, `TestAcceleratorPerformanceMetrics`, `TestAIServiceMetrics`, `TestGangScheduling`, `TestGatewayAPIInference`, `TestHPAAutoscaling`, `TestRobustCRDControllerOperation` and `TestWorkloadSandboxing` pass; `TestAcceleratorClusterAutoscaling` is skipped (no autoscaled node pool). The suite takes about 16 minutes. With one GPU node `TestHPAAutoscaling` is skipped, and without a sandboxed `RuntimeClass` `TestWorkloadSandboxing` is skipped.
