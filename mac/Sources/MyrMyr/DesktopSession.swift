import CoreGraphics
import Foundation
import ImageIO
import Network

/// One connection to a Windows PC running MyrMyr Host: TLS, password proof, the screen
/// (JPEG tiles drawn onto a canvas), and the Mac's mouse and keyboard going back.
final class DesktopSession: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case connecting
        case waking(until: Date)      // sent Wake-on-LAN, waiting for the PC to boot
        case live
        case reconnecting             // dropped (e.g. the PC switched to the login screen); retrying
        case failed(String)
        case ended
    }

    let id = UUID()
    let pcID: UUID
    @Published private(set) var phase: Phase = .connecting
    @Published private(set) var name: String
    @Published private(set) var screenSize = CGSize(width: 1920, height: 1080)
    /// "Default" for the normal desktop, "Winlogon" for the login / lock / admin-prompt screen.
    @Published private(set) var desktopName = "Default"
    /// How the PC captures its screen ("Desktop Duplication" or "GDI"), why if GDI, and versions.
    @Published private(set) var captureMethod = ""
    @Published private(set) var captureNote = ""
    @Published private(set) var graphicsAdapter = ""
    @Published private(set) var hostVersion = ""

    /// The latest frame (main thread). Several views can watch: the PC's window and its overview tile.
    private(set) var latestFrame: CGImage?
    private var frameObservers: [UUID: (CGImage) -> Void] = [:]

    func observeFrames(_ handler: @escaping (CGImage) -> Void) -> UUID {
        let token = UUID()
        frameObservers[token] = handler
        if let latestFrame { handler(latestFrame) }
        return token
    }

    func stopObservingFrames(_ token: UUID) { frameObservers[token] = nil }

    private let queue = DispatchQueue(label: "myrmyr.desktop")
    private let store: PCStore
    private var pc: SavedPC
    private let password: String
    private var connection: NWConnection?
    private var parser = PacketParser(magic: DesktopWire.magic, version: DesktopWire.version)
    private var certificateHash: Data?
    private var identityChanged = false
    private var authenticated = false
    private var canvas: CGContext?
    private var retryUntil: Date?
    private var closed = false

    init(pc: SavedPC, password: String, store: PCStore, wakeFirst: Bool) {
        self.pc = pc
        self.pcID = pc.id
        self.name = pc.name
        self.password = password
        self.store = store
        if wakeFirst {
            let until = Date().addingTimeInterval(180)
            phase = .waking(until: until)
            retryUntil = until
        }
    }

    func start() { queue.async { self.connect() } }

    // MARK: - Connection

    private func connect() {
        guard !closed else { return }
        parser = PacketParser(magic: DesktopWire.magic, version: DesktopWire.version)
        authenticated = false
        identityChanged = false
        canvas = nil

        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        let pinned = pc.fingerprint
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { [weak self] _, trust, complete in
            // The host's certificate is self-signed, so trust is "same certificate as last time".
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate], let leaf = chain.first else {
                complete(false); return
            }
            let hash = DesktopAuth.sha256(SecCertificateCopyData(leaf) as Data)
            self?.certificateHash = hash
            if let pinned, pinned != hash.hex {
                self?.identityChanged = true
                complete(false)
            } else {
                complete(true)
            }
        }, queue)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        let params = NWParameters(tls: tls, tcp: tcp)
        let port = NWEndpoint.Port(rawValue: UInt16(clamping: pc.port)) ?? NWEndpoint.Port(rawValue: DesktopWire.port)!
        let conn = NWConnection(host: NWEndpoint.Host(pc.address), port: port, using: params)
        connection = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, conn === self.connection else { return }
            switch state {
            case .failed(let error): self.dropped(error.localizedDescription)
            case .waiting(let error): self.dropped(error.localizedDescription)
            default: break
            }
        }
        conn.start(queue: queue)
        receive(on: conn)
    }

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self, conn === self.connection, !self.closed else { return }
            if let data, !data.isEmpty {
                self.parser.append(data)
                do { for p in try self.parser.next() { self.handle(p) } }
                catch { self.fail(error.localizedDescription); return }
            }
            if isComplete { self.dropped("The PC closed the connection"); return }
            if let error { self.dropped(error.localizedDescription); return }
            self.receive(on: conn)
        }
    }

    /// The connection went away. Retry while waking or after a drop; otherwise report.
    private func dropped(_ message: String) {
        guard !closed else { return }
        connection?.cancel()
        connection = nil
        if identityChanged {
            fail("This PC's identity changed since last time. If you reinstalled MyrMyr Host, remove and re-add the PC; otherwise something may be impersonating it.")
            return
        }
        if authenticated {
            // Was working: the PC may be switching to/from the login screen. Keep trying for 90 s.
            retryUntil = Date().addingTimeInterval(90)
            setPhase(.reconnecting)
        }
        if let until = retryUntil, Date() < until {
            queue.asyncAfter(deadline: .now() + 3) { self.connect() }
        } else {
            fail(pc.canWake
                 ? "Couldn't reach \(pc.name) (\(message)). If it's off or asleep, use Wake."
                 : "Couldn't reach \(pc.name) at \(pc.address) (\(message)).")
        }
    }

    private func fail(_ message: String) {
        closed = true
        connection?.cancel()
        connection = nil
        setPhase(.failed(message))
    }

    func disconnect() {
        queue.async {
            guard !self.closed else { return }
            self.send(DesktopWire.bye)
            self.closed = true
            self.queue.asyncAfter(deadline: .now() + 0.2) { self.connection?.cancel(); self.connection = nil }
            self.setPhase(.ended)
        }
    }

    private func setPhase(_ p: Phase) { DispatchQueue.main.async { self.phase = p } }

    // MARK: - Packets

    private func handle(_ p: Packet) {
        switch p.type {
        case DesktopWire.authChallenge: answerChallenge(p.payload)
        case DesktopWire.authResult: authResult(p.payload)
        case DesktopWire.screenInfo:
            let info = json(p.payload)
            let w = (info["width"] as? NSNumber)?.intValue ?? 0, h = (info["height"] as? NSNumber)?.intValue ?? 0
            guard w > 0, h > 0 else { return }
            canvas = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            DispatchQueue.main.async { self.screenSize = CGSize(width: w, height: h) }
        case DesktopWire.tile: drawTile(p.payload)
        case DesktopWire.frameEnd:
            if let image = canvas?.makeImage() {
                DispatchQueue.main.async {
                    self.latestFrame = image
                    self.frameObservers.values.forEach { $0(image) }
                }
            }
            send(DesktopWire.frameAck)
        case DesktopWire.status:
            let info = json(p.payload)
            let desk = info["desktop"] as? String ?? "Default"
            let method = info["capture"] as? String ?? ""
            let note = info["note"] as? String ?? ""
            let adapter = info["adapter"] as? String ?? ""
            let host = info["host"] as? String ?? ""
            DispatchQueue.main.async {
                self.desktopName = desk
                self.captureMethod = method
                self.captureNote = note
                self.graphicsAdapter = adapter
                self.hostVersion = host
            }
        default: break
        }
    }

    private func answerChallenge(_ payload: [UInt8]) {
        let info = json(payload)
        guard let salt = (info["salt"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let nonce = (info["nonce"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let iterations = (info["iterations"] as? NSNumber)?.intValue,
              let certHash = certificateHash else { fail("The PC sent an unexpected greeting"); return }
        let key = DesktopAuth.deriveKey(password: password, salt: salt, iterations: iterations)
        let proof = DesktopAuth.proof(key: key, nonce: nonce, certificateHash: certHash)
        send(DesktopWire.authResponse, json: ["proof": proof.base64EncodedString(),
                                              "client": Host.current().localizedName ?? "Mac"])
    }

    private func authResult(_ payload: [UInt8]) {
        let info = json(payload)
        guard info["ok"] as? Bool == true else {
            fail(info["reason"] as? String ?? "The PC refused the connection")
            return
        }
        authenticated = true
        retryUntil = nil
        // Remember what's needed to wake the PC and to recognise it next time.
        var updated = pc
        if let n = info["name"] as? String, !n.isEmpty { updated.name = n }
        if let macs = info["macs"] as? [String], !macs.isEmpty { updated.macs = macs }
        if let b = info["broadcast"] as? String { updated.broadcast = b }
        if let ip = info["ip"] as? String { updated.lastIP = ip }
        if updated.fingerprint == nil, let hash = certificateHash { updated.fingerprint = hash.hex }
        updated.lastConnected = Date()
        pc = updated
        DispatchQueue.main.async {
            self.store.upsert(updated)
            self.name = updated.name
            self.phase = .live
        }
    }

    private func drawTile(_ payload: [UInt8]) {
        guard payload.count > 8, let canvas else { return }
        func u16(_ i: Int) -> Int { Int(payload[i]) << 8 | Int(payload[i + 1]) }
        let x = u16(0), y = u16(2), w = u16(4), h = u16(6)
        let jpeg = Data(payload[8...])
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
        // CoreGraphics counts y from the bottom.
        canvas.draw(image, in: CGRect(x: x, y: canvas.height - y - h, width: w, height: h))
    }

    // MARK: - Input (call from the main thread)

    func sendMouseMove(x: Double, y: Double) {
        var d = Data(); d.appendBigEndian(Float(x)); d.appendBigEndian(Float(y))
        sendInput(DesktopWire.mouseMove, d)
    }

    /// button: 0 left, 1 right, 2 middle
    func sendMouseButton(_ button: UInt8, down: Bool, x: Double, y: Double) {
        var d = Data([button, down ? 1 : 0]); d.appendBigEndian(Float(x)); d.appendBigEndian(Float(y))
        sendInput(DesktopWire.mouseButton, d)
    }

    /// Windows wheel units (120 = one notch). Positive dy scrolls up, positive dx scrolls right.
    func sendWheel(dx: Int, dy: Int) {
        var d = Data()
        d.appendBigEndian(UInt16(bitPattern: Int16(clamping: dx)))
        d.appendBigEndian(UInt16(bitPattern: Int16(clamping: dy)))
        sendInput(DesktopWire.mouseWheel, d)
    }

    func sendKey(scanCode: UInt16, up: Bool) {
        var d = Data(); d.appendBigEndian(scanCode & 0xFF)
        d.append(UInt8((up ? 1 : 0) | (scanCode & 0x100 != 0 ? 2 : 0)))
        sendInput(DesktopWire.key, d)
    }

    func sendText(_ text: String) { sendInput(DesktopWire.text, Data(text.utf8)) }
    func sendCtrlAltDel() { sendInput(DesktopWire.secureAttention, Data()) }

    private func sendInput(_ type: UInt8, _ payload: Data) {
        guard phase == .live else { return }
        queue.async { self.send(type, payload: payload) }
    }

    private func send(_ type: UInt8, payload: Data = Data()) {
        guard let connection else { return }
        connection.send(content: Wire.encode(type: type, payload: payload), completion: .contentProcessed { _ in })
    }

    private func send(_ type: UInt8, json object: [String: Any]) {
        send(type, payload: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    private func json(_ bytes: [UInt8]) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(bytes))) as? [String: Any] ?? [:]
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
