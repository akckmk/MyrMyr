import AppKit
import SwiftUI

// MARK: - Floating phone window

/// The green button (or ⌃⌘F) turns one phone into a floating phone: a rugged-case phone
/// on a transparent, borderless window that can be dragged around the desktop by its case.
/// The main window hides meanwhile and comes back when the floating phone is closed.
final class WindowManager: NSObject, ObservableObject {
    @Published private(set) var phoneMode = false
    @Published private(set) var phoneSessionID: UUID?
    @Published var keepOnTop = true {
        didSet { floating?.level = keepOnTop ? .floating : .normal }
    }
    /// The phone focused in the main window; the floating phone prefers it.
    var preferredSessionID: UUID?

    weak var server: ReceiverServer?
    var settings: AppSettings?
    private weak var mainWindow: NSWindow?
    private var floating: FloatingPhoneWindow?

    func attach(_ window: NSWindow) {
        guard mainWindow !== window, !(window is FloatingPhoneWindow) else { return }
        mainWindow = window
        // Green button and ⌃⌘F open the floating phone instead of a full-screen Space.
        window.collectionBehavior.remove(.fullScreenPrimary)
        window.collectionBehavior.insert(.fullScreenNone)
        if let zoom = window.standardWindowButton(.zoomButton) {
            zoom.target = self
            zoom.action = #selector(zoomButtonPressed(_:))
        }
    }

    @objc private func zoomButtonPressed(_ sender: Any?) { toggle() }

    func toggle() { phoneMode ? exitPhoneMode() : enterPhoneMode() }

    func enterPhoneMode() {
        guard !phoneMode, let server, let settings else { return }
        guard let session = server.sessions.first(where: { $0.id == preferredSessionID }) ?? server.sessions.first else {
            mainWindow?.zoom(nil) // no phone connected: behave like a normal zoom
            return
        }
        phoneSessionID = session.id
        phoneMode = true

        let screen = mainWindow?.screen ?? NSScreen.main
        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CaseLayout.windowSize(aspect: session.videoSize, bodyHeight: area.height * 0.82)
        let origin = NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2)

        let window = FloatingPhoneWindow(contentRect: NSRect(origin: origin, size: size))
        window.title = session.name
        window.level = keepOnTop ? .floating : .normal
        window.contentAspectRatio = size
        window.contentView = NSHostingView(
            rootView: FloatingPhoneView(session: session).environmentObject(settings).environmentObject(self)
        )
        floating = window
        mainWindow?.orderOut(nil)
        window.makeKeyAndOrderFront(nil)
    }

    func exitPhoneMode() {
        guard phoneMode else { return }
        phoneMode = false
        phoneSessionID = nil
        floating?.orderOut(nil)
        floating?.contentView = nil
        floating = nil
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    /// The phone rotated: reshape the window, keeping its size and centre.
    func updateAspect(_ aspect: CGSize) {
        guard let window = floating, aspect.width > 0, aspect.height > 0 else { return }
        let current = window.frame
        let longSide = max(current.width, current.height)
        var size = CaseLayout.windowSize(aspect: aspect, bodyHeight: 1000)
        let scale = longSide / max(size.width, size.height)
        size = CGSize(width: size.width * scale, height: size.height * scale)
        var frame = NSRect(x: current.midX - size.width / 2, y: current.midY - size.height / 2,
                           width: size.width, height: size.height)
        if let area = window.screen?.visibleFrame {
            frame.size.width = min(frame.width, area.width)
            frame.size.height = min(frame.height, area.height)
            frame.origin.x = min(max(frame.minX, area.minX), area.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, area.minY), area.maxY - frame.height)
        }
        window.contentAspectRatio = frame.size
        window.setFrame(frame, display: true, animate: true)
    }
}

