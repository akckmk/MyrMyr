import AppKit
import Combine
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var server: ReceiverServer
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var windows: WindowManager
    @EnvironmentObject var desktops: DesktopManager
    @EnvironmentObject var pcStore: PCStore
    @State private var focused: UUID?

    var body: some View {
        ZStack {
            Backdrop(style: settings.background)
            if windows.phoneMode {
                // The phone is out in its floating window; this window is hidden meanwhile.
                // Not drawing its tiles here keeps the video in the floating phone.
                Button("Bring the phone back into this window") { windows.exitPhoneMode() }
            } else if server.sessions.isEmpty {
                WaitingView()
            } else {
                DeviceGrid(sessions: visibleSessions, focused: $focused)
                    .padding(28)
            }
        }
        .background(WindowAccessor { windows.attach($0) })
        .frame(minWidth: 560, minHeight: 520)
        .onChange(of: focused) { windows.preferredSessionID = $0 }
        .sheet(isPresented: $desktops.showingList) {
            PCListView().environmentObject(pcStore).environmentObject(desktops).environmentObject(desktops.monitor)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if settings.requirePin {
                    Label("PIN \(settings.pin)", systemImage: "lock")
                        .labelStyle(.titleAndIcon)
                        .font(.system(.body, design: .monospaced))
                        .help("Phones enter this PIN to connect")
                }
                Toggle(isOn: $settings.showFrames) {
                    Label("Device frames", systemImage: "iphone")
                }
                .help("Show a phone frame around each screen")
                Button { desktops.showingList = true } label: {
                    Label("Windows PCs", systemImage: "desktopcomputer")
                }
                .help("Control a Windows PC (⇧⌘K)")
                ConnectionInfoButton()
            }
        }
        .onChange(of: server.sessions.map(\.id)) { ids in
            if let f = focused, !ids.contains(f) { focused = nil }
            if windows.phoneMode && phoneSession == nil { windows.exitPhoneMode() }
        }
    }

    private var phoneSession: DeviceSession? {
        server.sessions.first { $0.id == windows.phoneSessionID }
    }

    // Floating phone: green button, ⌃⌘F, or View → Floating Phone.
    private var visibleSessions: [DeviceSession] {
        if let focused, let one = server.sessions.first(where: { $0.id == focused }) { return [one] }
        return server.sessions
    }
}

struct Backdrop: View {
    let style: AppSettings.BackdropStyle

    var body: some View {
        switch style {
        case .dark: Color(white: 0.08).ignoresSafeArea()
        case .light: Color(white: 0.94).ignoresSafeArea()
        case .green: Color(red: 0, green: 0.85, blue: 0.25).ignoresSafeArea()
        case .gradient:
            LinearGradient(
                colors: [Color(red: 0.07, green: 0.12, blue: 0.32), Color(red: 0.12, green: 0.36, blue: 0.95)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ).ignoresSafeArea()
        }
    }
}

// MARK: - Empty state

struct WaitingView: View {
    @EnvironmentObject var server: ReceiverServer
    @EnvironmentObject var settings: AppSettings
    @State private var addresses = NetworkInfo.addresses()
    private let refresh = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "rectangle.on.rectangle.angled")
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(.secondary)
            Text("Waiting for a phone")
                .font(.system(size: 26, weight: .semibold))
            Text("Open MyrMyr on your Android phone and tap Start mirroring.\nOn the same Wi-Fi this Mac shows up automatically. On a VPN, type one of these addresses into the phone.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(addresses, id: \.self) { addr in
                    HStack {
                        Text(addr.kind).foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
                        Text(addr.ip).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    }
                }
                HStack {
                    Text("Port").foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
                    Text(String(settings.port)).font(.system(.body, design: .monospaced))
                }
                if settings.requirePin {
                    HStack {
                        Text("PIN").foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
                        Text(settings.pin).font(.system(.title3, design: .monospaced).weight(.semibold))
                    }
                }
            }
            .padding(16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))

            if case let .failed(message) = server.status {
                Text(message).foregroundStyle(.red)
            }
            if let notice = server.lastNotice {
                Text(notice).foregroundStyle(.secondary).font(.callout)
            }
        }
        .padding(40)
        .onReceive(refresh) { _ in addresses = NetworkInfo.addresses() }
    }
}

// MARK: - Grid of phones

struct DeviceGrid: View {
    let sessions: [DeviceSession]
    @Binding var focused: UUID?

