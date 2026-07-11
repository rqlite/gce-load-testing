#!/usr/bin/env bash
#
# Run load scenarios against a rig, driven from its loadgen VM.
#
#   ./run-load.sh                       all scenarios in scenarios/, latest rig
#   ./run-load.sh write-batched ...     named scenario(s)
#   ./run-load.sh --rig <id> ...        a specific rig
#   ./run-load.sh --dry-run ...         print the remote commands, run nothing
#   ./run-load.sh --upload ...          copy runs/<rig>/ to the results bucket
#
# The load tool is rqbench, which ships inside the rqlite image itself, so
# the loadgen drives load with the same image the nodes run (entrypoint
# override). Override with --image or LOAD_IMAGE.
#
# Per scenario, this writes:
#   runs/<rig>/load-<scenario>.log       raw rqbench output
#   runs/<rig>/results-<scenario>.json   parameters, timestamps, wall-clock rate
#
# Throughput is wall-clock (statements / elapsed), measured around the whole
# remote docker run. Client-side latency percentiles need a JSON output mode
# in rqbench itself -- when that exists, parse it here and enrich the JSON.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${ROOT_DIR}/lib/common.sh"

usage() {
  awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
  exit 0
}

RIG_ID=""
DRY=0
UPLOAD=0
SCENARIOS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rig)     RIG_ID="$2"; shift 2 ;;
    --image)   LOAD_IMAGE="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --upload)  UPLOAD=1; shift ;;
    -h|--help) usage ;;
    -*)        die "unknown option: $1 (see --help)" ;;
    *)         SCENARIOS+=("$1"); shift ;;
  esac
done

RIG_ID="${RIG_ID:-$(latest_rig_id)}"
[[ -n "${RIG_ID}" ]] || die "no rig id given and no runs/latest found"
RIG_DIR="$(rig_dir "${RIG_ID}")"
RIG_JSON="${RIG_DIR}/rig.json"
[[ -f "${RIG_JSON}" ]] || die "no rig.json for ${RIG_ID}"

load_rig_context "${RIG_ID}"
require_project

NODE_IP="$(python3 -c "import json; print(json.load(open('${RIG_JSON}'))['node_ips'][0])")"
LOAD_IMAGE="${LOAD_IMAGE:-$(rig_json_field "${RIG_JSON}" rqlite_image)}"
LOADGEN="${RIG_ID}-loadgen"

