# provision/k0s

Azure VMs plus [k0sctl](https://github.com/k0sproject/k0sctl).

`up`: resource group, VNet, NSG, a controller (`controller+worker`) and two NVIDIA T4 workers with fixed private IPs, route table for pod CIDRs, kernel headers on the workers (the NVIDIA driver is built against the running kernel), gVisor on every node, `k0sctl apply` with a templated config, telemetry disabled, and a `gvisor` `RuntimeClass`. Writes `cluster.env` with `GPU_NODE` set to the first worker, `GPU_NODES` to both and `SANDBOX_RUNTIME_CLASS=gvisor`.

Two GPU workers because the HPA test (`TestHPAAutoscaling`) holds two accelerators at once, and NCasT4_v3 sizes below 64 vCPUs have one GPU each. `GPU_WORKERS=1` gives the older single-worker shape; the suite then skips that test.

gVisor follows the k0s documentation ([Using gVisor](https://docs.k0sproject.io/stable/runtime/#using-gvisor)): before k0s starts, the gVisor release `GVISOR_RELEASE` from `versions.env` (`runsc`, `containerd-shim-runsc-v1`, `gvisor-bin/`) is unpacked into `/usr/local/bin` and `/etc/k0s/containerd.d/gvisor.toml` adds the `runsc` runtime to k0s's containerd. After `k0sctl apply`, the `gvisor` `RuntimeClass` maps to handler `runsc`.

`down`: `az group delete --no-wait` on `conformance-k0s-<run-id>`.

`deps`: k0sctl at the version in `versions.env`.

`--version` selects what gets installed:

| Value | Source | k0sctl |
|---|---|---|
| `main` (default in the pipeline) | `k0s-linux-amd64` built from k0s `main`: `$K0S_BINARY` when the workflow built it, otherwise the artifact of the latest green main build, fetched with `gh` | `uploadBinary: true` + `k0sBinaryPath`; version read from the controller after apply |
| `stable` | `docs.k0sproject.io/stable.txt` | `spec.k0s.version` |
| `vX.Y.Z+k0s.N` | that release | `spec.k0s.version` |
| a file path | that linux/amd64 binary | as `main` |

Only the `gpu` profile exists; k0s Kubernetes conformance is run by the k0s project itself.
