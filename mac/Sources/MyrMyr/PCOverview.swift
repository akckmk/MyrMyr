import AppKit
import Combine
import SwiftUI

/// "All PCs": a tile per saved PC. Connected PCs show their live screen (click to take
/// control in that PC's own window); the others show whether they're on, with Connect / Wake.
struct PCOverviewView: View {
    @EnvironmentObject var manager: DesktopManager
    @EnvironmentObject var store: PCStore
    @EnvironmentObject var monitor: PCStatusMonitor

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("All PCs").font(.title2.weight(.semibold))
                Text("\(onlineCount) of \(store.pcs.count) on").foregroundStyle(.secondary)
                Spacer()
                Button { monitor.refresh() } label: { Label("Check now", systemImage: "arrow.clockwise") }
                Button { manager.showingList = true; NSApp.windows.first { $0.title.hasPrefix("MyrMyr") }?.makeKeyAndOrderFront(nil) } label: {
                    Label("Add or edit PCs…", systemImage: "list.bullet")
                }
                Button { manager.connectAll() } label: { Label("Connect all", systemImage: "bolt.horizontal.circle") }
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.pcs.isEmpty)
            }
            .padding(16)
            Divider()
            if store.pcs.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "desktopcomputer").font(.system(size: 44, weight: .light)).foregroundStyle(.secondary)
                    Text("No PCs yet. Add them in Windows PCs (⇧⌘K).").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 16)], spacing: 16) {
                        ForEach(store.pcs) { pc in PCTile(pc: pc) }
                    }
                    .padding(16)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 320)
    }

    private var onlineCount: Int {
        store.pcs.filter { pc in
            if let s = manager.session(for: pc.id), s.phase == .live { return true }
            return monitor.status(pc.id) == .online
        }.count
    }
}

private struct PCTile: View {
    let pc: SavedPC
    @EnvironmentObject var manager: DesktopManager
    @EnvironmentObject var monitor: PCStatusMonitor
    @State private var refresh = 0

    var body: some View {
        tile
            // Redraw when this PC's connection changes (connecting → connected, failed…).
            .onReceive(manager.session(for: pc.id)?.objectWillChange.eraseToAnyPublisher()
                       ?? Empty<Void, Never>().eraseToAnyPublisher()) { _ in
                DispatchQueue.main.async { refresh += 1 }
            }
            .id(refresh)
    }

    @ViewBuilder private var tile: some View {
        // Re-read the session each time: it appears when connecting.
        let session = manager.session(for: pc.id)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(dotColor(session)).frame(width: 9, height: 9)
                Text(pc.name).font(.headline).lineLimit(1)
                Spacer()
                Text(statusText(session)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.black)
                if let session, session.phase == .live {
                    LiveThumbnail(session: session)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                        .onTapGesture { manager.focus(pc.id) }
                        .help("Click to control \(pc.name)")
                } else {
                    VStack(spacing: 10) {
                        if let session, isBusy(session) { ProgressView().controlSize(.small) }
                        Image(systemName: "desktopcomputer").font(.system(size: 30, weight: .light)).foregroundStyle(.white.opacity(0.5))
                        if case .failed(let msg) = session?.phase {
                            Text(msg).font(.caption).foregroundStyle(.white.opacity(0.8)).multilineTextAlignment(.center).lineLimit(3).padding(.horizontal, 12)
                        }
                    }
                }
            }
            .aspectRatio(16 / 10, contentMode: .fit)
            HStack {
                if let session, session.phase == .live {
                    Button("Open") { manager.focus(pc.id) }
                    Button("Disconnect") { manager.close(pc.id) }
                } else if let session, isBusy(session) {
                    Button("Cancel") { manager.close(pc.id) }
                } else {
                    Button("Connect") { manager.open(pc, bringToFront: false) }
                        .disabled(monitor.status(pc.id) == .offline && pc.canWake)
                    Button("Wake & Connect") { manager.open(pc, wakeFirst: true, bringToFront: false) }
                        .disabled(!pc.canWake)
                        .help(pc.canWake ? "Send Wake-on-LAN, then connect when it's up" : "Connect once first so MyrMyr learns how to wake this PC")
                }
                Spacer()
                Text(pc.address).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }

    private func isBusy(_ s: DesktopSession) -> Bool {
        switch s.phase {
        case .connecting, .waking, .reconnecting: return true
        default: return false
        }
    }

    private func dotColor(_ s: DesktopSession?) -> Color {
        if let s, s.phase == .live { return .green }
        switch monitor.status(pc.id) {
        case .online: return .green
        case .offline: return .gray
        case .unknown: return .yellow
        }
    }

    private func statusText(_ s: DesktopSession?) -> String {
        if let s {
            switch s.phase {
            case .live: return s.desktopName.caseInsensitiveCompare("Winlogon") == .orderedSame ? "Connected · login screen" : "Connected"
            case .connecting: return "Connecting…"
            case .waking: return "Waking…"
            case .reconnecting: return "Reconnecting…"
            case .failed: return "Couldn't connect"
            case .ended: break
            }
        }
        switch monitor.status(pc.id) {
        case .online: return "On"
        case .offline: return pc.canWake ? "Off or asleep" : "Not reachable"
        case .unknown: return "Checking…"
        }
    }
}

/// A view-only copy of a PC's live screen.
private struct LiveThumbnail: NSViewRepresentable {
    @ObservedObject var session: DesktopSession

    func makeNSView(context: Context) -> ThumbView {
        let view = ThumbView()
        view.session = session
        view.token = session.observeFrames { [weak view] image in
            CATransaction.begin(); CATransaction.setDisableActions(true)
            view?.layer?.contents = image
            CATransaction.commit()
        }
        return view
    }

    func updateNSView(_ view: ThumbView, context: Context) {}

    static func dismantleNSView(_ view: ThumbView, coordinator: ()) {
        if let token = view.token { view.session?.stopObservingFrames(token) }
    }

    final class ThumbView: NSView {
        weak var session: DesktopSession?
        var token: UUID?
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.contentsGravity = .resizeAspect
            layer?.minificationFilter = .trilinear
        }
        required init?(coder: NSCoder) { fatalError("not used") }
        // Clicks go to SwiftUI (to open the PC's window), not to the PC.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
