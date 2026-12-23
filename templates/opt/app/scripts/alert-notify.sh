#!/usr/bin/env bash
# <APP> WeCom robot alert notifier.
# Webhook is read exclusively from /etc/<APP>/alert.env (root:root 600).
# Accepts [ALERT] lines via stdin or arguments; --test sends a marked test alert.
# Never echoes, logs, or embeds the webhook URL.
set -euo pipefail
export LC_ALL=C

ENV_FILE="/etc/<APP>/alert.env"
LOG_FILE="/var/log/<APP>/alert.log"
STATE_FILE="/var/log/<APP>/alert-state.json"
SERVER_ID="<SERVER_ID>"
COOLDOWN_SEC=1800

mkdir -p "$(dirname "${LOG_FILE}")"
touch "${LOG_FILE}" "${STATE_FILE}"
chmod 640 "${LOG_FILE}" "${STATE_FILE}" 2>/dev/null || true

log() {
  printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >> "${LOG_FILE}"
}

state_pair="$(python3 - "${STATE_FILE}" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as fh:
        data = json.load(fh)
    print(str(data.get("signature", "")) or "", int(data.get("last_sent_ts", 0) or 0))
except Exception:
    print("", 0)
PY
)" || true
state_sig="${state_pair%% *}"
state_ts="${state_pair##* }"
[ -n "${state_ts}" ] || state_ts=0

write_state() {
  python3 - "${STATE_FILE}" "$1" "$2" <<'PY'
import json, sys
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump({"signature": sys.argv[2], "last_sent_ts": int(sys.argv[3])}, fh)
PY
  chmod 640 "${STATE_FILE}" 2>/dev/null || true
}

test_mode=0
if [ "${1:-}" = "--test" ]; then
  test_mode=1
fi

alert_lines=()
if [ "${test_mode}" -eq 1 ]; then
  test_tag="$(printf '\u3010\u6d4b\u8bd5\u544a\u8b66\u3011')"
  alert_lines=("${test_tag} <APP> WeCom alert channel connectivity test")
else
  raw_lines=()
  if [ "$#" -gt 0 ]; then
    raw_lines=("$@")
  else
    while IFS= read -r line || [ -n "${line}" ]; do
      raw_lines+=("${line}")
    done
  fi
  for line in "${raw_lines[@]}"; do
    case "${line}" in
      "[ALERT]"*) alert_lines+=("${line}") ;;
    esac
  done
fi

if [ "${test_mode}" -eq 0 ] && [ "${#alert_lines[@]}" -eq 0 ]; then
  if [ -n "${state_sig}" ]; then
    write_state "" 0
    log "[RECOVER] alert signature cleared server=${SERVER_ID}"
  fi
  exit 0
fi

signature="$(printf '%s\n' "${alert_lines[@]}" | LC_ALL=C sort -u | sha256sum | awk '{print $1}')"
now_ts="$(date +%s)"
if [ "${test_mode}" -eq 0 ] && [ "${signature}" = "${state_sig}" ]; then
  remain=$(( COOLDOWN_SEC - (now_ts - state_ts) ))
  if [ "${remain}" -gt 0 ]; then
    log "[SKIP] cooldown active signature=${signature:0:12} remain_sec=${remain} alerts=${#alert_lines[@]}"
    exit 0
  fi
fi

lines_file="$(mktemp)"
printf '%s\n' "${alert_lines[@]}" > "${lines_file}"
payload="$(python3 - "${lines_file}" "${test_mode}" "${SERVER_ID}" <<'PY'
import datetime
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    lines = [line.rstrip("\r\n") for line in fh if line.strip()]
test_mode = int(sys.argv[2])
server = sys.argv[3]
now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
tag = "\u3010\u6d4b\u8bd5\u544a\u8b66\u3011" if test_mode else "\u3010\u544a\u8b66\u3011"
parts = [
    "**%s <APP>**" % tag,
    "> \u670d\u52a1\u5668: %s" % server,
    "> \u65f6\u95f4: %s" % now,
    "> \u5f02\u5e38\u9879\u6570: %d" % len(lines),
    "> \u5f02\u5e38\u660e\u7ec6:",
]
for line in lines:
    parts.append("> - %s" % line)
if test_mode:
    parts.append("> \u4f01\u4e1a\u5fae\u4fe1\u673a\u5668\u4eba\u901a\u9053\u8fde\u901a\u6027\u6d4b\u8bd5\uff0c\u8bf7\u786e\u8ba4\u7fa4\u5185\u6536\u5230\u3002")
print(json.dumps({"msgtype": "markdown", "markdown": {"content": "\n".join(parts)}}, ensure_ascii=False))
PY
)" || { rm -f "${lines_file}"; log "[FAIL] payload build failed server=${SERVER_ID}"; exit 0; }
rm -f "${lines_file}"

set -a
# shellcheck disable=SC1090
. "${ENV_FILE}"
set +a
if [ -z "${WECOM_WEBHOOK:-}" ]; then
  log "[FAIL] webhook env missing file=${ENV_FILE}"
  exit 0
fi

curl_err_file="$(mktemp)"
curl_rc=0
resp="$(curl -sS --max-time 8 -H 'Content-Type: application/json' -d "${payload}" "${WECOM_WEBHOOK}" 2>"${curl_err_file}")" || curl_rc=$?
curl_err="$(cat "${curl_err_file}")"
rm -f "${curl_err_file}"
resp="$(printf '%s' "${resp}" | sed "s|${WECOM_WEBHOOK}|<redacted>|g")"
curl_err="$(printf '%s' "${curl_err}" | sed "s|${WECOM_WEBHOOK}|<redacted>|g")"

errcode="$(python3 - "${resp}" <<'PY'
import json, sys
try:
    print(str(json.loads(sys.argv[1].strip()).get("errcode", "MISSING")))
except Exception:
    print("INVALID_JSON")
PY
)"

if [ "${curl_rc}" -eq 0 ] && [ "${errcode}" = "0" ]; then
  if [ "${test_mode}" -eq 1 ]; then
    log "[TEST_SENT] errcode=0 server=${SERVER_ID}"
  else
    write_state "${signature}" "${now_ts}"
    log "[SENT] errcode=0 server=${SERVER_ID} signature=${signature:0:12} alerts=${#alert_lines[@]}"
  fi
else
  log "[FAIL] curl_rc=${curl_rc} errcode=${errcode} server=${SERVER_ID} resp=${resp:0:200} curl_err=${curl_err:0:200}"
fi
exit 0
