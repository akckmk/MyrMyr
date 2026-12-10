import Foundation
import SwiftUI

/// User preferences, stored in UserDefaults.
final class AppSettings: ObservableObject {
    private let defaults = UserDefaults.standard

    @Published var requirePin: Bool { didSet { defaults.set(requirePin, forKey: "requirePin") } }
    @Published var pin: String { didSet { defaults.set(pin, forKey: "pin") } }
    @Published var showFrames: Bool { didSet { defaults.set(showFrames, forKey: "showFrames") } }
    @Published var frameColor: FrameColor { didSet { defaults.set(frameColor.rawValue, forKey: "frameColor") } }
    @Published var background: BackdropStyle { didSet { defaults.set(background.rawValue, forKey: "background") } }
    @Published var showNames: Bool { didSet { defaults.set(showNames, forKey: "showNames") } }

    let port: UInt16
    let receiverName: String

    enum FrameColor: String, CaseIterable, Identifiable {
        case graphite, silver, midnight, coral
        var id: String { rawValue }
        var color: Color {
            switch self {
            case .graphite: return Color(white: 0.12)
            case .silver: return Color(white: 0.82)
            case .midnight: return Color(red: 0.10, green: 0.14, blue: 0.28)
            case .coral: return Color(red: 0.95, green: 0.45, blue: 0.40)
            }
        }
    }

    enum BackdropStyle: String, CaseIterable, Identifiable {
        case dark, light, gradient, green
        var id: String { rawValue }
        var label: String {
            switch self {
            case .dark: return "Dark"
            case .light: return "Light"
            case .gradient: return "Blue gradient"
            case .green: return "Green screen"
            }
        }
    }

    init() {
        // A local copy: Swift doesn't allow reading self.defaults until every property is set.
        let defaults = UserDefaults.standard
        defaults.register(defaults: [
            "requirePin": true,
            "showFrames": true,
            "showNames": true,
            "frameColor": FrameColor.graphite.rawValue,
            "background": BackdropStyle.dark.rawValue,
            "port": Int(Wire.defaultPort),
        ])
        requirePin = defaults.bool(forKey: "requirePin")
        if let saved = defaults.string(forKey: "pin"), saved.count == 4 {
            pin = saved
        } else {
            pin = String(format: "%04d", Int.random(in: 0...9999))
        }
        showFrames = defaults.bool(forKey: "showFrames")
        showNames = defaults.bool(forKey: "showNames")
        frameColor = FrameColor(rawValue: defaults.string(forKey: "frameColor") ?? "") ?? .graphite
        background = BackdropStyle(rawValue: defaults.string(forKey: "background") ?? "") ?? .dark
        port = UInt16(clamping: defaults.integer(forKey: "port"))
        receiverName = Host.current().localizedName ?? "MyrMyr"
        defaults.set(pin, forKey: "pin")
    }

    func newPin() {
        pin = String(format: "%04d", Int.random(in: 0...9999))
    }

    // Safe to read from any thread.
    var recordingsFolder: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("MyrMyr", isDirectory: true)
    }

    var screenshotsFolder: URL {
        FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("MyrMyr", isDirectory: true)
    }
}
