import Foundation
import Security

/// A Windows PC the Mac knows. Saved in Application Support; the password lives in the Keychain.
struct SavedPC: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var address: String
    var port: Int = Int(DesktopWire.port)
    /// Learned from the PC after a successful connection; needed to wake it.
    var macs: [String] = []
    var broadcast: String?
    var lastIP: String?
    /// SHA-256 of the PC's certificate (hex), remembered on first connection.
    var fingerprint: String?
    var lastConnected: Date?

    var canWake: Bool { !macs.isEmpty }
}

final class PCStore: ObservableObject {
    @Published private(set) var pcs: [SavedPC] = []

    private let file: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MyrMyr", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("windows-pcs.json")
    }()

    init() {
        if let data = try? Data(contentsOf: file), let list = try? JSONDecoder().decode([SavedPC].self, from: data) {
            pcs = list
        }
    }

    func pc(_ id: UUID) -> SavedPC? { pcs.first { $0.id == id } }

    func upsert(_ pc: SavedPC) {
        if let i = pcs.firstIndex(where: { $0.id == pc.id }) { pcs[i] = pc } else { pcs.append(pc) }
        save()
    }

    func remove(_ pc: SavedPC) {
        pcs.removeAll { $0.id == pc.id }
        Keychain.delete(account: pc.id.uuidString)
        save()
    }

    func password(for id: UUID) -> String? { Keychain.read(account: id.uuidString) }
    func setPassword(_ password: String, for id: UUID) { Keychain.write(password, account: id.uuidString) }

    private func save() {
        if let data = try? JSONEncoder().encode(pcs) { try? data.write(to: file, options: .atomic) }
    }
}

/// Minimal generic-password Keychain wrapper.
enum Keychain {
    private static let service = "app.myrmyr.windows-pc"

    static func write(_ value: String, account: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: account]
        let attrs: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        if SecItemUpdate(query as CFDictionary, attrs as CFDictionary) == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = Data(value.utf8)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func read(account: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
    }
}
