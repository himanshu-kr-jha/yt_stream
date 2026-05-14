"""FastAPI control plane for the YouTube to RTSP test-fixture gateway.

Pushes YouTube live streams into your external MediaMTX so you can:
  - point your project's RTSP-pull code at rtsp://<your-mediamtx>:8554/<name>
  - test your project's camera-ingest path with realistic feeds
"""

from __future__ import annotations

import logging
import os
from contextlib import asynccontextmanager
from typing import List

from fastapi import Depends, FastAPI, Header, HTTPException, Response, status

from .models import StreamCreate, StreamInfo
from .stream_manager import StreamManager

logging.basicConfig(
    level=os.environ.get("LOG_LEVEL", "INFO"),
    format="%(asctime)s %(levelname)s %(name)s | %(message)s",
)

MEDIAMTX_BASE_URL = os.environ.get("MEDIAMTX_BASE_URL", "rtsp://host.docker.internal:8554")
API_KEY = os.environ.get("API_KEY", "")
YTDLP_FORMAT = os.environ.get("YTDLP_FORMAT", "best[protocol^=m3u8]/best")
RECONNECT_DELAY = int(os.environ.get("FFMPEG_RECONNECT_DELAY", "5"))

manager = StreamManager(
    mediamtx_base_url=MEDIAMTX_BASE_URL,
    ytdlp_format=YTDLP_FORMAT,
    reconnect_delay=RECONNECT_DELAY,
)


def require_api_key(x_api_key: str = Header(default="")) -> None:
    if API_KEY and x_api_key != API_KEY:
        raise HTTPException(status_code=401, detail="invalid api key")


@asynccontextmanager
async def lifespan(_app: FastAPI):
    yield
    await manager.shutdown()


app = FastAPI(
    title="YouTube to RTSP test fixture",
    description=(
        "Fake-camera generator. Each stream pushes a YouTube live feed into "
        "your MediaMTX so your project can pull RTSP from it for testing."
    ),
    version="0.2.0",
    lifespan=lifespan,
)


@app.get("/healthz")
async def healthz() -> dict:
    return {"ok": True, "mediamtx_base_url": MEDIAMTX_BASE_URL}


@app.post(
    "/streams",
    response_model=StreamInfo,
    status_code=status.HTTP_201_CREATED,
    dependencies=[Depends(require_api_key)],
)
async def create_stream(spec: StreamCreate) -> StreamInfo:
    try:
        return await manager.create(spec)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@app.get(
    "/streams",
    response_model=List[StreamInfo],
    dependencies=[Depends(require_api_key)],
)
async def list_streams() -> List[StreamInfo]:
    return await manager.list()


@app.get(
    "/streams/{name}",
    response_model=StreamInfo,
    dependencies=[Depends(require_api_key)],
)
async def get_stream(name: str) -> StreamInfo:
    try:
        return await manager.get(name)
    except KeyError:
        raise HTTPException(status_code=404, detail=f"stream '{name}' not found")


@app.delete(
    "/streams/{name}",
    status_code=status.HTTP_204_NO_CONTENT,
    response_class=Response,
    dependencies=[Depends(require_api_key)],
)
async def delete_stream(name: str) -> Response:
    try:
        await manager.stop(name)
    except KeyError:
        raise HTTPException(status_code=404, detail=f"stream '{name}' not found")
    return Response(status_code=status.HTTP_204_NO_CONTENT)
