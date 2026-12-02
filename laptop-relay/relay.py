#!/usr/bin/env python3
"""WebRTC phone ingress, optional Tailscale GPU bridge, and virtual A/V outputs."""
from __future__ import annotations

import argparse
import asyncio
import contextlib
import ipaddress
import json
import logging
import threading
import time
from dataclasses import dataclass
from typing import Any

import av
import cv2
import numpy as np
import pyvirtualcam
import uvicorn
import websockets
from aiortc import RTCPeerConnection, RTCSessionDescription
from aiortc.contrib.media import MediaRelay
from aiortc.sdp import candidate_from_sdp
from fastapi import FastAPI, WebSocket, WebSocketDisconnect

LOG = logging.getLogger("deprelay")
app = FastAPI()
relay = MediaRelay()
session_lock = asyncio.Lock()
GPU_IP: str | None = None


@dataclass
class Counters:
    ingress_frames: int = 0
    output_frames: int = 0
    gpu_rtt_ms: float | None = None


class CameraSink:
    """A camera writer thread with exactly one pending frame."""

    OUTPUT_WIDTH = 640
    OUTPUT_HEIGHT = 480

    def __init__(self, counters: Counters) -> None:
        self.counters = counters
        self.condition = threading.Condition()
        self.latest: np.ndarray | None = None
        self.stopped = False
        self.error: Exception | None = None
        self.thread = threading.Thread(target=self._run, name="virtual-camera", daemon=True)
        self.thread.start()

    def submit(self, frame: np.ndarray) -> None:
        if self.error:
            raise RuntimeError("Virtual camera failed") from self.error
        with self.condition:
            self.latest = frame
            self.condition.notify()

    def _run(self) -> None:
        camera: pyvirtualcam.Camera | None = None
        size: tuple[int, int] | None = None
        try:
            while True:
                with self.condition:
                    self.condition.wait_for(lambda: self.latest is not None or self.stopped)
                    if self.stopped:
                        break
                    frame = self.latest
                    self.latest = None
                assert frame is not None
                height, width = frame.shape[:2]
                width -= width % 2
                height -= height % 2
                frame = frame[:height, :width]
                frame = np.ascontiguousarray(frame, dtype=np.uint8)
                if size != (self.OUTPUT_WIDTH, self.OUTPUT_HEIGHT):
                    if camera:
                        camera.close()
                    camera = pyvirtualcam.Camera(
                        width=self.OUTPUT_WIDTH,
                        height=self.OUTPUT_HEIGHT,
                        fps=30,
                        device="/dev/video10",
                        fmt=pyvirtualcam.PixelFormat.YUYV,
                    )
                    size = (self.OUTPUT_WIDTH, self.OUTPUT_HEIGHT)
                if (frame.shape[1], frame.shape[0]) != (camera.width, camera.height):
                    # Fit without changing the phone's aspect ratio, then center
                    # on a stable even-sized canvas. The virtual device format
                    # and dimensions never change when the phone rotates.
                    scale = min(camera.width / width, camera.height / height)
                    fit_width = max(2, int(width * scale) & ~1)
                    fit_height = max(2, int(height * scale) & ~1)
                    resized = cv2.resize(
                        frame, (fit_width, fit_height), interpolation=cv2.INTER_LINEAR
                    )
                    canvas = np.zeros((camera.height, camera.width, 3), dtype=np.uint8)
                    left = (camera.width - fit_width) // 2
                    top = (camera.height - fit_height) // 2
                    canvas[top:top + fit_height, left:left + fit_width] = resized
                    frame = np.ascontiguousarray(canvas, dtype=np.uint8)
                # pyvirtualcam expects bytes in the selected fmt. Sending an
                # RGB array with fmt=YUYV has the wrong byte count/layout and
                # can corrupt chroma rows; convert RGB to packed YUYV first.
                packed_yuyv = cv2.cvtColor(frame, cv2.COLOR_RGB2YUV_YUY2)
                camera.send(np.ascontiguousarray(packed_yuyv, dtype=np.uint8))
                self.counters.output_frames += 1
        except Exception as exc:
            self.error = exc
            LOG.exception("Virtual camera writer stopped")
        finally:
            if camera:
                camera.close()

    def close(self) -> None:
        with self.condition:
            self.stopped = True
            self.condition.notify()
        self.thread.join(timeout=3)


