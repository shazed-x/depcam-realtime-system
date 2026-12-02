# DepCam specification

Android 26–35 sender for a Linux WebRTC relay. The app captures camera and microphone in a camera/microphone foreground service, exchanges `offer`, `answer`, and `ice` JSON over one WebSocket, and sends media only. The relay is supplied separately. Build with `./gradlew assembleDebug`; check lint with `./gradlew lintDebug`. Source is in `app/src/main/java/com/depcam`.

The URL accepts `wss` or `ws` for loopback/RFC1918 IPv4 hosts. Android network security config cannot express CIDR ranges; the app enforces this on the entered URL. The default loopback URL requires `adb reverse tcp:8080 tcp:8080`. RTP may use local UDP; the relay must advertise reachable ICE candidates. There is no TURN service in this scaffold.

Acceptance: permissions are requested before service start; streaming survives activity destruction; service exposes camera flip, resolution, torch, and mute; telemetry updates once per second; WebSocket reconnects with backoff and restarts ICE; `assembleDebug` and `lintDebug` pass. No credentials or session data are written to logs.
