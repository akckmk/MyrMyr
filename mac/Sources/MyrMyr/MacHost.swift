import AppKit
import CoreGraphics
import CoreMedia
import Darwin
import Foundation
import ImageIO
import IOKit.pwr_mgt
import Network
@preconcurrency import ScreenCaptureKit
import Security
import UniformTypeIdentifiers

/// Lets a phone running MyrMyr see and control THIS Mac. The Mac plays the same role a
/// Windows PC does with MyrMyr Host, speaking the same protocol (docs/DESKTOP-PROTOCOL.md):
/// TLS on port 7381, a password proof, the screen as JPEG tiles, mouse and keys coming back.
/// Off until the user turns it on and sets a password in Settings.
final class MacHost: NSObject, ObservableObject {
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "hostEnabled")
            enabled ? start() : stop()
        }
    }
    @Published private(set) var hasPassword = false
    @Published private(set) var status = "Off"
    @Published private(set) var clientName: String?
    @Published private(set) var screenAllowed = CGPreflightScreenCaptureAccess()
    @Published private(set) var inputAllowed = CGPreflightPostEventAccess()

    private let queue = DispatchQueue(label: "myrmyr.machost")
    private var listener: NWListener?
    private var discoveryFD: Int32 = -1
    private var session: HostSession?
    private var connections: [ObjectIdentifier: HostSession] = [:] // keeps each one alive until it ends
    private var lockouts: [String: [Date]] = [:]

    private struct Config: Codable { var salt: String; var verifier: String; var iterations: Int }
    private var config: Config?
    static let iterations = 210_000

    private static var folder: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MyrMyr", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static var configURL: URL { folder.appendingPathComponent("mac-host.json") }
    private static var identityURL: URL { folder.appendingPathComponent("mac-host-identity.p12") }

    override init() {
        enabled = UserDefaults.standard.bool(forKey: "hostEnabled")
        super.init()
        if let data = try? Data(contentsOf: Self.configURL), let c = try? JSONDecoder().decode(Config.self, from: data) {
            config = c
            hasPassword = true
        }
        if enabled { start() }
    }

    // MARK: - Settings

    /// Stores only a salted, stretched form of the password (never the password itself).
    func setPassword(_ password: String) {
        var salt = Data(count: 16)
        _ = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        let key = DesktopAuth.deriveKey(password: password, salt: salt, iterations: Self.iterations)
        let c = Config(salt: salt.base64EncodedString(), verifier: key.base64EncodedString(), iterations: Self.iterations)
        if let data = try? JSONEncoder().encode(c) {
            try? data.write(to: Self.configURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.configURL.path)
        }
        queue.async { self.config = c }
        hasPassword = true
        if enabled { start() }
    }

    func refreshPermissions() {
        screenAllowed = CGPreflightScreenCaptureAccess()
        inputAllowed = CGPreflightPostEventAccess()
    }

    /// Asks macOS for the two permissions (it shows its own prompts / opens System Settings).
    func requestPermissions() {
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        if !CGPreflightPostEventAccess() { CGRequestPostEventAccess() }
        refreshPermissions()
    }

    private func setStatus(_ s: String, client: String?? = nil) {
        DispatchQueue.main.async {
            self.status = s
            if let client { self.clientName = client }
        }
    }

    // MARK: - Listening

    func start() {
        queue.async {
            guard self.listener == nil else { return }
            guard self.config != nil else { self.setStatus("Set a password to turn this on"); return }
            do {
                let (identity, fingerprint) = try HostIdentity.loadOrCreate(at: Self.identityURL)
                let tls = NWProtocolTLS.Options()
                sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
                sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
                let tcp = NWProtocolTCP.Options()
                tcp.noDelay = true
                let params = NWParameters(tls: tls, tcp: tcp)
                params.allowLocalEndpointReuse = true
                let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: DesktopWire.port)!)
                listener.newConnectionHandler = { [weak self] conn in self?.accept(conn, fingerprint: fingerprint) }
                listener.stateUpdateHandler = { [weak self] state in
                    if case .failed(let e) = state { self?.setStatus("Couldn't listen: \(e.localizedDescription)") }
                }
                listener.start(queue: self.queue)
                self.listener = listener
                self.startDiscovery()
                self.setStatus("Ready for your phone")
            } catch {
                self.setStatus("Couldn't start: \(error.localizedDescription)")
            }
        }
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            if self.discoveryFD >= 0 { close(self.discoveryFD); self.discoveryFD = -1 }
            for s in Array(self.connections.values) { s.stop("turned off") }
            self.connections.removeAll()
            self.session = nil
            self.setStatus("Off", client: .some(nil))
        }
    }

    private func accept(_ conn: NWConnection, fingerprint: Data) {
        guard let config else { conn.cancel(); return }
        var address = "unknown"
        if case .hostPort(let host, _) = conn.endpoint { address = "\(host)" }
        let now = Date()
        lockouts[address] = (lockouts[address] ?? []).filter { now.timeIntervalSince($0) < 600 }
        if (lockouts[address]?.count ?? 0) >= 5 { conn.cancel(); return } // too many wrong passwords

        guard let verifier = Data(base64Encoded: config.verifier) else { conn.cancel(); return }
        let s = HostSession(connection: conn, queue: queue, salt: config.salt, iterations: config.iterations,
                            verifier: verifier, fingerprint: fingerprint)
        s.onAuthFailed = { [weak self] in self?.lockouts[address, default: []].append(Date()) }
        s.onAuthenticated = { [weak self, weak s] name in
            guard let self, let s else { return }
            self.lockouts[address] = nil
            if self.session !== s { self.session?.stop("another phone connected") }
            self.session = s
            self.setStatus("\(name) is controlling this Mac", client: .some(name))
        }
        connections[ObjectIdentifier(s)] = s
        s.onEnded = { [weak self, weak s] in
            guard let self, let s else { return }
            self.connections[ObjectIdentifier(s)] = nil
            guard self.session === s else { return }
            self.session = nil
            self.setStatus(self.listener == nil ? "Off" : "Ready for your phone", client: .some(nil))
        }
        s.start()
    }

    // MARK: - Discovery (answers the phone's "who's there?" broadcast on UDP 7382)

    private func startDiscovery() {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = DesktopWire.discoveryPort.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { close(fd); return }
        discoveryFD = fd
        let name = Host.current().localizedName ?? "Mac"
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 512)
            while true {
                var from = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &len) }
                }
                if n <= 0 { break } // socket closed
                guard String(decoding: buffer[0..<n], as: UTF8.self).hasPrefix("MYRMYR-DISCOVER") else { continue }
                let reply: [String: Any] = ["myrmyr": "host", "version": 1, "name": name, "port": Int(DesktopWire.port),
                                            "macs": [String](), "ip": NetworkInfo.addresses().first?.ip ?? "", "os": "mac"]
                guard let data = try? JSONSerialization.data(withJSONObject: reply) else { continue }
                _ = data.withUnsafeBytes { buf in
                    withUnsafePointer(to: &from) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, buf.baseAddress, data.count, 0, $0, len) }
                    }
                }
            }
        }
    }
}

