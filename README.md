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

Quickest MediaMTX on Mac:

```bash
docker run -d --name mediamtx --restart unless-stopped \
  -p 8554:8554 -p 8888:8888 -p 8889:8889 -p 9997:9997 \
  bluenviron/mediamtx:latest
```

That gives you `rtsp://host.docker.internal:8554` from inside containers and
`rtsp://127.0.0.1:8554` from the Mac itself.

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
On native Linux Docker Engine you must add this under the `api` service in
`docker-compose.yml`:

```yaml
    extra_hosts:
      - "host.docker.internal:host-gateway"
```

---

## 3. About the `vision-stack` network

`docker-compose.yml` attaches the api container to an **external** network
called `vision-stack_default`. This is the bridge created by the sibling
`vision-stack` repo's compose file, which is where MediaMTX runs in that
deployment.

You will hit one of two cases:

* **You already run `vision-stack`** (MediaMTX, Postgres, etc. — the network
  exists). Nothing to do.
* **You are running standalone on a Mac.** Either:
  1. Pre-create the network so compose doesn't complain:
     ```bash
     docker network create vision-stack_default
     ```
     and run MediaMTX on it:
     ```bash
     docker run -d --name mediamtx --network vision-stack_default \
       -p 8554:8554 -p 8888:8888 -p 8889:8889 -p 9997:9997 \
       bluenviron/mediamtx:latest
     ```
     Then set `MEDIAMTX_BASE_URL=rtsp://mediamtx:8554` in `.env` (container DNS).
  2. **Or** remove the `vision-stack` block from `docker-compose.yml` (the
     `networks:` entry at the bottom and the second item under `networks:`
     inside the `api` service) and point `MEDIAMTX_BASE_URL` at your MediaMTX
     directly (e.g. `rtsp://host.docker.internal:8554`).

---

## 4. Build and start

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

## 5. Install the `yts` shell alias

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

## 6. Your first stream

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

## 7. Common Mac gotchas

* **`ytstream-api` exits with `network vision-stack_default not found`**
  See section 3 — either create the network or remove it from compose.

* **`Cannot connect to the Docker daemon`**
  Docker Desktop is not running. Open it from `/Applications/Docker.app` and
  wait until the menu-bar whale icon stops animating.

* **`host.docker.internal` does not resolve inside the container (Linux only)**
  Add `extra_hosts: ["host.docker.internal:host-gateway"]` under the `api`
  service in `docker-compose.yml`. Not needed on macOS.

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

## 8. Stopping everything

```bash
yts rm all          # stop all running pipelines (gracefully)
docker compose down # stop the api container
```

If you spun up MediaMTX yourself:

```bash
docker rm -f mediamtx
```

---

## 9. API reference (if you skip `yts`)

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

## 10. Uninstall

```bash
# from the repo root
yts rm all
docker compose down --rmi local --volumes
docker rm -f mediamtx 2>/dev/null || true
docker network rm vision-stack_default 2>/dev/null || true

# remove the alias
sed -i '' "/scripts\/yts.sh/d" ~/.zshrc        # macOS sed
# sed -i "/scripts\/yts.sh/d" ~/.zshrc         # GNU sed (Linux)
```
