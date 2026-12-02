#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
trap 'status=$?; printf "ERROR: setup failed at line %s (exit %s)\n" "$LINENO" "$status" >&2; exit "$status"' ERR

if [[ "$(id -u)" -ne 0 ]]; then
  command -v sudo >/dev/null 2>&1 || fail 'Run as root or install sudo.'
  exec sudo -E bash "$SCRIPT_DIR/$(basename -- "${BASH_SOURCE[0]}")" "$@"
fi

unset PIP_CONSTRAINT || true
export PIP_CONSTRAINT=""
export DEBIAN_FRONTEND=noninteractive

[[ -f /etc/os-release ]] || fail 'Cannot identify operating system.'
# shellcheck disable=SC1091
source /etc/os-release
[[ "${ID:-}" == ubuntu && ("${VERSION_ID:-}" == 22.04 || "${VERSION_ID:-}" == 24.04) ]] \
  || fail 'Supported hosts are Ubuntu 22.04 and Ubuntu 24.04.'
command -v nvidia-smi >/dev/null 2>&1 || fail 'NVIDIA driver utilities are missing; install/attach a working NVIDIA driver first.'
nvidia-smi >/dev/null || fail 'nvidia-smi cannot communicate with an NVIDIA GPU.'

log 'Installing system, Python, and media dependencies.'
apt-get update
apt-get install -y \
  git curl wget tmux ffmpeg build-essential pkg-config ca-certificates \
  python3 python3-pip python3-venv python3-dev \
  libgl1 libglib2.0-0 libsm6 libxext6 libxrender-dev \
  libavformat-dev libavcodec-dev libavdevice-dev libavutil-dev \
  libswscale-dev libswresample-dev libavfilter-dev

if ! command -v tailscale >/dev/null 2>&1; then
  log 'Installing Tailscale.'
  curl -fsSL https://tailscale.com/install.sh | sh
fi
if [[ "$(ps -p 1 -o comm= | tr -d '[:space:]')" == systemd ]]; then
  systemctl enable --now tailscaled
else
  install -d -m 0755 /var/lib/tailscale /run/tailscale
  if ! pgrep -x tailscaled >/dev/null 2>&1; then
    log 'Starting tailscaled in userspace-networking mode (non-systemd host).'
    nohup tailscaled \
      --tun=userspace-networking \
      --state=/var/lib/tailscale/tailscaled.state \
      --socket=/run/tailscale/tailscaled.sock \
      >/var/log/tailscaled.log 2>&1 </dev/null &
  fi
  for _ in {1..30}; do
    [[ -S /run/tailscale/tailscaled.sock ]] && break
    sleep 1
  done
  [[ -S /run/tailscale/tailscaled.sock ]] || fail 'tailscaled did not create its control socket.'
fi

cuda_version="$(nvidia-smi 2>/dev/null | sed -nE 's/.*CUDA Version: ([0-9]+)\.([0-9]+).*/\1.\2/p' | head -n1)"
[[ -n "$cuda_version" ]] || fail 'Could not read CUDA compatibility version from nvidia-smi.'
cuda_major="${cuda_version%%.*}"
if (( cuda_major >= 13 )); then
  torch_index='https://download.pytorch.org/whl/cu130'
elif (( cuda_major == 12 )); then
  torch_index='https://download.pytorch.org/whl/cu128'
else
  fail "CUDA $cuda_version is unsupported; install a driver exposing CUDA 12 or newer."
fi
log "Detected driver CUDA compatibility $cuda_version; using PyTorch wheels from $torch_index."

cd -- "$SCRIPT_DIR"
python3 -m venv ./venv
./venv/bin/python -m pip install --upgrade pip setuptools wheel
./venv/bin/python -m pip install torch torchvision --index-url "$torch_index"
./venv/bin/python -m pip uninstall -y onnxruntime onnxruntime-gpu || true
./venv/bin/python -m pip install --no-cache-dir 'onnxruntime-gpu[cuda,cudnn]'
./venv/bin/python -m pip install \
  'numpy<2.0.0' insightface opencv-python-headless aiortc av fastapi \
  'uvicorn[standard]' websockets soundfile librosa

install -d -m 0755 ./models
if [[ ! -s ./models/inswapper_128.onnx ]]; then
  log 'Downloading inswapper_128.onnx.'
  wget --continue --output-document=./models/inswapper_128.onnx \
    'https://huggingface.co/ezioruan/inswapper_128.onnx/resolve/main/inswapper_128.onnx'
fi
[[ -s ./models/target_face.jpg ]] || fail 'models/target_face.jpg is missing; copy the intended source image into models/ before setup.'

log 'Downloading and warming buffalo_l, checking CUDA execution providers.'
./venv/bin/python - <<'PY'
import cv2
import onnxruntime as ort
import torch
from insightface import model_zoo
from insightface.app import FaceAnalysis

if not torch.cuda.is_available():
    raise SystemExit('PyTorch CUDA initialization failed.')
if 'CUDAExecutionProvider' not in ort.get_available_providers():
    raise SystemExit(f'ONNX Runtime CUDA provider unavailable: {ort.get_available_providers()}')

app = FaceAnalysis(name='buffalo_l', root='./models', providers=['CUDAExecutionProvider'])
app.prepare(ctx_id=0, det_size=(256, 256))
image = cv2.imread('./models/target_face.jpg')
if image is None:
    raise SystemExit('models/target_face.jpg is not a readable image.')
faces = app.get(image)
if not faces:
    raise SystemExit('No face detected in models/target_face.jpg.')
source = max(faces, key=lambda face: (face.bbox[2] - face.bbox[0]) * (face.bbox[3] - face.bbox[1]))
swapper = model_zoo.get_model('./models/inswapper_128.onnx', providers=['CUDAExecutionProvider'])
swapper.get(image.copy(), source, source, paste_back=True)
active = sorted({provider for model in app.models.values() for provider in model.session.get_providers()})
active.extend(provider for provider in swapper.session.get_providers() if provider not in active)
if 'CUDAExecutionProvider' not in active:
    raise SystemExit(f'FaceAnalysis did not activate CUDA: {active}')
print(f'CUDA initialized: {torch.cuda.get_device_name(0)}')
print(f'ONNX Runtime available providers: {ort.get_available_providers()}')
print(f'FaceAnalysis active providers: {active}; warmup faces: {len(faces)}')
PY

log 'GPU host bootstrap complete.'
printf '\nNext steps:\n  1. Authenticate Tailscale: tailscale up\n  2. Start the inference worker: ./run_gpu_server.sh\n  3. Check the worker: curl -fsS http://127.0.0.1:8080/health\n'