// MARK: - TLS identity

/// The Mac's self-signed certificate. The phone remembers its fingerprint the first time it
/// connects, and the password proof is tied to it, so nothing in between can impersonate the Mac.
enum HostIdentity {
    private static let passphrase = "myrmyr"

    static func loadOrCreate(at url: URL) throws -> (sec_identity_t, Data) {
        if !FileManager.default.fileExists(atPath: url.path) { try create(at: url) }
        let data = try Data(contentsOf: url)
        var options: [String: Any] = [kSecImportExportPassphrase as String: passphrase]
        if #available(macOS 15.0, *) { options[kSecImportToMemoryOnly as String] = true } // keep it out of the keychain
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first,
              let anyIdentity = first[kSecImportItemIdentity as String] else {
            throw NSError(domain: "MyrMyr", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Couldn't load this Mac's certificate (\(status))"])
        }
        let identity = anyIdentity as! SecIdentity
        var cert: SecCertificate?
        SecIdentityCopyCertificate(identity, &cert)
        guard let cert, let secIdentity = sec_identity_create(identity) else {
            throw NSError(domain: "MyrMyr", code: 1, userInfo: [NSLocalizedDescriptionKey: "Couldn't use this Mac's certificate"])
        }
        return (secIdentity, DesktopAuth.sha256(SecCertificateCopyData(cert) as Data))
    }

    /// Makes the certificate once, with the openssl that ships with macOS.
    private static func create(at url: URL) throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("myrmyr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tmp) }
        let key = tmp.appendingPathComponent("key.pem").path, cert = tmp.appendingPathComponent("cert.pem").path
        try run(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert, "-days", "3650", "-subj", "/CN=MyrMyr Mac"])
        try run(["pkcs12", "-export", "-out", url.path, "-inkey", key, "-in", cert, "-passout", "pass:\(passphrase)"])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func run(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            throw NSError(domain: "MyrMyr", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "Couldn't create this Mac's certificate"])
        }
    }
}

