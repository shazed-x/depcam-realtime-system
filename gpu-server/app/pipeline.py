"""Low-latency native InsightFace face swap for WebRTC video frames."""
from __future__ import annotations

import logging
import os
import time
from pathlib import Path
from threading import Lock

import av
import cv2
import numpy as np

LOG = logging.getLogger(__name__)
MODELS = Path(__file__).resolve().parents[1] / "models"


class AudioPassthrough:
    """Compatibility hook: native InsightFace uses camera lip movement directly."""

    def add(self, frame: av.AudioFrame) -> None:
        del frame


class FacePipeline:
    def __init__(self) -> None:
        self.ready = False
        self.audio = AudioPassthrough()
        self.timings: dict[str, float] = {
            "detect_ms": 0.0,
            "swap_ms": 0.0,
            "lipsync_ms": 0.0,
            "restore_ms": 0.0,
            "total_ms": 0.0,
        }
        self._timing_lock = Lock()

        target_path = MODELS / "target_face.jpg"
        if not target_path.is_file():
            raise FileNotFoundError(f"Target face image not found: {target_path}")

        import onnxruntime as ort
        import torch
        from insightface import model_zoo
        from insightface.app import FaceAnalysis

        if not torch.cuda.is_available():
            raise RuntimeError("CUDA is unavailable")
        if "CUDAExecutionProvider" not in ort.get_available_providers():
            raise RuntimeError("ONNX Runtime CUDAExecutionProvider is unavailable")

        self.app = FaceAnalysis(
            name="buffalo_l",
            root=str(MODELS),
            providers=["CUDAExecutionProvider"],
        )
        det_size = int(os.environ.get("DET_SIZE", "256"))
        self.app.prepare(ctx_id=0, det_size=(det_size, det_size))
        self.swapper = model_zoo.get_model(
            str(MODELS / "inswapper_128.onnx"),
            providers=["CUDAExecutionProvider"],
        )

        source_image = cv2.imread(str(target_path))
        if source_image is None:
            raise ValueError(f"Could not decode target face image: {target_path}")
        source_faces = self.app.get(source_image)
        if not source_faces:
            raise ValueError(f"No face detected in target image: {target_path}")
        self.source_face = max(source_faces, key=self._face_area)
        # Exercise the native CUDA swap path before live frames arrive so its
        # first-frame workspace allocation and kernel setup happen at startup.
        warmup_bgr = source_image.copy()
        for _ in range(3):
            self.swapper.get(
                warmup_bgr.copy(), self.source_face, self.source_face, paste_back=True
            )
        self.ready = True
        LOG.info(
            "Native face swap ready; detector=%s swapper=%s",
            self.app.models["detection"].session.get_providers(),
            self.swapper.session.get_providers(),
        )

    @staticmethod
    def _face_area(face) -> float:
        return float((face.bbox[2] - face.bbox[0]) * (face.bbox[3] - face.bbox[1]))

    def process_frame(self, frame: av.VideoFrame, arrived: float) -> av.VideoFrame:
        del arrived
        if not self.ready:
            return frame

        started = time.perf_counter()
        bgr = frame.to_ndarray(format="bgr24")
        detect_started = time.perf_counter()
        faces = self.app.get(bgr)
        detect_ms = (time.perf_counter() - detect_started) * 1000.0
        candidates = [face for face in faces if float(face.det_score) >= 0.65]

        if not candidates:
            values = {
                "detect_ms": detect_ms,
                "swap_ms": 0.0,
                "lipsync_ms": 0.0,
                "restore_ms": 0.0,
                "total_ms": (time.perf_counter() - started) * 1000.0,
            }
            with self._timing_lock:
                self.timings.update(values)
            return frame

        target_face = max(candidates, key=self._face_area)
        swap_started = time.perf_counter()
        out_bgr = self.swapper.get(bgr, target_face, self.source_face, paste_back=True)
        swap_ms = (time.perf_counter() - swap_started) * 1000.0

        # Add slight crispness only to the central 60% of the detected face.
        # Native InsightFace paste_back remains the sole face compositing pass.
        blurred = cv2.GaussianBlur(out_bgr, (0, 0), 1.2)
        sharp = cv2.addWeighted(out_bgr, 1.28, blurred, -0.28, 0)
        x1, y1, x2, y2 = (int(value) for value in target_face.bbox)
        height, width = out_bgr.shape[:2]
        x1, x2 = max(0, x1), min(width, x2)
        y1, y2 = max(0, y1), min(height, y2)
        if x2 > x1 and y2 > y1:
            roi_width, roi_height = x2 - x1, y2 - y1
            mask = np.zeros((roi_height, roi_width), dtype=np.uint8)
            center = (roi_width // 2, roi_height // 2)
            axes = (max(1, int(roi_width * 0.30)), max(1, int(roi_height * 0.30)))
            cv2.ellipse(mask, center, axes, 0, 0, 360, 255, -1)
            mask = cv2.GaussianBlur(mask, (21, 21), 0).astype(np.float32)[:, :, None] / 255.0
            base_roi = out_bgr[y1:y2, x1:x2].astype(np.float32)
            sharp_roi = sharp[y1:y2, x1:x2].astype(np.float32)
            out_bgr[y1:y2, x1:x2] = np.clip(
                base_roi * (1.0 - mask) + sharp_roi * mask, 0, 255
            ).astype(np.uint8)

        out_frame = av.VideoFrame.from_ndarray(out_bgr, format="bgr24")
        out_frame.pts = frame.pts
        out_frame.time_base = frame.time_base
        values = {
            "detect_ms": detect_ms,
            "swap_ms": swap_ms,
            "lipsync_ms": 0.0,
            "restore_ms": 0.0,
            "total_ms": (time.perf_counter() - started) * 1000.0,
        }
        with self._timing_lock:
            self.timings.update(values)
        return out_frame

    # Older server builds used process(); retain the alias during rolling deploys.
    def process(self, frame: av.VideoFrame, arrived: float) -> av.VideoFrame:
        return self.process_frame(frame, arrived)
