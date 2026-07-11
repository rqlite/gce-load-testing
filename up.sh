#!/usr/bin/env bash
#
# Provision an ephemeral rqlite perf rig:
#
#   N rqlite nodes (COS, host networking, pd-ssd)   <- RQLITE_IMAGE, default rqlite/rqlite:dev
#   1 GBOC collector VM (OTLP in -> Managed Prometheus, run_id-stamped)
#   1 load generator VM (bare COS; load runs via SSH)
#
# Every resource is named <rig-id>-* and labeled rig=<rig-id>, so down.sh can
# destroy the whole rig by ID. The rig ID is also the run_id metric label.
#
# Requires one-time ./setup.sh first.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${ROOT_DIR}/lib/common.sh"

usage() {
  cat <<EOF
Usage: ./up.sh [options]

Options (defaults in brackets; also settable via config.env):
  --nodes N                  number of rqlite nodes [1]
  --rqlite-image IMG         rqlite Docker image [${RQLITE_IMAGE}]
  --rqlite-flags "FLAGS"     extra rqlited flags, appended verbatim;
                             {collector} expands to the collector's internal IP
                             [${RQLITE_EXTRA_FLAGS:-<empty>}]
  --machine-type T           rqlite node shape [${NODE_MACHINE_TYPE}]
  --loadgen-machine-type T   load generator shape [${LOADGEN_MACHINE_TYPE}]
  --disk-type T              node boot disk type [${NODE_DISK_TYPE}]
  --disk-size GB             node boot disk size [${NODE_DISK_SIZE_GB}]
  --gboc-version V           Google-Built OTel Collector version [${GBOC_VERSION}]
  --rig-id ID                rig/run identifier [rqperf-<timestamp>]
  --spot                     use Spot VMs (cheaper; rare preemption risk)
  --zone Z                   [${ZONE}]
  --project P                [${PROJECT:-<gcloud config>}]
EOF
  exit 0
}

NODES=1
RIG_ID=""
SPOT=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --nodes)                 NODES="$2"; shift 2 ;;
    --rqlite-image)          RQLITE_IMAGE="$2"; shift 2 ;;
    --rqlite-flags)          RQLITE_EXTRA_FLAGS="$2"; shift 2 ;;
    --machine-type)          NODE_MACHINE_TYPE="$2"; shift 2 ;;
    --loadgen-machine-type)  LOADGEN_MACHINE_TYPE="$2"; shift 2 ;;
    --disk-type)             NODE_DISK_TYPE="$2"; shift 2 ;;
    --disk-size)             NODE_DISK_SIZE_GB="$2"; shift 2 ;;
    --gboc-version)          GBOC_VERSION="$2"; shift 2 ;;
    --rig-id)                RIG_ID="$2"; shift 2 ;;
    --spot)                  SPOT=1; shift ;;
    --zone)                  ZONE="$2"; REGION="${2%-*}"; shift 2 ;;
    --project)               PROJECT="$2"; shift 2 ;;
    -h|--help)               usage ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

require_project
[[ "${NODES}" =~ ^[0-9]+$ && "${NODES}" -ge 1 ]] || die "--nodes must be a positive integer"
gcloud compute networks subnets describe "${SUBNET}" \
  --project "${PROJECT}" --region "${REGION}" &>/dev/null \
  || die "subnet ${SUBNET} not found in ${REGION}; run ./setup.sh first"

RIG_ID="${RIG_ID:-$(new_rig_id)}"
RIG_DIR="$(rig_dir "${RIG_ID}")"
mkdir -p "${RIG_DIR}"
SA_EMAIL="$(sa_email)"
LOADGEN="${RIG_ID}-loadgen"
COLLECTOR="${RIG_ID}-otelcol"

SPOT_FLAGS=()
if ((SPOT)); then
  SPOT_FLAGS=("--provisioning-model=SPOT" "--instance-termination-action=DELETE")
fi

log "Rig ${RIG_ID}: ${NODES}x ${NODE_MACHINE_TYPE} (${NODE_DISK_TYPE} ${NODE_DISK_SIZE_GB}GB), image ${RQLITE_IMAGE}"
if [[ "${RQLITE_EXTRA_FLAGS}" != *"{collector}"* ]]; then
  log "note: rqlite flags don't reference {collector}; rqlite won't push metrics" \
      "(smoke.sh still validates the pipeline via telemetrygen)"
fi

# --- Reserve internal IPs ----------------------------------------------------
# Join addresses must be known before any node boots, so every node's address
# is reserved up front and templated into all cloud-inits.

