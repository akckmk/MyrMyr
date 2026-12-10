# MyrMyr desktop protocol (version 1)

How the Mac app controls a Windows PC running MyrMyr Host. Separate from the
phone protocol (docs/PROTOCOL.md): here the **Mac connects to the PC**.

Since Mac 0.6.0 / Android 0.4.0 the **phone** is also a client, and a **Mac** can be a host
(MyrMyr > Settings > "Control this Mac from your phone"). A Mac host adds `"os":"mac"` to its
discovery answer, AUTH_RESULT and STATUS; it maps Ctrl/Alt/Windows-key scan codes to
Control/Option/Command and ignores SECURE_ATTENTION. Clients don't send a magic header;
only the host does.

## Ports

| Port | Use |
|------|-----|
| TCP 7381 | Control connection, TLS 1.2+ |
| UDP 7382 | Discovery on the local network |

## Discovery (UDP 7382)

The Mac broadcasts the ASCII text `MYRMYR-DISCOVER 1` to 255.255.255.255:7382.
Each host answers (unicast, to the sender) with JSON:
`{"myrmyr":"host","version":1,"name":"Office PC","port":7381,"macs":["AA:BB:CC:DD:EE:FF"],"ip":"192.168.1.20","broadcast":"192.168.1.255"}`.

Discovery is only a convenience; over a VPN the Mac connects by address.

## Connection and authentication

1. Mac opens TCP 7381 and starts TLS. The host uses a self-signed certificate
   created at install. The Mac remembers its SHA-256 fingerprint per PC
   (trust on first use) and warns if it later changes.
2. Host sends 5 bytes `M Y R D 0x01`.
3. Host sends AUTH_CHALLENGE (0x40) JSON:
   `{"name":"Office PC","salt":"<base64>","iterations":210000,"nonce":"<base64 32 bytes>"}`
4. Mac computes `key = PBKDF2-HMAC-SHA256(password, salt, iterations, 32)` and
   `proof = HMAC-SHA256(key, nonce || certSHA256)`, where certSHA256 is the raw
   32-byte hash of the certificate the Mac saw in TLS. It sends
   AUTH_RESPONSE (0x41) JSON: `{"proof":"<base64>","client":"My MacBook"}`.
   Binding the certificate into the proof means a man in the middle (with a
   different certificate) can't relay a valid proof. The password itself never
   crosses the network.
5. Host replies AUTH_RESULT (0x42) JSON:
   `{"ok":true,"name":"Office PC","macs":[...],"ip":"...","broadcast":"..."}` or
   `{"ok":false,"reason":"Wrong password"}` and closes. After 5 failures from one
   address the host refuses that address for 10 minutes.

## Packets

Same framing as the phone protocol: 1 byte type, 1 byte flags, 4 byte length,
8 byte pts (big-endian), payload.

### Host → Mac

| type | name | payload |
|------|------|---------|
| 0x20 | SCREEN_INFO | JSON `{"width":1920,"height":1080}` — sent first and whenever the size changes |
| 0x21 | TILE | `x u16, y u16, w u16, h u16` then JPEG bytes for that rectangle |
| 0x22 | FRAME_END | empty — the tiles since the last FRAME_END form one frame |
| 0x23 | STATUS | JSON `{"desktop":"Default"|"Winlogon","user":"name or empty"}` |

The host sends a frame only when something changed, and at most one frame
ahead of the Mac's FRAME_ACK, so a slow link (VPN) gets fewer, fresher frames
instead of a growing delay.

### Mac → Host

| type | name | payload |
|------|------|---------|
| 0x30 | MOUSE_MOVE | `x f32, y f32` fractions of the screen (0…1) |
| 0x31 | MOUSE_BUTTON | `button u8 (0 left, 1 right, 2 middle), down u8, x f32, y f32` |
| 0x32 | MOUSE_WHEEL | `dx i16, dy i16` in Windows wheel units (120 = one notch) |
| 0x33 | KEY | `scancode u16, flags u8` — bit0 key up, bit1 extended key |
| 0x34 | TEXT | UTF-8 text typed as Unicode keystrokes |
| 0x35 | SECURE_ATTENTION | empty — Ctrl+Alt+Del |
| 0x36 | FRAME_ACK | empty — the Mac drew the last frame |
| 0x37 | BYE | empty |

Unknown packet types are ignored by both sides.
