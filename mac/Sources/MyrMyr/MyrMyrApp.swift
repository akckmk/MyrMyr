import AppKit
import SwiftUI

@main
struct MyrMyrApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var settings: AppSettings
    @StateObject private var server: ReceiverServer
    @StateObject private var windows: WindowManager
    @StateObject private var pcStore: PCStore
    @StateObject private var desktops: DesktopManager
    @StateObject private var macHost = MacHost()

    init() {
        let settings = AppSettings()
        let server = ReceiverServer(settings: settings)
        let windows = WindowManager()
        windows.server = server
        windows.settings = settings
        _settings = StateObject(wrappedValue: settings)
        _server = StateObject(wrappedValue: server)
        _windows = StateObject(wrappedValue: windows)
        let pcStore = PCStore()
        _pcStore = StateObject(wrappedValue: pcStore)
        _desktops = StateObject(wrappedValue: DesktopManager(store: pcStore))
    }

    var body: some Scene {
        WindowGroup("MyrMyr \(AppInfo.version)") {
            ContentView()
                .environmentObject(settings)
                .environmentObject(server)
                .environmentObject(windows)
                .environmentObject(pcStore)
                .environmentObject(desktops)
                .onAppear { server.start() }
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .toolbar) {
                Button(windows.phoneMode ? "Back to MyrMyr Window" : "Floating Phone") { windows.toggle() }
                    .keyboardShortcut("f", modifiers: [.command, .control])
                    .disabled(!windows.phoneMode && server.sessions.isEmpty)
            }
            CommandMenu("PCs") {
                Button("Windows PCs…") { desktops.showingList = true }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                Button("All PCs") { desktops.showOverview() }
                    .keyboardShortcut("a", modifiers: [.command, .shift])
                Button("Connect All PCs") { desktops.connectAll() }
                    .disabled(pcStore.pcs.isEmpty)
            }
            CommandMenu("Phones") {
                Button("Record All") {
                    server.sessions.filter { !$0.isRecording }.forEach { $0.toggleRecording() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(server.sessions.isEmpty)
                Button("Stop All Recordings") {
                    server.sessions.filter { $0.isRecording }.forEach { $0.toggleRecording() }
                }
                .keyboardShortcut(".", modifiers: [.command])
                Button("Screenshot All") {
                    server.sessions.forEach { $0.saveScreenshot() }
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(server.sessions.isEmpty)
                Divider()
                Button("Disconnect All") { server.sessions.forEach { $0.disconnect() } }
                    .disabled(server.sessions.isEmpty)
            }
        }

        Settings {
            SettingsView().environmentObject(settings).environmentObject(macHost)
        }
    }
}

/// The version from the app bundle's Info.plist ("dev" when run with `swift run`).
enum AppInfo {
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched from `swift run`, harmless inside the .app bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
