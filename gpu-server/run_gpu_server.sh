#!/usr/bin/env bash
set -Eeuo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
APP_DIR="$SCRIPT_DIR/app"
PYTHON="$SCRIPT_DIR/venv/bin/python"
SESSION='gpu-worker'

[[ -x "$PYTHON" ]] || { printf 'Missing venv interpreter: %s\nRun ./setup_gpu_server.sh first.\n' "$PYTHON" >&2; exit 1; }
[[ -f "$APP_DIR/server.py" && -f "$APP_DIR/pipeline.py" ]] || { printf 'GPU app files missing under %s\n' "$APP_DIR" >&2; exit 1; }
command -v tmux >/dev/null 2>&1 || { printf 'tmux is required; run ./setup_gpu_server.sh first.\n' >&2; exit 1; }

if [[ -f "$SCRIPT_DIR/.env" ]]; then
  set -a
  # This generated local file contains GPU metadata and runtime tunables only.
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/.env"
  set +a
fi
if command -v nvidia-smi >/dev/null 2>&1; then
  mapfile -t vram_rows < <(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits)
  if (( ${#vram_rows[@]} > 0 )) && [[ "${vram_rows[0]}" =~ ^[0-9]+$ ]]; then
    GPU_VRAM_MB="${vram_rows[0]}"
    if (( GPU_VRAM_MB <= 6144 )); then DET_SIZE=256; else DET_SIZE=320; fi
  fi
fi
if [[ -n "${DET_SIZE_OVERRIDE:-}" ]]; then
  [[ "$DET_SIZE_OVERRIDE" =~ ^(256|320)$ ]] || {
    printf 'DET_SIZE_OVERRIDE must be 256 or 320.\n' >&2
    exit 1
  }
  DET_SIZE="$DET_SIZE_OVERRIDE"
fi
DET_SIZE="${DET_SIZE:-256}"
export DET_SIZE
if [[ -n "${MAX_JOBS:-}" ]]; then export MAX_JOBS; fi

if tmux has-session -t "$SESSION" 2>/dev/null; then
  printf 'Session %s is already running. Attach with: tmux attach -t %s\n' "$SESSION" "$SESSION"
  exit 0
fi
command="cd $(printf '%q' "$APP_DIR") && export DET_SIZE=$(printf '%q' "$DET_SIZE") && exec $(printf '%q' "$PYTHON") -m uvicorn server:app --host 0.0.0.0 --port 8080"
tmux new-session -d -s "$SESSION" "$command"
printf 'GPU worker started in tmux session %s (DET_SIZE=%s).\nAttach: tmux attach -t %s\n' "$SESSION" "$DET_SIZE" "$SESSION"
