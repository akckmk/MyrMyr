import AppKit
import SwiftUI

// MARK: - Opening PC windows

/// Keeps one window per connected PC.
final class DesktopManager: NSObject, ObservableObject, NSWindowDelegate {
    let store: PCStore
    @Published private(set) var sessions: [UUID: DesktopSession] = [:] // by PC id
    @Published var showingList = false
    let monitor: PCStatusMonitor
    private var windows: [UUID: NSWindow] = [:]
    private var overviewWindow: NSWindow?

    init(store: PCStore) {
        self.store = store
        self.monitor = PCStatusMonitor(store: store)
    }

    func session(for id: UUID) -> DesktopSession? { sessions[id] }

    /// Connects every saved PC, waking the ones that look switched off. Windows open behind the overview.
    func connectAll() {
        for pc in store.pcs where store.password(for: pc.id) != nil {
            if let s = sessions[pc.id], s.phase != .ended, !isFailed(s) { continue }
            let off = monitor.status(pc.id) == .offline
            open(pc, wakeFirst: off && pc.canWake, bringToFront: false)
        }
    }

    /// One window with a tile per PC: live screens for connected ones, Connect/Wake for the rest.
    func showOverview() {
        if let overviewWindow { overviewWindow.makeKeyAndOrderFront(nil); return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "All PCs"
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentView = NSHostingView(rootView: PCOverviewView()
            .environmentObject(self).environmentObject(store).environmentObject(monitor))
        window.center()
        window.setFrameAutosaveName("MyrMyrAllPCs")
        window.delegate = self
        overviewWindow = window
        window.makeKeyAndOrderFront(nil)
        monitor.refresh()
    }

    /// Opens (or brings forward) the window for a PC. `wakeFirst` sends Wake-on-LAN and waits for it
    /// to boot. With `bringToFront: false` the window opens behind the current one (Connect all).
    func open(_ pc: SavedPC, wakeFirst: Bool = false, bringToFront: Bool = true) {
        if let window = windows[pc.id], let session = sessions[pc.id], session.phase != .ended, !isFailed(session) {
            if bringToFront { window.makeKeyAndOrderFront(nil) }
            return
        }
        close(pc.id)
        guard let password = store.password(for: pc.id) else { return }
        if wakeFirst { _ = WakeOnLAN.wake(macs: pc.macs, broadcast: pc.broadcast, lastIP: pc.lastIP) }

        let session = DesktopSession(pc: pc, password: password, store: store, wakeFirst: wakeFirst)
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = NSSize(width: min(1280, screen.width * 0.8), height: min(720, screen.height * 0.8))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = pc.name
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.backgroundColor = .black
        window.contentView = NSHostingView(rootView: DesktopContentView(session: session).environmentObject(self))
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = NSHostingView(rootView: DesktopTitleControls(session: session).environmentObject(self))
        accessory.view.frame.size = accessory.view.fittingSize
        accessory.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(accessory)
        window.delegate = self
        window.center()
        sessions[pc.id] = session
        windows[pc.id] = window
        if bringToFront {
            window.makeKeyAndOrderFront(nil)
        } else if let front = NSApp.keyWindow {
            window.order(.below, relativeTo: front.windowNumber)
        } else {
            window.orderFront(nil)
        }
        session.start()
    }

    /// Brings a connected PC's own window forward (from the overview).
    func focus(_ pcID: UUID) { windows[pcID]?.makeKeyAndOrderFront(nil) }

    func close(_ pcID: UUID) {
        sessions[pcID]?.disconnect()
        sessions[pcID] = nil
        if let window = windows.removeValue(forKey: pcID) {
            window.delegate = nil
            window.close()
        }
    }

    /// Keeps the window shaped like the PC's screen (plus the title bar).
    func fitWindow(for session: DesktopSession) {
        guard let window = windows[session.pcID] else { return }
        window.contentAspectRatio = session.screenSize
        var frame = window.frame
        let content = window.contentRect(forFrameRect: frame)
        let height = content.width * session.screenSize.height / max(session.screenSize.width, 1)
        frame.size.height += height - content.height
        frame.origin.y -= height - content.height
        window.setFrame(frame, display: true, animate: false)
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === overviewWindow { overviewWindow = nil; return }
        guard let window = notification.object as? NSWindow,
              let id = windows.first(where: { $0.value === window })?.key else { return }
        sessions[id]?.disconnect()
        sessions[id] = nil
        windows[id] = nil
    }

    private func isFailed(_ s: DesktopSession) -> Bool { if case .failed = s.phase { return true } else { return false } }
}

// MARK: - PC window content

struct DesktopContentView: View {
    @ObservedObject var session: DesktopSession
    @EnvironmentObject var manager: DesktopManager

