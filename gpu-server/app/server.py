"""Headless WebRTC inference server for one laptop relay session."""
from __future__ import annotations

import asyncio
import json
import logging
import subprocess
import time
from collections import deque
from dataclasses import dataclass
from typing import Any

import av
from aiortc import MediaStreamTrack, RTCPeerConnection, RTCSessionDescription, RTCRtpSender
from aiortc.codecs import h264, vpx
from aiortc.sdp import candidate_from_sdp
from fastapi import FastAPI, WebSocket, WebSocketDisconnect
from pipeline import FacePipeline

LOG = logging.getLogger(__name__)
VIDEO_TARGET_BPS = 2_500_000
# aiortc has no public initial-bitrate setter; these defaults are read when encoders start.
h264.DEFAULT_BITRATE = VIDEO_TARGET_BPS
vpx.DEFAULT_BITRATE = VIDEO_TARGET_BPS
vpx.MAX_BITRATE = VIDEO_TARGET_BPS
app = FastAPI()
peer_lock = asyncio.Lock()


@dataclass
class Metrics:
    frames: int = 0
    fps: float = 0.0
    inference_ms: float = 0.0
    queue_drops: int = 0
    last_tick: float = 0.0
    frame_times: deque[float] = None

    def __post_init__(self) -> None:
        self.frame_times = deque(maxlen=120)


metrics = Metrics()
pipeline: FacePipeline | None = None


class LatestQueue(asyncio.Queue[Any]):
    def __init__(self) -> None:
        # Single drop-oldest slot so WebRTC I/O never stalls behind inference.
        super().__init__(maxsize=1)

    def put_latest(self, item: Any) -> None:
        if self.full():
            self.get_nowait()
            metrics.queue_drops += 1
        self.put_nowait(item)


class OutgoingTrack(MediaStreamTrack):
    def __init__(self, kind: str, queue: LatestQueue) -> None:
        super().__init__()
        self.kind = kind
        self.queue = queue

    async def recv(self) -> av.Frame:
        return await self.queue.get()


async def add_candidate(pc: RTCPeerConnection, message: dict[str, Any]) -> None:
    raw = message.get("candidate")
    if not raw:
        return
    candidate = candidate_from_sdp(raw.removeprefix("candidate:"))
    candidate.sdpMid = message.get("sdpMid")
    candidate.sdpMLineIndex = message.get("sdpMLineIndex")
    await pc.addIceCandidate(candidate)


def vram() -> dict[str, int] | None:
    try:
        result = subprocess.run(
            ["nvidia-smi", "--query-gpu=memory.used,memory.total", "--format=csv,noheader,nounits"],
            capture_output=True, text=True, timeout=2, check=True,
        )
        used, total = (int(value.strip()) for value in result.stdout.splitlines()[0].split(","))
        return {"used_mb": used, "total_mb": total}
    except (OSError, subprocess.SubprocessError, ValueError, IndexError):
        return None


@app.on_event("startup")
async def startup() -> None:
    global pipeline
    pipeline = FacePipeline()


@app.get("/health")
async def health() -> dict[str, Any]:
    now = time.monotonic()
    metrics.fps = sum(timestamp >= now - 1 for timestamp in metrics.frame_times)
    return {
        "status": "ready" if pipeline and pipeline.ready else "passthrough",
        "fps": round(metrics.fps, 1),
        "inference_ms": round(metrics.inference_ms, 1),
        **{key: round(value, 1) for key, value in (pipeline.timings if pipeline else {}).items()},
        "video_target_bps": VIDEO_TARGET_BPS,
        "queue_drops": metrics.queue_drops,
        "vram": vram(),
    }


@app.websocket("/ws")
async def websocket(ws: WebSocket) -> None:
    await ws.accept()
    if peer_lock.locked():
        await ws.close(code=1013, reason="One stream at a time")
        return
    async with peer_lock:
        pc = RTCPeerConnection()
        video_decode = LatestQueue()
        video_encode = LatestQueue()
        audio_encode = LatestQueue()
        tasks: set[asyncio.Task[Any]] = set()
        pending_ice: list[dict[str, Any]] = []
        tracks_added: set[str] = set()

        def spawn(coro: Any) -> None:
            task = asyncio.create_task(coro)
            tasks.add(task)
            task.add_done_callback(lambda done: LOG.error("Media task failed: %s", done.exception()) if not done.cancelled() and done.exception() else None)

        @pc.on("track")
        def on_track(track: MediaStreamTrack) -> None:
            if track.kind in tracks_added:
                return
            tracks_added.add(track.kind)
            if track.kind == "video":
                sender = pc.addTrack(OutgoingTrack("video", video_encode))
                transceiver = next(item for item in pc.getTransceivers() if item.sender is sender)
                codecs = RTCRtpSender.getCapabilities("video").codecs
                transceiver.setCodecPreferences(sorted(codecs, key=lambda item: item.mimeType.lower() != "video/h264"))
                async def decode_video() -> None:
                    while True:
                        frame = await track.recv()
                        video_decode.put_latest((frame, time.monotonic()))
                spawn(decode_video())
            elif track.kind == "audio":
                pc.addTrack(OutgoingTrack("audio", audio_encode))
                async def decode_audio() -> None:
                    while True:
                        frame = await track.recv()
                        assert pipeline is not None
                        pipeline.audio.add(frame)
                        audio_encode.put_latest(frame)
                spawn(decode_audio())

        async def infer_video() -> None:
            assert pipeline is not None
            while True:
                frame, arrived = await video_decode.get()
                start = time.perf_counter()
                try:
                    output = await asyncio.to_thread(pipeline.process_frame, frame, arrived)
                except Exception:
                    LOG.exception("Inference failed; passing frame through")
                    output = frame
                metrics.inference_ms = (time.perf_counter() - start) * 1000
                metrics.frames += 1
                metrics.frame_times.append(time.monotonic())
                video_encode.put_latest(output)

        spawn(infer_video())
        try:
            while True:
                message = json.loads(await ws.receive_text())
                kind = message.get("type")
                if kind == "offer":
                    await pc.setRemoteDescription(RTCSessionDescription(sdp=message["sdp"], type="offer"))
                    for item in pending_ice:
                        await add_candidate(pc, item)
                    pending_ice.clear()
                    await pc.setLocalDescription(await pc.createAnswer())
                    await ws.send_json({"type": "answer", "sdp": pc.localDescription.sdp})
                elif kind == "ice":
                    if pc.remoteDescription is None:
                        pending_ice.append(message)
                    else:
                        await add_candidate(pc, message)
        except WebSocketDisconnect:
            pass
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            await pc.close()
