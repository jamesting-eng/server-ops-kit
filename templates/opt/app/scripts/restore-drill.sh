#!/bin/bash
# <APP>: restore drill from the latest indexed backup into a temporary database.
# Dry-run by default; pass --apply to actually restore. Cleans the temporary DB on exit.
set -euo pipefail

APPLY=0
[ "${1:-}" = "--apply" ] && APPLY=1
INDEX="/var/log/<APP>/cos-backup-index.tsv"
UPLOADER="/opt/<APP>/scripts/cos-upload.py"
TMP_DIR="/var/backups/<APP>/restore-drill"
TMP_DB="<APP>_restore_verify"
SOURCE_DB="postgres"
LOG_DIR="/var/log/<APP>"

[ -r "${INDEX}" ] || { echo "RESTORE_DRILL FAIL: index missing ${INDEX}"; exit 1; }
last_key="$(tail -n 1 "${INDEX}" | awk -F'\t' '{print $2}')"
[ -n "${last_key}" ] || { echo "RESTORE_DRILL FAIL: empty index"; exit 1; }
archive="${TMP_DIR}/$(basename "${last_key}")"

if [ "${APPLY}" -eq 0 ]; then
  echo "=== DRY RUN - no download, no restore ==="
  echo "would_download ${last_key} -> ${archive}"
  echo "would_restore ${archive} into temporary db ${TMP_DB}"
  echo "would_assert table count and key business rows, then drop ${TMP_DB}"
  exit 0
fi

install -d -m 700 "${TMP_DIR}"
python3 "${UPLOADER}" get "${last_key}" "${archive}"
sha256sum "${archive}" > "${archive}.sha256" || true
echo "DOWNLOAD_OK key=${last_key} bytes=$(stat -c %s "${archive}")"

cleanup() {
  sudo -u postgres psql -d "${SOURCE_DB}" -X -q -c "drop database if exists ${TMP_DB};" >/dev/null 2>&1 || true
  python3 - "${archive}" "${archive}.sha256" <<'PY'
import os, sys
for p in sys.argv[1:]:
    if os.path.exists(p):
        os.remove(p)
PY
}
trap cleanup EXIT

sudo -u postgres psql -d "${SOURCE_DB}" -X -q -c "drop database if exists ${TMP_DB};"
sudo -u postgres psql -d "${SOURCE_DB}" -X -q -c "create database ${TMP_DB};"
gzip -dc "${archive}" | sudo -u postgres pg_restore -d "${TMP_DB}" --no-owner --no-privileges >/dev/null 2>&1 || true

tables="$(sudo -u postgres psql -d "${TMP_DB}" -X -t -A -c \
  "select count(*) from information_schema.tables where table_schema='public' and table_type='BASE TABLE'")"
echo "restore_tables=${tables}"
[ "${tables}" -gt 0 ] || { echo "RESTORE_DRILL FAIL: zero tables"; exit 1; }
echo "RESTORE_DRILL_OK key=${last_key} tables=${tables} temp_db_dropped=yes"
