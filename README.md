# DEPCAM Real-Time AI Webcam System

A three-stage low-latency video pipeline:

1. **Android DEPCAM** captures phone camera video and microphone audio and sends them over WebRTC.
2. **Kali/Linux laptop relay** receives the stream, forwards it over Tailscale to the GPU worker, and publishes returned video/audio as `/dev/video10` and `AI-VirtualMic`.
3. **Cloud GPU worker** accepts WebRTC, runs native InsightFace face swapping on CUDA, and returns processed video with the incoming audio.

The source layout keeps each stage self-contained. The Android debug APK is included in `android-app/releases/`; GPU model weights other than the source reference image are downloaded during setup and are intentionally ignored by Git.

## GPU server deployment

The GPU server must run Ubuntu 22.04 or 24.04, have a functioning NVIDIA driver/GPU (`nvidia-smi`), and be reachable from this machine over SSH. From the repository root, copy the server payload to the path expected by the checked-in pipeline:

```bash
tar -C gpu-server -cf - . | ssh root@<GPU_SSH_HOST> 'mkdir -p /root/gpu-stream-engine && tar -xf - -C /root/gpu-stream-engine'
ssh root@<GPU_SSH_HOST> 'cd /root/gpu-stream-engine && ./setup_gpu_server.sh'
```

The bootstrap installs system/media packages, chooses PyTorch `cu128` or `cu130` based on the CUDA compatibility reported by `nvidia-smi`, installs GPU ONNX Runtime and the Python stack, downloads `inswapper_128.onnx`, downloads/warmups `buffalo_l`, and checks CUDA initialization. It requires `gpu-server/models/target_face.jpg`, which is included here.

Then authenticate the new host to your tailnet and start the worker:

```bash
ssh root@<GPU_SSH_HOST>
cd /root/gpu-stream-engine
tailscale up
./run_gpu_server.sh
curl -fsS http://127.0.0.1:8080/health
```

The launcher creates detached tmux session `gpu-worker`; attach with `tmux attach -t gpu-worker`. The server listens on `0.0.0.0:8080`. Restrict access to the tailnet using the host/provider firewall. WebRTC media also uses negotiated UDP ports between peers; ensure the network policy permits the required peer traffic.

`gpu-server/requirements.txt` records `pip freeze` from the live RTX A4500 environment used for this snapshot. The bootstrap selects the appropriate CUDA wheel index rather than blindly reinstalling that machine-specific freeze.

## Laptop relay setup

On the Kali/Ubuntu/Debian laptop, enter the copied relay directory and run its setup once:

```bash
cd laptop-relay
./setup_laptop.sh
```

Connect the Android phone by USB and authorize its ADB prompt. Start the relay using the GPU host's Tailscale IPv4 address:

```bash
./run_relay.sh --gpu-ip <GPU_TAILSCALE_IP>
```

For phone-to-laptop testing without the GPU, use `./run_relay.sh --loopback-test`. The relay runs in detached tmux session `laptop-relay`; attach with `tmux attach -t laptop-relay`. It publishes the camera at `/dev/video10` and audio source `AI-VirtualMic`. The YUYV camera output is fixed at 640×480; portrait input is centered with black side bars.

## Android installation

Install the included debug APK and reverse the signaling port for USB-connected testing:

```bash
adb install -r android-app/releases/depcam-debug.apk
adb reverse tcp:8080 tcp:8080
```

In DEPCAM, use `ws://127.0.0.1:8080/ws` for USB reverse, or enter the laptop's reachable LAN IP and port 8080 when connecting over Wi-Fi. Grant camera and microphone permissions, then start streaming. The signaling endpoint is `/ws`.

To rebuild from source with Android SDK command-line tools installed:

```bash
cd android-app
./gradlew assembleDebug lintDebug
```

## Repository contents

- `android-app/`: Kotlin/Jetpack Compose Android project, Gradle wrapper, SPEC, and debug APK.
- `laptop-relay/`: Linux bridge, virtual-device setup, and launcher.
- `gpu-server/`: CUDA server, native InsightFace pipeline, GPU bootstrap/launcher, model reference image, and captured environment requirements.

Large regenerable ONNX model files, virtual environments, Gradle outputs/caches, and TensorRT engines are excluded from Git.
