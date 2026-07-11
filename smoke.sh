#!/usr/bin/env bash
#
# Smoke-test a rig end to end:
#
#   1. every rqlite node answers /readyz
#   2. /nodes agrees the cluster is fully formed
#   3. a write round-trips through /db/execute -> /db/query
#   4. synthetic OTLP metrics (telemetrygen) flow through the GBOC collector
#      and are queryable in Managed Prometheus, stamped with this rig's run_id
#
# Check 4 validates the metrics pipeline independently of rqlite's own OTel
# export, so it distinguishes "rqlite isn't pushing" from "the pipeline is
# broken" when a dashboard comes up empty.
#
#   ./smoke.sh [rig-id]     default: runs/latest

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${ROOT_DIR}/lib/common.sh"

require_project

RIG_ID="${1:-$(latest_rig_id)}"
[[ -n "${RIG_ID}" ]] || die "no rig id given and no runs/latest found"
RIG_JSON="$(rig_dir "${RIG_ID}")/rig.json"
[[ -f "${RIG_JSON}" ]] || die "no rig.json for ${RIG_ID}; was it created by up.sh on this machine?"

# Target the project/zone this rig was created in.
load_rig_context "${RIG_ID}"

NODES="$(rig_json_field "${RIG_JSON}" nodes)"
COLLECTOR_IP="$(rig_json_field "${RIG_JSON}" collector_ip)"
mapfile -t NODE_IPS < <(python3 -c "
import json
print('\n'.join(json.load(open('${RIG_JSON}'))['node_ips']))
")
LOADGEN="${RIG_ID}-loadgen"

PASS=0
FAIL=0
check() { # check <description> <ok:0|1>
  if [[ "$2" -eq 0 ]]; then
    echo "  PASS  $1"
    ((PASS += 1))
  else
    echo "  FAIL  $1"
    ((FAIL += 1))
  fi
}

log "Smoke-testing rig ${RIG_ID} (${NODES} node(s)) via ${LOADGEN}"
ssh_wait "${LOADGEN}" || die "cannot SSH to ${LOADGEN}"

# --- 1. readyz ------------------------------------------------------------------

for ((i = 0; i < NODES; i++)); do
  probe_http "${LOADGEN}" "http://${NODE_IPS[$i]}:${RQLITE_HTTP_PORT}/readyz"
  check "node $((i + 1)) /readyz" $?
done

# --- 2. cluster membership --------------------------------------------------------

NODES_JSON="$(rig_ssh "${LOADGEN}" \
  "curl -s 'http://${NODE_IPS[0]}:${RQLITE_HTTP_PORT}/nodes?pretty'" 2>/dev/null || true)"
REACHABLE="$(printf '%s' "${NODES_JSON}" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    print(sum(1 for v in d.values() if isinstance(v, dict) and v.get('reachable')))
except Exception:
    print(-1)
")"
[[ "${REACHABLE}" -eq "${NODES}" ]]
check "cluster membership: ${REACHABLE}/${NODES} nodes reachable" $?

# --- 3. write/read round-trip ------------------------------------------------------
# --post301: rqlite redirects writes sent to a follower; keep the POST on redirect.

CURL="curl -sf -L --post301 --post302"
VAL="smoke-$$-${RANDOM}"

rig_ssh "${LOADGEN}" "${CURL} -XPOST 'http://${NODE_IPS[0]}:${RQLITE_HTTP_PORT}/db/execute' \
  -H 'Content-Type: application/json' \
  -d '[\"CREATE TABLE IF NOT EXISTS smoke (id INTEGER NOT NULL PRIMARY KEY, val TEXT)\"]'" >/dev/null 2>&1
check "create table" $?

rig_ssh "${LOADGEN}" "${CURL} -XPOST 'http://${NODE_IPS[0]}:${RQLITE_HTTP_PORT}/db/execute' \
  -H 'Content-Type: application/json' \
  -d '[[\"INSERT INTO smoke(val) VALUES(?)\", \"${VAL}\"]]'" >/dev/null 2>&1
check "insert row" $?

QUERY_OUT="$(rig_ssh "${LOADGEN}" "${CURL} -G 'http://${NODE_IPS[0]}:${RQLITE_HTTP_PORT}/db/query' \
  --data-urlencode 'q=SELECT val FROM smoke WHERE val='\''${VAL}'\'''" 2>/dev/null || true)"
grep -q "${VAL}" <<<"${QUERY_OUT}"
check "read row back" $?

# --- 4. metrics pipeline -----------------------------------------------------------

log "Sending synthetic OTLP metrics to ${COLLECTOR_IP}:${OTLP_GRPC_PORT} (telemetrygen)..."
rig_ssh "${LOADGEN}" "sudo docker run --rm \
  ghcr.io/open-telemetry/opentelemetry-collector-contrib/telemetrygen:latest \
  metrics --otlp-endpoint ${COLLECTOR_IP}:${OTLP_GRPC_PORT} --otlp-insecure \
  --duration 15s --rate 4" >/dev/null 2>&1
check "telemetrygen ran against collector" $?

# Managed Prometheus ingestion typically lags tens of seconds; poll for up to 3m.
promql_count() {
  curl -s -H "Authorization: Bearer $(gcloud auth print-access-token)" \
    "https://monitoring.googleapis.com/v1/projects/${PROJECT}/location/global/prometheus/api/v1/query" \
    --data-urlencode "query=count({run_id=\"${RIG_ID}\"})" \
  | python3 -c "
import json, sys
try:
    r = json.load(sys.stdin)['data']['result']
    print(int(float(r[0]['value'][1])) if r else 0)
except Exception:
    print(0)
"
}

log "Polling Managed Prometheus for series labeled run_id=${RIG_ID}..."
SERIES=0
for _ in $(seq 1 18); do
  SERIES="$(promql_count)"
  [[ "${SERIES}" -gt 0 ]] && break
  sleep 10
done
[[ "${SERIES}" -gt 0 ]]
check "metrics visible in Managed Prometheus (${SERIES} series)" $?

# --- Summary --------------------------------------------------------------------

echo
if ((FAIL == 0)); then
  log "SMOKE PASSED: ${PASS} checks."
  log "Explore: https://console.cloud.google.com/monitoring/metrics-explorer?project=${PROJECT}  PromQL: {run_id=\"${RIG_ID}\"}"
else
  log "SMOKE FAILED: ${FAIL} of $((PASS + FAIL)) checks failed."
  log "Debug: gcloud compute ssh <vm> --tunnel-through-iap -- sudo docker logs rqlite|otelcol"
  exit 1
fi
