# yt_stream — Mac setup guide

`yt_stream` is a small FastAPI control plane that turns any YouTube live URL
into an RTSP "fake camera" served by MediaMTX. Each stream runs a
`streamlink | ffmpeg` pipeline inside a Docker container, supervised by the
API. A `yts` shell wrapper is provided so day-to-day use is one short command.

```
            ┌─────────────┐   POST /streams   ┌──────────────────┐
   you  ──► │  yts (CLI)  │ ────────────────► │   ytstream-api   │
            └─────────────┘                   │  (FastAPI + uvi) │
                                              └──────┬───────────┘
                                                     │ streamlink | ffmpeg
                                                     ▼
                                              ┌──────────────────┐
                                              │     MediaMTX     │ ──► RTSP/HLS/WebRTC
                                              │ (VisionPlatform) │
                                              └──────────────────┘
```

This setup uses **VisionPlatform's MediaMTX** — the `ytstream-api` container
reaches it via `host.docker.internal`, which Docker Desktop resolves to your
Mac's loopback. VisionPlatform's MediaMTX is port-mapped to the host, so this
works without sharing Docker networks.

---

## 0. Prerequisites

| Thing              | Why                                           | How to install on Mac                             |
| ------------------ | --------------------------------------------- | ------------------------------------------------- |
| **Homebrew**       | Package manager for everything else           | See https://brew.sh                               |
| **Docker Desktop** | Runs the API + ffmpeg pipeline in a container | `brew install --cask docker` then launch it once  |
| **git**            | Clone the repo                                | `brew install git`                                |
| **curl**           | Talk to the API                               | Preinstalled on macOS                             |
| **jq**             | JSON parsing in the `yts` wrapper             | `brew install jq`                                 |
| **ffmpeg**         | Optional — only for `yts probe` / `yts check` | `brew install ffmpeg`                             |

**VisionPlatform must be running first.** At minimum the `mediamtx` container:

```bash
cd ~/Documents/VisionPlatform
docker compose up -d mediamtx

# Verify:
docker ps --filter name=mediamtx       # should show "Up"
curl -s -u visionuser:vision123 http://127.0.0.1:9997/v3/paths/list | head -c 80
```

---

## 1. Clone the repo

```bash
git clone <your-repo-url> yt_stream
cd yt_stream
```

Layout:

```
yt_stream/
├── api/                  FastAPI app + Dockerfile
├── scripts/yts.sh        CLI wrapper (the `yts` alias points here)
├── docker-compose.yml
├── .env                  pre-configured for VisionPlatform's MediaMTX
└── README.md
```

---

## 2. Configure `.env`

The `.env` is pre-configured for VisionPlatform's MediaMTX:

```ini
# VisionPlatform's MediaMTX — reached via host.docker.internal from
# inside the ytstream-api container. Credentials match mediamtx.yml.
MEDIAMTX_BASE_URL=rtsp://visionuser:vision123@host.docker.internal:8554

# Control-plane port on the Mac
API_PORT=8765

# Auth header on every yts/API call.
API_KEY=divyank-643

# yt-dlp / ffmpeg tuning — defaults are fine
YTDLP_FORMAT=best[protocol^=m3u8]/best
FFMPEG_RECONNECT_DELAY=5
```

> **No changes needed** if you're using the default VisionPlatform setup.

---

## 3. Build and start

```bash
cd ~/Documents/tools/yt_stream

docker compose up -d --build
docker compose ps                           # ytstream-api should be "healthy" after ~20s
curl -s http://localhost:8765/healthz
# {"ok":true,"mediamtx_base_url":"rtsp://visionuser:vision123@host.docker.internal:8554"}
```

Tail logs while debugging:

```bash
docker compose logs -f api
```

---

## 4. Install the `yts` shell alias

```bash
chmod +x scripts/yts.sh
echo "alias yts='$(pwd)/scripts/yts.sh'" >> ~/.zshrc
source ~/.zshrc
```

Verify:

```bash
yts help
```

---

## 5. Your first stream (local MediaMTX)

```bash
# Push a YouTube live URL into VisionPlatform's MediaMTX as path /lofi
yts add 'https://www.youtube.com/watch?v=jfKfPfyJRdk' lofi

# List what's running
yts ls

# Check MediaMTX paths
yts mtx

# Play it back (any RTSP player — VLC, ffplay, mpv)
ffplay -rtsp_transport tcp rtsp://visionuser:vision123@127.0.0.1:8554/lofi

# Or view via HLS in a browser:
# http://localhost:8888/lofi

# Health audit
yts check lofi

# Stop and remove
yts rm lofi
```

> **Note:** From your Mac, use `127.0.0.1` to reach MediaMTX (not
> `host.docker.internal`). The container hostname only resolves inside Docker.

---

## 6. Push to a friend's laptop (remote MediaMTX)

Use the `-t` (target) flag to push the YouTube stream directly to a remote
MediaMTX on your friend's public IP. The stream flows from your Mac to their
MediaMTX — they can then play it locally.