log "Reserving internal IPs..."
reserve_ip() {
  local name="$1"
  gcloud compute addresses create "${name}" \
    --project "${PROJECT}" --region "${REGION}" \
    --subnet "${SUBNET}" --quiet >/dev/null
  gcloud compute addresses describe "${name}" \
    --project "${PROJECT}" --region "${REGION}" --format='value(address)'
}

COLLECTOR_IP="$(reserve_ip "${COLLECTOR}")"
NODE_IPS=()
for ((i = 1; i <= NODES; i++)); do
  NODE_IPS+=("$(reserve_ip "${RIG_ID}-node-${i}")")
done
log "  collector ${COLLECTOR_IP}; nodes ${NODE_IPS[*]}"

# --- Render cloud-init files --------------------------------------------------

# rqlite 8.x: -join takes Raft addresses. Single-node rigs need no cluster args.
CLUSTER_ARGS=""
if ((NODES > 1)); then
  raft_addrs=()
  for ip in "${NODE_IPS[@]}"; do raft_addrs+=("${ip}:${RQLITE_RAFT_PORT}"); done
  CLUSTER_ARGS="-bootstrap-expect ${NODES} -join $(IFS=,; echo "${raft_addrs[*]}")"
fi

EXTRA_ARGS="${RQLITE_EXTRA_FLAGS//\{collector\}/${COLLECTOR_IP}}"

render "${ROOT_DIR}/templates/collector-cloud-init.yaml.tmpl" \
  "${RIG_DIR}/collector-cloud-init.yaml" \
  "RIG_ID=${RIG_ID}" \
  "GBOC_IMAGE=$(gboc_image)"

for ((i = 1; i <= NODES; i++)); do
  render "${ROOT_DIR}/templates/rqlite-cloud-init.yaml.tmpl" \
    "${RIG_DIR}/node-${i}-cloud-init.yaml" \
    "RQLITE_IMAGE=${RQLITE_IMAGE}" \
    "NODE_ID=${i}" \
    "NODE_IP=${NODE_IPS[$((i - 1))]}" \
    "CLUSTER_ARGS=${CLUSTER_ARGS}" \
    "EXTRA_ARGS=${EXTRA_ARGS}"
done

# --- Create instances -----------------------------------------------------------

# create_instance <name> <machine-type> <extra-tag> <role> <internal-ip> [user-data]
create_instance() {
  local name="$1" machine="$2" tag="$3" role="$4" ip="$5" user_data="${6:-}"
  local extra=()
  [[ -n "${ip}" ]] && extra+=(--private-network-ip "${ip}")
  [[ -n "${user_data}" ]] && extra+=(--metadata-from-file "user-data=${user_data}")
  gcloud compute instances create "${name}" \
    --project "${PROJECT}" --zone "${ZONE}" \
    --machine-type "${machine}" \
    --image-family cos-stable --image-project cos-cloud \
    --network "${NETWORK}" --subnet "${SUBNET}" \
    --tags "${TAG_ALL},${tag}" \
    --labels "rqlite-perf=true,rig=${RIG_ID},role=${role}" \
    --service-account "${SA_EMAIL}" --scopes cloud-platform \
    "${SPOT_FLAGS[@]}" "${extra[@]}" \
    --async --quiet >/dev/null
}

log "Creating instances (async)..."
create_instance "${COLLECTOR}" "${COLLECTOR_MACHINE_TYPE}" "${TAG_COLLECTOR}" \
  "collector" "${COLLECTOR_IP}" "${RIG_DIR}/collector-cloud-init.yaml"

for ((i = 1; i <= NODES; i++)); do
  gcloud compute instances create "${RIG_ID}-node-${i}" \
    --project "${PROJECT}" --zone "${ZONE}" \
    --machine-type "${NODE_MACHINE_TYPE}" \
    --image-family cos-stable --image-project cos-cloud \
    --boot-disk-type "${NODE_DISK_TYPE}" --boot-disk-size "${NODE_DISK_SIZE_GB}GB" \
    --network "${NETWORK}" --subnet "${SUBNET}" \
    --private-network-ip "${NODE_IPS[$((i - 1))]}" \
    --tags "${TAG_ALL},${TAG_NODE}" \
    --labels "rqlite-perf=true,rig=${RIG_ID},role=node" \
    --service-account "${SA_EMAIL}" --scopes cloud-platform \
    --metadata-from-file "user-data=${RIG_DIR}/node-${i}-cloud-init.yaml" \
    "${SPOT_FLAGS[@]}" \
    --async --quiet >/dev/null
done

create_instance "${LOADGEN}" "${LOADGEN_MACHINE_TYPE}" "rqlite-loadgen" "loadgen" ""

