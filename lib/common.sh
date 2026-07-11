# shellcheck shell=bash
# Shared helpers and defaults for the rqlite perf rig scripts.
# Sourced by setup.sh / up.sh / down.sh / status.sh / smoke.sh.
# Callers must set ROOT_DIR before sourcing.

set -euo pipefail

# --- User-overridable defaults (config.env, env vars, or flags) -------------

# Optional local overrides, gitignored.
if [[ -f "${ROOT_DIR}/config.env" ]]; then
  # shellcheck source=/dev/null
  source "${ROOT_DIR}/config.env"
fi

PROJECT="${PROJECT:-$(gcloud config get-value project 2>/dev/null || true)}"
ZONE="${ZONE:-$(gcloud config get-value compute/zone 2>/dev/null || true)}"
ZONE="${ZONE:-us-central1-a}"
REGION="${REGION:-${ZONE%-*}}"

RQLITE_IMAGE="${RQLITE_IMAGE:-rqlite/rqlite:dev}"

# Google-Built OpenTelemetry Collector. Pinned deliberately -- never :latest.
# A silent collector upgrade changing metric semantics mid-history is exactly
# the variance this rig exists to eliminate. Bump explicitly.
GBOC_VERSION="${GBOC_VERSION:-0.155.0}"
GBOC_IMAGE_REPO="us-docker.pkg.dev/cloud-ops-agents-artifacts/google-cloud-opentelemetry-collector/otelcol-google"

# Extra rqlited flags enabling OTLP export. The literal token {collector} is
# replaced with the collector VM's internal IP at provision time, e.g.:
#   RQLITE_OTEL_FLAGS="-otel-endpoint {collector}:4317"
# Left empty by default until the top-of-tree flag name is settled; the rig
# and the telemetrygen smoke test work without it.
RQLITE_OTEL_FLAGS="${RQLITE_OTEL_FLAGS:-}"

# Machine shapes. Fixed shapes are the point -- change deliberately, not per run.
NODE_MACHINE_TYPE="${NODE_MACHINE_TYPE:-c3-standard-4}"
LOADGEN_MACHINE_TYPE="${LOADGEN_MACHINE_TYPE:-c3-standard-8}"
COLLECTOR_MACHINE_TYPE="${COLLECTOR_MACHINE_TYPE:-e2-small}"

# rqlite's write path is fsync-bound, and PD performance scales with disk
# size: 200GB pd-ssd ~= 6000 IOPS / 96 MB/s write. Disk size is a performance
# parameter here, not a capacity one. Keep it constant across compared runs.
NODE_DISK_TYPE="${NODE_DISK_TYPE:-pd-ssd}"
NODE_DISK_SIZE_GB="${NODE_DISK_SIZE_GB:-200}"

# --- Fixed project-level names (created by setup.sh) -------------------------

NETWORK="rqlite-perf-net"
SUBNET="rqlite-perf"
SUBNET_RANGE="10.10.0.0/24"
SA_NAME="rqlite-perf-rig"
BUCKET_SUFFIX="rqlite-perf"

TAG_ALL="rqlite-perf"          # every rig VM; grants IAP SSH
TAG_NODE="rqlite-node"         # rqlite DB nodes; opens 4001/4002 from rig VMs
TAG_COLLECTOR="rqlite-collector" # GBOC VM; opens 4317/4318/13133 from rig VMs

RQLITE_HTTP_PORT=4001
RQLITE_RAFT_PORT=4002
OTLP_GRPC_PORT=4317
GBOC_HEALTH_PORT=13133

RUNS_DIR="${ROOT_DIR}/runs"

sa_email() { echo "${SA_NAME}@${PROJECT}.iam.gserviceaccount.com"; }
bucket_url() { echo "gs://${PROJECT}-${BUCKET_SUFFIX}"; }
gboc_image() { echo "${GBOC_IMAGE_REPO}:${GBOC_VERSION}"; }

