#!/usr/bin/env bash
#
# Show every rqlite-perf rig currently alive in the zone. Anything listed
# here is billing -- tear down with ./down.sh when finished.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${ROOT_DIR}/lib/common.sh"

require_project

gcloud compute instances list \
  --project "${PROJECT}" --zones "${ZONE}" \
  --filter "labels.rqlite-perf=true" \
  --format 'table(labels.rig, name, status, machineType.basename(), networkInterfaces[0].networkIP:label=INTERNAL_IP, creationTimestamp.date("%Y-%m-%d %H:%M"))'

LATEST="$(latest_rig_id)"
if [[ -n "${LATEST}" ]]; then
  echo -e "\nruns/latest -> ${LATEST}"
fi
