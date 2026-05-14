# yt_stream — Mac setup guide

`yt_stream` is a small FastAPI control plane that turns any YouTube live URL
into an RTSP "fake camera" served by a MediaMTX server. Each stream runs a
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
                                              └──────────────────┘
```

This guide targets **macOS (Intel and Apple Silicon)**. The same steps work
on Linux with minor notes called out where they diverge.

---

## 0. What you need before starting

| Thing                 | Why                                            | How to install on Mac                    |
| --------------------- | ---------------------------------------------- | ---------------------------------------- |
| **Homebrew**          | Package manager for everything else            | See https://brew.sh                      |
| **Docker Desktop**    | Runs the API + ffmpeg pipeline in a container  | `brew install --cask docker` then launch it once |
| **git**               | Clone the repo                                 | `brew install git`                       |
| **curl**              | Talk to the API                                | Preinstalled on macOS                    |
| **jq**                | JSON parsing in the `yts` wrapper              | `brew install jq`                        |
| **ffmpeg**            | Optional — only for `yts probe` / `yts check`  | `brew install ffmpeg`                    |

You also need a reachable **MediaMTX** server. Options:

1. Run MediaMTX on the **same Mac** (recommended — the included setup expects this), or
2. Push to a **remote MediaMTX** somewhere on your network.

Quickest MediaMTX on Mac (standalone, no extra network):

```bash
docker run -d --name mediamtx --restart unless-stopped \
  -p 8554:8554 -p 8888:8888 -p 8889:8889 -p 9997:9997 \
  -e MTX_API=yes \
  -e MTX_AUTHINTERNALUSERS_0_USER=any \
  -e MTX_AUTHINTERNALUSERS_0_PASS= \
  -e MTX_AUTHINTERNALUSERS_0_PERMISSIONS_0_ACTION=publish \
  -e MTX_AUTHINTERNALUSERS_0_PERMISSIONS_1_ACTION=read \
  -e MTX_AUTHINTERNALUSERS_0_PERMISSIONS_2_ACTION=playback \
  -e MTX_AUTHINTERNALUSERS_0_PERMISSIONS_3_ACTION=api \
  -e MTX_AUTHINTERNALUSERS_0_PERMISSIONS_4_ACTION=metrics \
  -e MTX_AUTHINTERNALUSERS_0_PERMISSIONS_5_ACTION=pprof \
  bluenviron/mediamtx:latest
```

That gives you `rtsp://host.docker.internal:8554` from inside containers and
`rtsp://127.0.0.1:8554` from the Mac itself. The api container reaches it via
`host.docker.internal` (wired up automatically by `extra_hosts` in
`docker-compose.yml`).

**Why the `MTX_*` env vars?** `yts add` polls MediaMTX's HTTP control API on
`:9997` to know when a stream has landed. Two things must be true for that:

1. **`MTX_API=yes`** turns the API on — it is off by default.
2. The default built-in user `any` only has `publish/read/playback` permissions,
   **not** `api`. The `MTX_AUTHINTERNALUSERS_0_*` block re-declares `any` with
   the same open permissions plus `api/metrics/pprof`, so unauthenticated
   localhost requests work. Without it, the API returns
   `{"status":"error","error":"authentication error"}` and `yts add` hangs at
   "waiting for stream to land on MediaMTX" until its 90 s deadline.

Verify both endpoints come up:

```bash
nc -zv 127.0.0.1 8554                                 # RTSP port reachable
curl -s http://127.0.0.1:9997/v3/paths/list | head -c 80   # API returns JSON
```

> **Don't** set `MTX_AUTHINTERNALUSERS_0_IPS=` (empty string) — MediaMTX tries
> to parse `""` as a CIDR and crash-loops. Omit the variable entirely instead;
> the default is "no IP restriction."

### Using credentials instead

If you want MediaMTX to require credentials, embed them in
`MEDIAMTX_BASE_URL` (e.g. `rtsp://visionuser:vision123@host.docker.internal:8554`)
and replace `_USER=any`/`_PASS=` above with the same user/pass. `yts.sh`
auto-detects whether creds are present and only adds `-u` to its curl calls
when they are.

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
├── .env.example          copy to .env and edit
└── README.md
```

---

## 2. Configure `.env`

```bash
cp .env.example .env
```

Open `.env` in your editor and set, at minimum:

```ini
# Where your MediaMTX lives. yts publishes to <MEDIAMTX_BASE_URL>/<stream-name>.
# On macOS (Docker Desktop), host.docker.internal points at your Mac:
MEDIAMTX_BASE_URL=rtsp://host.docker.internal:8554

# Control-plane port on the Mac
API_PORT=8765

# Auth header on every yts/API call. CHANGE THIS to anything you like.
API_KEY=change-me-please

# yt-dlp / ffmpeg tuning — defaults are fine
YTDLP_FORMAT=best[protocol^=m3u8]/best
FFMPEG_RECONNECT_DELAY=5
```

If your MediaMTX needs credentials, embed them in the URL, e.g.
`rtsp://user:pass@host.docker.internal:8554`.

### Linux note

`host.docker.internal` is provided automatically by Docker Desktop on macOS.
The `extra_hosts: ["host.docker.internal:host-gateway"]` entry in
`docker-compose.yml` makes the same name resolve on native Linux Docker
Engine as well, so the api container can always reach a host-side MediaMTX
the same way on both platforms.

