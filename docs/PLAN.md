# MyrMyr plan

Goal: an original Reflector-style mirroring app. Mac receiver, Android
sender, fully wireless on the same network or over a VPN.

## Why this design

- **Google Cast** screen mirroring needs Google-certified device keys, so a
  Mac can't legitimately act as a Cast receiver.
- **Miracast** needs Wi-Fi Direct, which macOS doesn't offer.
- **scrcpy-style** mirroring needs Developer Options and ADB on the phone.
- So MyrMyr ships its **own Android app** that uses Android's official
  screen-capture API (MediaProjection) and streams hardware-encoded H.264 over
  plain TCP. That works on any network path, including VPNs, needs no
  developer mode, and contains no GPL code.

## Phase 1: version 0.1 (this build)

- [x] Android sender: screen capture, H.264 encoder, rotation, phone audio
- [x] Finds Macs automatically via Bonjour; manual address for VPN
- [x] PIN pairing so random devices on the network can't connect
- [x] Drops frames gracefully on slow links instead of building up lag
- [x] Mac receiver: hardware decode, several phones side by side, focus one
- [x] Device frames (4 colors), backgrounds including green screen
- [x] Recording to .mov (video passthrough + AAC audio), screenshots
- [x] Versioned build outputs that never overwrite older builds

## Phase 2: polish (next)

- [x] Remote control from the Mac: click and type on the phone (accessibility
  service the user switches on once) — done in 0.2.0
- Live dragging (stream the stroke while the mouse is down, using
  `StrokeDescription.continueStroke`) instead of replaying it on release
- Before selling on Google Play: Play requires an accessibility-use
  declaration and review for apps with an AccessibilityService
- Quality picker on the Mac (resolution, frame rate) sent to the phone
- Auto-reconnect when Wi-Fi drops briefly
- Quick Settings tile on the phone to start mirroring without opening the app
- Full-screen presentation mode with hidden controls

## Windows PC control (started in Mac 0.4.0 / Host 0.1.0)

- [x] MyrMyr Host service for Windows, login-screen access, Wake-on-LAN
- [x] Encrypted connection, password proof, certificate pinning, lockout
- [x] Several PCs: online status, All PCs overview with live tiles, Connect all
- Next: clipboard sync, PC sound, multiple monitors, H.264 video for smoother
  motion, file drop, a "being controlled" notice on the PC, smaller exe

## Phase 3: show-and-tell features

- Picture-in-picture and always-on-top window
- Live streaming output (NDI or a virtual camera for Zoom/Meet)
- Touch indicators drawn on the mirrored screen
- Encrypted transport (TLS with the PIN as the pairing secret), useful
  outside private VPNs

## Phase 4: optional

- iPhone/iPad support via AirPlay (would need a clean-room AirPlay
  implementation or a GPL dependency; decide before starting)
- Windows receiver
- Signed and notarized Mac build (needs an Apple Developer account, $99/yr)
