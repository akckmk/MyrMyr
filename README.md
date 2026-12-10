# MyrMyr

Show your Android phone's screen on your Mac, wirelessly. Works on the same
Wi-Fi (the Mac is found automatically) or over a VPN like Tailscale or
WireGuard (type the Mac's address into the phone). Record each phone to a
movie file, take screenshots, and show several phones side by side, with or
without a phone frame.

Two apps:

| Folder     | What it is                         | Built with                          |
|------------|------------------------------------|-------------------------------------|
| `mac/`     | The receiver window on your Mac    | Swift + SwiftUI, no extra libraries |
| `android/` | The sender app on your phone       | Kotlin, no extra libraries          |

Everything is original code. No GPL parts, so it can be sold later without
open-sourcing it.

## Requirements

- Mac: macOS 13 Ventura or newer, with Xcode or the Command Line Tools.
- Phone: Android 10 or newer. No developer mode, no USB cable.

## Build and run the Mac app

```bash
xcode-select --install        # once, if you don't have Xcode
cd mac
./build-app.sh
open dist/MyrMyr-0.5.2/MyrMyr.app
```

The first time it opens, macOS asks to allow incoming connections and
access to the local network. Say **Allow** to both, or phones can't connect.
Because the app is self-signed, if macOS says it can't verify the developer,
right-click the app and choose **Open**.

For quick testing while editing code: `cd mac && swift run`.

## Build and install the Android app

Easiest: open the `android/` folder in Android Studio, plug the phone in
once, and press Run.

From the command line (needs the Android SDK, which Android Studio installs):

```bash
cd android
./gradlew assembleRelease
# APK: android/app/build/outputs/apk/release/MyrMyr-0.3.0-release.apk
```

Copy the APK to the phone (Google Drive, email, or a USB cable) and open
it. Android asks to allow installs from that app once.

## Control a Windows PC

1. Copy `windows/dist/MyrMyrHost-0.2.2/MyrMyrHost.exe` to the PC (Google Drive
   works) and double-click it. Say yes to the administrator prompt.
2. Choose an access password (8+ characters) and click **Install**. MyrMyr
   Host now starts with Windows, even before anyone logs in.
3. In the PC's BIOS/UEFI, turn on Wake-on-LAN (also called "Power On By
   PCI-E" or "Resume by LAN") so the Mac can switch it on.
4. On the Mac: **Windows PCs** in the toolbar (⇧⌘K). At home the PC appears by
   itself; over your VPN, **Add PC** with its address. Enter the password once.
5. **Connect**, or **Wake & Connect** if it's off. ⌘ works as Ctrl by default
   (switch to "⌘ = Windows key" in the window's title bar).

A reset or new Mac only needs the PC's address and the password.

**Updating a PC:** run the newer `MyrMyrHost.exe` on it and click **Update and
restart**. Leave the password boxes empty to keep the current password.

**Several PCs:** add each one (install MyrMyr Host on each). Dots show which
are on. **All PCs** (⇧⌘A) shows every PC as a live tile; **Connect all**
connects them all, waking the ones that are off.

## Use it

1. Open MyrMyr on the Mac. It shows its addresses and a 4-digit PIN.
2. Open MyrMyr on the phone.
   - Same Wi-Fi: tap the Mac in the list.
   - VPN: type the Mac's VPN address (shown in the Mac window, e.g. `100.x.x.x` for Tailscale).
3. Enter the PIN and tap **Start mirroring**, then **Start now** on Android's prompt.

**Floating phone:** click the green window button (or press ⌃⌘F) to pop the
phone out as a floating phone in a rugged case. Drag the case to move it,
resize it from its edges, and use the case's side buttons for volume and the
power menu. The strip beside it has Back, Home, Recents, Notifications,
record, screenshot, mute, keep-on-top and a button to go back to the window.

On the Mac, hover a phone for controls: record, screenshot, mute, show only
this phone, disconnect. Double-click a phone to focus it. The **Phones** menu
has Record All (⇧⌘R), Screenshot All (⇧⌘S) and Disconnect All. Settings
(⌘,) has the PIN, frame color and backgrounds including a green screen.

Recordings go to `Movies/MyrMyr`, screenshots to `Pictures/MyrMyr`
(and the clipboard).

## Control the phone from the Mac

On the phone, tap **Turn on remote control** in MyrMyr and switch on
**MyrMyr remote control** in Accessibility settings (once). On Android
13+ a sideloaded app's switch is greyed out at first: open **App info**, tap
**⋮ → Allow restricted settings**, then switch it on.

Then on the Mac: click = tap, hold = long press, drag = swipe, scroll wheel
or trackpad = scroll, typing goes into the phone's focused text field, ⌘V
pastes the Mac clipboard, Esc = Back, middle click = Home. Each phone's
controls also have Back, Home and Recent apps.

## Known limits in 0.2

- A drag is performed on the phone when you let go of the mouse, so long
  drags show up a moment late. Taps and scrolling feel immediate.
- Typing inserts text through accessibility, so keyboard-only tricks (arrow
  keys, autocomplete) don't apply; some games and custom text boxes ignore it.
- Some apps (Netflix and similar) block capture; their window shows black and
  their sound is silent. That's Android's rule.
- Bonjour discovery doesn't cross VPNs, so on a VPN type the address.

See `docs/PLAN.md` for what's next and `docs/PROTOCOL.md` for how the two
apps talk.

## Control your Mac or PC from the phone

Since Mac 0.6.0 / Android 0.4.0 the phone can also be the screen, mouse and
keyboard of your computers.

- **PC**: run MyrMyr Host on it once and set a password (same as for the Mac).
- **Mac**: open MyrMyr, go to **MyrMyr > Settings**, set a password under
  **Control this Mac from your phone**, and allow the two permissions macOS asks
  for (Screen Recording and Accessibility). MyrMyr must stay open on the Mac.
- **Phone**: open MyrMyr, tap **Control a computer**, pick the computer (or add
  it by address when you're on your VPN) and type its password.