/// Borderless, transparent window that can still take keyboard input (for typing into the phone).
final class FloatingPhoneWindow: NSWindow {
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        collectionBehavior = [.fullScreenAuxiliary]
        contentMinSize = Self.minSize
    }

    /// Smallest the floating phone can be made (the control strip needs this much height).
    static let minSize = NSSize(width: 200, height: 430)

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Hands the hosting NSWindow to the WindowManager.
struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let w = view.window { onWindow(w) } }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { if let w = view.window { onWindow(w) } }
    }
}

/// A patch that moves its window when dragged (used for the case and the control strip).
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ view: NSView, context: Context) {}

    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}

/// The top-right corner of the case: drag it to make the phone bigger or smaller.
/// The opposite (bottom-left) corner stays put and the phone keeps its shape.
struct WindowResizeGrip: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { GripView() }
    func updateNSView(_ view: NSView, context: Context) {}

    final class GripView: NSView {
        private var startMouse = NSPoint.zero
        private var startFrame = NSRect.zero

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            if #available(macOS 15.0, *) {
                addCursorRect(bounds, cursor: NSCursor.frameResize(position: .topRight, directions: .all))
            } else {
                addCursorRect(bounds, cursor: .crosshair)
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            startMouse = NSEvent.mouseLocation
            startFrame = window.frame
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, startFrame.width > 0, startFrame.height > 0 else { return }
            let now = NSEvent.mouseLocation
            // Follow whichever direction asks for the bigger change, keeping the proportions.
            let sx = (startFrame.width + now.x - startMouse.x) / startFrame.width
            let sy = (startFrame.height + now.y - startMouse.y) / startFrame.height
            var scale = abs(sx - 1) > abs(sy - 1) ? sx : sy

            // Not smaller than the controls beside the phone need, not bigger than the screen.
            let minScale = max(FloatingPhoneWindow.minSize.width / startFrame.width,
                               FloatingPhoneWindow.minSize.height / startFrame.height)
            var maxScale = CGFloat.greatestFiniteMagnitude
            if let area = (window.screen ?? NSScreen.main)?.visibleFrame {
                maxScale = min(area.width / startFrame.width, area.height / startFrame.height)
            }
            scale = min(max(scale, minScale), max(maxScale, minScale))

            let size = NSSize(width: (startFrame.width * scale).rounded(), height: (startFrame.height * scale).rounded())
            window.setFrame(NSRect(origin: startFrame.origin, size: size), display: true)
        }
    }
}

// MARK: - Case geometry

/// Proportions of the rugged case, all relative to the screen's short side so the case
/// looks the same at any size. `aspect` is the phone screen's width:height.
struct CaseLayout {
    static let border: CGFloat = 0.085     // rubber + shell + phone bezel, each side
    static let bezel: CGFloat = 0.022      // the phone's own black bezel inside the case
    static let buttonOut: CGFloat = 0.024  // how far the side buttons stick out
    static let overhang: CGFloat = 0.02    // room for the corner bumpers, each side
    static let gap: CGFloat = 14           // phone ↔ control strip (points)
    static let stripWidth: CGFloat = 46
    static let stripMinHeight: CGFloat = 420

    let landscape: Bool
    let screen: CGSize      // phone screen size
    let unit: CGFloat       // screen short side
    let body: CGSize        // case incl. protruding buttons

    var border: CGFloat { unit * Self.border }
    var bezel: CGFloat { unit * Self.bezel }
    var buttonOut: CGFloat { unit * Self.buttonOut }
    var caseSize: CGSize { CGSize(width: screen.width + 2 * border, height: screen.height + 2 * border) }

