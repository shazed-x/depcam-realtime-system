# DEPCAM Real-Time AI Webcam

Stream an Android phone camera and microphone over WebRTC, optionally face-swap video on a CUDA GPU, then expose the returned media as a Linux virtual camera and microphone.

```mermaid
flowchart LR
    Phone[Android DEPCAM\nCamera + microphone] -->|WebRTC| Laptop[Kali / Debian / Ubuntu\nRelay]
    Laptop -->|Tailscale + WebRTC| GPU[Ubuntu / Debian\nCUDA inference server]
    GPU -->|Processed video + original audio| Laptop
    Laptop --> Camera[/dev/video10\nAI-VirtualCam]
    Laptop --> Mic[AI-VirtualMic]
    Camera --> Apps[OBS · Meet · Zoom · Discord]
    Mic --> Apps
```

## Hardware requirements

- **GPU server:** Ubuntu/Debian, Python 3.10+, a working NVIDIA driver (`nvidia-smi`), and compatible CUDA support. Six GiB VRAM is a practical recommendation; the detector shrinks for GPUs with at most 6 GiB, but the face-swap models still need sufficient free VRAM. Under 12 GiB system RAM, setup attempts to enable a temporary 4 GiB swapfile when disk space and container permissions permit.
- **Laptop:** Kali/Debian/Ubuntu, sudo, ADB for USB mode, tmux, and a DKMS-capable kernel for `v4l2loopback`.
- **Phone:** Android 8/API 26 or later, with camera and microphone permissions granted.

## Quick start

Use separate terminals on the GPU host and laptop. The laptop and Android commands below are run from your local repository checkout.

### GPU server

On the Ubuntu/Debian GPU host:

```bash
git clone https://github.com/shazed-x/depcam-realtime-system.git depcam-realtime-system
cd depcam-realtime-system/gpu-server
./setup_gpu_server.sh
# Optional manual install; setup_gpu_server.sh installs Tailscale if missing.
curl -fsSL https://tailscale.com/install.sh | sh
tailscale up
./run_gpu_server.sh
curl -fsS http://127.0.0.1:8080/health
```

The bootstrap adapts PyTorch CUDA wheels and detector size to the detected GPU and verifies CUDA inference. It does not install NVIDIA kernel drivers; the host image must provide a working `nvidia-smi`.

### Laptop relay

```bash
cd ~/depcam-realtime-system/laptop-relay
./setup_laptop.sh
./run_relay.sh --gpu-ip <GPU_TAILSCALE_IP>
```

### Android phone

```bash
adb install -r ~/depcam-realtime-system/android-app/releases/depcam-debug.apk
adb reverse tcp:8080 tcp:8080
```

For USB reverse, set the DEPCAM URL to `ws://127.0.0.1:8080/ws`. For Wi-Fi, use `ws://<LAPTOP_LAN_IP>:8080/ws`.

See **[SETUP_GUIDE.md](SETUP_GUIDE.md)** for the full hardware matrix, stage-by-stage setup, configuration, verification, and troubleshooting guide.
For persistent maintenance context, see **[PROJECT_MEMORY.md](PROJECT_MEMORY.md)**.

## Repository layout

- `android-app/` — Kotlin/Jetpack Compose Android app source and debug APK.
- `laptop-relay/` — WebRTC bridge and YUYV virtual camera/microphone launch scripts.
- `gpu-server/` — WebRTC CUDA server, native InsightFace pipeline, universal-adaptive setup and launcher.

Downloaded ONNX models, GPU virtual environments, local `.env` hardware settings, and build caches are excluded from Git. The included `gpu-server/models/target_face.jpg` is the default source identity image.
