#!/usr/bin/env bash
# Submit the Mantis loop as a chia job so its driver logs show in the dashboard
# (http://localhost:8265). Running `python mantis_loop.py` directly also works for
# debugging but registers a DRIVER job the dashboard doesn't capture.
#
#   ./run.sh                       # full loop with config.py defaults
#   ./run.sh --max-iters 1         # one pass
#   ./run.sh --stages architecture,threat_model,plan,researcher,dedupe
#   ./run.sh --dry-run             # print the plan and exit (no cluster work)
set -euo pipefail
cd "$(dirname "$0")"

PY="${MANTIS_LOOP_PY:-python}"
CHIA="${MANTIS_LOOP_CHIA:-chia}"

# --dry-run needs no cluster; run it locally.
if [[ " $* " == *" --dry-run "* ]]; then
    exec "$PY" mantis_loop.py "$@"
fi

# Ship this shell's MANTIS_* config with the job: a long-lived Ray head keeps
# the env it started with, and the driver would otherwise inherit that instead.
# RAY_OVERRIDE_JOB_RUNTIME_ENV lets the driver's ray.init() re-declare these same
# MANTIS_* env_vars (to propagate them to workers) without Ray erroring on the
# duplicate keys between the job- and driver-level runtime envs.
RTE="$("$PY" - <<'PYEOF'
import json, os
env = {k: v for k, v in os.environ.items() if k.startswith("MANTIS_")}
env["RAY_OVERRIDE_JOB_RUNTIME_ENV"] = "1"
print(json.dumps({"env_vars": env}))
PYEOF
)"
exec "$CHIA" job submit --working-dir . --runtime-env-json "$RTE" -- "$PY" mantis_loop.py "$@"
