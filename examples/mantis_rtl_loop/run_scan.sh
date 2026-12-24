#!/usr/bin/env bash
# GitHub RTL repo scanner for the Mantis RTL design-bug loop.
#
# Give it a repo (URL or owner/repo) and it runs the full Mantis review loop
# against that repo's Verilog/SystemVerilog, auto-detecting which directories
# hold RTL. Self-contained: it bootstraps its own workspace (the directory
# holding this chia clone) - cloning dv-mantis and creating/updating the shared
# .venv as needed - then preflights docker, OpenShell, and agent credentials
# before spending cluster time.
#
# Usage:
#   ./run_scan.sh <owner/repo | repo-url>          # scan a GitHub repo
#   ./run_scan.sh YosysHQ/picorv32 --commit main   # pin a branch / tag / commit
#   ./run_scan.sh <repo> --review-dirs rtl,src     # skip auto-detect; force dirs
#   ./run_scan.sh <repo> --dry-run                 # print the plan (no cluster)
#   ./run_scan.sh <repo> -y --down                 # no prompt; teardown at the end
#   ./run_scan.sh <repo> --skip-smoke              # skip the sandbox sim smoke test
#
# The repo is the FIRST positional argument. Flags consumed here: --commit,
# --review-dirs, --down, -y/--yes, --skip-smoke, --chia-up. Everything else
# passes through to run.sh -> mantis_loop.py (--max-iters, --stages, --out-dir,
# --no-prepare, --dry-run, ...).
#
# Cluster: by default the loop runs against a host-local Ray head (reused if one
# is already up, else started with the resource counts from cluster.yaml) - no
# SSH needed. Pass --chia-up to orchestrate the docker worker cluster via
# `chia up cluster.yaml` instead (needs SSH to CHIA_HEAD and a worker image).
#
# Env overrides: MANTIS_TARGET_REPO, MANTIS_TARGET_COMMIT, MANTIS_REVIEW_DIRS,
# MANTIS_SANDBOX (openshell|local), DV_MANTIS_SKILLS_DIR, CHIA_HEAD.
set -euo pipefail

LOOP_DIR="$(cd "$(dirname "$0")" && pwd)"
CHIA_SRC="$(cd "$LOOP_DIR/../.." && pwd)"   # the chia repo this script lives in
WS="$(cd "$CHIA_SRC/.." && pwd)"            # workspace: holds chia/, dv-mantis/, .venv/
cd "$LOOP_DIR"

log()  { printf '\033[1;32m[mantis-scan]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[mantis-scan] WARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[mantis-scan] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# ---- sim-env smoke test ------------------------------------------------------
# Probe a throwaway sandbox (same image+policy the loop uses) for the two things
# the sim-executing stages (reproduce, patch) silently die without: a writable
# /dev/null (OpenShell policies can deny it, which breaks anything redirecting
# there and degrades those stages to 0 findings) and a working iverilog+vvp.
# Only warns; never blocks. The probe writes to /tmp, not /dev/null, so a broken
# /dev/null can't corrupt the probe itself.
sandbox_smoke_test() {
  local img="$1" pol="$2" name="mantis-smoke-$$" report=""
  local create_args=(sandbox create --name "$name" --no-tty)
  [[ -n "$img" ]] && create_args+=(--from "$img")
  [[ -n "$pol" ]] && create_args+=(--policy "$pol")
  create_args+=(-- true)
  log "sandbox preflight: probing sim env in a throwaway OpenShell sandbox (builds the image on first run) ..."
  if ! openshell "${create_args[@]}" >/dev/null 2>&1; then
    warn "could not create the smoke-test sandbox; skipping sim preflight (the loop will build/create it itself)."
    return 0
  fi
  report="$(openshell sandbox exec -n "$name" --no-tty -- bash -lc '
      if ( : > /dev/null ) 2>/tmp/dn.err; then echo DEVNULL_OK; else echo DEVNULL_FAIL; fi
      printf "module t; initial \$display(1); endmodule\n" > /tmp/s.v 2>/tmp/w.err
      if iverilog -o /tmp/s.out /tmp/s.v >/tmp/s.log 2>&1 && vvp /tmp/s.out >>/tmp/s.log 2>&1; then echo SIM_OK; else echo SIM_FAIL; fi
  ' 2>/dev/null)"
  openshell sandbox delete "$name" >/dev/null 2>&1 || true
  case "$report" in
    *DEVNULL_FAIL*)
      warn "sandbox /dev/null is NOT writable under policy ${pol:-<none>} - reproduce/patch will degrade to 0 findings."
      warn "  Relax the policy's device handling or run with MANTIS_SANDBOX=local. Proceeding anyway." ;;
    *DEVNULL_OK*) log "sandbox /dev/null writable: OK." ;;
  esac
  case "$report" in
    *SIM_OK*)   log "sandbox sim toolchain (iverilog+vvp): OK." ;;
    *SIM_FAIL*) warn "iverilog/vvp did NOT run in the sandbox - reproduce/patch cannot execute testbenches. Check sandbox/Dockerfile." ;;
    *)          warn "could not determine sandbox sim status (probe returned: ${report:-<none>})." ;;
  esac
}