    /// Largest layout that fits in `available` (phone + strip side by side).
    init(aspect: CGSize, available: CGSize) {
        let r = aspect.width / max(aspect.height, 1)
        landscape = r > 1
        let width = max(available.width - Self.gap - Self.stripWidth, 50)
        let height = max(available.height, 50)
        let k = 2 * Self.border, b = 2 * Self.buttonOut, o = 2 * Self.overhang
        if landscape {
            // short side = screen height; buttons stick out top and bottom
            let sh = min(width / (r + k + o), height / (1 + k + max(b, o)))
            screen = CGSize(width: sh * r, height: sh)
            unit = sh
            body = CGSize(width: sh * (r + k + o), height: sh * (1 + k + max(b, o)))
        } else {
            // short side = screen width; buttons stick out left and right
            let sw = min(width / (1 + k + max(b, o)), height / (1 / r + k + o))
            screen = CGSize(width: sw, height: sw / r)
            unit = sw
            body = CGSize(width: sw * (1 + k + max(b, o)), height: sw * (1 / r + k + o))
        }
    }

    /// Window size for a phone whose case (with buttons) is `bodyHeight` tall.
    static func windowSize(aspect: CGSize, bodyHeight: CGFloat) -> CGSize {
        let big = CaseLayout(aspect: aspect, available: CGSize(width: 100_000, height: bodyHeight))
        return CGSize(width: big.body.width + gap + stripWidth, height: max(big.body.height, stripMinHeight))
    }
}

// MARK: - Floating phone view

struct FloatingPhoneView: View {
    @ObservedObject var session: DeviceSession
    @EnvironmentObject var windows: WindowManager

    var body: some View {
        GeometryReader { geo in
            let layout = CaseLayout(aspect: session.videoSize, available: geo.size)
            HStack(alignment: .center, spacing: CaseLayout.gap) {
                RuggedPhone(session: session, layout: layout)
                    .frame(width: layout.body.width, height: layout.body.height)
                ControlStrip(session: session)
                    .frame(width: CaseLayout.stripWidth)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .onAppear { windows.updateAspect(session.videoSize) }
        .onChange(of: session.videoSize) { windows.updateAspect($0) }
        .onChange(of: session.phase) { if case .ended = $0 { windows.exitPhoneMode() } }
    }
}

/// The phone in a rugged two-layer case: rubber outer skin with reinforced corners,
/// a hard inner shell, molded button covers, a port flap, and the live screen inside.
struct RuggedPhone: View {
    @ObservedObject var session: DeviceSession
    let layout: CaseLayout

    var body: some View {
        let u = layout.unit
        let caseSize = layout.caseSize
        ZStack {
            // Case drawn upright (portrait) and turned for landscape; the screen sits on top unturned.
            CaseShell(unit: u, caseSize: layout.landscape ? CGSize(width: caseSize.height, height: caseSize.width) : caseSize,
                      buttonOut: layout.buttonOut, session: session)
                .frame(width: layout.landscape ? layout.body.height : layout.body.width,
                       height: layout.landscape ? layout.body.width : layout.body.height)
                .rotationEffect(.degrees(layout.landscape ? -90 : 0))
                .frame(width: layout.body.width, height: layout.body.height)

            // Top-right corner: drag to resize. (The other three corners still move the phone.)
            // It sits under the screen, so only the case corner itself is the handle.
            let corner = u * 0.30
            ZStack {
                WindowResizeGrip()
                ResizeMarks()
                    .stroke(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: max(1.5, u * 0.008), lineCap: .round))
                    .frame(width: corner * 0.26, height: corner * 0.26)
                    .offset(x: corner * 0.27, y: -corner * 0.27)
                    .allowsHitTesting(false)
            }
            .frame(width: corner, height: corner)
            .offset(x: caseSize.width / 2 - corner / 2 + u * 0.006, y: -(caseSize.height / 2 - corner / 2 + u * 0.006))
            .help("Drag this corner to make the phone bigger or smaller")

            VideoView(renderer: session.renderer, session: session)
                .frame(width: layout.screen.width, height: layout.screen.height)
                .clipShape(RoundedRectangle(cornerRadius: u * 0.075, style: .continuous))

            if session.isRecording {
                RecordingBadge(started: session.recordingStarted)
                    .scaleEffect(0.85)
                    .offset(y: -layout.screen.height / 2 + 22)
            }
        }
    }
}

/// Three short diagonal lines, the usual "drag here to resize" mark, pointing to the top right.
private struct ResizeMarks: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        for f in [0.0, 0.4, 0.8] as [CGFloat] {
            p.move(to: CGPoint(x: rect.minX + rect.width * f, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - rect.height * f))
        }
        return p
    }
}

