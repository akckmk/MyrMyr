import AppKit
import CoreMedia
import Foundation
import Network

/// One connected phone: its stream, its tile on screen, and its recording.
final class DeviceSession: ObservableObject, Identifiable {
    enum Phase: Equatable { case handshaking, waitingForVideo, live, ended(String?) }

    let id = UUID()
    @Published private(set) var name = "Phone"
    @Published private(set) var model = ""
    @Published private(set) var phase: Phase = .handshaking
    @Published private(set) var videoSize = CGSize(width: 9, height: 19.5)
    @Published private(set) var hasAudio = false
    /// The phone has remote control switched on, so clicks and typing go to it.
    @Published private(set) var controlAvailable = false
    @Published private(set) var isRecording = false
    @Published private(set) var recordingStarted: Date?
    @Published var muted = false {
        didSet { let m = muted; queue.async { self.audio?.muted = m } }
    }

    let renderer = VideoRenderer()
    let address: String

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let parser = PacketParser()
    private let decoder = VideoDecoder()
    private let settings: AppSettings
    private let onClose: (DeviceSession) -> Void

    // Session-queue state.
    private var audio: AudioPlayer?
    private var audioConfig: (sampleRate: Double, channels: Int)?
    private var recorder: Recorder?
    private var recordingPart = 1
    private var lastPacket = Date()
    private var watchdog: DispatchSourceTimer?
    private var closed = false

