#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
if [[ ! -f /etc/debian_version ]]; then echo 'Debian, Ubuntu, or Kali is required' >&2; exit 1; fi
if ! command -v sudo >/dev/null; then echo 'sudo is required' >&2; exit 1; fi
sudo apt-get update
sudo apt-get install -y v4l2loopback-dkms v4l-utils ffmpeg pulseaudio-utils tmux python3-venv python3-pip python3-dev build-essential libopus-dev libvpx-dev
bootstrap="$(mktemp -d)"
trap 'rm -rf -- "$bootstrap"' EXIT
python3 -m venv "$bootstrap/venv"
"$bootstrap/venv/bin/python" -m pip install uv
"$bootstrap/venv/bin/uv" python install 3.12
"$bootstrap/venv/bin/uv" venv --python 3.12 ./venv
"$bootstrap/venv/bin/uv" pip install --python ./venv/bin/python aiortc av fastapi 'uvicorn[standard]' websockets 'numpy<2.0.0' opencv-python-headless pyvirtualcam
if lsmod | awk 'NR>1 && $1=="v4l2loopback" {found=1} END {exit !found}'; then
  sudo modprobe -r v4l2loopback
fi
sudo modprobe v4l2loopback devices=1 video_nr=10 card_label="AI-VirtualCam" exclusive_caps=1
if [[ ! -e /dev/video10 ]]; then echo '/dev/video10 was not created' >&2; exit 1; fi
if ! command -v pactl >/dev/null; then echo 'pactl is missing' >&2; exit 1; fi
if ! pactl list short sinks | awk '{print $2}' | grep -Fxq 'AI-VirtualMic'; then
  pactl load-module module-null-sink sink_name=AI-VirtualMic sink_properties=device.description=AI-VirtualMic >/dev/null
fi
if ! pactl list short sources | awk '{print $2}' | grep -Fxq 'AI-VirtualMic'; then
  pactl load-module module-remap-source master=AI-VirtualMic.monitor source_name=AI-VirtualMic source_properties=device.description=AI-VirtualMic >/dev/null
fi
pactl set-default-source AI-VirtualMic
if command -v adb >/dev/null && adb devices | awk 'NR>1 && $2=="device" {found=1} END {exit !found}'; then
  adb reverse tcp:8080 tcp:8080
fi
echo 'Ready: /dev/video10 and AI-VirtualMic. Run ./run_relay.sh --loopback-test'