async def write_video(track: Any, sink: CameraSink) -> None:
    first = True
    while True:
        frame = await track.recv()
        rgb = frame.to_ndarray(format="rgb24")
        if first:
            LOG.info("GPU return video: %dx%d %s (decoded from %s)", rgb.shape[1], rgb.shape[0], rgb.dtype, frame.format.name)
            first = False
        sink.submit(rgb)


async def count_video(track: Any, counters: Counters) -> None:
    first = True
    while True:
        frame = await track.recv()
        if first:
            LOG.info("Android ingress video: %dx%d (decoded from %s)", frame.width, frame.height, frame.format.name)
            first = False
        counters.ingress_frames += 1


async def write_audio(track: Any) -> None:
    """Play PCM into the null sink; its remapped monitor is the virtual mic."""
    proc = await asyncio.create_subprocess_exec(
        "pacat", "--playback", "--device=AI-VirtualMic", "--raw", "--format=s16le",
        "--rate=48000", "--channels=2", "--latency-msec=20", stdin=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )
    resampler = av.AudioResampler(format="s16", layout="stereo", rate=48000)
    try:
        while True:
            frame = await track.recv()
            if proc.returncode is not None:
                raise RuntimeError("pacat exited")
            for chunk in resampler.resample(frame):
                assert proc.stdin is not None
                proc.stdin.write(chunk.to_ndarray().tobytes())
                await proc.stdin.drain()
    finally:
        if proc.stdin:
            proc.stdin.close()
        with contextlib.suppress(ProcessLookupError):
            proc.terminate()
        with contextlib.suppress(asyncio.TimeoutError):
            await asyncio.wait_for(proc.wait(), 2)


async def status(counters: Counters) -> None:
    last_in = last_out = 0
    while True:
        await asyncio.sleep(1)
        current_in, current_out = counters.ingress_frames, counters.output_frames
        rtt = f"{counters.gpu_rtt_ms:.0f}" if counters.gpu_rtt_ms is not None else "—"
        print(f"Android ingress {current_in-last_in:2d} FPS | GPU RTT {rtt} ms | VirtualCam output {current_out-last_out:2d} FPS", flush=True)
        last_in, last_out = current_in, current_out


async def gpu_ping(ws: Any, counters: Counters) -> None:
    while True:
        try:
            start = time.monotonic()
            waiter = await ws.ping()
            await asyncio.wait_for(waiter, timeout=4)
            counters.gpu_rtt_ms = (time.monotonic() - start) * 1000
        except Exception:
            counters.gpu_rtt_ms = None
        await asyncio.sleep(1)


async def add_ice(pc: RTCPeerConnection, message: dict[str, Any]) -> None:
    raw = message.get("candidate")
    if not raw:
        return
    candidate = candidate_from_sdp(raw.removeprefix("candidate:"))
    candidate.sdpMid = message.get("sdpMid")
    candidate.sdpMLineIndex = message.get("sdpMLineIndex")
    await pc.addIceCandidate(candidate)


async def bridge_gpu(
    video: Any, audio: Any, counters: Counters,
    tasks: set[asyncio.Task[Any]], outputs: asyncio.Queue[Any],
) -> None:
    assert GPU_IP is not None
    gpu = RTCPeerConnection()
    url = f"ws://{GPU_IP}:8080/ws"
    try:
        async with websockets.connect(url, max_size=2**20, open_timeout=10) as ws:
            @gpu.on("track")
            def on_track(track: Any) -> None:
                outputs.put_nowait(track)

            gpu.addTrack(relay.subscribe(video, buffered=False))
            gpu.addTrack(relay.subscribe(audio, buffered=False))
            tasks.add(asyncio.create_task(gpu_ping(ws, counters)))
            await gpu.setLocalDescription(await gpu.createOffer())
            await ws.send(json.dumps({"type": "offer", "sdp": gpu.localDescription.sdp}))
            async for raw in ws:
                message = json.loads(raw)
                if message.get("type") == "answer":
                    await gpu.setRemoteDescription(RTCSessionDescription(sdp=message["sdp"], type="answer"))
                elif message.get("type") == "ice":
                    await add_ice(gpu, message)
    finally:
        await gpu.close()


