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
case "${ID:-}" in
  ubuntu|debian) ;;
  *) fail "Ubuntu or Debian is required (detected ${ID:-unknown})." ;;
esac

mem_total_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
[[ "$mem_total_kb" =~ ^[0-9]+$ ]] || fail 'Could not read total RAM from /proc/meminfo.'
MAX_JOBS="$(nproc)"
if (( mem_total_kb < 12582912 )); then
  MAX_JOBS=2
  if ! awk 'NR > 1 { active=1 } END { exit !active }' /proc/swaps; then
    log 'RAM is below 12 GiB and no swap is active; enabling a temporary 4 GiB /swapfile.'
    if [[ ! -e /swapfile ]]; then
      available_kb="$(df --output=avail / | awk 'NR == 2 {print $1}')"
      (( available_kb >= 5242880 )) || fail 'At least 5 GiB free disk space is needed to create /swapfile.'
      if ! fallocate -l 4G /swapfile; then
        dd if=/dev/zero of=/swapfile bs=1M count=4096 status=progress
      fi
      chmod 600 /swapfile
      mkswap /swapfile
    fi
    if swapon /swapfile; then
      log 'Temporary swap is active.'
    else
      log 'WARNING: this VM/container denied swapon; continuing with MAX_JOBS=2, but installation may need more RAM.'
    fi
  fi
fi
export MAX_JOBS
export CMAKE_BUILD_PARALLEL_LEVEL="$MAX_JOBS"
export MAKEFLAGS="-j$MAX_JOBS"
log "Detected system RAM: $((mem_total_kb / 1024)) MiB; MAX_JOBS=$MAX_JOBS."

