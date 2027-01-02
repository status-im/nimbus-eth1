#!/usr/bin/env bash
set -euo pipefail

LOGS_DIR="${WORKSPACE}/hive/workspace/logs"
REMOTE_HOST="jenkins@node-01.he-eu-hel1.ci.hive.status.im"
MAX_ATTEMPTS="${HIVE_UPLOAD_ATTEMPTS:-10}"
RETRY_DELAY="${HIVE_UPLOAD_DELAY:-15}"

if [ ! -d "${LOGS_DIR}" ]; then
  echo "No logs directory found, skipping upload"
  exit 0
fi

# The remote key is confined with rrsync, so the target path is relative to the allowed directory.
# rrsync allows one session at a time, so retry when another build is uploading.
for attempt in $(seq 1 "${MAX_ATTEMPTS}"); do
  if rsync -a \
    -e "ssh -i ${HIVE_SSH_KEY} -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=${WORKSPACE}/ci/hive_known_hosts" \
    "${LOGS_DIR}/" "${REMOTE_HOST}:"; then
    exit 0
  fi
  if [ "${attempt}" -lt "${MAX_ATTEMPTS}" ]; then
    echo "Upload attempt ${attempt}/${MAX_ATTEMPTS} failed, retrying in ${RETRY_DELAY}s"
    sleep "${RETRY_DELAY}"
  fi
done

echo "Upload failed after ${MAX_ATTEMPTS} attempts"
exit 1