# ---- repo URL normalization: accept owner/repo shorthand or a full URL -------
normalize_repo_url() {
  local r="$1"
  case "$r" in
    http://*|https://*|git@*|ssh://*) printf '%s' "$r" ;;
    */*) printf 'https://github.com/%s' "$r" ;;
    *)   printf '%s' "$r" ;;
  esac
}

# ---- RTL directory auto-detection --------------------------------------------
# Shallow-clone the target into a throwaway dir and print the top-most dirs
# containing Verilog/SystemVerilog, comma-separated (empty => whole repo).
# Non-zero only if the clone itself fails.
detect_review_dirs() {
  local repo="$1" commit="$2" tmp files dirs
  tmp="$(mktemp -d)"
  # Fall back to the default branch if the ref isn't cloneable (e.g. a bare SHA);
  # layout rarely differs, and detection is only a hint the user can override.
  if ! git clone --quiet --depth 1 ${commit:+--branch "$commit"} "$repo" "$tmp" 2>/dev/null; then
    git clone --quiet --depth 1 "$repo" "$tmp" 2>/dev/null || { rm -rf "$tmp"; return 1; }
  fi
  # BSD/macOS find has no -printf; sed strips the filename to get each dir.
  files="$(cd "$tmp" && find . -type f \
             \( -name '*.v' -o -name '*.sv' -o -name '*.svh' -o -name '*.vh' \) \
             -not -path './.git/*' 2>/dev/null | sed 's#/[^/]*$##; s#^\./##' | sort -u)"
  rm -rf "$tmp"
  [[ -n "$files" ]] || return 0                      # no RTL found -> whole repo
  grep -qxF '.' <<<"$files" && return 0              # RTL at repo root -> whole repo
  # Reduce to top-most roots: drop any dir nested under another in the set.
  dirs=""
  while IFS= read -r d; do
    [[ -n "$d" ]] || continue
    local nested=0 o
    while IFS= read -r o; do
      [[ -n "$o" && "$o" != "$d" ]] || continue
      if [[ "$d" == "$o"/* ]]; then nested=1; break; fi
    done <<<"$files"
    [[ "$nested" == "0" ]] && dirs+="${dirs:+,}$d"
  done <<<"$files"
  printf '%s' "$dirs"
}

# ---- parse args --------------------------------------------------------------
export MANTIS_SANDBOX="${MANTIS_SANDBOX:-openshell}"
REPO_ARG=""
COMMIT_ARG=""
REVIEW_DIRS_ARG=""
TEARDOWN=0
ASSUME_YES=0
DRY_RUN=0
SKIP_SMOKE=0
CHIA_UP=0
OUT_DIR_OVERRIDE=""
EXPECT_OUTDIR=0
EXPECT_COMMIT=0
EXPECT_REVIEW=0
PASS_ARGS=()
for a in "$@"; do
  if [[ "$EXPECT_OUTDIR" == "1" ]]; then
    OUT_DIR_OVERRIDE="$a"; EXPECT_OUTDIR=0; PASS_ARGS+=("$a"); continue
  fi
  if [[ "$EXPECT_COMMIT" == "1" ]]; then COMMIT_ARG="$a"; EXPECT_COMMIT=0; continue; fi
  if [[ "$EXPECT_REVIEW" == "1" ]]; then REVIEW_DIRS_ARG="$a"; EXPECT_REVIEW=0; continue; fi
  case "$a" in
    --down)          TEARDOWN=1 ;;
    -y|--yes)        ASSUME_YES=1 ;;
    --skip-smoke)    SKIP_SMOKE=1 ;;
    --chia-up)       CHIA_UP=1 ;;
    --commit)        EXPECT_COMMIT=1 ;;
    --commit=*)      COMMIT_ARG="${a#*=}" ;;
    --review-dirs)   EXPECT_REVIEW=1 ;;
    --review-dirs=*) REVIEW_DIRS_ARG="${a#*=}" ;;
    --out-dir)       EXPECT_OUTDIR=1; PASS_ARGS+=("$a") ;;
    --out-dir=*)     OUT_DIR_OVERRIDE="${a#*=}"; PASS_ARGS+=("$a") ;;
    --dry-run)       DRY_RUN=1; PASS_ARGS+=("$a") ;;
    -*)              PASS_ARGS+=("$a") ;;
    *)               if [[ -z "$REPO_ARG" && ( "$a" == *"/"* || "$a" == *"://"* ) ]]; then
                       REPO_ARG="$a"
                     else
                       PASS_ARGS+=("$a")
                     fi ;;
  esac
done

export MANTIS_TARGET_REPO="$(normalize_repo_url "${REPO_ARG:-${MANTIS_TARGET_REPO:-https://github.com/YosysHQ/picorv32}}")"
export MANTIS_TARGET_COMMIT="${COMMIT_ARG:-${MANTIS_TARGET_COMMIT:-main}}"

# ---- workspace bootstrap -----------------------------------------------------
# Expected layout (created here as needed):
#   $WS/chia       this repo
#   $WS/dv-mantis  review skills (cloned if missing; DV_MANTIS_SKILLS_DIR overrides)
#   $WS/.venv      python env with an editable chia install ($WS/chia/.venv reused)
command -v git >/dev/null 2>&1 \
  || die "git not found - install git (https://git-scm.com) and retry."

if [[ -z "${DV_MANTIS_SKILLS_DIR:-}" ]]; then
  if [[ ! -d "$WS/dv-mantis" ]]; then
    log "cloning dv-mantis into $WS/dv-mantis ..."
    git clone --quiet https://github.com/sw23/dv-mantis.git "$WS/dv-mantis" \
      || die "could not clone dv-mantis. Clone it manually and export DV_MANTIS_SKILLS_DIR."
  fi
  DV_MANTIS_SKILLS_DIR="$WS/dv-mantis"
fi
[[ -d "$DV_MANTIS_SKILLS_DIR" ]] || die "DV_MANTIS_SKILLS_DIR='$DV_MANTIS_SKILLS_DIR' does not exist."
export DV_MANTIS_SKILLS_DIR="$(cd "$DV_MANTIS_SKILLS_DIR" && pwd)"

VENV="$WS/.venv"
[[ ! -d "$VENV" && -d "$CHIA_SRC/.venv" ]] && VENV="$CHIA_SRC/.venv"
if [[ ! -f "$VENV/bin/activate" ]]; then
  PY_BOOT=""
  for cand in python3 python3.13 python3.12 python3.11 python3.10; do
    command -v "$cand" >/dev/null 2>&1 || continue
    if "$cand" -c 'import sys; sys.exit(sys.version_info < (3, 10))' 2>/dev/null; then PY_BOOT="$cand"; break; fi
  done
  [[ -n "$PY_BOOT" ]] || die "Python 3.10+ not found (python3 is $(python3 -V 2>/dev/null || echo missing)) - install it and retry."
  log "creating venv at $VENV and installing chia (one-time) ..."
  "$PY_BOOT" -m venv "$VENV"
  "$VENV/bin/pip" install --quiet --upgrade pip
  "$VENV/bin/pip" install --quiet -e "$CHIA_SRC"
  touch "$VENV/.stamp"
elif [[ "$CHIA_SRC/pyproject.toml" -nt "$VENV/.stamp" ]]; then
  log "chia/pyproject.toml changed - updating venv ..."
  "$VENV/bin/pip" install --quiet -e "$CHIA_SRC"
  touch "$VENV/.stamp"
fi
# Activate by exporting PATH directly - bin/activate bakes the venv's creation
# path and silently breaks if the workspace was moved.
export VIRTUAL_ENV="$VENV"
export PATH="$VENV/bin:$PATH"
command -v chia >/dev/null 2>&1 && "$VENV/bin/python" -c 'import chia' >/dev/null 2>&1 \
  || die "chia not usable from $VENV - delete that venv and re-run to rebuild it."
export MANTIS_VENV="$VENV"   # cluster.yaml's head commands activate this venv

# ---- resolve the RTL review dirs (auto-detect unless provided) ---------------
# Precedence: --review-dirs > MANTIS_REVIEW_DIRS env > auto-detection > whole repo.
if [[ -n "$REVIEW_DIRS_ARG" ]]; then
  export MANTIS_REVIEW_DIRS="$REVIEW_DIRS_ARG"
  log "review dirs (from --review-dirs): $MANTIS_REVIEW_DIRS"
elif [[ -n "${MANTIS_REVIEW_DIRS:-}" ]]; then
  log "review dirs (from MANTIS_REVIEW_DIRS): $MANTIS_REVIEW_DIRS"
else
  log "scanning $MANTIS_TARGET_REPO@$MANTIS_TARGET_COMMIT for Verilog/SystemVerilog dirs (shallow clone) ..."
  if detected="$(detect_review_dirs "$MANTIS_TARGET_REPO" "$MANTIS_TARGET_COMMIT")"; then
    export MANTIS_REVIEW_DIRS="$detected"
    if [[ -n "$detected" ]]; then
      log "detected RTL dirs: $detected"
    else
      warn "no Verilog/SystemVerilog dirs detected (or RTL sits at the repo root) - reviewing the whole repo."
    fi
  else
    export MANTIS_REVIEW_DIRS=""
    warn "could not clone $MANTIS_TARGET_REPO to auto-detect RTL dirs - reviewing the whole repo. Use --review-dirs to set them."
  fi
fi

# No design container on a local head: point the harness at a host-writable
# checkout path (agent turns get the design uploaded into the sandbox anyway,
# so the host location is arbitrary). config.py derives WORKSPACE_DIR and
# SIM_WORK_DIR from this.
if [[ "$CHIA_UP" != "1" ]]; then
  export MANTIS_DESIGN_DIR="${MANTIS_DESIGN_DIR:-$CHIA_SRC/out/mantis_design}"
  mkdir -p "$(dirname "$MANTIS_DESIGN_DIR")" 2>/dev/null && [[ -w "$(dirname "$MANTIS_DESIGN_DIR")" ]] \
    || die "cannot write to $(dirname "$MANTIS_DESIGN_DIR") - set MANTIS_DESIGN_DIR to a writable path."
fi

# ---- --dry-run needs no cluster or further preflight; delegate to run.sh -----
if [[ "$DRY_RUN" == "1" ]]; then
  exec ./run.sh ${PASS_ARGS[@]+"${PASS_ARGS[@]}"}
fi

# ---- preflight ---------------------------------------------------------------
# docker backs the OpenShell sandbox image build and (with --chia-up) the
# design-worker container; a local-head run with MANTIS_SANDBOX=local needs neither.
if [[ "$MANTIS_SANDBOX" == "openshell" || "$CHIA_UP" == "1" ]]; then
  command -v docker >/dev/null 2>&1 \
    || die "docker not found - install Docker Desktop / docker engine (https://docs.docker.com/get-docker/)."
  docker info >/dev/null 2>&1 \
    || die "docker daemon not running - start Docker and retry."
fi

: "${CHIA_HEAD:=$(hostname)}"
export CHIA_HEAD

if [[ "$CHIA_UP" == "1" ]]; then
  # chia up reaches the head over SSH even for a single-machine cluster.
  ssh -o BatchMode=yes -o ConnectTimeout=5 "$CHIA_HEAD" true >/dev/null 2>&1 \
    || die "cannot SSH to CHIA_HEAD ($CHIA_HEAD) - chia up needs passwordless SSH to the head.
  macOS: enable Remote Login (System Settings > General > Sharing, or: sudo systemsetup -setremotelogin on).
  Then ensure key auth to self works: ssh-keygen -t ed25519 && cat ~/.ssh/id_ed25519.pub >> ~/.ssh/authorized_keys
  (Or drop --chia-up to run against a local Ray head, which needs no SSH.)"
  curl -s -o /dev/null --max-time 2 http://localhost:8265 2>/dev/null \
    && warn "a Ray dashboard is already serving on http://localhost:8265 - if it's a stale cluster, 'ray stop' before chia up."
fi

# Ground-truth config values, read defensively (getattr) so a config.py revision
# that drops an attribute degrades gracefully. One value per line for paths.
CFG_VALS="$(python - <<'PY'
import importlib.util as u, os
s = u.spec_from_file_location("c", "config.py")
m = u.module_from_spec(s); s.loader.exec_module(m)
osh = getattr(m, "OPENSHELL", {}) or {}
print(getattr(m, "TARGET_REPO_URL", os.environ.get("MANTIS_TARGET_REPO", "")))
print(os.environ.get("MANTIS_SANDBOX", getattr(m, "SANDBOX", "local")))
print(osh.get("policy", ""))
print(osh.get("sandbox_from", ""))
print(getattr(m, "ARTIFACT_DIR", ""))
print(",".join(getattr(m, "REVIEW_DIRS", []) or []))
print(";".join(p for p in (getattr(m, "PY_MODULES", []) or []) if not os.path.exists(p)))
print(getattr(m, "DESIGN_DIR", ""))
print(",".join(osh.get("provider_names", []) or []))
PY
)"
TARGET="$(sed -n 1p <<<"$CFG_VALS")"
SANDBOX="$(sed -n 2p <<<"$CFG_VALS")"
POLICY="$(sed -n 3p <<<"$CFG_VALS")"
SANDBOX_FROM="$(sed -n 4p <<<"$CFG_VALS")"
ARTIFACT_DIR="$(sed -n 5p <<<"$CFG_VALS")"
REVIEW_DIRS="$(sed -n 6p <<<"$CFG_VALS")"
MISSING_PYMODS="$(sed -n 7p <<<"$CFG_VALS")"
DESIGN_DIR_CFG="$(sed -n 8p <<<"$CFG_VALS")"
OSH_PROVIDERS="$(sed -n 9p <<<"$CFG_VALS")"

# A PY_MODULES path that doesn't exist would fail ray.init AFTER bring-up.
[[ -z "$MISSING_PYMODS" ]] \
  || die "config.py PY_MODULES paths do not exist: $MISSING_PYMODS"

OUT_DIR="${OUT_DIR_OVERRIDE:-$ARTIFACT_DIR}"

# Pin the driver's artifact dir to a stable, absolute HOST path. Under
# `chia job submit --working-dir .` the driver's config.py resolves its default
# ARTIFACT_DIR (FLOW_DIR-relative) against Ray's ephemeral working-dir unpack, so
# reports would land in a temp dir that teardown deletes. Exporting an absolute
# MANTIS_ARTIFACT_DIR (shipped to the driver via run.sh's MANTIS_* env) makes the
# harness write into the repo instead. Local-head only: a --chia-up head writes
# inside its own container, where a host path wouldn't exist.
if [[ "$CHIA_UP" != "1" && -n "$OUT_DIR" ]]; then
  case "$OUT_DIR" in /*) : ;; *) OUT_DIR="$PWD/$OUT_DIR" ;; esac
  export MANTIS_ARTIFACT_DIR="$OUT_DIR"
  mkdir -p "$MANTIS_ARTIFACT_DIR" 2>/dev/null && [[ -w "$MANTIS_ARTIFACT_DIR" ]] \
    || die "cannot write to artifact dir $MANTIS_ARTIFACT_DIR - set --out-dir or MANTIS_ARTIFACT_DIR to a writable path."
fi

if [[ "$SANDBOX" == "openshell" ]]; then
  command -v openshell >/dev/null 2>&1 \
    || die "SANDBOX=openshell but the openshell CLI is not installed (see docs/user_guides/openshell_agent_nodes.rst)."
  openshell status >/dev/null 2>&1 \
    || die "OpenShell gateway is not reachable. Start it (macOS: brew services restart openshell) and retry."
  # Sandboxes attach these pre-created providers at creation; a missing one
  # fails every agent turn mid-loop instead of here.
  for p in ${OSH_PROVIDERS//,/ }; do
    openshell provider list 2>/dev/null | grep -q "^$p " \
      || die "OpenShell provider '$p' not found. Create it once: COPILOT_GITHUB_TOKEN=\"\$(gh auth token)\" openshell provider create --name $p --type copilot --credential COPILOT_GITHUB_TOKEN"
  done
  if [[ -z "$SANDBOX_FROM" || -z "$POLICY" ]]; then
    warn "config.py defines no OPENSHELL block (policy/sandbox_from) - agent turns will run UNSANDBOXED."
    warn "  Restore the OpenShell wiring in config.py, or run with MANTIS_SANDBOX=local intentionally."
  elif [[ "$SKIP_SMOKE" != "1" ]]; then
    sandbox_smoke_test "$SANDBOX_FROM" "$POLICY"
  fi
fi

# Agent credentials (default copilot backend). A token env works too, so only warn.
[[ -d "$HOME/.copilot" || -n "${COPILOT_GITHUB_TOKEN:-}" ]] \
  || warn "no ~/.copilot and COPILOT_GITHUB_TOKEN unset - run 'copilot login' or the agent stages will fail to authenticate."

# Catch a config.py that ignores the env overrides, so we don't scan the wrong design.
[[ -z "$TARGET" || "$TARGET" == "$MANTIS_TARGET_REPO" ]] \
  || warn "config.py ignores MANTIS_TARGET_REPO - it resolved '$TARGET' and the run would review that instead."
[[ "$REVIEW_DIRS" == "$MANTIS_REVIEW_DIRS" ]] \
  || warn "config.py ignores MANTIS_REVIEW_DIRS - it resolved '${REVIEW_DIRS:-<whole repo>}', not '${MANTIS_REVIEW_DIRS:-<whole repo>}'."

# ---- summary + confirmation --------------------------------------------------
log "target design : $TARGET"
log "cluster       : $([[ "$CHIA_UP" == "1" ]] && echo "chia up cluster.yaml (docker worker over SSH)" || echo "local Ray head (no SSH)")"
log "design dir    : $DESIGN_DIR_CFG"
log "sandbox mode  : $SANDBOX${POLICY:+  (policy: ${POLICY##*/})}"
log "review dirs   : ${REVIEW_DIRS:-<whole repo>}  (full repo always cloned)"
log "CHIA_HEAD     : $CHIA_HEAD"
log "venv          : $VENV"
log "dv-mantis     : $DV_MANTIS_SKILLS_DIR"
log "output dir    : ${OUT_DIR:-<harness default>}"
log "loop args     : ${PASS_ARGS[*]:-<none> (full multi-iteration loop)}"