```
  Your Mac                              Friend's Laptop
  ┌──────────────┐    RTSP push         ┌──────────────┐
  │ ytstream-api │ ──────────────────►  │   MediaMTX   │
  │  streamlink  │   public internet    │  :8554/demo  │
  │    ffmpeg    │                      └──────┬───────┘
  └──────────────┘                             │
                                         ffplay / VLC / browser
```

### Step-by-step

**A. Your friend sets up MediaMTX on their laptop:**

```bash
# Quickest way — one Docker command:
docker run -d --name mediamtx --restart unless-stopped \
  -p 8554:8554 -p 8888:8888 -p 8889:8889 -p 9997:9997 \
  bluenviron/mediamtx:latest

# Verify it's listening:
nc -zv 127.0.0.1 8554
```

> By default MediaMTX allows anonymous publish/read — no credentials needed.
> If they want auth, they should configure `mediamtx.yml` and share the
> credentials with you.

**B. Your friend shares their public IP** (or a tailscale/ngrok/wireguard address):

```bash
# They can find it with:
curl -s ifconfig.me
# e.g. 203.0.113.42
```

> **Firewall:** Port `8554` (RTSP) must be open inbound on their router/firewall.
> If they're behind NAT, they need to port-forward `8554` to their laptop, or
> use a tunnel (Tailscale, ngrok, WireGuard).

**C. You push the stream from your Mac:**

```bash
# Push YouTube live → friend's MediaMTX at <FRIEND_IP>:8554/demo
yts add 'https://www.youtube.com/watch?v=jfKfPfyJRdk' demo \
    -t 'rtsp://<FRIEND_IP>:8554/demo'

# With credentials (if their MediaMTX requires auth):
yts add 'https://www.youtube.com/watch?v=jfKfPfyJRdk' demo \
    -t 'rtsp://user:pass@<FRIEND_IP>:8554/demo'
```

**D. Your friend watches it:**

```bash
# RTSP (lowest latency)
ffplay -rtsp_transport tcp rtsp://127.0.0.1:8554/demo

# HLS (browser — works on any device)
# http://127.0.0.1:8888/demo

# VLC
# Media → Open Network Stream → rtsp://127.0.0.1:8554/demo
```

### Managing remote streams

```bash
# Check status
yts ls

# Stop the remote push
yts rm demo

# Stop all streams
yts rm all
```

### Troubleshooting remote push

| Symptom | Cause | Fix |
| ------- | ----- | --- |
| `ffmpeg rc=110` (connection timeout) | Can't reach friend's IP:8554 | Check firewall / port forwarding. Test: `nc -zv <FRIEND_IP> 8554` |
| `ffmpeg rc=183` (auth rejected) | MediaMTX requires credentials | Add `user:pass@` to the `-t` URL |
| Stream starts but friend sees nothing | Wrong path name | Make sure the path in `-t` matches what they play (e.g. both use `/demo`) |
| High latency / buffering | Network bandwidth | Add `transcode: true` to reduce bitrate, or use a lower quality YouTube stream |

---

## 7. Common Mac gotchas

* **`Cannot connect to the Docker daemon`**
  Docker Desktop is not running. Open it from `/Applications/Docker.app`.

* **`yts add` hangs at "waiting for stream to land on MediaMTX"**
  The stream itself may be live — the wrapper polls MediaMTX's API on `:9997`.
  Verify manually: `curl -sf -u visionuser:vision123 http://127.0.0.1:9997/v3/paths/get/<name>`

* **YouTube returns 429 (Too Many Requests)**
  YouTube is rate-limiting streamlink. Try a different live URL, wait a few
  minutes, or configure streamlink cookies.

* **Apple Silicon (M1/M2/M3)**
  No special flags. The `python:3.12-slim` base image is multi-arch.

* **Stream stuck in `reconnecting`**
  MediaMTX has the path pre-claimed as a pull source. Pick a different stream
  name or delete the path:
  ```bash
  curl -X DELETE -u visionuser:vision123 \
      http://127.0.0.1:9997/v3/config/paths/delete/<name>
  ```

* **Ports already in use**
  `lsof -nP -iTCP:8765 -sTCP:LISTEN` — change `API_PORT` in `.env`.

---

## 8. Stopping everything

```bash
yts rm all          # stop all running pipelines
docker compose down # stop the ytstream-api container
```

VisionPlatform's MediaMTX keeps running independently.

---

## 9. API reference (if you skip `yts`)

All endpoints require the header `x-api-key: $API_KEY`.

| Method | Path              | Body                                            |
| ------ | ----------------- | ----------------------------------------------- |
| GET    | `/healthz`        | —                                               |
| POST   | `/streams`        | `{name, youtube_url, push_target?, transcode?}` |
| GET    | `/streams`        | —                                               |
| GET    | `/streams/{name}` | —                                                |
| DELETE | `/streams/{name}` | —                                                |

Interactive OpenAPI docs at `http://localhost:${API_PORT}/docs`.

---

## 10. Uninstall

```bash
yts rm all
docker compose down --rmi local --volumes

# remove the alias
sed -i '' "/scripts\/yts.sh/d" ~/.zshrc
```
