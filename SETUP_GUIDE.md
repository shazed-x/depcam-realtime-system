# DEPCAM setup, configuration, and troubleshooting

This guide takes the Android app, Linux relay, and CUDA inference worker from a fresh clone to a live stream. The examples assume the repository is named `depcam-realtime-system`.

## 1. Architecture and hardware compatibility

```mermaid
flowchart LR
    A[Android DEPCAM\nCamera + mic] -->|WebRTC| B[Laptop relay\nFastAPI /ws]
    B -->|Tailscale network\nWebRTC media| C[GPU server\nInsightFace CUDA]
    C -->|Processed video + original audio| B
    B --> D[/dev/video10\n640x480 YUYV]
    B --> E[AI-VirtualMic\nPulse/PipeWire source]
    D --> F[OBS, Meet, Zoom, Discord]
    E --> F
```

| Component | Minimum / practical requirement | Notes |
|---|---|---|
| GPU server OS | Ubuntu or Debian with apt | Bare metal, VM, or container/cloud pod. A working NVIDIA driver must already be provided; the bootstrap checks it but does not install a kernel driver. |
| NVIDIA GPU | CUDA-capable NVIDIA GPU visible to `nvidia-smi` | CUDA wheel selection follows the driver's reported CUDA compatibility. Low VRAM uses `DET_SIZE=256`; more than 6 GiB uses `320`. |
| GPU VRAM | 6 GiB or more recommended; 4–6 GiB may work at lower detector size; under 4 GiB is not reliable | `buffalo_l` and `inswapper_128` still need memory even with a 256px detector. Other GPU processes consume the same budget. No software setup can guarantee operation on arbitrary VRAM. |
| Host RAM | 12 GiB or more recommended; 8 GiB is a practical lower bound | Under 12 GiB, setup creates and attempts to enable a temporary 4 GiB `/swapfile` if no swap is active and limits build parallelism to two jobs. Some containers deny `swapon`; setup warns and continues with limited parallelism. It needs at least 5 GiB free disk. Swap helps installation, not GPU VRAM. |
| Laptop | Debian, Kali, or Ubuntu; USB ADB for reverse mode or LAN reachability for Wi-Fi | Camera output uses `/dev/video10` at 640×480 YUYV. Kernel headers/DKMS support is required for `v4l2loopback`. |
| Android | Android 8.0 / API 26 or later | Grant camera and microphone permissions. The included APK is a debug build. |
| Network | Stable LAN/Tailscale path; low RTT preferred | WebRTC media negotiates UDP paths in addition to WebSocket signaling on TCP 8080. Configure host/cloud firewall rules for peer media traffic. |

“Any hardware” means the setup adapts across supported Ubuntu/Debian hosts and NVIDIA CUDA wheel families. It does not mean CPU-only servers, unsupported NVIDIA drivers, or GPUs with insufficient free VRAM can run this model pipeline.

## 2. Cloud GPU server

### Requirements

- Ubuntu or Debian with apt and Python 3 available.
- NVIDIA driver installed by the image/provider and visible through `nvidia-smi`.
- Root access or sudo, internet access for packages and models, and at least 5 GiB free disk if the low-RAM swap path is needed.

### Install from GitHub

Run this on the GPU server:

```bash
git clone https://github.com/shazed-x/depcam-realtime-system.git depcam-realtime-system
cd depcam-realtime-system/gpu-server
./setup_gpu_server.sh
```

The script:

1. Clears inherited pip constraint settings and installs system/media dependencies.
2. Reads host RAM, creates and attempts to enable temporary `/swapfile` on low-RAM/no-swap systems, and sets `MAX_JOBS=2` in that case.
3. Starts Tailscale as a service on systemd hosts or starts `tailscaled` with userspace networking on containers/pods.
4. Checks GPU 0 name/VRAM and driver CUDA version, chooses PyTorch `cu130`, `cu128`, `cu124`, or `cu118`, and writes local hardware settings to `gpu-server/.env` (ignored by Git).
5. Installs the virtual environment and GPU ONNX Runtime, downloads `inswapper_128.onnx`, and warms `buffalo_l` plus the face swapper using the included `models/target_face.jpg`.
6. Fails with a diagnostic if CUDA is unavailable or the target image contains no detectable face.

