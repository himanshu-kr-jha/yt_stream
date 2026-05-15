#!/usr/bin/env bash
# yts — manage YouTube-live -> RTSP fake cameras via the local control plane.
#
# Usage:
#   yts add <youtube_url> [name]    create a fake camera, wait for it on MediaMTX, print URLs
#   yts ls                           list active fake cameras
#   yts rm <name|all>                stop and remove a (or all) fake cameras
#   yts urls <name>                  print the consumer URLs for a stream
#   yts logs [name]                  follow the API logs (optionally filtered)
#   yts mtx                          show every active path on MediaMTX
#   yts probe <name>                 ffprobe the resulting RTSP URL
#
# Reads .env at the project root for API_PORT, API_KEY, MEDIAMTX_BASE_URL.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="$ROOT_DIR/.env"

if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

API_PORT="${API_PORT:-8765}"
API_KEY="${API_KEY:-change-me-please}"
MEDIAMTX_BASE_URL="${MEDIAMTX_BASE_URL:-rtsp://visionuser:vision123@mediamtx:8554}"
HLS_PORT="${HLS_PORT:-8888}"
WEBRTC_PORT="${WEBRTC_PORT:-8889}"

API="http://localhost:${API_PORT}"

# Parse "rtsp://user:pass@host:port" — keep creds, swap container-DNS host for LAN IP.
parse_mtx() {
  local url="$1"
  local rest="${url#rtsp://}"
  local creds=""
  if [[ "$rest" == *"@"* ]]; then
    creds="${rest%@*}@"
    rest="${rest##*@}"
  fi
  local host="${rest%%:*}"
  local port="${rest##*:}"
  [[ "$host" == "$port" ]] && port="8554"
  local lan_ip=""
  # macOS: ipconfig getifaddr; Linux: hostname -I
  lan_ip=$(ipconfig getifaddr en0 2>/dev/null) \
    || lan_ip=$(ipconfig getifaddr en1 2>/dev/null) \
    || lan_ip=$(hostname -I 2>/dev/null | awk '{print $1}') \
    || lan_ip=""
  local pub_host="${lan_ip:-127.0.0.1}"
  # One field per line — preserves empty creds. `read` with whitespace IFS
  # would otherwise collapse a leading empty token and shift the rest left.
  printf '%s\n%s\n%s\n' "$creds" "$pub_host" "$port"
}

{ IFS= read -r MTX_CREDS
  IFS= read -r PUB_HOST
  IFS= read -r MTX_PORT
} < <(parse_mtx "$MEDIAMTX_BASE_URL")

# Only pass -u to curl when creds are actually set; otherwise curl prompts for a password.
MTX_AUTH=()
[[ -n "${MTX_CREDS%@}" ]] && MTX_AUTH=(-u "${MTX_CREDS%@}")

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing dependency: $1" >&2; exit 1; }; }
need curl
need jq

api_call() {
  local method="$1" path="$2" data="${3:-}"
  if [[ -n "$data" ]]; then
    curl -sS -X "$method" "${API}${path}" \
      -H "x-api-key: ${API_KEY}" -H "content-type: application/json" \
      -d "$data"
  else
    curl -sS -X "$method" "${API}${path}" -H "x-api-key: ${API_KEY}"
  fi
}

auto_name() {
  local url="$1"
  local id
  id=$(echo "$url" | grep -oE 'v=[A-Za-z0-9_-]+' | head -1 | cut -c3-)
  if [[ -z "$id" ]]; then
    id=$(echo "$url" | grep -oE '[A-Za-z0-9_-]{11}' | head -1)
  fi
  if [[ -z "$id" ]]; then
    id="stream$(date +%s)"
  fi
  echo "yt-${id}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '-' | sed 's/-*$//'
}