// MARK: - One connected phone

final class HostSession: NSObject, SCStreamOutput, SCStreamDelegate {
    var onAuthFailed: (() -> Void)?
    var onAuthenticated: ((String) -> Void)?
    var onEnded: (() -> Void)?

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let salt: String
    private let iterations: Int
    private let verifier: Data
    private let fingerprint: Data
    private var nonce = Data()
    private var buffer = [UInt8]()
    private var authenticated = false
    private var stopped = false

    private var stream: SCStream?
    private var pending: CVPixelBuffer?
    private var awaitingAck = false
    private var ackToken = 0
    private var previous: Data?
    private var size = (w: 0, h: 0)
    private let input = InputPoster()
    private var activity: NSObjectProtocol?

    init(connection: NWConnection, queue: DispatchQueue, salt: String, iterations: Int, verifier: Data, fingerprint: Data) {
        self.connection = connection
        self.queue = queue
        self.salt = salt
        self.iterations = iterations
        self.verifier = verifier
        self.fingerprint = fingerprint
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.greet()
            case .failed, .cancelled: self.stop("connection closed")
            default: break
            }
        }
        connection.start(queue: queue)
        // Someone who connects but never proves the password is dropped after 30 s.
        queue.asyncAfter(deadline: .now() + 30) { [weak self] in
            if let self, !self.authenticated { self.stop("no password given") }
        }
    }

    private func greet() {
        var n = Data(count: 32)
        _ = n.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        nonce = n
        connection.send(content: Data(DesktopWire.magic + [DesktopWire.version]), completion: .contentProcessed { _ in })
        send(DesktopWire.authChallenge, json: ["name": Host.current().localizedName ?? "Mac", "salt": salt,
                                               "iterations": iterations, "nonce": n.base64EncodedString()])
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, error in
            guard let self, !self.stopped else { return }
            if let data { self.buffer.append(contentsOf: data) }
            while self.buffer.count >= Wire.headerSize {
                let length = Int(self.buffer[2]) << 24 | Int(self.buffer[3]) << 16 | Int(self.buffer[4]) << 8 | Int(self.buffer[5])
                guard length <= 1 << 20 else { self.stop("bad packet"); return }
                guard self.buffer.count >= Wire.headerSize + length else { break }
                let type = self.buffer[0]
                let payload = Array(self.buffer[Wire.headerSize..<(Wire.headerSize + length)])
                self.buffer.removeFirst(Wire.headerSize + length)
                self.handle(type, payload)
                if self.stopped { return }
            }
            if done || error != nil { self.stop("the phone disconnected"); return }
            self.receive()
        }
    }

    private func handle(_ type: UInt8, _ payload: [UInt8]) {
        guard authenticated else {
            if type == DesktopWire.authResponse { checkProof(payload) }
            return // nothing else is listened to before the password proof
        }
        switch type {
        case DesktopWire.frameAck:
            awaitingAck = false
            sendPendingFrame()
        case DesktopWire.bye: stop("the phone disconnected")
        case DesktopWire.mouseMove, DesktopWire.mouseButton, DesktopWire.mouseWheel, DesktopWire.key, DesktopWire.text:
            input.apply(type, payload)
        default: break
        }
    }

    private func checkProof(_ payload: [UInt8]) {
        let info = (try? JSONSerialization.jsonObject(with: Data(payload))) as? [String: Any] ?? [:]
        let proof = (info["proof"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        let expected = DesktopAuth.proof(key: verifier, nonce: nonce, certificateHash: fingerprint)
        var diff = UInt8(proof.count == expected.count ? 0 : 1)
        for (a, b) in zip(proof, expected) { diff |= a ^ b } // same time whether or not it matches
        guard diff == 0 else {
            onAuthFailed?()
            send(DesktopWire.authResult, json: ["ok": false, "reason": "Wrong password"])
            queue.asyncAfter(deadline: .now() + 0.3) { self.stop("wrong password") }
            return
        }
        authenticated = true
        let client = String((info["client"] as? String ?? "A phone").prefix(60))
        send(DesktopWire.authResult, json: ["ok": true, "name": Host.current().localizedName ?? "Mac", "macs": [String](),
                                            "ip": NetworkInfo.addresses().first?.ip ?? "", "os": "mac"])
        onAuthenticated?(client)
        // Wake the display and keep it awake while the phone is in control.
        var id = IOPMAssertionID(0)
        IOPMAssertionDeclareUserActivity("MyrMyr phone control" as CFString, kIOPMUserActiveLocal, &id)
        activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "A phone is controlling this Mac")
        startCapture()
    }

    // MARK: Screen

    private func startCapture() {
        let allowedInput = CGPreflightPostEventAccess()
        guard CGPreflightScreenCaptureAccess() else {
            sendStatus(note: "On the Mac, allow MyrMyr under System Settings > Privacy & Security > Screen & System Audio Recording, then reopen MyrMyr.")
            return
        }
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                    throw NSError(domain: "MyrMyr", code: 2, userInfo: [NSLocalizedDescriptionKey: "No display found"])
                }
                // Up to Retina sharpness, but no wider than 2048 so it stays quick over a VPN.
                let scale = min(NSScreen.main?.backingScaleFactor ?? 2, 2)
                var w = CGFloat(display.width) * scale, h = CGFloat(display.height) * scale
                let shrink = min(1, 2048 / max(w, h))
                w = (w * shrink).rounded(); h = (h * shrink).rounded()
                let config = SCStreamConfiguration()
                config.width = Int(w) & ~1
                config.height = Int(h) & ~1
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.colorSpaceName = CGColorSpace.sRGB
                config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
                config.showsCursor = true
                config.queueDepth = 3
                let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: self)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
                try await stream.startCapture()
                self.queue.async {
                    if self.stopped { stream.stopCapture { _ in } } else { self.stream = stream }
                    self.sendStatus(note: allowedInput ? "" : "View only: on the Mac, allow MyrMyr under System Settings > Privacy & Security > Accessibility to click and type.")
                }
            } catch {
                self.queue.async { self.sendStatus(note: "The Mac couldn't share its screen: \(error.localizedDescription)") }
            }
        }
    }

    private func sendStatus(note: String) {
        send(DesktopWire.status, json: ["desktop": "Mac", "capture": "ScreenCaptureKit", "note": note,
                                        "adapter": "", "host": AppInfo.version, "os": "mac"])
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !stopped,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        pending = pixels // keep only the newest
        sendPendingFrame()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { self.stop("screen sharing stopped") }
    }

    /// At most one frame in flight: a slow link gets fewer, fresher frames, never a growing delay.
    private func sendPendingFrame() {
        guard !awaitingAck, !stopped, let pixels = pending else { return }
        pending = nil
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        guard let base = CVPixelBufferGetBaseAddress(pixels), w > 0, h > 0 else { return }

        let rowBytes = w * 4
        var current = Data(count: rowBytes * h)
        current.withUnsafeMutableBytes { dst in
            for y in 0..<h { memcpy(dst.baseAddress! + y * rowBytes, base + y * stride, rowBytes) }
        }
        if w != size.w || h != size.h {
            size = (w, h)
            previous = nil
            send(DesktopWire.screenInfo, json: ["width": w, "height": h])
        }

        // Find the 128-pixel squares that changed and join neighbours in a row into one piece.
        let tile = 128
        var rects: [CGRect] = []
        current.withUnsafeBytes { cur in
            let old = previous
            for ty in stride2(0, h, tile) {
                let th = min(tile, h - ty)
                var runStart = -1
                for tx in stride2(0, w + tile, tile) {
                    var changed = false
                    if tx < w {
                        let tw = min(tile, w - tx)
                        if let old {
                            old.withUnsafeBytes { prev in
                                for y in ty..<(ty + th) where memcmp(cur.baseAddress! + y * rowBytes + tx * 4, prev.baseAddress! + y * rowBytes + tx * 4, tw * 4) != 0 {
                                    changed = true
                                    break
                                }
                            }
                        } else { changed = true }
                    }
                    if changed, runStart < 0 { runStart = tx }
                    if !changed, runStart >= 0 {
                        rects.append(CGRect(x: runStart, y: ty, width: min(tx, w) - runStart, height: th))
                        runStart = -1
                    }
                }
            }
        }
        previous = current
        guard !rects.isEmpty else { return }

        guard let provider = CGDataProvider(data: current as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
        var sent = false
        for r in rects {
            guard let piece = image.cropping(to: r) else { continue }
            let jpeg = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, piece, [kCGImageDestinationLossyCompressionQuality: 0.65] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { continue }
            var payload = Data()
            for v in [r.minX, r.minY, r.width, r.height] { payload.appendBigEndian(UInt16(v)) }
            payload.append(jpeg as Data)
            send(DesktopWire.tile, payload: payload)
            sent = true
        }
        guard sent else { return }
        send(DesktopWire.frameEnd)
        awaitingAck = true
        ackToken += 1
        let token = ackToken
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in // don't stall forever on a lost acknowledgement
            guard let self, self.awaitingAck, self.ackToken == token else { return }
            self.awaitingAck = false
            self.sendPendingFrame()
        }
    }

    private func stride2(_ from: Int, _ to: Int, _ by: Int) -> StrideTo<Int> { Swift.stride(from: from, to: to, by: by) }

    // MARK: Sending and stopping

    private func send(_ type: UInt8, payload: Data = Data()) {
        guard !stopped else { return }
        connection.send(content: Wire.encode(type: type, payload: payload), completion: .contentProcessed { _ in })
    }

    private func send(_ type: UInt8, json: [String: Any]) {
        send(type, payload: (try? JSONSerialization.data(withJSONObject: json)) ?? Data())
    }

    func stop(_ reason: String) {
        guard !stopped else { return }
        stopped = true
        stream?.stopCapture { _ in }
        stream = nil
        pending = nil
        input.releaseEverything()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        connection.cancel()
        onEnded?()
    }
}