    var body: some View {
        GeometryReader { geo in
            let columns = Self.columnCount(sessions.count, in: geo.size)
            let rows = Int(ceil(Double(sessions.count) / Double(columns)))
            VStack(spacing: 24) {
                ForEach(0..<rows, id: \.self) { row in
                    HStack(spacing: 24) {
                        ForEach(sessions[(row * columns)..<min(sessions.count, (row + 1) * columns)]) { session in
                            DeviceTile(session: session, focused: $focused)
                        }
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    /// Phones are tall, so prefer side by side; wrap only when there are many.
    static func columnCount(_ count: Int, in size: CGSize) -> Int {
        guard count > 1 else { return 1 }
        let wide = size.width / max(size.height, 1) > 1.1
        if count <= 4 && wide { return count }
        return Int(ceil(sqrt(Double(count))))
    }
}

struct DeviceTile: View {
    @ObservedObject var session: DeviceSession
    @EnvironmentObject var settings: AppSettings
    @Binding var focused: UUID?
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 10) {
            if settings.showNames {
                Text(session.name)
                    .font(.headline)
                    .foregroundStyle(settings.background == .light ? Color.black : Color.white)
                    .lineLimit(1)
            }
            ZStack {
                DeviceFrame(session: session, showFrame: settings.showFrames, color: settings.frameColor.color)
                if session.phase != .live {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text(session.phase == .handshaking ? "Connecting…" : "Starting video…")
                            .font(.callout).foregroundStyle(Color.white.opacity(0.8))
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                if session.isRecording { RecordingBadge(started: session.recordingStarted).padding(14) }
            }
            // Double-click toggles focus, unless clicks are going to the phone.
            .gesture(
                TapGesture(count: 2).onEnded { focused = focused == session.id ? nil : session.id },
                including: session.controlAvailable ? .subviews : .all
            )

            TileControls(session: session, focused: $focused)
                .opacity(hovering || session.isRecording ? 1 : 0.35)
        }
        .onHover { hovering = $0 }
        .contextMenu {
            Button(session.isRecording ? "Stop recording" : "Start recording") { session.toggleRecording() }
            Button("Save screenshot") { session.saveScreenshot() }
            if session.hasAudio { Button(session.muted ? "Unmute" : "Mute") { session.muted.toggle() } }
            if session.controlAvailable {
                Divider()
                Button("Back") { session.sendKey(.back) }
                Button("Home") { session.sendKey(.home) }
                Button("Recent apps") { session.sendKey(.recents) }
                Button("Notifications") { session.sendKey(.notifications) }
                Button("Quick settings") { session.sendKey(.quickSettings) }
                Button("Lock phone") { session.sendKey(.lockScreen) }
                Button("Paste Mac clipboard") {
                    if let text = NSPasteboard.general.string(forType: .string) { session.sendText(text) }
                }
            }
            Divider()
            Button("Disconnect") { session.disconnect() }
        }
    }
}

struct DeviceFrame: View {
    @ObservedObject var session: DeviceSession
    let showFrame: Bool
    let color: Color

    var body: some View {
        let size = session.videoSize
        let aspect = size.width / max(size.height, 1)
        let screenRadius: CGFloat = showFrame ? 18 : 6
        VideoView(renderer: session.renderer, session: session)
            .aspectRatio(aspect, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: screenRadius, style: .continuous))
            .padding(showFrame ? 10 : 0)
            .background {
                if showFrame {
                    RoundedRectangle(cornerRadius: 30, style: .continuous)
                        .fill(color)
                        .overlay(
                            RoundedRectangle(cornerRadius: 30, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.45), radius: 24, y: 10)
                }
            }
    }
}

struct TileControls: View {
    @ObservedObject var session: DeviceSession
    @Binding var focused: UUID?

    var body: some View {
        HStack(spacing: 14) {
            if session.controlAvailable {
                Button { session.sendKey(.back) } label: { Image(systemName: "chevron.backward") }
                    .help("Back (Esc)")
                Button { session.sendKey(.home) } label: { Image(systemName: "circle") }
                    .help("Home (middle click)")
                Button { session.sendKey(.recents) } label: { Image(systemName: "square.on.square") }
                    .help("Recent apps")
                Divider().frame(height: 18)
            } else if session.phase == .live {
                Image(systemName: "hand.tap")
                    .foregroundStyle(.secondary)
                    .opacity(0.5)
                    .help("To click and type on this phone, open MyrMyr on the phone, tap Turn on remote control, and switch on MyrMyr in Accessibility settings.")
            }
            Button { session.toggleRecording() } label: {
                Image(systemName: session.isRecording ? "stop.circle.fill" : "record.circle")
                    .foregroundStyle(session.isRecording ? Color.red : Color.primary)
            }
            .help(session.isRecording ? "Stop recording" : "Record to Movies/MyrMyr")
            .disabled(session.phase != .live)

            Button { session.saveScreenshot() } label: { Image(systemName: "camera") }
                .help("Save a screenshot to Pictures/MyrMyr")
                .disabled(session.phase != .live)

            if session.hasAudio {
                Button { session.muted.toggle() } label: {
                    Image(systemName: session.muted ? "speaker.slash" : "speaker.wave.2")
                }
                .help(session.muted ? "Unmute" : "Mute")
            }

            Button { focused = focused == session.id ? nil : session.id } label: {
                Image(systemName: focused == session.id ? "rectangle.grid.2x2" : "arrow.up.left.and.arrow.down.right")
            }
            .help(focused == session.id ? "Show all phones" : "Show only this phone")

            Button { session.disconnect() } label: { Image(systemName: "xmark.circle") }
                .help("Disconnect")
        }
        .buttonStyle(.borderless)
        .font(.system(size: 17))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
    }
}

struct RecordingBadge: View {
    let started: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 6) {
                Circle().fill(Color.red).frame(width: 8, height: 8)
                Text(elapsed(at: context.date)).font(.system(.caption, design: .monospaced).weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.6), in: Capsule())
            .foregroundStyle(Color.white)
        }
    }