cmd_add() {
  # usage:
  #   yts add <youtube_url> [name]                        push to local MediaMTX
  #   yts add <youtube_url> -t rtsp://host:8554/path      push to a remote MediaMTX
  #   yts add <youtube_url> name -t rtsp://host:8554/path same, with our internal name
  local url="" name="" target=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -t|--target) target="$2"; shift 2 ;;
      -h|--help)   echo "yts add <youtube_url> [name] [-t rtsp://host:port/path]"; return 0 ;;
      *)
        if [[ -z "$url" ]]; then url="$1"
        elif [[ -z "$name" ]]; then name="$1"
        else echo "unexpected arg: $1" >&2; exit 64
        fi
        shift ;;
    esac
  done
  [[ -n "$url" ]] || { echo "usage: yts add <youtube_url> [name] [-t rtsp://host:port/path]" >&2; exit 64; }
  [[ -n "$name" ]] || name="$(auto_name "$url")"

  if [[ -n "$target" ]]; then
    echo "Creating stream '${name}' from ${url}"
    echo "  pushing to external target: ${target}"
    local body
    body=$(jq -nc --arg n "$name" --arg u "$url" --arg t "$target" \
            '{name:$n, youtube_url:$u, push_target:$t}')
  else
    echo "Creating stream '${name}' from ${url}"
    local body
    body=$(jq -nc --arg n "$name" --arg u "$url" '{name:$n, youtube_url:$u}')
  fi

  local resp
  resp=$(api_call POST /streams "$body") || true
  if echo "$resp" | jq -e .detail >/dev/null 2>&1; then
    echo "  error: $(echo "$resp" | jq -r .detail)" >&2
    exit 1
  fi

  if [[ -n "$target" ]]; then
    # We can't peek at a remote MediaMTX's API without creds, so just poll our
    # supervisor's status field and print the resolved target.
    printf '  waiting for supervisor to start pipeline'
    local deadline=$(( $(date +%s) + 60 ))
    while [[ $(date +%s) -lt $deadline ]]; do
      local s
      s=$(api_call GET "/streams/${name}" | jq -r '.status')
      if [[ "$s" == "running" ]]; then echo " — running"; break; fi
      printf '.'
      sleep 2
    done
    echo
    api_call GET "/streams/${name}" | jq
    cat <<EOF

  Pushed to: ${target}
  Ask the remote MediaMTX owner to consume:
    ffplay -rtsp_transport tcp '${target}'

EOF
    return 0
  fi

  printf '  waiting for stream to land on MediaMTX'
  local deadline=$(( $(date +%s) + 90 ))
  while [[ $(date +%s) -lt $deadline ]]; do
    if curl -sf "${MTX_AUTH[@]}" "http://127.0.0.1:9997/v3/paths/get/${name}" 2>/dev/null \
        | jq -e '.ready == true' >/dev/null 2>&1; then
      echo " — ready"
      cmd_urls "$name"
      return 0
    fi
    printf '.'
    sleep 2
  done
  echo
  echo "  WARNING: still not ready after 90s. Current status:"
  api_call GET "/streams/${name}" | jq
}