The bootstrap installs Tailscale when it is missing. To install it manually instead, run:

```bash
curl -fsSL https://tailscale.com/install.sh | sh
```

Authenticate this host to the same tailnet as the laptop, start the worker, and check readiness:

```bash
tailscale up
./run_gpu_server.sh
curl -fsS http://127.0.0.1:8080/health
```

The worker runs in detached tmux session `gpu-worker` and binds Uvicorn to `0.0.0.0:8080`. Useful commands:

```bash
tmux attach -t gpu-worker
tmux ls
curl -fsS http://127.0.0.1:8080/health
```

`run_gpu_server.sh` re-reads GPU VRAM at launch and exports `DET_SIZE=256` for up to 6 GiB or `320` above 6 GiB. The pipeline uses native InsightFace FP32 CUDA providers, `det_score >= 0.65`, native `paste_back=True`, startup warmup, and a subtle inset sharpening step.

Restrict signaling and media traffic to trusted peers/tailnet using your cloud firewall and Tailscale ACLs. Do not expose unauthenticated port 8080 publicly. WebRTC media uses negotiated UDP ports, so permitting only TCP 8080 may allow signaling but still prevent media.

### Change the replacement/source face

Replace the image with a clear, front-facing image of a person you have permission to use. For example, copy from your workstation:

```bash
scp ./new_target_face.jpg <GPU_SSH_HOST>:<CLONE_DIR>/gpu-server/models/target_face.jpg
```

Then restart the worker so it reloads the image and model state:

```bash
tmux kill-session -t gpu-worker
cd <CLONE_DIR>/gpu-server
./run_gpu_server.sh
```

The checked-in image is deliberately tracked as the initial source identity. Downloaded `.onnx` files and detector assets are regenerated by setup and ignored by Git.

## 3. Linux laptop relay

Use Debian/Kali/Ubuntu with sudo access. The setup installs `v4l2loopback-dkms`, `v4l-utils`, FFmpeg, ADB, tmux and Python build dependencies, then creates `laptop-relay/venv` and installs the relay packages.

```bash
cd depcam-realtime-system/laptop-relay
./setup_laptop.sh
```

Connect the phone over USB and approve its debugging authorization prompt. Verify ADB sees it:

```bash
adb devices
```

Start the relay using the GPU server's Tailscale IPv4 address:

```bash
./run_relay.sh --gpu-ip <GPU_TAILSCALE_IP>
```

The launcher loads `v4l2loopback` at `/dev/video10` labeled `AI-VirtualCam`, applies `adb reverse tcp:8080 tcp:8080` when a USB device is authorized, and starts `relay.py` in detached tmux session `laptop-relay`.

To validate the laptop-phone path without GPU processing:

```bash
./run_relay.sh --loopback-test
```

Inspect logs and camera negotiation:

```bash
tmux attach -t laptop-relay
v4l2-ctl -d /dev/video10 --all
```

The relay aspect-fits portrait or landscape frames onto a fixed 640×480 RGB canvas, converts to packed contiguous YUYV, and sends that format to pyvirtualcam. This avoids resolution-dependent planar chroma strides. Select **AI-VirtualCam** as the camera and **AI-VirtualMic** as the microphone in OBS, Google Meet, Zoom, or Discord. If the app opened the camera before the relay started, close/reopen its camera selection so it enumerates the virtual device again.

For Wi-Fi phone signaling, allow inbound TCP 8080 on the laptop's LAN firewall and use the laptop LAN address in the app. The GPU address remains the Tailscale address for relay-to-GPU traffic.

## 4. Android DEPCAM

Install the included debug APK from the repository root:

```bash
adb install -r android-app/releases/depcam-debug.apk
```

### USB-connected phone

With USB debugging enabled and the phone authorized:

```bash
adb reverse tcp:8080 tcp:8080
```

Set the app URL to:

```text
ws://127.0.0.1:8080/ws
```

The setup and relay launcher also attempt to apply this reverse when they find an authorized ADB device.

### Wi-Fi phone

Set the app URL to:

