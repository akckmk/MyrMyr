import Foundation

/// Wire format shared with the Android sender. See docs/PROTOCOL.md.
enum Wire {
    static let defaultPort: UInt16 = 7380
    static let serviceType = "_myrmyr._tcp"
    static let magic: [UInt8] = Array("MYRM".utf8)
    static let version: UInt8 = 1
    static let headerSize = 14
    static let maxPayload = 16 * 1024 * 1024

    // Phone -> Mac
    static let hello: UInt8 = 0x01
    static let videoConfig: UInt8 = 0x02
    static let videoFrame: UInt8 = 0x03
    static let audioConfig: UInt8 = 0x04
    static let audioData: UInt8 = 0x05
    static let controlStatus: UInt8 = 0x06
    static let bye: UInt8 = 0x07

    // Mac -> phone
    static let helloAck: UInt8 = 0x10
    static let requestKeyframe: UInt8 = 0x11
    static let inputPointer: UInt8 = 0x12
    static let inputScroll: UInt8 = 0x13
    static let inputKey: UInt8 = 0x14
    static let inputText: UInt8 = 0x15

    static let flagKeyframe: UInt8 = 0x01

    static func encode(type: UInt8, flags: UInt8 = 0, pts: Int64 = 0, payload: Data = Data()) -> Data {
        var out = Data(capacity: headerSize + payload.count)
        out.append(type)
        out.append(flags)
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
        var time = pts.bigEndian
        withUnsafeBytes(of: &time) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }
}

/// Keys the phone understands in INPUT_KEY.
enum PhoneKey: UInt8 {
    case back = 1, home = 2, recents = 3, notifications = 4, quickSettings = 5, powerMenu = 6, lockScreen = 7
    case volumeUp = 8, volumeDown = 9
    case backspace = 16, enter = 17
}

enum PointerAction: UInt8 { case down = 0, move = 1, up = 2 }

extension Data {
    mutating func appendBigEndian(_ value: Float) {
        var bits = value.bitPattern.bigEndian
        Swift.withUnsafeBytes(of: &bits) { append(contentsOf: $0) }
    }

    mutating func appendBigEndian(_ value: UInt16) {
        var v = value.bigEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}

struct Packet {
    let type: UInt8
    let flags: UInt8
    let pts: Int64
    let payload: [UInt8]
    var isKeyframe: Bool { flags & Wire.flagKeyframe != 0 }
}

enum WireError: Error, LocalizedError {
    case badMagic, unsupportedVersion(UInt8), tooLarge(Int)
    var errorDescription: String? {
        switch self {
        case .badMagic: return "Not a MyrMyr device"
        case .unsupportedVersion(let v): return "Phone app uses protocol \(v); update both apps"
        case .tooLarge(let n): return "Packet too large (\(n) bytes)"
        }
    }
}

/// Turns the TCP byte stream into packets.
final class PacketParser {
    private var buffer: [UInt8] = []
    private var start = 0
    private var sawMagic = false
    private let magic: [UInt8]
    private let version: UInt8

    /// Phone connections open with "MYRM"; Windows PC connections with "MYRD".
    init(magic: [UInt8] = Wire.magic, version: UInt8 = Wire.version) {
        self.magic = magic
        self.version = version
    }

    func append(_ data: Data) { buffer.append(contentsOf: data) }

    /// Returns every complete packet currently buffered.
    func next() throws -> [Packet] {
        var packets: [Packet] = []
        if !sawMagic {
            guard available >= 5 else { return [] }
            if Array(buffer[start..<start + 4]) != magic { throw WireError.badMagic }
            let v = buffer[start + 4]
            if v != version { throw WireError.unsupportedVersion(v) }
            start += 5
            sawMagic = true
        }
        while available >= Wire.headerSize {
            let h = start
            let type = buffer[h]
            let flags = buffer[h + 1]
            let length = Int(readU32(h + 2))
            if length > Wire.maxPayload { throw WireError.tooLarge(length) }
            guard available >= Wire.headerSize + length else { break }
            let pts = Int64(bitPattern: readU64(h + 6))
            let bodyStart = h + Wire.headerSize
            let payload = Array(buffer[bodyStart..<bodyStart + length])
            start = bodyStart + length
            packets.append(Packet(type: type, flags: flags, pts: pts, payload: payload))
        }
        compact()
        return packets
    }

    private var available: Int { buffer.count - start }

    private func readU32(_ i: Int) -> UInt32 {
        (UInt32(buffer[i]) << 24) | (UInt32(buffer[i + 1]) << 16) | (UInt32(buffer[i + 2]) << 8) | UInt32(buffer[i + 3])
    }

    private func readU64(_ i: Int) -> UInt64 {
        var v: UInt64 = 0
        for k in 0..<8 { v = (v << 8) | UInt64(buffer[i + k]) }
        return v
    }

    private func compact() {
        if start == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            start = 0
        } else if start > 1 << 20 {
            buffer.removeFirst(start)
            start = 0
        }
    }
}
