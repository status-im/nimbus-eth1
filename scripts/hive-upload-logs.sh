#!/usr/bin/env bash
set -euo pipefail

LOGS_DIR="${WORKSPACE}/hive/workspace/logs"
REMOTE_HOST="jenkins@node-01.he-eu-hel1.ci.hive.status.im"

if [ ! -d "${LOGS_DIR}" ]; then
  echo "No logs directory found, skipping upload"
  exit 0
fi

# The remote key is confined with rrsync, so the target path is relative to the allowed directory.
rsync -a \
  -e "ssh -i ${HIVE_SSH_KEY} -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=${WORKSPACE}/ci/hive_known_hosts" \
  "${LOGS_DIR}/" "${REMOTE_HOST}:"