// MARK: - Mouse and keyboard

/// Turns the phone's packets into real mouse and keyboard events on this Mac.
/// Needs the Accessibility permission; without it macOS silently ignores the events.
final class InputPoster {
    private var flags: CGEventFlags = []
    private var heldKeys = Set<CGKeyCode>()
    private var leftDown = false, rightDown = false
    private var position = CGPoint.zero
    private var lastClick = (time: 0.0, point: CGPoint.zero, count: 0)

    /// PC scan code -> Mac key code (the reverse of the table the Mac uses to drive PCs).
    private static let keyCodes: [UInt16: CGKeyCode] = {
        var map: [UInt16: CGKeyCode] = [:]
        for (mac, pc) in PCKeyMap.scanCodes { map[pc] = CGKeyCode(mac) }
        return map
    }()
    /// Ctrl -> Control, Alt -> Option, Windows key -> Command.
    private static let modifiers: [UInt16: (CGKeyCode, CGEventFlags)] = [
        0x2A: (0x38, .maskShift), 0x36: (0x3C, .maskShift),
        0x38: (0x3A, .maskAlternate), 0x138: (0x3D, .maskAlternate),
        0x1D: (0x3B, .maskControl), 0x11D: (0x3E, .maskControl),
        0x15B: (0x37, .maskCommand), 0x15C: (0x36, .maskCommand),
    ]

