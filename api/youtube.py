"""Resolve a YouTube live URL to a playable HLS manifest URL using yt-dlp."""

from __future__ import annotations

import logging
import time
from dataclasses import dataclass
from typing import Optional

import yt_dlp

log = logging.getLogger(__name__)


@dataclass
class ResolvedStream:
    manifest_url: str
    title: str
    is_live: bool
    video_codec: Optional[str]
    audio_codec: Optional[str]
    width: Optional[int]
    height: Optional[int]
    resolved_at: float

    @property
    def age(self) -> float:
        return time.time() - self.resolved_at

    @property
    def can_copy_video(self) -> bool:
        if not self.video_codec:
            return False
        return self.video_codec.lower().startswith(("avc", "h264"))


class YouTubeResolver:
    def __init__(self, ytdlp_format: str = "best[protocol^=m3u8]/best") -> None:
        self._format = ytdlp_format

    def resolve(self, url: str) -> ResolvedStream:
        opts = {
            "quiet": True,
            "no_warnings": True,
            "skip_download": True,
            "format": self._format,
            "noplaylist": True,
            "live_from_start": False,
        }
        log.info("yt-dlp resolving %s", url)
        with yt_dlp.YoutubeDL(opts) as ydl:
            info = ydl.extract_info(url, download=False)

        if info is None:
            raise ValueError(f"yt-dlp returned no info for {url}")

        manifest_url = info.get("url") or info.get("manifest_url")
        if not manifest_url:
            formats = info.get("requested_formats") or info.get("formats") or []
            if formats:
                manifest_url = formats[0].get("url") or formats[0].get("manifest_url")
        if not manifest_url:
            raise ValueError(f"could not extract playable URL for {url}")

        return ResolvedStream(
            manifest_url=manifest_url,
            title=info.get("title", ""),
            is_live=bool(info.get("is_live")),
            video_codec=info.get("vcodec"),
            audio_codec=info.get("acodec"),
            width=info.get("width"),
            height=info.get("height"),
            resolved_at=time.time(),
        )