    private func elapsed(at now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(started ?? now))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

// MARK: - Toolbar popover

struct ConnectionInfoButton: View {
    @EnvironmentObject var settings: AppSettings
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: { Label("Connect a phone", systemImage: "antenna.radiowaves.left.and.right") }
            .help("How to connect a phone")
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Connect a phone").font(.headline)
                    Text("Same Wi-Fi: open MyrMyr on the phone and pick this Mac.")
                    Text("VPN: type one of these into the phone:")
                    ForEach(NetworkInfo.addresses(), id: \.self) { addr in
                        Text("\(addr.ip):\(String(settings.port))  ·  \(addr.kind)")
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    if settings.requirePin {
                        Text("PIN: \(settings.pin)").font(.system(.title3, design: .monospaced).weight(.semibold))
                    }
                }
                .padding(18)
                .frame(width: 340, alignment: .leading)
            }
    }
}

// MARK: - Settings window

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var host: MacHost
    @State private var newPassword = ""

    var body: some View {
        Form {
            Section("Control this Mac from your phone") {
                Toggle("Let my phone control this Mac", isOn: $host.enabled)
                    .disabled(!host.hasPassword)
                LabeledContent("Status", value: host.status)
                HStack {
                    SecureField(host.hasPassword ? "New password" : "Choose a password (8+ characters)", text: $newPassword)
                    Button(host.hasPassword ? "Change" : "Set password") {
                        host.setPassword(newPassword)
                        newPassword = ""
                        if !host.enabled { host.enabled = true }
                        host.requestPermissions()
                    }
                    .disabled(newPassword.count < 8)
                }
                if host.enabled {
                    permissionRow("See the screen", ok: host.screenAllowed, pane: "Privacy_ScreenCapture")
                    permissionRow("Click and type", ok: host.inputAllowed, pane: "Privacy_Accessibility")
                    LabeledContent("Address for the phone",
                                   value: NetworkInfo.addresses().map { "\($0.ip) (\($0.kind))" }.joined(separator: "\n"))
                }
                Text("In MyrMyr on the phone, tap Control a computer. MyrMyr must be open on this Mac, and the Mac awake and unlocked.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .onAppear { host.refreshPermissions() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in host.refreshPermissions() }
            Section("Security") {
                Toggle("Require a PIN to connect", isOn: $settings.requirePin)
                HStack {
                    Text("PIN")
                    Spacer()
                    Text(settings.pin).font(.system(.body, design: .monospaced))
                    Button("New PIN") { settings.newPin() }
                }
            }
            Section("Look") {
                Toggle("Show device frames", isOn: $settings.showFrames)
                Picker("Frame color", selection: $settings.frameColor) {
                    ForEach(AppSettings.FrameColor.allCases) { Text($0.rawValue.capitalized).tag($0) }
                }
                Picker("Background", selection: $settings.background) {
                    ForEach(AppSettings.BackdropStyle.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Show phone names", isOn: $settings.showNames)
            }
            Section("About") {
                LabeledContent("Version", value: AppInfo.version)
            }
            Section("Files") {
                LabeledContent("Recordings", value: "Movies/MyrMyr")
                LabeledContent("Screenshots", value: "Pictures/MyrMyr")
                Button("Open recordings folder") {
                    try? FileManager.default.createDirectory(at: settings.recordingsFolder, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(settings.recordingsFolder)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .padding(.vertical, 8)
    }

    /// One macOS permission: a tick, or a button that opens the right page of System Settings.
    private func permissionRow(_ title: String, ok: Bool, pane: String) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? Color.green : Color.orange)
            Text(ok ? "\(title): allowed" : "\(title): not allowed yet")
            Spacer()
            if !ok {
                Button("Allow…") {
                    host.requestPermissions()
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
                }
            }
        }
    }
}