```text
ws://<LAPTOP_LAN_IP>:8080/ws
```

Keep the phone and laptop on a reachable network, allow TCP 8080 to the laptop, grant camera/microphone permissions, and press **Start**. Use the in-app 480p/720p resolution toggle as needed. The relay's output stays 640×480 and aspect-preserves either phone orientation.

If you build a new debug APK from source, install Android SDK command-line tools and Java 17, then run:

```bash
cd android-app
./gradlew assembleDebug lintDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

## 5. Verification checklist

1. GPU worker returns ready status and non-null `vram` from `curl http://127.0.0.1:8080/health`.
2. Laptop logs show Android ingress FPS, GPU RTT, and VirtualCam output FPS in `tmux attach -t laptop-relay`.
3. `v4l2-ctl -d /dev/video10 --all` shows 640×480 and YUYV while the relay is streaming.
4. Android reports a connected stream and the receiving app displays `AI-VirtualCam` and receives audio from `AI-VirtualMic`.
5. For USB mode, `adb reverse --list` includes `tcp:8080 tcp:8080`.

## 6. Troubleshooting

| Symptom | Check | Resolution |
|---|---|---|
| `nvidia-smi` missing or fails | `nvidia-smi` | Use a GPU image with its host driver mounted/installed. The bootstrap intentionally does not install kernel drivers. |
| `CUDAExecutionProvider` unavailable | `./venv/bin/python -c 'import onnxruntime as o; print(o.get_available_providers())'` | Re-run setup to remove CPU ONNX Runtime and install `onnxruntime-gpu[cuda,cudnn]`; check driver/CUDA compatibility. |
| CUDA out-of-memory during warmup/stream | `nvidia-smi` and GPU free memory | Stop competing GPU tasks. A 256 detector helps, but small VRAM may still be insufficient for InsightFace/swapper. Use a GPU with more VRAM. |
| Setup OOMs on a low-RAM pod | `free -h`, `swapon --show`, `df -h /` | Ensure at least 5 GiB disk is free for temporary swap. Setup sets `MAX_JOBS=2`; if provider blocks swap, provision more RAM. |
| Tailscale not online | `tailscale status`, `systemctl status tailscaled` or `cat /var/log/tailscaled.log` | Run `tailscale up`; complete browser/key authentication. In non-systemd pods, verify userspace `tailscaled` remains running. |
| Health says `passthrough` | `curl -s http://127.0.0.1:8080/health`; inspect `tmux attach -t gpu-worker` | Check that `target_face.jpg` is readable, model downloads completed, CUDA provider loaded, and the worker was restarted after setup. |
| No face swap or source image rejected | Review worker startup log and target image | Use a clear, front-facing image with one prominent face; replace `models/target_face.jpg` and restart `gpu-worker`. |
| WebSocket connects but no WebRTC media | Check `/health`, laptop logs, Tailscale status, and firewall | Verify both peers are online, signaling URL/IP is correct, TCP 8080 is reachable, and negotiated UDP media traffic is permitted. |
| Android USB connection fails | `adb devices`, `adb reverse --list` | Accept the RSA authorization dialog, rerun `adb reverse tcp:8080 tcp:8080`, and use `ws://127.0.0.1:8080/ws`. |
| Wi-Fi phone cannot connect | Check laptop LAN IP and firewall | Use `ws://<LAPTOP_LAN_IP>:8080/ws`; allow laptop TCP 8080 from the phone's subnet. |
| `/dev/video10` missing | `ls -l /dev/video10`, `lsmod | grep v4l2loopback` | Run setup or `sudo modprobe v4l2loopback devices=1 video_nr=10 card_label="AI-VirtualCam" exclusive_caps=1`; check DKMS/kernel headers. |
| Wrong pixel format or colored stripes | `v4l2-ctl -d /dev/video10 --all` | While the relay is actively streaming, expect 640×480 YUYV. Close camera consumers before reloading the module, then restart the relay. |
| `AI-VirtualCam` / `AI-VirtualMic` absent in Meet/OBS | Reopen app camera/audio selection; inspect `pactl list short sinks` and `/dev/video10` | Start the relay after setup and restart the consuming app if it cached devices before they appeared. |