# Default: every scenario file in scenarios/.
if [[ ${#SCENARIOS[@]} -eq 0 ]]; then
  for f in "${ROOT_DIR}/scenarios"/*.env; do
    SCENARIOS+=("$(basename "${f}" .env)")
  done
fi

log "Rig ${RIG_ID}: target ${NODE_IP}:${RQLITE_HTTP_PORT}, load image ${LOAD_IMAGE}"
log "Scenarios: ${SCENARIOS[*]}"

if ((!DRY)); then
  ssh_wait "${LOADGEN}" || die "cannot SSH to ${LOADGEN}"
  log "Pulling ${LOAD_IMAGE} on ${LOADGEN}..."
  rig_ssh "${LOADGEN}" "sudo docker pull ${LOAD_IMAGE} >/dev/null" \
    || die "could not pull ${LOAD_IMAGE} on the loadgen"
fi

FAILED=0
for scenario in "${SCENARIOS[@]}"; do
  sfile="${ROOT_DIR}/scenarios/${scenario}.env"
  [[ -f "${sfile}" ]] || die "no such scenario: ${scenario} (${sfile})"

  # Reset to defaults, then let the scenario override.
  DESC="" PRELOAD="" STMT=""
  REQUESTS=1000 BATCH=1 QUEUED=0 TXN=0 CLIENTS=1 ENDPOINT="/db/execute"
  # shellcheck source=/dev/null
  source "${sfile}"
  [[ -n "${STMT}" ]] || die "scenario ${scenario} sets no STMT"

  bench="sudo docker run --rm ${LOAD_IMAGE} rqbench"
  bench+=" -a ${NODE_IP}:${RQLITE_HTTP_PORT} -n ${REQUESTS} -b ${BATCH} -p '${ENDPOINT}'"
  ((QUEUED)) && bench+=" -q"
  ((TXN)) && bench+=" -x"
  ((REQUESTS >= 10)) && bench+=" -m $((REQUESTS / 10))"
  [[ -n "${PRELOAD}" ]] && bench+=" -o '${PRELOAD}'"
  bench+=" '${STMT}'"

  # CLIENTS > 1: concurrent rqbench containers; aggregate throughput is
  # total statements over shared wall-clock.
  if ((CLIENTS > 1)); then
    body="pids=\"\"; for i in \$(seq ${CLIENTS}); do ${bench} & pids=\"\$pids \$!\"; done; rc=0; for p in \$pids; do wait \$p || rc=1; done; exit \$rc"
  else
    body="${bench}"
  fi
  remote="S=\$(date +%s.%N); ( ${body} ); RC=\$?; E=\$(date +%s.%N); echo \"__WALL \$S \$E \$RC\"; exit \$RC"

  if ((DRY)); then
    echo "--- ${scenario} ---"
    echo "${remote}"
    continue
  fi

  stmts=$((REQUESTS * BATCH * CLIENTS))
  log "Scenario ${scenario}: ${DESC:-${STMT}} (${stmts} statements)..."
  logf="${RIG_DIR}/load-${scenario}.log"

  set +e
  out="$(rig_ssh "${LOADGEN}" "${remote}" 2>&1)"
  rc=$?
  set -e
  printf '%s\n' "${out}" > "${logf}"

  SCENARIO="${scenario}" OUT="${out}" STMTS="${stmts}" RC="${rc}" \
  RIG_ID="${RIG_ID}" DESC="${DESC}" STMT="${STMT}" PRELOAD="${PRELOAD}" \
  REQUESTS="${REQUESTS}" BATCH="${BATCH}" QUEUED="${QUEUED}" TXN="${TXN}" \
  CLIENTS="${CLIENTS}" ENDPOINT="${ENDPOINT}" LOAD_IMAGE="${LOAD_IMAGE}" \
  python3 - "${RIG_DIR}/results-${scenario}.json" <<'PY'
import json, os, re, sys
out = os.environ["OUT"]
m = re.search(r"__WALL ([\d.]+) ([\d.]+) (\d+)", out)
start, end, remote_rc = (float(m[1]), float(m[2]), int(m[3])) if m else (0.0, 0.0, -1)
wall = round(end - start, 3) if m else None
stmts = int(os.environ["STMTS"])
result = {
    "rig_id": os.environ["RIG_ID"],
    "scenario": os.environ["SCENARIO"],
    "description": os.environ["DESC"],
    "load_image": os.environ["LOAD_IMAGE"],
    "params": {
        "stmt": os.environ["STMT"],
        "preload": os.environ["PRELOAD"],
        "requests": int(os.environ["REQUESTS"]),
        "batch": int(os.environ["BATCH"]),
        "clients": int(os.environ["CLIENTS"]),
        "queued": os.environ["QUEUED"] == "1",
        "txn": os.environ["TXN"] == "1",
        "endpoint": os.environ["ENDPOINT"],
    },
    "start_epoch": start or None,
    "end_epoch": end or None,
    "wall_seconds": wall,
    "statements": stmts,
    "stmts_per_sec_wallclock": round(stmts / wall, 1) if wall else None,
    "exit_code": int(os.environ["RC"]) if int(os.environ["RC"]) else remote_rc,
    "note": "wall-clock rate around the remote docker run; "
            "latency percentiles pending a rqbench JSON output mode",
}
with open(sys.argv[1], "w") as f:
    json.dump(result, f, indent=2)
print(f"  -> {stmts} stmts in {wall}s = "
      f"{result['stmts_per_sec_wallclock']} stmts/sec (wall-clock)"
      if wall else "  -> could not parse wall-clock markers; see log")
PY

  if ((rc != 0)); then
    warn "scenario ${scenario} exited ${rc}; see ${logf}"
    FAILED=1
  fi
done

((DRY)) && exit 0

# Post-load server state snapshot: pairs with the pre-load one from up.sh.
rig_ssh "${LOADGEN}" \
  "curl -s 'http://${NODE_IP}:${RQLITE_HTTP_PORT}/status?pretty'" \
  > "${RIG_DIR}/status-node-1-postload.json" 2>/dev/null || warn "could not capture post-load /status"

if ((UPLOAD)); then
  BUCKET="$(bucket_url)"
  log "Uploading ${RIG_DIR} to ${BUCKET}/runs/${RIG_ID}/..."
  gcloud storage rsync --recursive "${RIG_DIR}" "${BUCKET}/runs/${RIG_ID}" \
    --project "${PROJECT}" --quiet
fi

log "Results in ${RIG_DIR}/:"
ls -1 "${RIG_DIR}" | sed 's/^/  /'
exit "${FAILED}"
