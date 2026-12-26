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
url=${DUCKPANEL_URL:-https://ingest.duckpanel.io}
if [[ $url == *'?'* || $url == *'#'* ]]; then
  warn 'DUCKPANEL_URL must not contain a query or fragment'
  exit 0
fi
while [[ $url == */ ]]; do url=${url%/}; done
umask 077
tmp=$(mktemp -d "${TMPDIR:-/tmp}/duckpanel.XXXXXXXX") || { warn 'cannot create temporary directory'; exit 0; }
trap 'rm -f "$tmp/auth" "$tmp/files" "$tmp/headers" "$tmp/reply" "$tmp/status"; rmdir "$tmp"' EXIT
if [[ $DUCKPANEL_UPLOAD_TOKEN == *$'\n'* || $DUCKPANEL_UPLOAD_TOKEN == *$'\r'* ]] ||
   ! printf 'Authorization: Bearer %s\n' "$DUCKPANEL_UPLOAD_TOKEN" > "$tmp/auth"; then
  warn 'cannot prepare authorization header'
  exit 0
fi

encode() {
  local i c byte
  for ((i=0; i<${#1}; i++)); do
    c=${1:i:1}
    case $c in
      [a-zA-Z0-9.~_-]) printf '%s' "$c" ;;
      # macOS Bash treats bytes above 127 as signed.
      *) printf -v byte '%d' "'$c"; printf '%%%02X' "$((byte & 255))" ;;
    esac
  done
}

register_release() {
  local name=$DUCKPANEL_RELEASE version build status plist=$TARGET_BUILD_DIR/$INFOPLIST_PATH
  if [[ $CONFIGURATION == [Dd][Ee][Bb][Uu][Gg] ]]; then
    echo 'duckpanel: debug build; release not registered'
    return
  fi
  if [[ -z $name ]]; then
    if [[ -n $TARGET_BUILD_DIR && -n $INFOPLIST_PATH ]] && plutil -lint -- "$plist" >/dev/null; then
      version=$(plutil -extract CFBundleShortVersionString raw -n -o - -- "$plist") || version=
      build=$(plutil -extract CFBundleVersion raw -n -o - -- "$plist") || build=
    else
      version=$MARKETING_VERSION
      build=$CURRENT_PROJECT_VERSION
    fi
    if [[ -z $version ]]; then
      echo 'duckpanel: no release to register'
      return
    fi
    name=$version${build:+ ($build)}
  fi
  if (( $(printf '%s' "$name" | LC_ALL=en_US.UTF-8 wc -m) > 200 )); then
    warn 'release name exceeds 200 characters'
    return
  fi
  status=$(curl -q -s --max-time "${DUCKPANEL_TEST_TIMEOUT:-10}" -o /dev/null -w '%{http_code}' \
    -X PUT -H "@$tmp/auth" -H 'Content-Type: application/json' --data '{}' \
    --path-as-is --url "$url/v1/releases/$(encode "$name")") ||
    { warn "release registration failed (curl exit $?)"; return; }
  if [[ $status == 2?? ]]; then
    name=${name//"$DUCKPANEL_UPLOAD_TOKEN"/[redacted]}
    printf 'duckpanel: release %s registered\n' "${name//[$'\r\n']/ }"
  else
    warn "release registration failed (HTTP $status)"
  fi
}

register_release
folder=${1:-$DWARF_DSYM_FOLDER_PATH}
if [[ -z $folder || ! -d $folder ]]; then
  echo 'duckpanel: no dSYMs found'
  exit 0
fi

request() {
  local attempt delay codes
  local args=(-q -s --connect-timeout 20 --max-time 600 --header "@$tmp/auth" -D "$tmp/headers" -o "$tmp/reply" -w '%{http_code}')
  for attempt in 1 2; do
    if [[ $1 == GET ]]; then
      status=$(curl "${args[@]}" "$url/v1/symbols/check?fingerprint=$hash") ||
        { warn "symbol check failed (curl exit $?)"; return 1; }
    else
      gzip -c < "$path" | curl "${args[@]}" -X PUT -H 'Content-Encoding: gzip' \
        -H 'Content-Type: application/octet-stream' -H 'Expect:' --data-binary @- \
        "$url/v1/symbols?name=$name&fingerprint=$hash" > "$tmp/status"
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
