# MyrMyr wire protocol (version 1)

One TCP connection per phone. The Mac receiver listens on port **7380** and
advertises itself over Bonjour as `_myrmyr._tcp`. Phones on the same Wi-Fi
find it automatically; over a VPN (Tailscale, WireGuard, etc.) Bonjour doesn't
cross, so the phone connects to the Mac's VPN address typed in by hand.

## Opening

The phone sends 5 bytes: `M Y R M` followed by the protocol version byte `0x01`.

## Packets (both directions)

Every packet has a 14-byte header, all integers big-endian:

| bytes | field   | meaning                                   |
|-------|---------|-------------------------------------------|
| 1     | type    | see table below                           |
| 1     | flags   | bit 0 = key frame (video only)            |
| 4     | length  | payload length in bytes                   |
| 8     | pts     | presentation time in microseconds         |
| n     | payload |                                           |

### Phone to Mac

| type | name         | payload |
|------|--------------|---------|
| 0x01 | HELLO        | JSON: `protocol`, `name`, `model`, `manufacturer`, `android`, `pin`, `audio` |
| 0x02 | VIDEO_CONFIG | H.264 SPS + PPS in Annex-B form. Sent again whenever the size changes (rotation). |
| 0x03 | VIDEO_FRAME  | One H.264 access unit, Annex-B |
| 0x04 | AUDIO_CONFIG | JSON: `sampleRate`, `channels`, `encoding` (`pcm16`) |
| 0x05 | AUDIO_DATA   | Interleaved signed 16-bit little-endian PCM |
| 0x06 | CONTROL_STATUS | JSON: `available` (bool). Sent after HELLO_ACK and whenever it changes: true when the phone's MyrMyr accessibility service is on and the user allowed control. |
| 0x07 | BYE          | empty |

### Mac to phone

| type | name             | payload |
|------|------------------|---------|
| 0x10 | HELLO_ACK        | JSON: `ok` (bool), `name`, `reason` when refused |
| 0x11 | REQUEST_KEYFRAME | empty |
| 0x12 | INPUT_POINTER    | 9 bytes: action `u8` (0 down, 1 move, 2 up), x `f32`, y `f32`. `pts` = Mac event time in µs (only differences matter). |
| 0x13 | INPUT_SCROLL     | 18 bytes: x, y, dx, dy as `f32`, duration ms `u16`. |
| 0x14 | INPUT_KEY        | 1 byte: 1 Back, 2 Home, 3 Recents, 4 Notifications, 5 Quick Settings, 6 Power menu, 7 Lock screen, 8 Volume up, 9 Volume down, 16 Backspace, 17 Enter |
| 0x15 | INPUT_TEXT       | UTF-8 text to insert at the cursor of the focused text field (max 16 KB) |

All coordinates are fractions of the phone screen (0…1, origin top-left), so
they are independent of the video size and follow rotation. A pointer gesture
is performed on the phone when the `up` arrives, replaying the path at the
speed it was drawn. Scroll deltas are fractions of the screen too, in the
direction the finger moves.

The phone waits for `HELLO_ACK` before it starts the screen encoder. If the
Mac has a PIN switched on and the PIN in HELLO doesn't match, the Mac answers
`ok: false` and closes the connection.

Timestamps for video and audio both come from the phone's monotonic clock, so
the Mac can line them up when recording.

## Remote control

Input packets are optional. Phones that don't know them ignore them, and the
Mac only sends them after CONTROL_STATUS says `available: true`, so adding
them didn't change the protocol version.