EXPECTED=$((NODES + 2))
check_all_running() {
  local statuses
  statuses="$(gcloud compute instances list \
    --project "${PROJECT}" --zones "${ZONE}" \
    --filter "labels.rig=${RIG_ID}" --format 'value(status)')"
  [[ "$(wc -l <<<"${statuses}")" -eq "${EXPECTED}" ]] \
    && ! grep -qv RUNNING <<<"${statuses}"
}
log "Waiting for ${EXPECTED} instances to reach RUNNING..."
retry 30 10 "instances RUNNING" check_all_running \
  || die "instances did not all start; inspect with ./status.sh, clean up with ./down.sh ${RIG_ID}"

# --- Readiness -------------------------------------------------------------------
# Probes run from the loadgen VM: the laptop has no route into the VPC, and
# the loadgen exercising the same path the benchmark will use is a feature.

log "Waiting for SSH on ${LOADGEN}..."
ssh_wait "${LOADGEN}" || die "could not SSH to ${LOADGEN}"

log "Waiting for collector health (:${GBOC_HEALTH_PORT})..."
retry 24 10 "collector health" probe_http "${LOADGEN}" \
  "http://${COLLECTOR_IP}:${GBOC_HEALTH_PORT}/" \
  || die "collector never became healthy; try: gcloud compute ssh ${COLLECTOR} --tunnel-through-iap -- sudo docker logs otelcol"

for ((i = 1; i <= NODES; i++)); do
  log "Waiting for rqlite /readyz on node ${i}..."
  retry 24 10 "node ${i} ready" probe_http "${LOADGEN}" \
    "http://${NODE_IPS[$((i - 1))]}:${RQLITE_HTTP_PORT}/readyz" \
    || die "node ${i} never became ready; try: gcloud compute ssh ${RIG_ID}-node-${i} --tunnel-through-iap -- sudo docker logs rqlite"
done

# Snapshot node 1's /status: records the exact build under test, which a
# moving "dev" tag does not.
rig_ssh "${LOADGEN}" \
  "curl -s 'http://${NODE_IPS[0]}:${RQLITE_HTTP_PORT}/status?pretty'" \
  > "${RIG_DIR}/status-node-1.json" 2>/dev/null || warn "could not capture /status"
RQLITE_VERSION="$(python3 -c "
import json
print(json.load(open('${RIG_DIR}/status-node-1.json'))['build']['version'])
" 2>/dev/null || echo unknown)"

# --- Record the rig ------------------------------------------------------------

{
  printf '{\n'
  printf '  "rig_id": "%s",\n' "${RIG_ID}"
  printf '  "created": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '  "project": "%s",\n' "${PROJECT}"
  printf '  "zone": "%s",\n' "${ZONE}"
  printf '  "nodes": %s,\n' "${NODES}"
  printf '  "rqlite_image": "%s",\n' "${RQLITE_IMAGE}"
  printf '  "rqlite_version": "%s",\n' "${RQLITE_VERSION}"
  printf '  "rqlite_extra_flags": "%s",\n' "${EXTRA_ARGS}"
  printf '  "gboc_version": "%s",\n' "${GBOC_VERSION}"
  printf '  "node_machine_type": "%s",\n' "${NODE_MACHINE_TYPE}"
  printf '  "node_disk": "%s-%sGB",\n' "${NODE_DISK_TYPE}" "${NODE_DISK_SIZE_GB}"
  printf '  "spot": %s,\n' "$([[ ${SPOT} -eq 1 ]] && echo true || echo false)"
  printf '  "collector_ip": "%s",\n' "${COLLECTOR_IP}"
  printf '  "node_ips": [%s]\n' "$(printf '"%s",' "${NODE_IPS[@]}" | sed 's/,$//')"
  printf '}\n'
} > "${RIG_DIR}/rig.json"
echo "${RIG_ID}" > "${RUNS_DIR}/latest"

cat <<EOF

Rig ${RIG_ID} is up (rqlite ${RQLITE_VERSION}).

  nodes:      ${NODE_IPS[*]} (:${RQLITE_HTTP_PORT} http, :${RQLITE_RAFT_PORT} raft)
  collector:  ${COLLECTOR_IP}:${OTLP_GRPC_PORT} (OTLP gRPC)
  loadgen:    gcloud compute ssh ${LOADGEN} --tunnel-through-iap

Next:
  ./smoke.sh                 validate cluster + metrics pipeline
  ./down.sh                  tear this rig down (VMs bill until you do)

Metrics: https://console.cloud.google.com/monitoring/metrics-explorer?project=${PROJECT}
  PromQL: {run_id="${RIG_ID}"}
EOF
