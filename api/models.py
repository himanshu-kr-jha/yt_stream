"""Pydantic request/response models for the control plane API."""

from __future__ import annotations

from typing import Optional

from pydantic import BaseModel, Field, HttpUrl


class StreamCreate(BaseModel):
    name: str = Field(
        ...,
        min_length=1,
        max_length=64,
        pattern=r"^[a-zA-Z0-9_-]+$",
        description="Path segment in the RTSP URL: rtsp://<mediamtx>:8554/<name>",
    )
    youtube_url: HttpUrl = Field(..., description="YouTube live URL")
    push_target: Optional[str] = Field(
        default=None,
        description=(
            "Optional override. If unset, defaults to "
            "MEDIAMTX_BASE_URL + '/' + name. Pass any rtsp/rtmp/srt URL to "
            "publish elsewhere."
        ),
    )
    transcode: bool = Field(
        default=False,
        description="Force re-encode (libx264). Default copies H.264 as-is.",
    )


class StreamInfo(BaseModel):
    name: str
    youtube_url: str
    title: Optional[str] = None
    status: str
    push_target: str
    started_at: Optional[float] = None
    last_error: Optional[str] = None
    restart_count: int = 0
    pid: Optional[int] = None
