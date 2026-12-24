# mantis_rtl_loop - deterministic Mantis RTL design-bug loop (CHIA example)

A CHIA loop that runs the [dv-mantis](https://github.com/sw23/dv-mantis) hardware
RTL design-bug review **skills** as a deterministic agent harness, to hunt design
bugs and hardware-security weaknesses in open-source RTL.

dv-mantis ships the review *skills* (`SKILL.md` per stage) and the inter-stage
state contract (`schema.json`), and explicitly recommends wrapping them in a
**deterministic programmatic pipeline** for reliability, sandboxing, and scale.
This example is that pipeline, built on CHIA: the CHIA runtime is the
supervisor/orchestrator, each Mantis stage is a discrete CHIA node, and the
`workspace/findings/*.json` state store is read/written through deterministic,
harness-owned tools.

## How a Mantis skill becomes a CHIA function

The dv-mantis skills are the CHIA functions. For each stage, the harness:

1. loads the stage's `SKILL.md` body from a dv-mantis checkout
   (`chia.analysis.mantis.skill_loader`) - dv-mantis stays the source of truth;
2. wraps it with the concrete workspace paths + the state contract and dispatches
   it to a coding agent running on the design worker
   (`chia.analysis.mantis.stages`), with the design checkout + workspace reached
   through pinned MCP tools;
3. lets deterministic Python own everything that must be reproducible - merging
   duplicates, computing risk scores, running control flow, rendering reports.

## Data-driven graph, discrete nodes

CHIA prefers each unit of work to carry its own `@ChiaFunction` decorator, but we
want the pipeline itself to be editable as data. The split:

- **The graph is data** - `chia/analysis/mantis/config.py` holds an ordered list
  of `StageSpec` records (stage, model tier, fan-out shape, sim requirement,
  timeout). Reordering, re-tiering, or changing a stage's fan-out is a data edit.
- **The nodes are code** - `chia/analysis/mantis/stages.py` defines one discrete
  `@ChiaFunction` per stage. The driver walks the data and dispatches the matching
  node; fan-out stages are dispatched once per investigation / per finding.

## The pipeline (12 stages)

```
architecture -> threat_model -> plan -> researcher* -> dedupe -> review* ->
critic* -> reproduce*+ -> chain -> patch*+ -> calibrate -> reflect
```

`*` fans out (researcher over `plan.json` investigations; review/critic/reproduce/
patch over findings). `+` runs AI-generated testbenches/formal harnesses, and does
so **only** through the allow-listed `SimTool` sandbox. Two control-flow edges
wrap the backbone: **patch -> reproduce** (re-verify findings whose fix was
incomplete) and **reflect -> architecture** (each iteration re-reads the learnings
the previous pass wrote). `dedupe` and `calibrate` are deterministic: dedupe has
the LLM only pick duplicate *groups* and merges them in Python; calibrate is pure
scoring with no LLM.

## Layout

| File | Where it runs | Purpose |
|---|---|---|
| `config.py` | head | target design + review dirs, dv-mantis path, backend, model tiers, per-stage agents, timeouts, loop bounds |
| `mantis_loop.py` | head | driver: prepare -> walk PIPELINE -> fan-out -> re-verify -> archive -> report |
| `report.py` | head | deterministic findings-JSON -> ranked Markdown report |
| `cluster.yaml` | - | single `mantis_design` worker (agent + simulators + checkout) |
| `run.sh` | head | minimal `chia job submit` wrapper |
| `run_scan.sh` | head | GitHub repo scanner: auto-detect the repo's Verilog/SystemVerilog dirs, preflight + sandbox smoke test, cluster up->submit->(optional) down |
| `chia/analysis/mantis/` | package | schema, finding store, merge/calibrate, skill loader, tools, stage nodes |

The reusable library ships in the `chia` package (like `chia.chipyard.circt`), so
head-side edits reach workers on the next submit with no image rebuild.

## Setup

Host prerequisites (checked by `run_scan.sh` with actionable errors):

1. `git` and Python 3.10+.
2. Docker, with the daemon running (backs the OpenShell sandbox image build,
   and the `cluster.yaml` design worker when using `--chia-up`).
3. The OpenShell CLI with a reachable gateway (only for the default
   `MANTIS_SANDBOX=openshell`; `MANTIS_SANDBOX=local` skips it).

By default the loop runs against a **host-local Ray head** (reused if already
running, else started with the resource counts from `cluster.yaml`) - no SSH
needed. Pass `--chia-up` to instead orchestrate the docker worker cluster via
`chia up cluster.yaml`, which requires passwordless SSH to `CHIA_HEAD` (macOS:
Remote Login enabled) and a worker image.
4. Authenticate the GitHub Copilot CLI so `~/.copilot` holds valid credentials
   (mounted into the container): `copilot login` (or set `COPILOT_GITHUB_TOKEN`).
   To drive Claude Code instead, set `BACKEND="claude"` / `CREDS_RESOURCE=
   "claude_creds"` in `config.py` and mount `~/.claude` in `cluster.yaml`.
5. Provide a design-worker image (`cluster.yaml`) with: `git`, the `copilot` CLI
   on PATH, Icarus Verilog and/or Verilator, and the chia py_worker env. Give it
   several CPUs (each stage task blocks on a nested agent-turn task on the same
   node). Once the design is cloned, run the container with `--network none` to
   sandbox the AI-generated harnesses (per the dv-mantis safety guidance).

Everything else is bootstrapped by `run_scan.sh` in the **workspace** - the
directory holding this chia clone: it clones `dv-mantis` alongside chia (or
honors `DV_MANTIS_SKILLS_DIR`) and creates/updates a `.venv` at the workspace
root with an editable chia install (a `chia/.venv` is reused if present).

The default target is [picorv32](https://github.com/YosysHQ/picorv32) (a small,
single-file Verilog CPU that simulates cleanly under iverilog/verilator). Retarget
by editing `TARGET_REPO_URL` / `TARGET_REPO_COMMIT` in `config.py`.

## Run

One command - bootstrap, preflight, cluster up, full loop:

```bash
./run_scan.sh YosysHQ/picorv32
```

Or drive the minimal `run.sh` shim directly from the venv (no bootstrap or
preflight; conda users can `conda env create -f env.yml && conda activate
mantis_loop` instead of the venv):

```bash
source ../../../.venv/bin/activate   # or chia/.venv
export CHIA_HEAD=$(hostname)

chia up cluster.yaml

./run.sh --dry-run                   # print the resolved pipeline plan, no cluster
./run.sh --max-iters 1               # one pass over the whole pipeline
./run.sh --stages architecture,threat_model,plan,researcher,dedupe,calibrate
./run.sh                             # full multi-iteration loop

chia down cluster.yaml
```

Reports land in `out/chia_rtl_loop/iter_<n>/report.md` (+ `snapshot.json`) and a
final `out/chia_rtl_loop/report.md` (under the repo-root, git-ignored `out/`).
Driver flags: `--max-iters`, `--stages` (subset), `--no-prepare`
(reuse the checkout), `--no-archive`, `--dry-run`.

### Scanning a GitHub repo with `run_scan.sh`

`run.sh` is the minimal `chia job submit` shim. `run_scan.sh` turns the loop into
a one-command **GitHub repo scanner**: give it a repo and it auto-detects which
directories hold Verilog / SystemVerilog (`*.v` / `*.sv` / `*.svh` / `*.vh`) via a
shallow throwaway clone, scopes the agents' audit to them (`MANTIS_REVIEW_DIRS`),
then runs the full review loop - with preflight checks, the OpenShell sim-env
smoke test, a config summary, and cluster up -> submit -> (optional) teardown
around it.

```bash
./run_scan.sh YosysHQ/picorv32                    # scan a repo (owner/repo shorthand)
./run_scan.sh https://github.com/YosysHQ/picorv32 # ...or a full URL
./run_scan.sh OWNER/REPO --commit v1.2         # pin a branch / tag / commit
./run_scan.sh OWNER/REPO --max-iters 1         # one pass over the pipeline
./run_scan.sh OWNER/REPO --dry-run             # print the plan (+ detected dirs), no cluster
./run_scan.sh OWNER/REPO -y --down             # skip the prompt; tear the cluster down at the end
```

The repo is the **first** positional argument (URL or `owner/repo`); everything
after it is passed through to `run.sh` -> `mantis_loop.py`. Auto-detection reduces
the RTL directories to their top-most roots and skips the rest of the repo (docs,
software, sim glue). If the repo keeps its RTL at the root, or nothing is
detected, the whole repo is reviewed. Override detection with
`--review-dirs rtl,src` (or `MANTIS_REVIEW_DIRS`).

What `run_scan.sh` does before spending cluster time:

- bootstraps the workspace: clones `dv-mantis` next to the chia checkout if
  missing and creates/updates + activates the workspace `.venv` (editable chia
  install);
- auto-detects the repo's RTL directories (shallow clone) unless `--review-dirs`
  / `MANTIS_REVIEW_DIRS` is set;
- verifies `git`, docker (installed and running), the OpenShell gateway, and the
  agent credentials (`~/.copilot` or `COPILOT_GITHUB_TOKEN`);
- in the default OpenShell sandbox, runs a **sim-env smoke test** in a throwaway
  sandbox built from the same image + policy the loop uses - catching the case
  where the policy makes `/dev/null` unwritable (which silently degrades the
  `reproduce`/`patch` stages to 0 findings) *before* the long loop. It only
  warns; use `--skip-smoke` to skip it;
- warns if `config.py` isn't honoring the `MANTIS_TARGET_REPO` /
  `MANTIS_REVIEW_DIRS` overrides, so you don't silently scan the wrong design;
- prints the resolved target / detected RTL dirs / sandbox / output dir and asks
  for confirmation (`-y`/`--yes` to skip).

Consumed flags: `--commit`, `--review-dirs`, `--down`, `-y`/`--yes`,
`--skip-smoke`, `--chia-up`. Everything else passes through (`--max-iters`, `--stages`,
`--out-dir`, `--no-prepare`, `--dry-run`, ...). Key environment overrides:
`MANTIS_TARGET_REPO`, `MANTIS_TARGET_COMMIT`, `MANTIS_REVIEW_DIRS`,
`MANTIS_SANDBOX` (`openshell` | `local`), `DV_MANTIS_SKILLS_DIR`, `CHIA_HEAD`.
To hard-wire a *specific* design instead of scanning arbitrary repos, write a
thin wrapper next to that RTL that exports `MANTIS_TARGET_REPO` /
`MANTIS_REVIEW_DIRS` and execs `run_scan.sh`.

## Safety

**Use only in an isolated environment.** The reproduce and patch stages execute
autonomously generated testbenches / formal harnesses. This loop confines them to
the allow-listed `SimTool` inside the design container; you should additionally
run that container network-isolated (`--network none`) and never point it at
production silicon or shared lab equipment. All findings are AI-generated and
**must be verified by a hardware engineer** before being acted upon - see the
dv-mantis README's responsible-use notes.

`SimTool` runs its allow-listed program **without a shell**, so shell operators
(`&&`, `|`, `;`, `$(...)`) are not interpreted and the `argv[0]` allow-list is
actually enforced - chain steps with a Makefile target or a design-provided
script rather than shell operators.

### OpenShell sandbox (default)

By default each agent turn runs inside an
[NVIDIA OpenShell](https://github.com/NVIDIA/OpenShell) sandbox (declarative
filesystem / network / process / inference policy) rather than a local subprocess,
for stronger isolation. To run agents as plain local subprocesses instead, set
`SANDBOX = "local"` (or `export MANTIS_SANDBOX=local`). The `OPENSHELL` block in
`config.py` configures the sandbox. A generic locked-down base policy (default-deny
network, minimal read-write filesystem) that works for any design is provided at
`lockdown-policy.yaml`. The egress allow-list for the harness MCP tools is
generated automatically. See
[docs/user_guides/openshell_agent_nodes](../../docs/user_guides/openshell_agent_nodes.rst)
for prerequisites and topology guidance.

## Notes

- **Single machine.** `cluster.yaml` runs head + one design worker on one host.
  Scale by raising `mantis_design`/`copilot_creds` counts and `max_workers`.
- **Model tiering.** Frontier models for deep stages (architecture/researcher/
  critic/reproduce/chain/patch), a cheaper utility model for the fast sweeps -
  edit `MODELS` in `config.py`.
- **Per-stage agents.** Each stage otherwise uses its tier default, but the
  `AGENTS` map in `config.py` overrides the model / reasoning effort / backend /
  credential resource for individual stages. By default `reproduce` and `chain`
  run on Claude Opus 4.8 (high effort, 1M context) - served through the same
  Copilot CLI (so the sandbox and credentials are unchanged; only the model slug
  `claude-opus-4.8` + `--context long_context` differ). `./run.sh --dry-run`
  prints the resolved agent for every stage.
- **Review scoping + full history.** The loop clones the *full* target repo
  (including its `.git` history, so history-aware stages can mine past bug
  fixes). Set `REVIEW_DIRS` in `config.py` (or `MANTIS_REVIEW_DIRS="rtl,src"`) to
  point the agents at the design's Verilog source dirs; the rest of the repo
  stays available for context and history. Leave it empty to review the whole
  checkout.
- **Determinism.** State mutation (merge, calibrate), control flow, and reporting
  are Python, not LLM, so a run is reproducible and can't be corrupted by an agent
  mangling JSON. The non-deterministic part is confined to the agent stages.
