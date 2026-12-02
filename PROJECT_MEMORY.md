# DEPCAM project memory

This file is the durable handoff for future maintenance sessions. Start by reading this file, then check `git status` and the latest commit before changing anything. Treat the live files in this repository as authoritative.

## Repository status and privacy

- Public GitHub repository: <https://github.com/shazed-x/depcam-realtime-system>
- Default branch: `main`; remote name: `origin`.
- The commit author is intentionally `DEPCAM Project` with an unlinked placeholder email so the commit is not attributed to the unrelated GitHub account previously associated with the old email.
- This repository is public. It intentionally tracks `android-app/releases/depcam-debug.apk` and `gpu-server/models/target_face.jpg`. Do not add credentials, access tokens, private hostnames/IPs, personal contact details, or private keys to source, docs, or commits.
- Protect the GPU WebSocket endpoint with trusted network controls/Tailscale ACLs. The WebRTC signaling endpoint has no application authentication, and media also needs negotiated UDP connectivity.

## Three-stage architecture

1. **Android (`android-app/`)** — Kotlin/Jetpack Compose DEPCAM app captures camera and microphone media and signals over WebSocket/WebRTC. It uses `SoftwareVideoEncoderFactory` for broader device compatibility. USB testing uses `adb reverse tcp:8080 tcp:8080` and `ws://127.0.0.1:8080/ws`; Wi-Fi uses `ws://<LAPTOP_LAN_IP>:8080/ws`.
2. **Laptop relay (`laptop-relay/`)** — `relay.py` accepts the phone stream, optionally bridges to a GPU server over Tailscale, and publishes output at `/dev/video10` (`AI-VirtualCam`) plus `AI-VirtualMic`. Virtual camera output is fixed 640×480 packed YUYV. RGB input is aspect-fit into a centered canvas, converted with `cv2.COLOR_RGB2YUV_YUY2`, made contiguous, and sent to pyvirtualcam. This avoids planar chroma-stride corruption when orientation/resolution changes.
3. **GPU server (`gpu-server/`)** — FastAPI/aiortc WebRTC server listens on port 8080 and runs a native InsightFace `buffalo_l` + `inswapper_128.onnx` CUDA face swap. It uses FP32 `CUDAExecutionProvider`, score threshold 0.65, native `paste_back=True`, startup warmup, and subtle inner-face sharpening. Audio passes through. It does not use GFPGAN, Wav2Lip, or TensorRT.

## Important paths and commands

### GPU host

```bash
cd gpu-server
./setup_gpu_server.sh
# Optional/manual install; setup does this when Tailscale is missing.
curl -fsSL https://tailscale.com/install.sh | sh
tailscale up
./run_gpu_server.sh
curl -fsS http://127.0.0.1:8080/health
tmux attach -t gpu-worker
```

- `setup_gpu_server.sh` supports Ubuntu/Debian with Python 3.10+ and expects the provider/image to supply a working NVIDIA driver (`nvidia-smi`). It does not install kernel GPU drivers.
- CUDA wheel mapping: CUDA 13+ → `cu130`; 12.8+ → `cu128`; 12.1–12.7 → `cu124`; CUDA 11.x → `cu118`.
- GPU 0 VRAM at or below 6144 MiB selects `DET_SIZE=256`; above that selects `320`. `run_gpu_server.sh` re-detects VRAM and passes `DET_SIZE` to the pipeline.
- Under 12 GiB system RAM with no active swap, setup attempts a temporary 4 GiB `/swapfile` and limits jobs to two. Containers may deny `swapon`; the script warns and continues. Swap cannot replace GPU VRAM.
- Practical GPU recommendation: 6 GiB or more. Under 4 GiB VRAM is not reliable for these models. Low detector size does not guarantee operation with arbitrary GPU memory.
- Setup writes hardware settings to ignored `gpu-server/.env`, installs GPU ONNX Runtime, downloads `models/inswapper_128.onnx`, and warms InsightFace using the tracked `models/target_face.jpg`. Buffalo assets are downloaded beneath `models/` at setup/runtime.
- The pipeline locates models relative to `gpu-server/app/pipeline.py`, so the repository can be cloned to a normal path; it no longer requires `/root/gpu-stream-engine`.
- Worker runs in detached tmux session `gpu-worker`. Check logs with `tmux attach -t gpu-worker` and readiness/metrics with `/health`.

### Laptop

```bash
cd laptop-relay
./setup_laptop.sh
./run_relay.sh --gpu-ip <GPU_TAILSCALE_IP>
# For local path testing:
./run_relay.sh --loopback-test
tmux attach -t laptop-relay
```

Setup requires Debian/Kali/Ubuntu, sudo, a DKMS-capable kernel, and installs ADB and Python dependencies. The launcher creates `/dev/video10` if missing, applies ADB reverse when a phone is authorized, and starts the relay in tmux session `laptop-relay`. Select `AI-VirtualCam` and `AI-VirtualMic` in OBS/Meet/Zoom/Discord.

### Android

```bash
adb install -r android-app/releases/depcam-debug.apk
adb reverse tcp:8080 tcp:8080
```

Grant camera/microphone permissions. Use the USB or Wi-Fi WebSocket URL above. The app provides 480p/720p selection and camera/microphone controls.

## Verification notes

- The Android project was built and linted successfully with JDK 17 and the Android SDK using `./gradlew assembleDebug lintDebug`; the tracked debug APK was copied from that build. GitHub warned that the APK is just over its recommended 50 MB file-size threshold, though the push succeeded.
- Bash syntax checks (`bash -n`) passed for the GPU and laptop shell scripts; Python source passed `python3 -m py_compile`.
- The relay's packed YUYV format was tested against `/dev/video10`; `v4l2-ctl` reported 640×480 YUYV with 1280 bytes per line, and an FFmpeg capture showed clean natural colors and pillarboxing.
- The GPU setup script has not been run from scratch on a new server. Revalidate package availability, CUDA wheel selection, provider activation, model downloads, and `/health` on each new GPU image. `requirements.txt` is a snapshot from the earlier live GPU environment, not the universal install recipe; use the adaptive setup script.
- `shellcheck` was unavailable during prior validation.

## Future change workflow

1. `git status --short` and read the current commit before edits.
2. Keep generated `venv/`, `.env`, ONNX weights, buffalo assets, Gradle output/cache, and Python cache out of Git; see `.gitignore`.
3. Run the checks relevant to the change. For shell/Python edits, run `bash -n gpu-server/*.sh laptop-relay/*.sh` and `python3 -m py_compile gpu-server/app/*.py laptop-relay/*.py`. For Android changes, use JDK 17 and run `./gradlew assembleDebug lintDebug` from `android-app/`.
4. Use `DEPCAM Project <depcam-project@example.invalid>` as commit author/committer to avoid reintroducing the old GitHub account attribution. Push reviewed commits to `origin main`.