command -v nvidia-smi >/dev/null 2>&1 || fail 'NVIDIA driver utilities are missing; install/attach a working NVIDIA driver first.'
nvidia-smi >/dev/null || fail 'nvidia-smi cannot communicate with an NVIDIA GPU.'
mapfile -t gpu_rows < <(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader,nounits)
(( ${#gpu_rows[@]} > 0 )) || fail 'nvidia-smi did not report any GPUs.'
IFS=, read -r gpu_name gpu_vram_mb <<< "${gpu_rows[0]}"
gpu_name="${gpu_name#"${gpu_name%%[![:space:]]*}"}"
gpu_vram_mb="${gpu_vram_mb//[[:space:]]/}"
[[ "$gpu_vram_mb" =~ ^[0-9]+$ ]] || fail "Could not parse GPU VRAM from: ${gpu_rows[0]}"
driver_version="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | sed -n '1p' | tr -d '[:space:]')"
[[ -n "$driver_version" ]] || fail 'Could not read NVIDIA driver version.'
cuda_version="$(nvidia-smi 2>/dev/null | sed -nE 's/.*CUDA Version: ([0-9]+)\.([0-9]+).*/\1.\2/p' | head -n1)"
[[ -n "$cuda_version" ]] || fail 'Could not read driver CUDA compatibility version from nvidia-smi.'
IFS=. read -r cuda_major cuda_minor <<< "$cuda_version"
if (( cuda_major >= 13 )); then
  torch_tag='cu130'
elif (( cuda_major == 12 && cuda_minor >= 8 )); then
  torch_tag='cu128'
elif (( cuda_major == 12 && cuda_minor >= 1 )); then
  torch_tag='cu124'
elif (( cuda_major == 11 )); then
  torch_tag='cu118'
else
  fail "CUDA $cuda_version has no configured PyTorch wheel mapping (supported: CUDA 11.x, 12.1+, and 13+)."
fi
if (( gpu_vram_mb <= 6144 )); then det_size=256; else det_size=320; fi
log "GPU 0: $gpu_name, ${gpu_vram_mb} MiB VRAM, driver $driver_version/CUDA $cuda_version, PyTorch $torch_tag, detector ${det_size}px."

log 'Installing system and media dependencies.'
apt-get update
apt-get install -y \
  git curl wget tmux ffmpeg build-essential pkg-config ca-certificates \
  python3 python3-pip python3-venv python3-dev \
  libgl1 libglib2.0-0 libsm6 libxext6 libxrender-dev \
  libavformat-dev libavcodec-dev libavdevice-dev libavutil-dev \
  libswscale-dev libswresample-dev libavfilter-dev
python3 - <<'PY'
import sys
if sys.version_info < (3, 10):
    raise SystemExit(f'Python 3.10+ is required for current CUDA wheels (found {sys.version.split()[0]}).')
PY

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

cd -- "$SCRIPT_DIR"
printf 'GPU_NAME=%q\nGPU_VRAM_MB=%s\nDRIVER_VERSION=%s\nCUDA_VERSION=%s\nTORCH_CUDA_TAG=%s\nDET_SIZE=%s\nMAX_JOBS=%s\n' \
  "$gpu_name" "$gpu_vram_mb" "$driver_version" "$cuda_version" "$torch_tag" "$det_size" "$MAX_JOBS" > .env
export DET_SIZE MAX_JOBS
export PIP_CONSTRAINT=""
python3 -m venv ./venv
./venv/bin/python -m pip install --upgrade pip setuptools wheel
./venv/bin/python -m pip install torch torchvision torchaudio --index-url "https://download.pytorch.org/whl/$torch_tag"
./venv/bin/python -m pip install \
  'numpy<2.0.0' insightface opencv-python-headless aiortc av fastapi \
  'uvicorn[standard]' websockets soundfile librosa
# InsightFace declares the CPU onnxruntime package as a dependency. Remove it
# after installing InsightFace, then install the GPU distribution last so it
# supplies the shared `onnxruntime` module and CUDAExecutionProvider.
./venv/bin/python -m pip uninstall -y onnxruntime onnxruntime-gpu || true
./venv/bin/python -m pip install --no-cache-dir 'onnxruntime-gpu[cuda,cudnn]'

install -d -m 0755 ./models
if [[ ! -s ./models/inswapper_128.onnx ]]; then
  log 'Downloading inswapper_128.onnx.'
  wget --continue --output-document=./models/inswapper_128.onnx \
    'https://huggingface.co/ezioruan/inswapper_128.onnx/resolve/main/inswapper_128.onnx'
fi
[[ -s ./models/target_face.jpg ]] || fail 'models/target_face.jpg is missing; copy the intended source image into models/ before setup.'

log 'Downloading and warming buffalo_l and inswapper_128; verifying CUDA execution.'
./venv/bin/python - <<'PY'
import cv2
import os
import onnxruntime as ort
import torch
from insightface import model_zoo
from insightface.app import FaceAnalysis

if not torch.cuda.is_available():
    raise SystemExit('PyTorch CUDA initialization failed.')
if 'CUDAExecutionProvider' not in ort.get_available_providers():
    raise SystemExit(f'ONNX Runtime CUDA provider unavailable: {ort.get_available_providers()}')

app = FaceAnalysis(name='buffalo_l', root='./models', providers=['CUDAExecutionProvider'])
det_size = int(os.environ.get('DET_SIZE', '256'))
app.prepare(ctx_id=0, det_size=(det_size, det_size))
image = cv2.imread('./models/target_face.jpg')
if image is None:
    raise SystemExit('models/target_face.jpg is not a readable image.')
faces = app.get(image)
if not faces:
    raise SystemExit('No face detected in models/target_face.jpg.')
source = max(faces, key=lambda face: (face.bbox[2] - face.bbox[0]) * (face.bbox[3] - face.bbox[1]))
swapper = model_zoo.get_model('./models/inswapper_128.onnx', providers=['CUDAExecutionProvider'])
swapper.get(image.copy(), source, source, paste_back=True)
active = {provider for model in app.models.values() for provider in model.session.get_providers()}
active.update(swapper.session.get_providers())
if 'CUDAExecutionProvider' not in active:
    raise SystemExit(f'FaceAnalysis/swapper did not activate CUDA: {sorted(active)}')
print(f'CUDA initialized: {torch.cuda.get_device_name(0)}')
print(f'ONNX Runtime available providers: {ort.get_available_providers()}')
print(f'FaceAnalysis/swapper active providers: {sorted(active)}; warmup faces: {len(faces)}')
PY

log 'GPU host bootstrap complete.'
printf '\nNext steps:\n  1. Authenticate Tailscale: tailscale up\n  2. Start the inference worker: ./run_gpu_server.sh\n  3. Check the worker: curl -fsS http://127.0.0.1:8080/health\n'