    var body: some View {
        ZStack {
            Color.black
            RemoteScreen(session: session)
            switch session.phase {
            case .live: EmptyView()
            case .connecting: overlay("Connecting to \(session.name)…", spinner: true)
            case .waking(let until):
                overlay("Waking \(session.name)… MyrMyr will connect as soon as it has started (up to \(until.formatted(date: .omitted, time: .shortened))).", spinner: true)
            case .reconnecting: overlay("Reconnecting…", spinner: true)
            case .failed(let message): overlay(message, spinner: false)
            case .ended: overlay("Disconnected.", spinner: false)
            }
        }
        .onChange(of: session.screenSize) { _ in manager.fitWindow(for: session) }
    }

    private func overlay(_ text: String, spinner: Bool) -> some View {
        VStack(spacing: 12) {
            if spinner { ProgressView() }
            Text(text).multilineTextAlignment(.center).foregroundStyle(.white).frame(maxWidth: 420)
        }
        .padding(24)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 14))
    }
}

/// Buttons in the PC window's title bar.
struct DesktopTitleControls: View {
    @ObservedObject var session: DesktopSession
    @EnvironmentObject var manager: DesktopManager
    @AppStorage("pcCommandIsControl") private var commandIsControl = true

    var body: some View {
        HStack(spacing: 10) {
            if session.desktopName.caseInsensitiveCompare("Winlogon") == .orderedSame {
                Label("Login screen", systemImage: "lock").labelStyle(.titleAndIcon).font(.caption).foregroundStyle(.secondary)
            }
            if session.phase == .live {
                captureBadge
            }
            Picker("", selection: $commandIsControl) {
                Text("⌘ = Ctrl").tag(true)
                Text("⌘ = Windows key").tag(false)
            }
            .labelsHidden()
            .fixedSize()
            .help("What the Mac's ⌘ key does on the PC. The Mac's Control key does the other.")
            Button("Ctrl+Alt+Del") { session.sendCtrlAltDel() }
                .disabled(session.phase != .live)
            Button { manager.close(session.pcID) } label: { Image(systemName: "xmark.circle") }
                .help("Disconnect")
                .buttonStyle(.borderless)
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
    }

    /// Which capture method the PC uses. GDI (older PC app, or Desktop Duplication refused)
    /// can flicker with apps drawn by the graphics card, so it's flagged in orange.
    @ViewBuilder private var captureBadge: some View {
        let details = [
            session.hostVersion.isEmpty ? "MyrMyr Host 0.1/0.2 (update the PC for details)" : "MyrMyr Host \(session.hostVersion)",
            session.graphicsAdapter.isEmpty ? nil : "Graphics: \(session.graphicsAdapter)",
            session.captureNote.isEmpty ? nil : "Reason: \(session.captureNote)",
        ].compactMap { $0 }.joined(separator: "\n")
        switch session.captureMethod {
        case "Desktop Duplication":
            Label("Smooth capture", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
                .help("Screen captured with Desktop Duplication.\n" + details)
        case "":
            EmptyView()
        default:
            Label("Basic capture", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                .help("The PC is using GDI capture, which can flicker with some apps.\n" + details)
        }
    }
}

// MARK: - The remote screen: shows frames, sends mouse and keyboard

struct RemoteScreen: NSViewRepresentable {
    let session: DesktopSession

    func makeNSView(context: Context) -> RemoteScreenView {
        let view = RemoteScreenView()
        view.session = session
        view.frameToken = session.observeFrames { [weak view] image in view?.show(image) }
        return view
    }

    func updateNSView(_ view: RemoteScreenView, context: Context) {}

    static func dismantleNSView(_ view: RemoteScreenView, coordinator: ()) {
        if let token = view.frameToken { view.session?.stopObservingFrames(token) }
    }
}

final class RemoteScreenView: NSView {
    weak var session: DesktopSession?
    var frameToken: UUID?
    private var image: CGImage?
    private var heldKeys = Set<UInt16>()
    private var lastMove: TimeInterval = 0
    private var wheelX: Double = 0, wheelY: Double = 0

    private var commandIsControl: Bool {
        UserDefaults.standard.object(forKey: "pcCommandIsControl") as? Bool ?? true
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
        layer?.magnificationFilter = .linear
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ image: CGImage) {
        self.image = image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = image
        CATransaction.commit()
    }

    // MARK: Mouse

    private var screenRect: CGRect {
        guard let size = session?.screenSize, size.width > 0, size.height > 0 else { return bounds }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    private func position(_ event: NSEvent) -> (Double, Double) {
        let p = convert(event.locationInWindow, from: nil)
        let r = screenRect
        let x = (p.x - r.minX) / max(r.width, 1)
        let y = 1 - (p.y - r.minY) / max(r.height, 1)
        return (min(max(x, 0), 1), min(max(y, 0), 1))
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func move(_ event: NSEvent, force: Bool = false) {
        // ~120 moves a second is plenty and keeps the VPN link light.
        guard force || event.timestamp - lastMove > 0.008 else { return }
        lastMove = event.timestamp
        let (x, y) = position(event)
        session?.sendMouseMove(x: x, y: y)
    }

    private func button(_ b: UInt8, _ event: NSEvent, down: Bool) {
        window?.makeFirstResponder(self)
        let (x, y) = position(event)
        session?.sendMouseButton(b, down: down, x: x, y: y)
    }

    override func mouseMoved(with event: NSEvent) { move(event) }
    override func mouseDragged(with event: NSEvent) { move(event) }
    override func rightMouseDragged(with event: NSEvent) { move(event) }
    override func otherMouseDragged(with event: NSEvent) { move(event) }
    override func mouseDown(with event: NSEvent) { button(0, event, down: true) }
    override func mouseUp(with event: NSEvent) { button(0, event, down: false) }
    override func rightMouseDown(with event: NSEvent) { button(1, event, down: true) }
    override func rightMouseUp(with event: NSEvent) { button(1, event, down: false) }
    override func otherMouseDown(with event: NSEvent) { button(2, event, down: true) }
    override func otherMouseUp(with event: NSEvent) { button(2, event, down: false) }

    override func scrollWheel(with event: NSEvent) {
        // Windows counts 120 units per wheel notch. Trackpads give pixels; ~40 px ≈ one notch.
        let factor = event.hasPreciseScrollingDeltas ? 3.0 : 120.0
        wheelY += event.scrollingDeltaY * factor
        wheelX -= event.scrollingDeltaX * factor
        let dy = Int(wheelY), dx = Int(wheelX)
        guard dx != 0 || dy != 0 else { return }
        wheelY -= Double(dy)
        wheelX -= Double(dx)
        session?.sendWheel(dx: dx, dy: dy)
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) { key(event, up: false) }
    override func keyUp(with event: NSEvent) { key(event, up: true) }

    /// ⌘-shortcuts go to the PC too (⌘C becomes Ctrl+C), not to MyrMyr's menus.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        key(event, up: false)
        return true
    }

    private func key(_ event: NSEvent, up: Bool) {
        if let scan = PCKeyMap.scanCodes[event.keyCode] {
            sendKey(scan, up: up)
        } else if !up, let text = event.characters, !text.isEmpty {
            session?.sendText(text)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        if event.keyCode == 0x39 { // Caps Lock: Windows wants a press for each change
            sendKey(0x3A, up: false)
            sendKey(0x3A, up: true)
            return
        }
        guard let m = PCKeyMap.modifiers.first(where: { $0.keyCode == event.keyCode }) else { return }
        let down = event.modifierFlags.rawValue & m.flag != 0
        sendKey(commandIsControl ? m.macStyle : m.pcStyle, up: !down)
    }

    private func sendKey(_ scan: UInt16, up: Bool) {
        if up { heldKeys.remove(scan) } else { heldKeys.insert(scan) }
        session?.sendKey(scanCode: scan, up: up)
    }

    /// Don't leave keys stuck down on the PC when the window loses focus.
    override func resignFirstResponder() -> Bool {
        heldKeys.forEach { session?.sendKey(scanCode: $0, up: true) }
        heldKeys.removeAll()
        return super.resignFirstResponder()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        if let window {
            NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.heldKeys.forEach { self.session?.sendKey(scanCode: $0, up: true) }
                self.heldKeys.removeAll()
            }
            window.makeFirstResponder(self)
        }
    }
}

// MARK: - Windows PCs list (sheet from the main window)

struct PCListView: View {
    @EnvironmentObject var store: PCStore
    @EnvironmentObject var manager: DesktopManager
    @EnvironmentObject var monitor: PCStatusMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var found: [DiscoveredPC] = []
    @State private var scanning = false
    @State private var editing: SavedPC?
    @State private var wakeNote: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Windows PCs").font(.title2.weight(.semibold))
                Spacer()
                Button { dismiss(); manager.showOverview() } label: { Label("All PCs", systemImage: "square.grid.2x2") }
                    .help("See all your PCs at once (⇧⌘A)")
                Button { editing = SavedPC(name: "", address: "") } label: { Label("Add PC", systemImage: "plus") }
            }
            Text("Control a Windows PC running MyrMyr Host. On your home network PCs show up below; over your VPN, add one by its address.")
                .font(.callout).foregroundStyle(.secondary)

            if store.pcs.isEmpty {
                Text("No PCs yet.").foregroundStyle(.secondary).padding(.vertical, 6)
            } else {
                ForEach(store.pcs) { pc in savedRow(pc) }
            }

            Divider()
            HStack {
                Text("On this network").font(.headline)
                if scanning { ProgressView().controlSize(.small) }
                Spacer()
                Button("Search again") { scan() }.disabled(scanning)
            }
            let newOnes = found.filter { f in !store.pcs.contains { saved in saved.macs.contains { f.macs.contains($0) } || saved.address == f.ip } }
            if newOnes.isEmpty {
                Text(scanning ? "Searching…" : "No other PCs with MyrMyr Host found.").foregroundStyle(.secondary).font(.callout)
            }
            ForEach(newOnes) { f in
                HStack {
                    Image(systemName: "desktopcomputer")
                    VStack(alignment: .leading) {
                        Text(f.name)
                        Text(f.ip ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Add…") {
                        editing = SavedPC(name: f.name, address: f.ip ?? "", port: f.port, macs: f.macs, broadcast: f.broadcast, lastIP: f.ip)
                    }
                }
            }
            if let wakeNote { Text(wakeNote).font(.callout).foregroundStyle(.secondary) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(22)
        .frame(width: 520)
        .onAppear { scan() }
        .sheet(item: $editing) { pc in
            PCEditView(pc: pc, isNew: store.pc(pc.id) == nil).environmentObject(store)
        }
    }

    private func savedRow(_ pc: SavedPC) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "desktopcomputer").font(.title2)
                .overlay(alignment: .bottomTrailing) {
                    Circle().fill(statusColor(pc)).frame(width: 9, height: 9)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                }
                .help(statusHelp(pc))
            VStack(alignment: .leading, spacing: 2) {
                Text(pc.name.isEmpty ? pc.address : pc.name).font(.body.weight(.medium))
                Text(pc.address + (pc.lastConnected.map { " · last connected \($0.formatted(.relative(presentation: .named)))" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Wake") {
                let ok = WakeOnLAN.wake(macs: pc.macs, broadcast: pc.broadcast, lastIP: pc.lastIP)
                wakeNote = ok ? "Sent a wake-up to \(pc.name). Allow 30–90 seconds for it to start." : "Couldn't send a wake-up."
            }
            .disabled(!pc.canWake)
            .help(pc.canWake ? "Send Wake-on-LAN" : "Connect once first so MyrMyr learns how to wake this PC")
            Button("Wake & Connect") { manager.open(pc, wakeFirst: true); dismiss() }
                .disabled(!pc.canWake)
            Button("Connect") { manager.open(pc); dismiss() }
                .keyboardShortcut(store.pcs.first?.id == pc.id ? .defaultAction : nil)
            Menu {
                Button("Edit…") { editing = pc }
                Button("Remove", role: .destructive) { store.remove(pc) }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .fixedSize()
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private func statusColor(_ pc: SavedPC) -> Color {
        if manager.session(for: pc.id)?.phase == .live { return .green }
        switch monitor.status(pc.id) { case .online: return .green; case .offline: return .gray; case .unknown: return .yellow }
    }

    private func statusHelp(_ pc: SavedPC) -> String {
        switch monitor.status(pc.id) { case .online: return "On"; case .offline: return "Off, asleep or not reachable"; case .unknown: return "Checking…" }
    }

    private func scan() {
        monitor.refresh()
        scanning = true
        DispatchQueue.global().async {
            let results = PCDiscovery.scan()
            DispatchQueue.main.async { found = results; scanning = false }
        }
    }
}

struct PCEditView: View {
    @EnvironmentObject var store: PCStore
    @Environment(\.dismiss) private var dismiss
    @State var pc: SavedPC
    let isNew: Bool
    @State private var password = ""
    @State private var portText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "Add Windows PC" : "Edit \(pc.name)").font(.title3.weight(.semibold))
            Form {
                TextField("Name", text: $pc.name, prompt: Text("Office PC"))
                TextField("Address", text: $pc.address, prompt: Text("192.168.1.20 or the PC's VPN address"))
                TextField("Port", text: $portText, prompt: Text("7381"))
                SecureField("Access password", text: $password,
                            prompt: Text(isNew ? "The password you set in MyrMyr Host" : "Leave empty to keep the saved one"))
            }
            Text("The password is kept in this Mac's Keychain. After the first connection MyrMyr also remembers how to wake the PC.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    pc.port = Int(portText) ?? Int(DesktopWire.port)
                    pc.address = pc.address.trimmingCharacters(in: .whitespaces)
                    if pc.name.trimmingCharacters(in: .whitespaces).isEmpty { pc.name = pc.address }
                    store.upsert(pc)
                    if !password.isEmpty { store.setPassword(password, for: pc.id) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(pc.address.trimmingCharacters(in: .whitespaces).isEmpty || (isNew && password.isEmpty))
            }
        }
        .padding(22)
        .frame(width: 440)
        .onAppear { portText = String(pc.port) }
    }
}
