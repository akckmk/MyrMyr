import CommonCrypto
import CryptoKit
import Darwin
import Foundation

/// Wire constants for Windows PCs running MyrMyr Host. See docs/DESKTOP-PROTOCOL.md.
enum DesktopWire {
    static let port: UInt16 = 7381
    static let discoveryPort: UInt16 = 7382
    static let magic: [UInt8] = Array("MYRD".utf8)
    static let version: UInt8 = 1

    // Host -> Mac
    static let screenInfo: UInt8 = 0x20
    static let tile: UInt8 = 0x21
    static let frameEnd: UInt8 = 0x22
    static let status: UInt8 = 0x23
    static let authChallenge: UInt8 = 0x40
    static let authResult: UInt8 = 0x42
    // Mac -> Host
    static let mouseMove: UInt8 = 0x30
    static let mouseButton: UInt8 = 0x31
    static let mouseWheel: UInt8 = 0x32
    static let key: UInt8 = 0x33
    static let text: UInt8 = 0x34
    static let secureAttention: UInt8 = 0x35
    static let frameAck: UInt8 = 0x36
    static let bye: UInt8 = 0x37
    static let authResponse: UInt8 = 0x41
}

// MARK: - Password proof

enum DesktopAuth {
    /// PBKDF2-HMAC-SHA256, the same derivation the host stored as its verifier.
    static func deriveKey(password: String, salt: Data, iterations: Int) -> Data {
        var key = Data(count: 32)
        let pw = Array(password.utf8)
        _ = key.withUnsafeMutableBytes { keyPtr in
            salt.withUnsafeBytes { saltPtr in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                     pw.map { Int8(bitPattern: $0) }, pw.count,
                                     saltPtr.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations),
                                     keyPtr.bindMemory(to: UInt8.self).baseAddress, 32)
            }
        }
        return key
    }

    /// HMAC(key, nonce || certificate hash): proves the password without sending it, and only
    /// for the certificate this Mac actually connected to.
    static func proof(key: Data, nonce: Data, certificateHash: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: nonce + certificateHash, using: SymmetricKey(data: key)))
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
}

// MARK: - Wake-on-LAN and discovery (plain UDP sockets: broadcasts are simplest here)

enum WakeOnLAN {
    /// Sends the magic packet to every useful address: the PC's own network broadcast, the
    /// all-ones broadcast, and its last known address, on the usual ports 9 and 7.
    static func wake(macs: [String], broadcast: String?, lastIP: String?) -> Bool {
        var sent = false
        let targets = Set([broadcast, "255.255.255.255", lastIP].compactMap { $0 }.filter { !$0.isEmpty })
        for mac in macs {
            guard let packet = magicPacket(mac) else { continue }
            for host in targets {
                for port: UInt16 in [9, 7] where send(packet, to: host, port: port) { sent = true }
            }
        }
        return sent
    }

    static func magicPacket(_ mac: String) -> Data? {
        let bytes = mac.split(whereSeparator: { $0 == ":" || $0 == "-" }).compactMap { UInt8($0, radix: 16) }
        guard bytes.count == 6 else { return nil }
        var packet = Data(repeating: 0xFF, count: 6)
        for _ in 0..<16 { packet.append(contentsOf: bytes) }
        return packet
    }

    @discardableResult
    static func send(_ data: Data, to host: String, port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return false }
        let n = data.withUnsafeBytes { buf in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return n == data.count
    }
}

/// A PC that answered the discovery broadcast.
struct DiscoveredPC: Identifiable, Hashable, Decodable {
    var id: String { macs.first ?? ip ?? name }
    let name: String
    let port: Int
    let macs: [String]
    let ip: String?
    let broadcast: String?
    /// "mac" when the answer came from a Mac that lets phones control it (not a PC).
    var os: String? = nil
}

enum PCDiscovery {
    /// Broadcasts "who's there?" and collects answers for `seconds`. Blocking: call off the main thread.
    static func scan(seconds: Double = 1.5) -> [DiscoveredPC] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = DesktopWire.discoveryPort.bigEndian
        addr.sin_addr.s_addr = INADDR_BROADCAST
        let probe = Array("MYRMYR-DISCOVER 1".utf8)
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, probe, probe.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        var found: [String: DiscoveredPC] = [:]
        let deadline = Date().addingTimeInterval(seconds)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &len) }
            }
            guard n > 0, let pc = try? JSONDecoder().decode(DiscoveredPC.self, from: Data(buffer[0..<n])) else { continue }
            if pc.os == "mac" { continue } // that's a Mac (maybe this one), not a Windows PC
            found[pc.id] = pc
        }
        return found.values.sorted { $0.name < $1.name }
    }

    /// Asks one PC directly "are you there?" (works over a VPN, unlike the broadcast).
    /// Returns its answer, or nil if it didn't reply within `timeout`. Blocking.
    static func probe(host: String, port: UInt16 = DesktopWire.discoveryPort, timeout: Double = 1.2) -> DiscoveredPC? {
        guard var addr = ipv4Address(host) else { return nil }
        addr.sin_port = port.bigEndian
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let probe = Array("MYRMYR-DISCOVER 1".utf8)
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 4096)
        var lastSend = Date.distantPast
        while Date() < deadline {
            if Date().timeIntervalSince(lastSend) > 0.4 { // resend in case a packet was lost
                _ = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, probe, probe.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                lastSend = Date()
            }
            let n = recv(fd, &buffer, buffer.count, 0)
            if n > 0, let pc = try? JSONDecoder().decode(DiscoveredPC.self, from: Data(buffer[0..<n])) { return pc }
        }
        return nil
    }

    /// IPv4 address for "192.168.1.20" or a name like "office-pc.local".
    private static func ipv4Address(_ host: String) -> sockaddr_in? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(result) }
        return first.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
    }
}

