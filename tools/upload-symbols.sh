#!/bin/bash
set +x
if [[ -z $DUCKPANEL_UPLOAD_TOKEN ]]; then
  echo 'duckpanel: no DUCKPANEL_UPLOAD_TOKEN; no symbols uploaded'
  exit 0
fi

set -o pipefail
export LC_ALL=C
export -n DUCKPANEL_UPLOAD_TOKEN
exec 2>/dev/null
warn() { printf 'warning: duckpanel: %s\n' "${1//"$DUCKPANEL_UPLOAD_TOKEN"/[redacted]}"; }
folder=${1:-$DWARF_DSYM_FOLDER_PATH}
if [[ -z $folder || ! -d $folder ]]; then
  echo 'duckpanel: no dSYMs found'
  exit 0
fi
url=${DUCKPANEL_URL:-https://ingest.duckpanel.io}
umask 077
tmp=$(mktemp -d "${TMPDIR:-/tmp}/duckpanel.XXXXXXXX") || { warn 'cannot create temporary directory'; exit 0; }
trap 'rm -f "$tmp/auth" "$tmp/files" "$tmp/headers" "$tmp/reply" "$tmp/status"; rmdir "$tmp"' EXIT
if [[ $DUCKPANEL_UPLOAD_TOKEN == *$'\n'* || $DUCKPANEL_UPLOAD_TOKEN == *$'\r'* ]] ||
   ! printf 'Authorization: Bearer %s\n' "$DUCKPANEL_UPLOAD_TOKEN" > "$tmp/auth"; then
  warn 'cannot prepare authorization header'
  exit 0
fi

encode() {
  local i c
  for ((i=0; i<${#1}; i++)); do
    c=${1:i:1}
    case $c in
      [a-zA-Z0-9.~_-]) printf '%s' "$c" ;;
      *) printf '%%%02X' "'$c" ;;
    esac
  done
}

request() {
  local attempt delay codes
  local args=(-q -s --connect-timeout 20 --max-time 600 --header "@$tmp/auth" -D "$tmp/headers" -o "$tmp/reply" -w '%{http_code}')
  for attempt in 1 2; do
    if [[ $1 == GET ]]; then
      status=$(curl "${args[@]}" "${url%/}/v1/symbols/check?fingerprint=$hash") ||
        { warn "symbol check failed (curl exit $?)"; return 1; }
    else
      gzip -c < "$path" | curl "${args[@]}" -X PUT -H 'Content-Encoding: gzip' \
        -H 'Content-Type: application/octet-stream' -H 'Expect:' --data-binary @- \
        "${url%/}/v1/symbols?name=$name&fingerprint=$hash" > "$tmp/status"
      # With pipefail, $? alone cannot distinguish a gzip failure from a curl failure.
      codes=("${PIPESTATUS[@]}")
      if (( codes[1] )); then
        warn "symbol upload failed (curl exit ${codes[1]})"
        return 1
      elif (( codes[0] )); then
        warn "symbol upload failed (gzip exit ${codes[0]})"
        return 1
      fi
      status=$(< "$tmp/status")
    fi
    [[ $status == 429 && $attempt == 1 ]] || return 0
    delay=$(grep -i '^Retry-After:' "$tmp/headers" | sed -E 's/^[^:]+:[[:space:]]*([0-9]+).*/\1/' | tail -1)
    [[ $delay =~ ^[0-9]{1,2}$ ]] || delay=60
    (( 10#$delay > 60 )) && delay=60
    sleep "$delay"
  done
}

field() {
  local value
  value=$(plutil -extract "$1" raw -expect string -n -o - "$tmp/reply") || return 1
  printf "%s" "$value" | tr '\r\n' ' '
}

upload() {
  local path=$1 hash size status state reason name
  size=$(stat -f %z "$path") || { warn 'cannot read symbol file size'; return; }
  if (( size > 2147483648 )); then
    warn 'symbol file exceeds 2 GiB, skipping'
    return
  fi
  hash=$(shasum -a 256 < "$path") || { warn 'cannot hash symbol file'; return; }
  hash=${hash%% *}
  request GET || return
  if [[ $status == 200 ]]; then
    state=$(field state)
    case $state in
      failed|too_large) warn "already there ($state)" ;;
      '') warn 'missing symbol state' ;;
      *) printf 'duckpanel: already there (%s)\n' "${state//"$DUCKPANEL_UPLOAD_TOKEN"/[redacted]}" ;;
    esac
    return
  fi
  if [[ $status == 404 ]]; then
    name=$(encode "${path##*/}")
    request PUT || return
    if [[ $status == 202 || $status == 200 ]]; then
      echo 'duckpanel: uploaded'
      return
    fi
  fi
  reason=$(field reason)
  [[ -n $reason ]] || reason=$(field error)
  warn "${reason:-HTTP $status}"
  case $status in 401|409|503) exit 0 ;; esac
}

[[ $folder == /* ]] || folder=./$folder
find "$folder" -type f -path '*.dSYM/Contents/Resources/DWARF/*' -print0 > "$tmp/files" ||
  { warn 'cannot search dSYM folder'; exit 0; }
found=false
while IFS= read -r -d '' path; do
  kind=$(file -b "$path") || { warn 'cannot inspect symbol file'; continue; }
  [[ $kind == *Mach-O* ]] || continue
  found=true
  upload "$path"
done < "$tmp/files"
$found || echo 'duckpanel: no dSYMs found'
exit 0