---

## 3. Build and start the service

```bash
docker compose up -d --build
docker compose ps                           # ytstream-api should be "healthy" after ~20s
curl -s http://localhost:8765/healthz
# {"ok":true,"mediamtx_base_url":"rtsp://host.docker.internal:8554"}
```

Tail logs while debugging:

```bash
docker compose logs -f api
```

---

## 4. Install the `yts` shell alias

The wrapper is `scripts/yts.sh`. Add an alias so you can call it from any
directory.

macOS uses **zsh** by default (since Catalina). From the repo root:

```bash
chmod +x scripts/yts.sh
echo "alias yts='$(pwd)/scripts/yts.sh'" >> ~/.zshrc
exec $SHELL -l
```

If you use bash on Mac, replace `~/.zshrc` with `~/.bash_profile`. On Linux,
use `~/.bashrc`.

Verify:

```bash
yts help
```

---

## 5. Your first stream

```bash
# Push a YouTube live URL into MediaMTX as path /lofi
yts add https://www.youtube.com/watch?v=jfKfPfyJRdk lofi

# List what's running
yts ls

# Pull it back from MediaMTX (any RTSP player works — VLC, ffplay, mpv)
ffplay -rtsp_transport tcp rtsp://127.0.0.1:8554/lofi

# Read-side health audit (TCP probe, ffprobe, byte-flow delta over 3s)
yts check lofi

# Stop and remove
yts rm lofi
```

You can also point at a **remote** MediaMTX without changing `.env`:

```bash
yts add https://www.youtube.com/watch?v=jfKfPfyJRdk mirror \
    -t rtsp://user:pass@remote.host:8554/mirror
```

---

## 6. Common Mac gotchas

* **`Cannot connect to the Docker daemon`**
  Docker Desktop is not running. Open it from `/Applications/Docker.app` and
  wait until the menu-bar whale icon stops animating.

* **`host.docker.internal` does not resolve inside the container**
  The shipped `docker-compose.yml` already adds
  `extra_hosts: ["host.docker.internal:host-gateway"]`, so this should work on
  both macOS and native Linux. If you removed that line, put it back.

* **`yts add` hangs at "waiting for stream to land on MediaMTX"**
  The stream itself is probably already live — the wrapper just can't see it.
  Causes, in order of likelihood:
  1. MediaMTX was started **without `MTX_API=yes`** → port `:9997` exists but
     instantly closes the connection. `curl -s http://127.0.0.1:9997/v3/paths/list`
     returns nothing.
  2. MediaMTX was started **with the API on but the default `any` user lacks
     the `api` permission** → API returns
     `{"status":"error","error":"authentication error"}`.
  3. **MediaMTX is crash-looping** (e.g. you passed
     `MTX_AUTHINTERNALUSERS_0_IPS=` as empty string) — `docker logs mediamtx`
     shows `ERR: ... unable to parse IP/CIDR ''` in a loop.

  In all three cases the underlying RTSP push works (verify with `ffprobe
  -rtsp_transport tcp rtsp://127.0.0.1:8554/<name>`); only the readiness check
  is broken. Re-run the MediaMTX `docker run` command from section 0 to fix.

* **Apple Silicon (M1/M2/M3)**
  No special flags. The `python:3.12-slim` base image is multi-arch.

* **Stream stuck in `reconnecting`, `ffmpeg rc=183`**
  MediaMTX has the path pre-claimed as a **pull source** (its config has
  `source: rtsp://...` for that path), which refuses publishers. Either pick a
  different stream name or delete the path:
  ```bash
  curl -X DELETE -u <user>:<pass> \
      http://127.0.0.1:9997/v3/config/paths/delete/<name>
  ```

* **`yts check` shows ffprobe FAIL but `bytes/3s` is positive**
  Expected when `MEDIAMTX_BASE_URL` uses the container hostname `mediamtx` —
  that name only resolves inside Docker. The byte-flow line is the source of
  truth. Use `rtsp://127.0.0.1:8554/<name>` from the Mac itself to play.

* **Ports already in use**
  Change `API_PORT` in `.env`, or kill whatever owns the port:
  `lsof -nP -iTCP:8765 -sTCP:LISTEN`.

---

## 7. Stopping everything

```bash
yts rm all          # stop all running pipelines (gracefully)
docker compose down # stop the api container
```

If you spun up MediaMTX yourself:

```bash
docker rm -f mediamtx
```

---

## 8. API reference (if you skip `yts`)

All endpoints require the header `x-api-key: $API_KEY`.

| Method | Path                | Body                                             |
| ------ | ------------------- | ------------------------------------------------ |
| GET    | `/healthz`          | —                                                |
| POST   | `/streams`          | `{name, youtube_url, push_target?, transcode?}`  |
| GET    | `/streams`          | —                                                |
| GET    | `/streams/{name}`   | —                                                |
| DELETE | `/streams/{name}`   | —                                                |

Interactive OpenAPI docs at `http://localhost:${API_PORT}/docs`.

---

## 9. Uninstall

```bash
# from the repo root
yts rm all
docker compose down --rmi local --volumes
docker rm -f mediamtx 2>/dev/null || true

# remove the alias
sed -i '' "/scripts\/yts.sh/d" ~/.zshrc        # macOS sed
# sed -i "/scripts\/yts.sh/d" ~/.zshrc         # GNU sed (Linux)
```