    func apply(_ type: UInt8, _ p: [UInt8]) {
        func f32(_ i: Int) -> CGFloat {
            CGFloat(Float(bitPattern: UInt32(p[i]) << 24 | UInt32(p[i + 1]) << 16 | UInt32(p[i + 2]) << 8 | UInt32(p[i + 3])))
        }
        func point(_ i: Int) -> CGPoint {
            let b = CGDisplayBounds(CGMainDisplayID())
            return CGPoint(x: b.minX + min(max(f32(i), 0), 1) * (b.width - 1), y: b.minY + min(max(f32(i + 4), 0), 1) * (b.height - 1))
        }
        switch type {
        case DesktopWire.mouseMove where p.count >= 8:
            position = point(0)
            mouse(leftDown ? .leftMouseDragged : rightDown ? .rightMouseDragged : .mouseMoved, leftDown || !rightDown ? .left : .right)
        case DesktopWire.mouseButton where p.count >= 10:
            position = point(2)
            let down = p[1] != 0
            let now = ProcessInfo.processInfo.systemUptime
            if down {
                let near = hypot(position.x - lastClick.point.x, position.y - lastClick.point.y) < 8
                lastClick = (now, position, now - lastClick.time < 0.45 && near ? lastClick.count + 1 : 1)
            }
            switch p[0] {
            case 0: leftDown = down; mouse(down ? .leftMouseDown : .leftMouseUp, .left, clicks: lastClick.count)
            case 1: rightDown = down; mouse(down ? .rightMouseDown : .rightMouseUp, .right, clicks: 1)
            default: mouse(down ? .otherMouseDown : .otherMouseUp, .center, clicks: 1)
            }
        case DesktopWire.mouseWheel where p.count >= 4:
            let dx = Int32(Int16(bitPattern: UInt16(p[0]) << 8 | UInt16(p[1])))
            let dy = Int32(Int16(bitPattern: UInt16(p[2]) << 8 | UInt16(p[3])))
            // 120 units is one notch on a PC mouse; about 40 points here.
            if let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy / 3, wheel2: -dx / 3, wheel3: 0) {
                e.flags = flags
                e.post(tap: .cghidEventTap)
            }
        case DesktopWire.key where p.count >= 3:
            let scan = (UInt16(p[0]) << 8 | UInt16(p[1])) & 0xFF | (p[2] & 2 != 0 ? 0x100 : 0)
            let up = p[2] & 1 != 0
            if let (code, flag) = Self.modifiers[scan] {
                if up { flags.remove(flag) } else { flags.insert(flag) }
                key(code, down: !up)
            } else if let code = Self.keyCodes[scan] {
                key(code, down: !up)
            }
        case DesktopWire.text:
            for ch in String(decoding: p, as: UTF8.self) {
                if ch == "\n" || ch == "\r" { key(0x24, down: true); key(0x24, down: false); continue }
                if ch == "\t" { key(0x30, down: true); key(0x30, down: false); continue }
                let units = Array(String(ch).utf16)
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                    e.flags = []
                    e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    e.post(tap: .cghidEventTap)
                }
            }
        default: break
        }
    }

    private func mouse(_ type: CGEventType, _ button: CGMouseButton, clicks: Int = 0) {
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: position, mouseButton: button) else { return }
        if clicks > 0 { e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
        e.flags = flags
        e.post(tap: .cghidEventTap)
    }

    private func key(_ code: CGKeyCode, down: Bool) {
        if down { heldKeys.insert(code) } else { heldKeys.remove(code) }
        guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return }
        e.flags = flags
        e.post(tap: .cghidEventTap)
    }

    /// The phone went away: don't leave a key or button stuck down.
    func releaseEverything() {
        flags = []
        for code in heldKeys { key(code, down: false) }
        if leftDown { leftDown = false; mouse(.leftMouseUp, .left, clicks: 1) }
        if rightDown { rightDown = false; mouse(.rightMouseUp, .right, clicks: 1) }
    }
}