# --- Logging -----------------------------------------------------------------

log()  { echo "[$(date +%H:%M:%S)] $*"; }
warn() { echo "[$(date +%H:%M:%S)] WARNING: $*" >&2; }
die()  { echo "[$(date +%H:%M:%S)] ERROR: $*" >&2; exit 1; }

require_project() {
  [[ -n "${PROJECT}" ]] || die "no GCP project set; run 'gcloud config set project ...' or set PROJECT="
}

confirm() {
  local prompt="$1"
  read -r -p "${prompt} [y/N] " reply
  [[ "${reply}" == "y" || "${reply}" == "Y" ]]
}

# retry <attempts> <sleep_secs> <description> <cmd...>
retry() {
  local attempts="$1" delay="$2" desc="$3"
  shift 3
  local i
  for ((i = 1; i <= attempts; i++)); do
    if "$@"; then
      return 0
    fi
    if ((i < attempts)); then
      log "  ${desc}: not ready (attempt ${i}/${attempts}), retrying in ${delay}s..."
      sleep "${delay}"
    fi
  done
  return 1
}

# --- Templating ---------------------------------------------------------------

# render <template> <output> KEY=VALUE...
# Replaces @KEY@ tokens. Pure bash substitution, so values may contain any
# character except the @KEY@ token pattern itself.
render() {
  local tmpl="$1" out="$2"
  shift 2
  local content kv key val
  content="$(cat "${tmpl}")"
  for kv in "$@"; do
    key="${kv%%=*}"
    val="${kv#*=}"
    content="${content//@${key}@/${val}}"
  done
  if grep -qo '@[A-Z_]\+@' <<<"${content}"; then
    die "unreplaced placeholders in ${tmpl}: $(grep -o '@[A-Z_]\+@' <<<"${content}" | sort -u | tr '\n' ' ')"
  fi
  printf '%s\n' "${content}" > "${out}"
}

# --- Rig helpers ---------------------------------------------------------------

# The rig ID doubles as the run_id label on every metric and the name prefix
# of every cloud resource. Lowercase alnum + hyphens only (GCE label rules).
new_rig_id() { echo "rqperf-$(date +%Y%m%d-%H%M%S)"; }

latest_rig_id() {
  [[ -f "${RUNS_DIR}/latest" ]] && cat "${RUNS_DIR}/latest" || true
}

rig_dir() { echo "${RUNS_DIR}/$1"; }

# rig_json_field <rig.json> <field>
rig_json_field() {
  python3 -c "import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])" "$1" "$2"
}

# A rig's manifest records the project/zone it was created in. Scripts that
# operate on an existing rig call this so they target where the rig actually
# lives, not the current gcloud default.
load_rig_context() {
  local rj
  rj="$(rig_dir "$1")/rig.json"
  if [[ -f "${rj}" ]]; then
    PROJECT="$(rig_json_field "${rj}" project)"
    ZONE="$(rig_json_field "${rj}" zone)"
    REGION="${ZONE%-*}"
  fi
}

# rig_ssh <instance> <command>  -- run a command on a rig VM over IAP.
rig_ssh() {
  local inst="$1"
  shift
  gcloud compute ssh "${inst}" \
    --project "${PROJECT}" --zone "${ZONE}" \
    --tunnel-through-iap --quiet \
    --command "$*"
}

# Wait until SSH works (key propagation on a fresh VM takes ~30-60s).
ssh_wait() {
  local inst="$1"
  retry 18 10 "ssh to ${inst}" rig_ssh "${inst}" "true" >/dev/null 2>&1
}

# probe_http <loadgen-instance> <url>  -- curl a rig-internal URL from the
# loadgen VM (the laptop has no route into the VPC).
probe_http() {
  local via="$1" url="$2"
  rig_ssh "${via}" "timeout 5 curl -sfo /dev/null '${url}'" >/dev/null 2>&1
}