if [[ "$ASSUME_YES" != "1" ]]; then
  if [[ -t 0 ]]; then
    printf '\033[1;36m[mantis-scan]\033[0m Bring the cluster up and start the loop? [y/N] '
    read -r reply
    [[ "$reply" =~ ^[Yy]$ ]] || die "aborted by user."
  else
    die "non-interactive shell: re-run with -y/--yes to proceed."
  fi
fi

# ---- bring the cluster up, run the loop, optional teardown -------------------
# Trap installed BEFORE bring-up so even a failed/partial bring-up gets torn
# down (--down) or leaves a teardown hint.
cleanup() {
  local rc=$?
  local down_cmd="ray stop"
  [[ "$CHIA_UP" == "1" ]] && down_cmd="chia down cluster.yaml"
  if [[ "$TEARDOWN" == "1" ]]; then
    log "tearing down cluster ($down_cmd) ..."
    if [[ "$CHIA_UP" == "1" ]]; then chia down -y cluster.yaml || true; else ray stop >/dev/null 2>&1 || true; fi
  elif [[ "$CHIA_UP" == "1" ]]; then
    log "cluster left running (possibly partial on failure). Tear down when done: $down_cmd"
  else
    log "local Ray head left running. Stop when done: ray stop"
  fi
  return $rc
}
trap cleanup EXIT