// MARK: - Mac key codes -> PC scan codes (set 1). Bit 0x100 marks an "extended" key (E0 prefix).

enum PCKeyMap {
    static let scanCodes: [UInt16: UInt16] = [
        0x00: 0x1E, 0x01: 0x1F, 0x02: 0x20, 0x03: 0x21, 0x04: 0x23, 0x05: 0x22, 0x06: 0x2C, 0x07: 0x2D,
        0x08: 0x2E, 0x09: 0x2F, 0x0A: 0x56, 0x0B: 0x30, 0x0C: 0x10, 0x0D: 0x11, 0x0E: 0x12, 0x0F: 0x13,
        0x10: 0x15, 0x11: 0x14, 0x12: 0x02, 0x13: 0x03, 0x14: 0x04, 0x15: 0x05, 0x16: 0x07, 0x17: 0x06,
        0x18: 0x0D, 0x19: 0x0A, 0x1A: 0x08, 0x1B: 0x0C, 0x1C: 0x09, 0x1D: 0x0B, 0x1E: 0x1B, 0x1F: 0x18,
        0x20: 0x16, 0x21: 0x1A, 0x22: 0x17, 0x23: 0x19, 0x24: 0x1C, 0x25: 0x26, 0x26: 0x24, 0x27: 0x28,
        0x28: 0x25, 0x29: 0x27, 0x2A: 0x2B, 0x2B: 0x33, 0x2C: 0x35, 0x2D: 0x31, 0x2E: 0x32, 0x2F: 0x34,
        0x30: 0x0F, 0x31: 0x39, 0x32: 0x29, 0x33: 0x0E, 0x35: 0x01,
        // keypad
        0x41: 0x53, 0x43: 0x37, 0x45: 0x4E, 0x47: 0x45, 0x4B: 0x135, 0x4C: 0x11C, 0x4E: 0x4A,
        0x52: 0x52, 0x53: 0x4F, 0x54: 0x50, 0x55: 0x51, 0x56: 0x4B, 0x57: 0x4C, 0x58: 0x4D,
        0x59: 0x47, 0x5B: 0x48, 0x5C: 0x49,
        // function keys
        0x7A: 0x3B, 0x78: 0x3C, 0x63: 0x3D, 0x76: 0x3E, 0x60: 0x3F, 0x61: 0x40, 0x62: 0x41, 0x64: 0x42,
        0x65: 0x43, 0x6D: 0x44, 0x67: 0x57, 0x6F: 0x58, 0x69: 0x64, 0x6B: 0x65, 0x71: 0x66,
        // navigation
        0x72: 0x152, 0x73: 0x147, 0x74: 0x149, 0x75: 0x153, 0x77: 0x14F, 0x79: 0x151,
        0x7B: 0x14B, 0x7C: 0x14D, 0x7D: 0x150, 0x7E: 0x148,
    ]

    /// Modifier keys: Mac key code, device-specific flag bit, PC scan code when ⌘ means Ctrl,
    /// and PC scan code when ⌘ means the Windows key.
    struct Modifier { let keyCode: UInt16; let flag: UInt; let macStyle: UInt16; let pcStyle: UInt16 }
    static let modifiers: [Modifier] = [
        Modifier(keyCode: 0x38, flag: 0x02, macStyle: 0x2A, pcStyle: 0x2A),     // left shift
        Modifier(keyCode: 0x3C, flag: 0x04, macStyle: 0x36, pcStyle: 0x36),     // right shift
        Modifier(keyCode: 0x3A, flag: 0x20, macStyle: 0x38, pcStyle: 0x38),     // left option -> Alt
        Modifier(keyCode: 0x3D, flag: 0x40, macStyle: 0x138, pcStyle: 0x138),   // right option -> AltGr
        Modifier(keyCode: 0x37, flag: 0x08, macStyle: 0x1D, pcStyle: 0x15B),    // left ⌘ -> Ctrl / Win
        Modifier(keyCode: 0x36, flag: 0x10, macStyle: 0x11D, pcStyle: 0x15C),   // right ⌘ -> Ctrl / Win
        Modifier(keyCode: 0x3B, flag: 0x01, macStyle: 0x15B, pcStyle: 0x1D),    // left control -> Win / Ctrl
        Modifier(keyCode: 0x3E, flag: 0x2000, macStyle: 0x15C, pcStyle: 0x11D), // right control -> Win / Ctrl
    ]
}