cmd_ls() {
  api_call GET /streams | jq -r '
    if length == 0 then "(no streams)"
    else
      (["NAME","STATUS","RESTARTS","STARTED_AT","LAST_ERROR"] | @tsv),
      (.[] | [.name, .status, (.restart_count|tostring),
              (if .started_at then (.started_at|todate) else "-" end),
              (.last_error // "-")] | @tsv)
    end' | column -t -s $'\t'
}

cmd_rm() {
  [[ $# -ge 1 ]] || { echo "usage: yts rm <name|all>" >&2; exit 64; }
  if [[ "$1" == "all" ]]; then
    local names
    names=$(api_call GET /streams | jq -r '.[].name')
    [[ -z "$names" ]] && { echo "(nothing to remove)"; return 0; }
    for n in $names; do
      api_call DELETE "/streams/$n" >/dev/null && echo "removed: $n"
    done
  else
    api_call DELETE "/streams/$1" >/dev/null && echo "removed: $1"
  fi
}

cmd_urls() {
  [[ $# -ge 1 ]] || { echo "usage: yts urls <name>" >&2; exit 64; }
  local name="$1"
  local cred_url="${MTX_CREDS}${PUB_HOST}:${MTX_PORT}/${name}"
  cat <<EOF

  RTSP  : rtsp://${cred_url}
  HLS   : http://${PUB_HOST}:${HLS_PORT}/${name}
  WebRTC: http://${PUB_HOST}:${WEBRTC_PORT}/${name}

  ffplay:
    ffplay -rtsp_transport tcp 'rtsp://${cred_url}'

  VLC:
    Media -> Open Network Stream -> rtsp://${cred_url}

EOF
}

cmd_logs() {
  if [[ $# -ge 1 ]]; then
    docker logs -f ytstream-api 2>&1 | grep --line-buffered -i "$1"
  else
    docker logs -f ytstream-api
  fi
}

cmd_mtx() {
  curl -sS "${MTX_AUTH[@]}" "http://127.0.0.1:9997/v3/paths/list" \
    | jq -r '
      if .itemCount == 0 then "(no paths)"
      else
        (["PATH","READY","SOURCE","TRACKS","READERS","BYTES_IN"] | @tsv),
        (.items[] | [.name, (.ready|tostring), (.source.type // "-"),
                     ((.tracks // []) | join(",")),
                     ((.readers // []) | length | tostring),
                     ((.bytesReceived // 0) | tostring)] | @tsv)
      end' | column -t -s $'\t'
}

cmd_probe() {
  [[ $# -ge 1 ]] || { echo "usage: yts probe <name>" >&2; exit 64; }
  local name="$1"
  # If the stream has a custom push_target, probe THAT (remote MediaMTX).
  # Otherwise use the local MediaMTX URL.
  local info url
  info=$(api_call GET "/streams/${name}" 2>/dev/null)
  local target
  target=$(echo "$info" | jq -r '.push_target // empty' 2>/dev/null)
  if [[ -n "$target" && "$target" != "null" ]] \
     && [[ "$target" != "rtsp://${MTX_CREDS}mediamtx:${MTX_PORT}/${name}" ]] \
     && [[ "$target" != "rtsp://${MTX_CREDS}127.0.0.1:${MTX_PORT}/${name}" ]]; then
    url="$target"
  else
    url="rtsp://${MTX_CREDS}${PUB_HOST}:${MTX_PORT}/${name}"
  fi
  echo "ffprobe ${url}"
  timeout 10 ffprobe -v error -rtsp_transport tcp \
    -show_entries stream=codec_name,codec_type,width,height,r_frame_rate \
    -of default=noprint_wrappers=1 "$url"
}

cmd_check() {
  # Full read-side health check for a stream:
  #   1. supervisor status
  #   2. TCP reach to the target MediaMTX
  #   3. ffprobe pulls back at least one frame
  #   4. byte counter advances (proves bytes flowing right now)
  [[ $# -ge 1 ]] || { echo "usage: yts check <name>" >&2; exit 64; }
  local name="$1"
  local info target host port
  info=$(api_call GET "/streams/${name}" 2>/dev/null)
  if [[ -z "$info" ]] || echo "$info" | jq -e .detail >/dev/null 2>&1; then
    echo "stream '${name}' not found in our API" >&2; exit 1
  fi
  target=$(echo "$info" | jq -r '.push_target')
  # split scheme/creds/host/port from the target
  local rest="${target#rtsp://}"
  [[ "$rest" == *"@"* ]] && rest="${rest##*@}"
  host="${rest%%:*}"
  port="${rest#*:}"; port="${port%%/*}"
  [[ "$host" == "$port" ]] && port="8554"

  local status restarts last_err
  status=$(echo "$info"   | jq -r '.status')
  restarts=$(echo "$info" | jq -r '.restart_count')
  last_err=$(echo "$info" | jq -r '.last_error // "-"')
  echo "stream:      ${name}"
  echo "supervisor:  status=${status} restarts=${restarts} last_error=${last_err}"
  echo "push_target: ${target}"

  printf "TCP reach:   "
  if docker exec ytstream-api bash -c "timeout 5 bash -c '</dev/tcp/${host}/${port}'" 2>/dev/null; then
    echo "OK (${host}:${port})"
  else
    echo "FAIL — container can't reach ${host}:${port}"
    return 1
  fi

  echo "ffprobe ..."
  local out="" rc=0
  out=$(timeout 15 ffprobe -v warning -rtsp_transport tcp \
        -show_entries stream=codec_name,codec_type,width,height,r_frame_rate \
        -of default=noprint_wrappers=1 "$target" 2>&1) || rc=$?
  [[ -n "$out" ]] && echo "$out"
  if [[ $rc -eq 0 ]] && echo "$out" | grep -q '^codec_name='; then
    echo "ffprobe:     OK"
  else
    echo "ffprobe:     FAIL (rc=$rc) — read-auth, path not ready, or network loss"
  fi

  # Byte-counter delta only works for local MediaMTX (we have API creds).
  if [[ "$host" == "mediamtx" || "$host" == "127.0.0.1" || "$host" == "$PUB_HOST" ]]; then
    local b1 b2
    b1=$(curl -sS "${MTX_AUTH[@]}" "http://127.0.0.1:9997/v3/paths/get/${name}" 2>/dev/null | jq -r '.bytesReceived // 0')
    sleep 3
    b2=$(curl -sS "${MTX_AUTH[@]}" "http://127.0.0.1:9997/v3/paths/get/${name}" 2>/dev/null | jq -r '.bytesReceived // 0')
    local delta=$(( b2 - b1 ))
    if [[ $delta -gt 0 ]]; then
      echo "bytes/3s:    +${delta} (~$(( delta * 8 / 3000 )) kbps) — flowing ✅"
    else
      echo "bytes/3s:    0 — no data right now ❌"
      return 1
    fi
  else
    echo "byte counter: skipped (remote MediaMTX — ask its owner to check its own /v3/paths/get/${name})"
  fi
}

cmd_help() {
  cat <<'EOF'
yts — manage YouTube-live -> RTSP fake cameras via the local control plane.

COMMANDS

  yts add <youtube_url> [name] [-t rtsp://host:port/path]
      Create a fake camera. Auto-derives a name from the YouTube ID if you
      don't supply one. By default publishes to the local MediaMTX configured
      in .env (MEDIAMTX_BASE_URL). Use -t / --target to push elsewhere.

      Examples:
        yts add https://www.youtube.com/watch?v=jfKfPfyJRdk
        yts add https://www.youtube.com/watch?v=jfKfPfyJRdk lofi-test
        yts add https://www.youtube.com/watch?v=jfKfPfyJRdk lofi-mirror \
            -t rtsp://user:pass@remote.host:8554/lofi-mirror

  yts ls
      Tabular list of all fake cameras: name, status, restart count,
      start time, last_error. Use this first when something feels wrong.

  yts rm <name|all>
      Stop and remove one camera, or every camera at once.
      Examples:
        yts rm lofi-test
        yts rm all

  yts urls <name>
      Re-print the consumer URLs (RTSP, HLS, WebRTC) for a stream.
      Useful when you forgot what 'add' printed.

  yts probe <name>
      ffprobe the stream URL — confirms codec, resolution, framerate.
      Automatically picks the remote URL if the stream has a custom push_target,
      otherwise probes the local MediaMTX.

  yts check <name>
      Full read-side health audit: supervisor status, TCP reachability of the
      target MediaMTX, ffprobe handshake, and byte-flow delta over 3 seconds.
      Use this to definitively answer "can MediaMTX serve this stream to a
      reader right now?". Works for both local and remote push targets.

  yts mtx
      Show every active path on MediaMTX — real cameras, your fakes, and
      any other publishers. Includes byte counters as proof of data flow.

  yts logs [filter]
      Follow the API container's logs. Optional filter (any case-insensitive
      substring): yts logs lofi    follows only lines containing "lofi".

  yts help | -h | --help
      This message.

ENVIRONMENT (read from .env at project root)

  API_PORT           local control-plane port (default 8765)
  API_KEY            auth header for the control plane
  MEDIAMTX_BASE_URL  rtsp://user:pass@host:port — default push target
  HLS_PORT           MediaMTX HLS port for consumer URLs (default 8888)
  WEBRTC_PORT        MediaMTX WebRTC port for consumer URLs (default 8889)

CONSUMER URLS PRINTED BY 'add' / 'urls'

  RTSP    rtsp://user:pass@<lan-ip>:8554/<name>      ffplay, VLC, your app
  HLS     http://<lan-ip>:8888/<name>                any browser, mobile
  WebRTC  http://<lan-ip>:8889/<name>                low-latency browser

EOF
}

sub="${1:-help}"
shift || true
case "$sub" in
  add)   cmd_add   "$@" ;;
  ls)    cmd_ls    "$@" ;;
  rm)    cmd_rm    "$@" ;;
  urls)  cmd_urls  "$@" ;;
  logs)  cmd_logs  "$@" ;;
  mtx)   cmd_mtx   "$@" ;;
  probe) cmd_probe "$@" ;;
  check) cmd_check "$@" ;;
  help|-h|--help) cmd_help ;;
  *) echo "unknown command: $sub" >&2; cmd_help; exit 64 ;;
esac
