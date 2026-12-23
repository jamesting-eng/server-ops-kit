#!/bin/bash
# <APP>: full PostgreSQL custom-format backup with gzip, SHA256, COS upload and 30-day COS prune.
set -euo pipefail

ENV_FILE="/etc/<APP>/backup.env"
BACKUP_DIR="/var/backups/<APP>"
LOG_DIR="/var/log/<APP>"
LOG_FILE="${LOG_DIR}/db-backup.log"
COS_INDEX="${LOG_DIR}/cos-backup-index.tsv"
UPLOADER="/opt/<APP>/scripts/cos-upload.py"
COS_PREFIX="postgres"
RETENTION_DAYS=7
COS_RETENTION_DAYS=30

set -a
# shellcheck disable=SC1090
. "${ENV_FILE}"
set +a

install -d -m 700 -o root -g root "${BACKUP_DIR}"
install -d -m 750 -o root -g root "${LOG_DIR}"
touch "${LOG_FILE}" "${COS_INDEX}"
chmod 640 "${LOG_FILE}" "${COS_INDEX}"

START_TS="$(date +%s)"
STAMP="$(date +%Y%m%d-%H%M%S)"
BASENAME="<APP>-${STAMP}.dump.gz"
BACKUP_FILE="${BACKUP_DIR}/${BASENAME}"
SHA_FILE="${BACKUP_FILE}.sha256"
TMP_FILE="${BACKUP_DIR}/.${BASENAME}.tmp"
COS_KEY="${COS_PREFIX}/${BASENAME}"

log() {
  printf "%s %s\n" "$(date "+%Y-%m-%d %H:%M:%S %Z")" "$*" >> "${LOG_FILE}"
}

on_error() {
  local rc=$?
  log "ERROR backup failed rc=${rc} line=${LINENO} file=${BASENAME}"
  exit "${rc}"
}
trap on_error ERR
trap 'rm -f "${TMP_FILE}"' EXIT

log "START file=${BASENAME} target=postgres"

# Full database dump in PostgreSQL custom format, including all large lookup tables.
sudo -u postgres pg_dump -d postgres --no-owner --no-privileges -Fc | gzip -6 > "${TMP_FILE}"
mv "${TMP_FILE}" "${BACKUP_FILE}"
trap - EXIT

BACKUP_BYTES="$(stat -c %s "${BACKUP_FILE}")"
(cd "${BACKUP_DIR}" && sha256sum "${BASENAME}" > "${BASENAME}.sha256")
SHA_VALUE="$(awk "{print \$1}" "${SHA_FILE}")"
log "DUMP_OK file=${BASENAME} bytes=${BACKUP_BYTES} sha256=${SHA_VALUE}"

# Local retention: only this script's timestamped files, by mtime.
find "${BACKUP_DIR}" -maxdepth 1 -type f \
  -name "<APP>-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].dump.gz" \
  -mtime +"${RETENTION_DAYS}" -print -delete | while read -r old_file; do
  log "PRUNE_LOCAL file=$(basename "${old_file}")"
done
find "${BACKUP_DIR}" -maxdepth 1 -type f \
  -name "<APP>-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].dump.gz.sha256" \
  -mtime +"${RETENTION_DAYS}" -print -delete | while read -r old_file; do
  log "PRUNE_LOCAL file=$(basename "${old_file}")"
done

# Upload with PutObject and verify object existence/size/ETag on COS.
UPLOAD_OUT="$(python3 "${UPLOADER}" put "${BACKUP_FILE}" "${COS_KEY}" "${BACKUP_BYTES}" 2>&1)"
log "UPLOAD ${UPLOAD_OUT}"

# Verify checksum of local artifact one more time.
(cd "${BACKUP_DIR}" && sha256sum -c "${BASENAME}.sha256" >/dev/null)

# Record the uploaded key locally, then prune ONLY expired indexed timestamped backups on COS.
INDEX_OUT="$(python3 "${UPLOADER}" record --index "${COS_INDEX}" --key "${COS_KEY}" --bytes "${BACKUP_BYTES}" 2>&1)"
log "INDEX ${INDEX_OUT}"
PRUNE_OUT="$(python3 "${UPLOADER}" prune --index "${COS_INDEX}" --days "${COS_RETENTION_DAYS}" --verbose 2>&1)"
printf "%s\n" "${PRUNE_OUT}" | while read -r prune_line; do
  log "PRUNE_COS ${prune_line}"
done

ELAPSED=$(( $(date +%s) - START_TS ))
log "DONE file=${BASENAME} bytes=${BACKUP_BYTES} sha256=${SHA_VALUE} elapsed_sec=${ELAPSED} status=OK"
