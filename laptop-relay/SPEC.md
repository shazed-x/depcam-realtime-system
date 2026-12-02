# DepRelay specification

## Objective
A Debian-family laptop accepts the DEPCAM Android WebRTC sender on `ws://0.0.0.0:8080/ws`. `--loopback-test` feeds received media to `/dev/video10` and an `AI-VirtualMic` PulseAudio/PipeWire source. `--gpu-ip` relays received tracks to a Tailscale GPU WebRTC peer and plays returned tracks. The GPU endpoint must use the same JSON `offer`/`answer`/`ice` signaling over `/ws`, accept sendrecv audio/video, and return processed tracks; it is not supplied here.

## Commands
Setup: `./setup_laptop.sh`
Run loopback: `./run_relay.sh --loopback-test`
Run GPU: `./run_relay.sh --gpu-ip 100.x.y.z`
Inspect: `tmux attach -t laptop-relay`
Verify: `bash -n setup_laptop.sh run_relay.sh && ./venv/bin/python -m py_compile relay.py`

## Structure and style
`relay.py` owns WebSocket/WebRTC session lifetimes and media tasks. Shell scripts use `set -euo pipefail`, explicit prerequisites, and quoted paths. Python uses async tasks with cancellation on disconnect. The camera writer has a single frame slot; no unbounded media queue is allowed.

## Boundaries and tests
Setup changes host packages and virtual devices only when run explicitly. The launcher does not install packages. Verification includes shell syntax, Python imports, CLI parsing, and a local WebSocket handshake. End-to-end media requires the Android app and, in GPU mode, the compatible cloud service.

## Notes
The GPU RTT status is WebSocket ping/pong round-trip time over Tailscale, not end-to-end media processing latency. A receiver with processing delay must expose its own timestamps to measure true media latency. `0.0.0.0` is a bind address; the phone uses `127.0.0.1` with ADB reverse or the laptop's LAN IP.
