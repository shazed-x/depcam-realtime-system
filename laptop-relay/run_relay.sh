#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
if [[ $# -eq 1 && $1 == --loopback-test ]]; then
  args=(--loopback-test)
elif [[ $# -eq 2 && $1 == --gpu-ip ]]; then
  args=(--gpu-ip "$2")
else
  echo 'Usage: ./run_relay.sh --loopback-test | --gpu-ip TAILSCALE_IP' >&2; exit 2
fi
if [[ ! -e /dev/video10 ]]; then
  if ! command -v sudo >/dev/null; then echo 'sudo is required to load v4l2loopback' >&2; exit 1; fi
  sudo modprobe v4l2loopback devices=1 video_nr=10 card_label="AI-VirtualCam" exclusive_caps=1
fi
if [[ ! -e /dev/video10 ]]; then echo '/dev/video10 was not created; run ./setup_laptop.sh' >&2; exit 1; fi
if [[ ! -x ./venv/bin/python ]]; then echo './venv is missing; run ./setup_laptop.sh' >&2; exit 1; fi
if ! command -v tmux >/dev/null; then echo 'tmux is missing' >&2; exit 1; fi
if ! command -v pactl >/dev/null || ! pactl list short sinks | awk '{print $2}' | grep -Fxq AI-VirtualMic; then echo 'AI-VirtualMic sink is missing; run ./setup_laptop.sh' >&2; exit 1; fi
if command -v adb >/dev/null && adb devices | awk 'NR>1 && $2=="device" {found=1} END {exit !found}'; then
  adb reverse tcp:8080 tcp:8080
fi
if tmux has-session -t laptop-relay 2>/dev/null; then echo 'Session laptop-relay already exists. Attach with: tmux attach -t laptop-relay' >&2; exit 1; fi
printf -v cmd '%q ' "$PWD/venv/bin/python" "$PWD/relay.py" "${args[@]}"
tmux new-session -d -s laptop-relay -c "$PWD" "$cmd"
echo 'Relay started. Attach with: tmux attach -t laptop-relay'