@app.websocket("/ws")
async def phone_websocket(ws: WebSocket) -> None:
    await ws.accept()
    if session_lock.locked():
        await ws.close(code=1013, reason="Only one stream is supported")
        return
    async with session_lock:
        pc = RTCPeerConnection()
        counters = Counters()
        camera = CameraSink(counters)
        tasks: set[asyncio.Task[Any]] = {asyncio.create_task(status(counters))}
        incoming: dict[str, Any] = {}
        pending_ice: list[dict[str, Any]] = []
        output_queue: asyncio.Queue[Any] = asyncio.Queue()

        def spawn(coro: Any) -> None:
            task = asyncio.create_task(coro)
            tasks.add(task)
            task.add_done_callback(lambda done: LOG.error("Media task failed: %s", done.exception()) if not done.cancelled() and done.exception() else None)

        @pc.on("track")
        def on_track(track: Any) -> None:
            incoming[track.kind] = track
            if track.kind == "video":
                if GPU_IP:
                    spawn(count_video(relay.subscribe(track, buffered=False), counters))
                else:
                    async def local_video() -> None:
                        first = True
                        while True:
                            frame = await track.recv()
                            counters.ingress_frames += 1
                            rgb = frame.to_ndarray(format="rgb24")
                            if first:
                                LOG.info("Android ingress video: %dx%d %s (decoded from %s)", rgb.shape[1], rgb.shape[0], rgb.dtype, frame.format.name)
                                first = False
                            camera.submit(rgb)
                    spawn(local_video())
            elif track.kind == "audio" and not GPU_IP:
                spawn(write_audio(track))
            if GPU_IP and "video" in incoming and "audio" in incoming and not any(t.get_name() == "gpu-bridge" for t in tasks):
                task = asyncio.create_task(bridge_gpu(incoming["video"], incoming["audio"], counters, tasks, output_queue), name="gpu-bridge")
                tasks.add(task)

        async def consume_gpu_outputs() -> None:
            while True:
                track = await output_queue.get()
                if track.kind == "video":
                    spawn(write_video(track, camera))
                elif track.kind == "audio":
                    spawn(write_audio(track))

        if GPU_IP:
            tasks.add(asyncio.create_task(consume_gpu_outputs()))
        try:
            while True:
                message = json.loads(await ws.receive_text())
                kind = message.get("type")
                if kind == "offer":
                    await pc.setRemoteDescription(RTCSessionDescription(sdp=message["sdp"], type="offer"))
                    for candidate in pending_ice:
                        await add_ice(pc, candidate)
                    pending_ice.clear()
                    await pc.setLocalDescription(await pc.createAnswer())
                    await ws.send_json({"type": "answer", "sdp": pc.localDescription.sdp})
                elif kind == "ice":
                    if pc.remoteDescription is None:
                        pending_ice.append(message)
                    else:
                        await add_ice(pc, message)
        except WebSocketDisconnect:
            pass
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            await pc.close()
            camera.close()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--loopback-test", action="store_true")
    group.add_argument("--gpu-ip")
    args = parser.parse_args()
    global GPU_IP
    if args.gpu_ip:
        ip = ipaddress.ip_address(args.gpu_ip)
        if ip.version != 4 or not ip in ipaddress.ip_network("100.64.0.0/10"):
            parser.error("--gpu-ip must be a Tailscale IPv4 address in 100.64.0.0/10")
        GPU_IP = args.gpu_ip
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    uvicorn.run(app, host="0.0.0.0", port=8080, log_level="info")


if __name__ == "__main__":
    main()
