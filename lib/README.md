# lib

Shell helpers sourced by `run.sh`, every provisioner and every suite.

`common.sh`: `log`, `die`, `load_versions`, `stage` (runs a function, records name, seconds and exit code to `debug/timings.csv`), `wait_for` (poll with timeout), `retry` (fixed number of attempts, for downloads), `require_tools`, `write_env`, `timings_json`, `api_reachable`, `collect_cluster_state`.

Nothing here may know about a specific product or suite.