if [[ "$CHIA_UP" == "1" ]]; then
  log "bringing up cluster (chia up cluster.yaml) ..."
  chia up -y cluster.yaml   # confirmation already happened above
else
  # Local head advertising the resource counts cluster.yaml would give the
  # docker worker, so the loop's resource-pinned tasks schedule identically.
  RES_JSON="$(python - <<'PY'
import json, yaml
c = yaml.safe_load(open("cluster.yaml"))
res = {}
for cfg in (c.get("available_node_types") or {}).values():
    for k, v in (cfg.get("resources") or {}).items():
        res[k] = res.get(k, 0) + v
print(json.dumps(res))
PY
)"
  if curl -s --max-time 2 http://localhost:8265/api/version 2>/dev/null | grep -q '"ray_version"'; then
    # Reuse only a head that actually advertises the loop's resources; a
    # mismatched head would leave the resource-pinned tasks queued forever.
    RAY_STATUS="$(ray status 2>/dev/null || true)"
    for r in $(python -c 'import json,sys; print(" ".join(json.loads(sys.argv[1])))' "$RES_JSON"); do
      grep -q "$r" <<<"$RAY_STATUS" \
        || die "the Ray head at localhost:8265 does not advertise '$r' - 'ray stop' and re-run to start a fresh head."
    done
    log "reusing the Ray head already running at localhost:8265 ('ray stop' first if you want a fresh one)."
  elif curl -s -o /dev/null --max-time 2 http://localhost:8265 2>/dev/null; then
    die "something is listening on localhost:8265 but it is not a Ray dashboard - free the port and retry."
  else
    log "starting a local Ray head (resources: $RES_JSON) ..."
    ray start --head --port=6379 --include-dashboard=True --dashboard-agent-listen-port=0 \
      --resources "$RES_JSON" >/dev/null
  fi
fi

log "submitting Mantis loop on the target design ..."
./run.sh ${PASS_ARGS[@]+"${PASS_ARGS[@]}"}

log "loop finished. Reports: ${OUT_DIR:-<harness default>} (iter_<n>/report.md, final report.md)."
