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
if ! [[ $url =~ ^[Hh][Tt][Tt][Pp][Ss]?://[^/] ]]; then
  warn 'DUCKPANEL_URL must be an absolute HTTP or HTTPS URL'
  exit 0
fi
if [[ $url == *'?'* || $url == *'#'* ]]; then
  warn 'DUCKPANEL_URL must not contain a query or fragment'
  exit 0
fi
while [[ $url == */ ]]; do url=${url%/}; done
umask 077
tmp=$(mktemp -d "${TMPDIR:-/tmp}/duckpanel.XXXXXXXX") || { warn 'cannot create temporary directory'; exit 0; }
trap 'rm -f "$tmp/release" "$tmp/auth" "$tmp/files" "$tmp/headers" "$tmp/reply" "$tmp/status"; rmdir "$tmp"' EXIT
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

first_value() {
  local key
  for key in "$@"; do
    if [[ -n ${!key} ]]; then printf '%s' "${!key}"; return; fi
  done
}

clean_repository() {
  local remote=${1%%[?#]*} scheme=https host path
  local scp='^[^/@:[:space:]]+@([^/@:[:space:]]+):(.+)$'
  local address='^(https?|ssh|git)://([^/]+)/(.+)$'
  local authority='^(\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9._-]+)(:[0-9]+)?$'
  if [[ $remote =~ $address ]]; then
    scheme=${BASH_REMATCH[1]}
    host=${BASH_REMATCH[2]##*@}
    path=${BASH_REMATCH[3]}
    [[ $host =~ $authority ]] || return
    if [[ $scheme == ssh || $scheme == git ]]; then
      scheme=https
      host=${BASH_REMATCH[1]}
    fi
  elif [[ $remote =~ $scp ]]; then
    host=${BASH_REMATCH[1]}
    path=${BASH_REMATCH[2]}
    [[ $host =~ $authority ]] || return
  else
    return
  fi
  while [[ $path == */ ]]; do path=${path%/}; done
  path=${path%.git}
  [[ -n $path ]] && printf '%s://%s/%s' "$scheme" "$host" "$path"
}

release_body() {
  local commit branch repository key value json
  local hash='^([[:xdigit:]]{40}|[[:xdigit:]]{64})$'
  local root=${SRCROOT:-.}
  # Xcode can allow listing the project folder but hide its checkout from git.
  if [[ ! -e $root/.git ]] && ls -1a "$root" | grep -Fx .git >/dev/null; then
    :
  elif git -C "$root" rev-parse HEAD:./ >/dev/null; then
    commit=$(git -C "$root" rev-parse HEAD) || commit=
    branch=$(git -C "$root" branch --show-current) || branch=
    repository=$(git -C "$root" remote get-url origin) || repository=
  fi
  if ! [[ $commit =~ $hash ]]; then
    commit=$(first_value GITHUB_SHA CI_COMMIT_SHA VERCEL_GIT_COMMIT_SHA CF_PAGES_COMMIT_SHA \
      BITBUCKET_COMMIT CIRCLE_SHA1 BUILDKITE_COMMIT BITRISE_GIT_COMMIT EAS_BUILD_GIT_COMMIT_HASH)
  fi
  [[ $commit =~ $hash ]] || commit=
  commit=$(printf '%s' "$commit" | tr A-F a-f)
  if [[ -z $branch ]]; then
    branch=$(first_value GITHUB_HEAD_REF CI_MERGE_REQUEST_SOURCE_BRANCH_NAME CI_COMMIT_BRANCH \
      VERCEL_GIT_COMMIT_REF CF_PAGES_BRANCH BITBUCKET_BRANCH CIRCLE_BRANCH BITRISE_GIT_BRANCH)
  fi
  if [[ -z $repository ]]; then
    if [[ -n $GITHUB_SERVER_URL && -n $GITHUB_REPOSITORY ]]; then
      repository=$GITHUB_SERVER_URL/$GITHUB_REPOSITORY
    else
      repository=$CI_PROJECT_URL
    fi
  fi
  repository=$(clean_repository "$repository")
  plutil -create binary1 "$tmp/release" >/dev/null || { printf '{}'; return; }
  for key in commit branch repository; do
    value=${!key}
    [[ -n $value ]] || continue
    (( $(printf '%s' "$value" | LC_ALL=en_US.UTF-8 wc -m) <= 500 )) || continue
    plutil -insert "$key" -string "$value" "$tmp/release" >/dev/null
  done
  json=$(plutil -convert json -o - "$tmp/release") || json='{}'
  printf '%s' "$json"
}

history_json() {
  local id shallow partial=true limit=1 range=HEAD
  for id in "$@"; do
    [[ $id =~ ^[[:xdigit:]]{7,64}$ ]] || continue
    (( SECONDS < deadline )) || return 1
    git -C "$root" merge-base --is-ancestor "$id" HEAD
    case $? in
      0) range="$id..HEAD"; limit=1000; partial=false; break ;;
      1|128) ;;
      *) return 1 ;;
    esac
  done
  (( SECONDS < deadline )) || return 1
  shallow=$(git -C "$root" rev-parse --is-shallow-repository) || return 1
  case $shallow in
    true) partial=true; limit=1000 ;;
    false) ;;
    *) return 1 ;;
  esac
  (( SECONDS < deadline )) || return 1
  git -C "$root" -c core.quotePath=false log -n "$limit" "$range" --name-only \
    --format=%x1e%H%x1f%an%x1f%ae%x1f%aI%x1f%B%x1f |
    iconv -f UTF-8 -t UTF-8 -c |
    LC_ALL=en_US.UTF-8 awk -v partial="$partial" '
    BEGIN {
      RS="\036"; FS="\037"
      for (i=1;i<32;i++) escape[sprintf("%c",i)]=sprintf("\\u%04x",i)
      escape["\""]="\\\""; escape["\\"]="\\\\"
      # Older macOS awk indexes bytes even in a UTF-8 locale.
      if (length("😀")>1)
        for (i=128;i<192;i++) continuation[sprintf("%c",i)]=1
      printf "{\"commits_partial\":%s,\"commits\":[",partial
    }
    function quote(s, truncate,    i,c,n,out,pending) {
      out="\""
      for (i=1;i<=length(s);i++) {
        c=substr(s,i,1)
        if (truncate && !(c in continuation) && ++n>4000) break
        if (truncate && c=="\n") {pending=pending escape[c]; continue}
        out=out pending; pending=""
        out=out ((c in escape) ? escape[c] : c)
      }
      return out "\""
    }
    NR==1 && !length {next}
    NF!=6 {exit 1}
    {
      if (count++) printf ","
      printf "{\"id\":%s,\"author\":{\"name\":%s,\"email\":%s},",quote($1),quote($2),quote($3)
      printf "\"time\":%s,\"message\":%s,\"files\":[",quote($4),quote($5,1)
      total=split($6,paths,"\n"); sep=""
      for (i=1;i<=total;i++) if (length(paths[i])) {
        printf "%s%s",sep,quote(paths[i]); sep=","
      }
      printf "]}"
    }
    END {print "]}"}
    '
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
    -X PUT -H "@$tmp/auth" -H 'Content-Type: application/json' --data "$(release_body)" \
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
