"""Per-stream yt-dlp | ffmpeg supervisor.

For each StreamCreate we spawn a yt-dlp subprocess that streams the YouTube
live feed to its stdout, and an ffmpeg subprocess that reads stdin and pushes
to the RTSP target. yt-dlp is the right tool for fetching YouTube segments
(it handles the auth, signature, and IP-binding YouTube requires); ffmpeg is
the right tool for muxing RTSP. We pipe them.

If either side dies, we kill the other and restart the pair with backoff.
"""

from __future__ import annotations

import asyncio
import logging
import os
import signal
import time
from dataclasses import dataclass, field
from typing import Dict, List, Optional

from .models import StreamCreate, StreamInfo

log = logging.getLogger(__name__)

MAX_BACKOFF = 30


@dataclass
class _StreamRecord:
    spec: StreamCreate
    push_target: str
    status: str = "starting"
    ytdlp_proc: Optional[asyncio.subprocess.Process] = None
    ffmpeg_proc: Optional[asyncio.subprocess.Process] = None
    task: Optional[asyncio.Task] = None
    title: Optional[str] = None
    started_at: Optional[float] = None
    last_error: Optional[str] = None
    restart_count: int = 0
    stop_flag: asyncio.Event = field(default_factory=asyncio.Event)


class StreamManager:
    def __init__(
        self,
        mediamtx_base_url: str,
        ytdlp_format: str = "best[protocol^=m3u8]/best",
        reconnect_delay: int = 5,
    ) -> None:
        self._records: Dict[str, _StreamRecord] = {}
        self._lock = asyncio.Lock()
        self._mediamtx_base_url = mediamtx_base_url.rstrip("/")
        self._ytdlp_format = ytdlp_format
        self._reconnect_delay = reconnect_delay

    async def create(self, spec: StreamCreate) -> StreamInfo:
        push_target = spec.push_target or f"{self._mediamtx_base_url}/{spec.name}"

        async with self._lock:
            if spec.name in self._records:
                raise ValueError(f"stream '{spec.name}' already exists")
            record = _StreamRecord(spec=spec, push_target=push_target)
            self._records[spec.name] = record

        record.task = asyncio.create_task(self._supervise(record))
        return self._info(record)

    async def stop(self, name: str) -> None:
        async with self._lock:
            record = self._records.get(name)
            if record is None:
                raise KeyError(name)

        record.stop_flag.set()
        await self._kill_pair(record)
        if record.task is not None:
            try:
                await asyncio.wait_for(record.task, timeout=10)
            except (asyncio.TimeoutError, asyncio.CancelledError):
                pass

        async with self._lock:
            self._records.pop(name, None)

    async def list(self) -> List[StreamInfo]:
        async with self._lock:
            return [self._info(r) for r in self._records.values()]

    async def get(self, name: str) -> StreamInfo:
        async with self._lock:
            record = self._records.get(name)
            if record is None:
                raise KeyError(name)
            return self._info(record)

    async def shutdown(self) -> None:
        async with self._lock:
            names = list(self._records.keys())
        for n in names:
            try:
                await self.stop(n)
            except Exception:
                log.exception("error stopping %s during shutdown", n)

    def _info(self, record: _StreamRecord) -> StreamInfo:
        pid = None
        if record.ffmpeg_proc and record.ffmpeg_proc.returncode is None:
            pid = record.ffmpeg_proc.pid
        return StreamInfo(
            name=record.spec.name,
            youtube_url=str(record.spec.youtube_url),
            title=record.title,
            status=record.status,
            push_target=record.push_target,
            started_at=record.started_at,
            last_error=record.last_error,
            restart_count=record.restart_count,
            pid=pid,
        )

    async def _supervise(self, record: _StreamRecord) -> None:
        backoff = self._reconnect_delay
        while not record.stop_flag.is_set():
            try:
                ytdlp_cmd = self._build_ytdlp_cmd(str(record.spec.youtube_url))
                ffmpeg_cmd = self._build_ffmpeg_cmd(record.push_target, record.spec.transcode)
                log.info(
                    "starting yt-dlp | ffmpeg for %s -> %s",
                    record.spec.name, record.push_target,
                )

                # OS-level pipe so the two subprocesses can be chained without
                # routing media bytes through the Python event loop.
                pipe_r, pipe_w = os.pipe()
                try:
                    ytdlp_proc = await asyncio.create_subprocess_exec(
                        *ytdlp_cmd,
                        stdout=pipe_w,
                        stderr=asyncio.subprocess.PIPE,
                    )
                    ffmpeg_proc = await asyncio.create_subprocess_exec(
                        *ffmpeg_cmd,
                        stdin=pipe_r,
                        stdout=asyncio.subprocess.DEVNULL,
                        stderr=asyncio.subprocess.PIPE,
                    )
                finally:
                    # Parent must close both ends so SIGPIPE propagates correctly.
                    os.close(pipe_r)
                    os.close(pipe_w)

                record.ytdlp_proc = ytdlp_proc
                record.ffmpeg_proc = ffmpeg_proc
                record.status = "running"
                record.started_at = time.time()
                record.last_error = None
                backoff = self._reconnect_delay

                yt_stderr = asyncio.create_task(
                    self._drain_stderr(record, ytdlp_proc, "streamlink")
                )
                ff_stderr = asyncio.create_task(
                    self._drain_stderr(record, ffmpeg_proc, "ffmpeg")
                )
                stop_task = asyncio.create_task(record.stop_flag.wait())
                yt_wait = asyncio.create_task(ytdlp_proc.wait())
                ff_wait = asyncio.create_task(ffmpeg_proc.wait())

                done, _ = await asyncio.wait(
                    {stop_task, yt_wait, ff_wait},
                    return_when=asyncio.FIRST_COMPLETED,
                )

                # Whatever caused us to wake up, take both subprocesses down.
                await self._kill_pair(record)
                for t in (yt_wait, ff_wait):
                    try:
                        await t
                    except Exception:
                        pass
                yt_stderr.cancel()
                ff_stderr.cancel()

                if stop_task in done or record.stop_flag.is_set():
                    record.status = "stopped"
                    return

                yt_rc = yt_wait.result() if yt_wait.done() else None
                ff_rc = ff_wait.result() if ff_wait.done() else None
                record.last_error = (
                    f"pipeline exited (yt-dlp rc={yt_rc}, ffmpeg rc={ff_rc})"
                )
                record.status = "reconnecting"
                record.restart_count += 1
                log.warning(
                    "stream %s pipeline died (yt-dlp=%s ffmpeg=%s); restarting in %ss",
                    record.spec.name, yt_rc, ff_rc, backoff,
                )

            except Exception as exc:
                record.last_error = str(exc)
                record.status = "errored"
                record.restart_count += 1
                log.exception("stream %s supervisor error", record.spec.name)

            try:
                await asyncio.wait_for(record.stop_flag.wait(), timeout=backoff)
                record.status = "stopped"
                return
            except asyncio.TimeoutError:
                pass
            backoff = min(MAX_BACKOFF, backoff * 2)

        record.status = "stopped"

    async def _drain_stderr(
        self,
        record: _StreamRecord,
        proc: asyncio.subprocess.Process,
        tag: str,
    ) -> None:
        if proc.stderr is None:
            return
        try:
            while True:
                line = await proc.stderr.readline()
                if not line:
                    break
                text = line.decode(errors="replace").rstrip()
                if not text:
                    continue
                log.debug("%s[%s] %s", tag, record.spec.name, text)
                low = text.lower()
                # Capture title from yt-dlp's "[download] Destination:" or "[info] ..." lines.
                if tag == "yt-dlp" and "[download]" in text and record.title is None:
                    # Best-effort title fish; yt-dlp prints "[info] <id>: Downloading webpage"
                    # before the format line. We'll keep title None unless we see something
                    # useful — main usecase is video, not metadata.
                    pass
                if any(k in low for k in ("error", "failed", "403", "404", "forbidden")):
                    record.last_error = f"[{tag}] {text[-400:]}"
        except asyncio.CancelledError:
            pass

    async def _kill_pair(self, record: _StreamRecord) -> None:
        # Kill yt-dlp first so ffmpeg sees EOF and exits cleanly; then ensure ffmpeg dies.
        await self._kill_proc(record.ytdlp_proc)
        await self._kill_proc(record.ffmpeg_proc)

    async def _kill_proc(self, proc: Optional[asyncio.subprocess.Process]) -> None:
        if proc is None or proc.returncode is not None:
            return
        try:
            proc.send_signal(signal.SIGINT)
            try:
                await asyncio.wait_for(proc.wait(), timeout=5)
                return
            except asyncio.TimeoutError:
                pass
            proc.terminate()
            try:
                await asyncio.wait_for(proc.wait(), timeout=5)
                return
            except asyncio.TimeoutError:
                pass
            proc.kill()
        except ProcessLookupError:
            return

    def _build_ytdlp_cmd(self, url: str) -> List[str]:
        # streamlink follows YouTube live indefinitely; yt-dlp exits clean every
        # ~2.5 min causing supervisor restart gaps. We keep the function name
        # for compatibility but the binary is streamlink.
        quality = "best"
        if "[" in self._ytdlp_format and "p]" in self._ytdlp_format:
            # let users override via env, e.g. "720p"
            quality = self._ytdlp_format
        return [
            "streamlink",
            "--stdout",
            "--loglevel", "warning",
            "--retry-streams", "5",
            "--retry-max", "0",  # 0 = infinite
            "--retry-open", "5",
            url,
            quality,
        ]

    def _build_ffmpeg_cmd(self, target: str, transcode: bool) -> List[str]:
        cmd: List[str] = [
            "ffmpeg",
            "-hide_banner",
            "-loglevel", "warning",
            "-fflags", "+genpts+discardcorrupt",
            "-i", "pipe:0",
        ]

        if transcode:
            cmd += [
                "-c:v", "libx264",
                "-preset", "veryfast",
                "-tune", "zerolatency",
                "-pix_fmt", "yuv420p",
                "-g", "60",
                "-c:a", "aac",
                "-b:a", "128k",
                "-ar", "44100",
            ]
        else:
            cmd += ["-c:v", "copy", "-c:a", "aac", "-b:a", "128k", "-ar", "44100"]

        if target.startswith("rtsp://"):
            cmd += ["-f", "rtsp", "-rtsp_transport", "tcp"]
        elif target.startswith("rtmp://") or target.startswith("rtmps://"):
            cmd += ["-f", "flv"]
        elif target.startswith("srt://"):
            cmd += ["-f", "mpegts"]

        cmd.append(target)
        return cmd
