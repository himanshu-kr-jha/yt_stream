#!/usr/bin/env bash
# One-shot: pull a YouTube live URL with yt-dlp and push to any RTSP/RTMP/SRT target.
# Standalone alternative to the FastAPI control plane.
#
# Usage:
#   scripts/push_oneshot.sh <youtube_url> <output_url>

set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "usage: $0 <youtube_url> <output_url>" >&2
  exit 64
fi

YT_URL="$1"
OUT_URL="$2"
BACKOFF=5
MAX_BACKOFF=30

while true; do
  echo "[$(date -Is)] resolving manifest..."
  MANIFEST=$(yt-dlp -g -f 'best[protocol^=m3u8]/best' "$YT_URL" | head -n1 || true)
  if [[ -z "${MANIFEST}" ]]; then
    echo "[$(date -Is)] failed to resolve manifest; retrying in ${BACKOFF}s" >&2
    sleep "$BACKOFF"
    BACKOFF=$(( BACKOFF * 2 < MAX_BACKOFF ? BACKOFF * 2 : MAX_BACKOFF ))
    continue
  fi

  FMT_FLAG=()
  case "$OUT_URL" in
    rtsp://*) FMT_FLAG=(-f rtsp -rtsp_transport tcp) ;;
    rtmp://*|rtmps://*) FMT_FLAG=(-f flv) ;;
    srt://*) FMT_FLAG=(-f mpegts) ;;
  esac

  echo "[$(date -Is)] streaming -> ${OUT_URL}"
  ffmpeg -hide_banner -loglevel warning \
    -fflags +genpts+discardcorrupt \
    -rw_timeout 15000000 \
    -reconnect 1 -reconnect_at_eof 1 -reconnect_streamed 1 -reconnect_delay_max 10 \
    -i "${MANIFEST}" \
    -c:v copy -c:a aac -b:a 128k -ar 44100 \
    "${FMT_FLAG[@]}" "${OUT_URL}" || true

  echo "[$(date -Is)] ffmpeg exited; reconnecting in ${BACKOFF}s"
  sleep "$BACKOFF"
  BACKOFF=$(( BACKOFF * 2 < MAX_BACKOFF ? BACKOFF * 2 : MAX_BACKOFF ))
done