/// Everything except the screen, in portrait orientation.
private struct CaseShell: View {
    let unit: CGFloat
    let caseSize: CGSize
    let buttonOut: CGFloat
    @ObservedObject var session: DeviceSession

    var body: some View {
        let u = unit
        let border = u * CaseLayout.border
        let bezel = u * CaseLayout.bezel
        let outerR = u * 0.19
        let rubber = LinearGradient(colors: [Color(white: 0.20), Color(white: 0.11)], startPoint: .topLeading, endPoint: .bottomTrailing)

        ZStack {
            // Side buttons: drawn first so they sit under the rubber edge.
            sideButtons(drawOnly: true)

            // Rubber outer skin
            RoundedRectangle(cornerRadius: outerR, style: .continuous)
                .fill(rubber)
                .overlay(RoundedRectangle(cornerRadius: outerR, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: max(1, u * 0.004)))
                .frame(width: caseSize.width, height: caseSize.height)

            // Reinforced corner bumpers
            ForEach(0..<4, id: \.self) { i in
                let corner = u * 0.30
                RoundedRectangle(cornerRadius: outerR, style: .continuous)
                    .fill(Color(white: 0.08))
                    .overlay(RoundedRectangle(cornerRadius: outerR, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
                    .frame(width: corner, height: corner)
                    .offset(x: (i % 2 == 0 ? -1 : 1) * (caseSize.width / 2 - corner / 2 + u * 0.006),
                            y: (i < 2 ? -1 : 1) * (caseSize.height / 2 - corner / 2 + u * 0.006))
            }

            // Grip ridges along both long sides
            ForEach(0..<2, id: \.self) { side in
                VStack(spacing: u * 0.028) {
                    ForEach(0..<9, id: \.self) { _ in
                        Capsule().fill(Color.black.opacity(0.45)).frame(width: border * 0.35, height: max(1.5, u * 0.008))
                    }
                }
                .offset(x: (side == 0 ? -1 : 1) * (caseSize.width / 2 - border * 0.32), y: caseSize.height * 0.16)
            }

            // Hard inner shell
            let shellInset = border * 0.42
            RoundedRectangle(cornerRadius: outerR - shellInset * 0.7, style: .continuous)
                .fill(LinearGradient(colors: [Color(white: 0.26), Color(white: 0.17)], startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: outerR - shellInset * 0.7, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                .frame(width: caseSize.width - 2 * shellInset, height: caseSize.height - 2 * shellInset)

            // Phone body / black bezel around the screen
            let phoneInset = border - bezel
            RoundedRectangle(cornerRadius: u * 0.10, style: .continuous)
                .fill(Color.black)
                .frame(width: caseSize.width - 2 * phoneInset, height: caseSize.height - 2 * phoneInset)

            // Port flap on the bottom edge
            RoundedRectangle(cornerRadius: u * 0.02, style: .continuous)
                .fill(Color(white: 0.09))
                .overlay(RoundedRectangle(cornerRadius: u * 0.02, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
                .frame(width: u * 0.24, height: border * 0.32)
                .offset(y: caseSize.height / 2 - border * 0.22)

            // Drag anywhere on the case to move the phone
            WindowDragArea()
                .clipShape(RoundedRectangle(cornerRadius: outerR, style: .continuous))
                .frame(width: caseSize.width, height: caseSize.height)
                .help("Drag the case to move the phone")

            // Clickable side buttons on top of the drag area
            sideButtons(drawOnly: false)
        }
    }

    /// Volume up and down on the left, power on the right, as molded button covers.
    @ViewBuilder private func sideButtons(drawOnly: Bool) -> some View {
        let u = unit
        let border = u * CaseLayout.border
        let depth = buttonOut + border * 0.55
        let x = caseSize.width / 2 + buttonOut - depth / 2
        let h = caseSize.height
        CaseButton(drawOnly: drawOnly, width: depth, height: h * 0.085, unit: u,
                   help: "Volume up", enabled: session.controlAvailable) { session.sendKey(.volumeUp) }
            .offset(x: -x, y: -h * 0.24)
        CaseButton(drawOnly: drawOnly, width: depth, height: h * 0.085, unit: u,
                   help: "Volume down", enabled: session.controlAvailable) { session.sendKey(.volumeDown) }
            .offset(x: -x, y: -h * 0.14)
        CaseButton(drawOnly: drawOnly, width: depth, height: h * 0.10, unit: u,
                   help: "Power menu", enabled: session.controlAvailable) { session.sendKey(.powerMenu) }
            .offset(x: x, y: -h * 0.19)
    }
}

/// One molded button cover. Drawn under the case edge (`drawOnly`) and again as an
/// invisible click target on top, so it looks tucked in but is easy to press.
private struct CaseButton: View {
    let drawOnly: Bool
    let width: CGFloat
    let height: CGFloat
    let unit: CGFloat
    let help: String
    let enabled: Bool
    let action: () -> Void
    @State private var pressed = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: min(width, height) * 0.45, style: .continuous)
        if drawOnly {
            shape
                .fill(LinearGradient(colors: [Color(white: 0.24), Color(white: 0.12)], startPoint: .leading, endPoint: .trailing))
                .overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                .frame(width: width, height: height)
        } else {
            shape
                .fill(Color.white.opacity(pressed ? 0.12 : 0.001))
                .frame(width: width, height: height)
                .contentShape(shape)
                .onTapGesture { if enabled { action() } }
                .onLongPressGesture(minimumDuration: 0.01, pressing: { pressed = $0 && enabled }, perform: {})
                .help(enabled ? help : "\(help) (turn on remote control on the phone)")
        }
    }
}

/// Controls beside the phone, so nothing covers the screen.
private struct ControlStrip: View {
    @ObservedObject var session: DeviceSession
    @EnvironmentObject var windows: WindowManager

    var body: some View {
        VStack(spacing: 14) {
            if session.controlAvailable {
                button("chevron.backward", "Back (Esc)") { session.sendKey(.back) }
                button("circle", "Home") { session.sendKey(.home) }
                button("square.on.square", "Recent apps") { session.sendKey(.recents) }
                button("bell", "Notifications") { session.sendKey(.notifications) }
                Divider().frame(width: 22)
            }
            Button { session.toggleRecording() } label: {
                Image(systemName: session.isRecording ? "stop.circle.fill" : "record.circle")
                    .foregroundStyle(session.isRecording ? Color.red : Color.primary)
                    .frame(width: 28, height: 24)
            }
            .help(session.isRecording ? "Stop recording" : "Record")
            button("camera", "Screenshot") { session.saveScreenshot() }
            if session.hasAudio {
                button(session.muted ? "speaker.slash" : "speaker.wave.2", session.muted ? "Unmute on Mac" : "Mute on Mac") {
                    session.muted.toggle()
                }
            }
            Divider().frame(width: 22)
            button(windows.keepOnTop ? "pin.fill" : "pin", windows.keepOnTop ? "Floating above other windows" : "Not kept on top") {
                windows.keepOnTop.toggle()
            }
            button("rectangle.on.rectangle", "Back to the MyrMyr window (⌃⌘F)") { windows.exitPhoneMode() }
        }
        .buttonStyle(.borderless)
        .font(.system(size: 15))
        .padding(.vertical, 14)
        .frame(width: CaseLayout.stripWidth)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.regularMaterial)
                WindowDragArea().clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private func button(_ icon: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 28, height: 24) }.help(help)
    }
}