    init(connection: NWConnection, settings: AppSettings, onClose: @escaping (DeviceSession) -> Void) {
        self.connection = connection
        self.settings = settings
        self.onClose = onClose
        self.queue = DispatchQueue(label: "myrmyr.session")
        if case let .hostPort(host, _) = connection.endpoint {
            address = "\(host)".components(separatedBy: "%").first ?? "\(host)"
        } else {
            address = "\(connection.endpoint)"
        }

        decoder.onFrame = { [weak self] pixelBuffer, pts in
            self?.renderer.display(pixelBuffer, pts: pts)
        }
        decoder.onCompressedSample = { [weak self] sample, key in
            self?.recordVideo(sample, isKeyframe: key)
        }
        decoder.onNeedKeyframe = { [weak self] in
            self?.send(Wire.requestKeyframe)
        }
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let error): self?.close(reason: error.localizedDescription)
            case .cancelled: self?.close(reason: nil)
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if Date().timeIntervalSince(self.lastPacket) > 15 {
                self.close(reason: "The phone stopped responding")
            }
        }
        timer.resume()
        watchdog = timer
    }

    // MARK: - Network

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.lastPacket = Date()
                self.parser.append(data)
                do {
                    for packet in try self.parser.next() { self.handle(packet) }
                } catch {
                    self.close(reason: error.localizedDescription)
                    return
                }
            }
            if isComplete { self.close(reason: nil); return }
            if let error { self.close(reason: error.localizedDescription); return }
            self.receive()
        }
    }

    private func send(_ type: UInt8, json: [String: Any]? = nil) {
        var payload = Data()
        if let json, let data = try? JSONSerialization.data(withJSONObject: json) { payload = data }
        connection.send(content: Wire.encode(type: type, payload: payload), completion: .contentProcessed { _ in })
    }

    private func handle(_ packet: Packet) {
        switch packet.type {
        case Wire.hello: handleHello(packet.payload)
        case Wire.videoConfig:
            decoder.handleConfig(packet.payload)
            publishVideoSize()
        case Wire.videoFrame:
            decoder.handleFrame(packet.payload, pts: packet.pts, isKeyframe: packet.isKeyframe)
            publishVideoSize()
        case Wire.audioConfig: handleAudioConfig(packet.payload)
        case Wire.controlStatus:
            let info = (try? JSONSerialization.jsonObject(with: Data(packet.payload))) as? [String: Any] ?? [:]
            let on = info["available"] as? Bool ?? false
            DispatchQueue.main.async { self.controlAvailable = on }
        case Wire.audioData:
            audio?.play(pcm16: packet.payload)
            if let recorder, let cfg = audioConfig {
                recorder.appendAudio(pcm16: packet.payload, pts: packet.pts, channels: cfg.channels)
            }
        case Wire.bye: close(reason: nil)
        default: break // unknown packets are ignored so newer phones still work
        }
    }

    private func handleHello(_ payload: [UInt8]) {
        let info = (try? JSONSerialization.jsonObject(with: Data(payload))) as? [String: Any] ?? [:]
        let phoneName = (info["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Android phone"
        let phoneModel = [info["manufacturer"] as? String, info["model"] as? String].compactMap { $0 }.joined(separator: " ")
        let pin = info["pin"] as? String ?? ""

        let (requirePin, expected) = DispatchQueue.main.sync { (settings.requirePin, settings.pin) }
        if requirePin && pin != expected {
            send(Wire.helloAck, json: ["ok": false, "reason": pin.isEmpty ? "Enter the PIN shown on the Mac" : "Wrong PIN"])
            queue.asyncAfter(deadline: .now() + 0.5) { self.close(reason: "Wrong PIN from \(phoneName)") }
            return
        }
        send(Wire.helloAck, json: ["ok": true, "name": Host.current().localizedName ?? "Mac"])
        DispatchQueue.main.async {
            self.name = phoneName
            self.model = phoneModel
            self.phase = .waitingForVideo
        }
    }

    private func handleAudioConfig(_ payload: [UInt8]) {
        let info = (try? JSONSerialization.jsonObject(with: Data(payload))) as? [String: Any] ?? [:]
        let rate = (info["sampleRate"] as? NSNumber)?.doubleValue ?? 48_000
        let channels = (info["channels"] as? NSNumber)?.intValue ?? 2
        audio?.stop()
        audio = AudioPlayer(sampleRate: rate, channels: channels)
        audio?.muted = DispatchQueue.main.sync { muted }
        audioConfig = audio == nil ? nil : (rate, channels)
        let ok = audio != nil
        DispatchQueue.main.async { self.hasAudio = ok }
    }

    private func publishVideoSize() {
        guard let dims = decoder.dimensions else { return }
        let size = CGSize(width: Int(dims.width), height: Int(dims.height))
        DispatchQueue.main.async {
            if self.videoSize != size { self.videoSize = size }
            if self.phase == .waitingForVideo || self.phase == .handshaking { self.phase = .live }
        }
    }

    // MARK: - Remote control (call from the main thread)

    /// x and y are fractions of the phone screen, origin top-left. `time` is the event's timestamp in seconds.
    func sendPointer(_ action: PointerAction, x: Double, y: Double, time: TimeInterval) {
        var payload = Data([action.rawValue])
        payload.appendBigEndian(Float(x))
        payload.appendBigEndian(Float(y))
        sendInput(Wire.inputPointer, payload, pts: Int64(time * 1_000_000))
    }

    /// dx and dy are fractions of the phone screen, in the direction the finger should move.
    func sendScroll(x: Double, y: Double, dx: Double, dy: Double, durationMs: Int) {
        var payload = Data()
        for v in [x, y, dx, dy] { payload.appendBigEndian(Float(v)) }
        payload.appendBigEndian(UInt16(clamping: durationMs))
        sendInput(Wire.inputScroll, payload)
    }

    func sendKey(_ key: PhoneKey) {
        sendInput(Wire.inputKey, Data([key.rawValue]))
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        var data = Data(text.utf8)
        if data.count > 16_000 { data = Data(String(decoding: data.prefix(16_000), as: UTF8.self).utf8) }
        sendInput(Wire.inputText, data)
    }

    private func sendInput(_ type: UInt8, _ payload: Data, pts: Int64 = 0) {
        guard controlAvailable else { return }
        queue.async {
            guard !self.closed else { return }
            self.connection.send(content: Wire.encode(type: type, pts: pts, payload: payload), completion: .contentProcessed { _ in })
        }
    }

    // MARK: - Recording

    func toggleRecording() {
        queue.async { self.recorder == nil ? self.startRecording(part: 1) : self.stopRecording(reveal: true) }
    }

    private func startRecording(part: Int) {
        guard let format = decoder.formatDescription else { return }
        let folder = settings.recordingsFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = Self.fileStamp.string(from: Date())
        let safeName = DispatchQueue.main.sync { name }.replacingOccurrences(of: "/", with: "-")
        let suffix = part > 1 ? " (part \(part))" : ""
        let url = folder.appendingPathComponent("\(safeName) \(stamp)\(suffix).mov")
        do {
            recorder = try Recorder(url: url, videoFormat: format, audio: audioConfig)
            recordingPart = part
            send(Wire.requestKeyframe)
            DispatchQueue.main.async {
                self.isRecording = true
                if part == 1 { self.recordingStarted = Date() }
            }
        } catch {
            NSLog("MyrMyr: recording failed: \(error)")
        }
    }

    private func stopRecording(reveal: Bool) {
        guard let recorder else { return }
        self.recorder = nil
        recorder.finish { url in
            if reveal, let url { DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
        }
        DispatchQueue.main.async {
            self.isRecording = false
            self.recordingStarted = nil
        }
    }

    private func recordVideo(_ sample: CMSampleBuffer, isKeyframe: Bool) {
        guard let recorder else { return }
        // Rotation changes the video size; a .mov can't change size midway, so start a new part.
        if let format = CMSampleBufferGetFormatDescription(sample),
           CMVideoFormatDescriptionGetDimensions(format) != CMVideoFormatDescriptionGetDimensions(recorder.videoFormat) {
            let next = recordingPart + 1
            self.recorder = nil
            recorder.finish { _ in }
            startRecording(part: next)
            self.recorder?.appendVideo(sample, isKeyframe: isKeyframe)
            return
        }
        recorder.appendVideo(sample, isKeyframe: isKeyframe)
    }

    // MARK: - Screenshots

    func saveScreenshot() {
        guard let png = renderer.snapshotPNG() else { return }
        let folder = settings.screenshotsFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(name) \(Self.fileStamp.string(from: Date())).png")
        do {
            try png.write(to: url)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setData(png, forType: .png)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            NSLog("MyrMyr: screenshot failed: \(error)")
        }
    }

    // MARK: - Teardown

    func disconnect() {
        queue.async {
            self.send(Wire.bye)
            self.queue.asyncAfter(deadline: .now() + 0.2) { self.close(reason: nil) }
        }
    }

    private func close(reason: String?) {
        guard !closed else { return }
        closed = true
        watchdog?.cancel()
        stopRecording(reveal: false)
        audio?.stop()
        audio = nil
        decoder.reset()
        connection.cancel()
        renderer.clear()
        DispatchQueue.main.async {
            self.phase = .ended(reason)
            self.onClose(self)
        }
    }

    private static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return f
    }()
}

private func != (a: CMVideoDimensions, b: CMVideoDimensions) -> Bool {
    a.width != b.width || a.height != b.height
}
