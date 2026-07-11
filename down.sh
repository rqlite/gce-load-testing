#!/usr/bin/env bash
#
# Tear down a rig: delete its instances and reserved internal addresses.
#
#   ./down.sh              tear down the most recent rig (runs/latest)
#   ./down.sh <rig-id>     tear down a specific rig
#   ./down.sh --all        tear down EVERY rqlite-perf rig in the zone
#   ./down.sh --list       show what exists, delete nothing
#
# A specific rig is deleted from the project/zone recorded in its rig.json
# (written by up.sh); --project/--zone override, and scope --all sweeps.
# Local run artifacts under runs/ are kept -- they record what was tested.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${ROOT_DIR}/lib/common.sh"

require_project

MODE="one"
RIG_ID=""
YES=0
FLAG_PROJECT=""
FLAG_ZONE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --all)     MODE="all"; shift ;;
    --list)    MODE="list"; shift ;;
    --yes)     YES=1; shift ;;
    --project) FLAG_PROJECT="$2"; shift 2 ;;
    --zone)    FLAG_ZONE="$2"; shift 2 ;;
    -h|--help)
      awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
      exit 0 ;;
    *) RIG_ID="$1"; shift ;;
  esac
done

if [[ "${MODE}" == "one" && -z "${RIG_ID}" ]]; then
  RIG_ID="$(latest_rig_id)"
  [[ -n "${RIG_ID}" ]] || die "no rig id given and no runs/latest found"
fi

# Target where the rig actually lives (rig.json), unless overridden.
if [[ "${MODE}" == "one" ]]; then
  load_rig_context "${RIG_ID}"
fi
[[ -n "${FLAG_PROJECT}" ]] && PROJECT="${FLAG_PROJECT}"
if [[ -n "${FLAG_ZONE}" ]]; then
  ZONE="${FLAG_ZONE}"
  REGION="${FLAG_ZONE%-*}"
fi

case "${MODE}" in
  one)  INSTANCE_FILTER="labels.rig=${RIG_ID}"; ADDRESS_FILTER="name~^${RIG_ID}-" ;;
  *)    INSTANCE_FILTER="labels.rqlite-perf=true"; ADDRESS_FILTER="name~^rqperf-" ;;
esac

mapfile -t INSTANCES < <(gcloud compute instances list \
  --project "${PROJECT}" --zones "${ZONE}" \
  --filter "${INSTANCE_FILTER}" --format 'value(name)')
mapfile -t ADDRESSES < <(gcloud compute addresses list \
  --project "${PROJECT}" --regions "${REGION}" \
  --filter "${ADDRESS_FILTER}" --format 'value(name)')

if [[ ${#INSTANCES[@]} -eq 0 && ${#ADDRESSES[@]} -eq 0 ]]; then
  log "Nothing to delete."
  exit 0
fi

echo "Instances (${ZONE}):"
printf '  %s\n' "${INSTANCES[@]:-<none>}"
echo "Reserved addresses (${REGION}):"
printf '  %s\n' "${ADDRESSES[@]:-<none>}"

[[ "${MODE}" == "list" ]] && exit 0

if ((!YES)); then
  confirm "Delete all of the above?" || die "aborted"
fi

if [[ ${#INSTANCES[@]} -gt 0 ]]; then
  log "Deleting ${#INSTANCES[@]} instance(s)..."
  gcloud compute instances delete "${INSTANCES[@]}" \
    --project "${PROJECT}" --zone "${ZONE}" --quiet
fi

if [[ ${#ADDRESSES[@]} -gt 0 ]]; then
  log "Deleting ${#ADDRESSES[@]} reserved address(es)..."
  gcloud compute addresses delete "${ADDRESSES[@]}" \
    --project "${PROJECT}" --region "${REGION}" --quiet
fi

# Clear the latest pointer if it referred to a rig that no longer exists.
if [[ "${MODE}" == "all" || "$(latest_rig_id)" == "${RIG_ID}" ]]; then
  rm -f "${RUNS_DIR}/latest"
fi

log "Done."
