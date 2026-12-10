import AppKit
import AVFoundation
import CoreImage
import SwiftUI

/// Owns the layer a phone's frames are drawn into, plus the latest frame for screenshots.
final class VideoRenderer {
    let layer = AVSampleBufferDisplayLayer()
    private let lock = NSLock()
    private var latest: CVPixelBuffer?

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    /// Called from the session queue for every decoded frame.
    func display(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        lock.lock(); latest = pixelBuffer; lock.unlock()

        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format
        ) == noErr, let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample
        ) == noErr, let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        DispatchQueue.main.async { [layer] in
            if layer.status == .failed { layer.flush() }
            layer.enqueue(sample)
        }
    }

    func clear() {
        DispatchQueue.main.async { [layer] in layer.flushAndRemoveImage() }
    }

    /// PNG of the most recent frame, at the phone's resolution.
    func snapshotPNG() -> Data? {
        lock.lock(); let frame = latest; lock.unlock()
        guard let frame else { return nil }
        let image = CIImage(cvPixelBuffer: frame)
        let context = CIContext()
        guard let cg = context.createCGImage(image, from: image.extent) else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }
}

/// Hosts a renderer's layer inside SwiftUI. When the phone allows remote control,
/// clicks, drags, scrolling and typing on this view are sent to the phone.
struct VideoView: NSViewRepresentable {
    let renderer: VideoRenderer
    var session: DeviceSession? = nil

    func makeNSView(context: Context) -> LayerHostView {
        let view = LayerHostView()
        view.host(renderer.layer)
        view.session = session
        return view
    }

    func updateNSView(_ view: LayerHostView, context: Context) {
        view.host(renderer.layer)
        view.session = session
        view.window?.invalidateCursorRects(for: view)
    }

    final class LayerHostView: NSView {
        private weak var hosted: CALayer?
        weak var session: DeviceSession?

        // Scroll events are gathered for a moment and sent as one swipe.
        private var scrollStart: CGPoint?
        private var scrollDelta = CGVector.zero
        private var scrollBegan: TimeInterval = 0
        private var lastScroll: TimeInterval = 0
        private static let scrollWindow: TimeInterval = 0.1
        /// Shortest swipe sent, as a fraction of the phone screen. Android treats shorter
        /// movements as taps, which made scrolling select things.
        private static let minSwipe: CGFloat = 0.03

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        func host(_ sublayer: CALayer) {
            guard hosted !== sublayer else { return }
            sublayer.removeFromSuperlayer()
            layer?.addSublayer(sublayer)
            hosted = sublayer
            needsLayout = true
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hosted?.frame = bounds
            CATransaction.commit()
        }

        // MARK: Input

        private var controlling: DeviceSession? {
            guard let session, session.controlAvailable, session.phase == .live else { return nil }
            return session
        }

        /// Where the video is drawn inside the view (aspect fit).
        private var videoRect: CGRect {
            let size = session?.videoSize ?? bounds.size
            return AVMakeRect(aspectRatio: size, insideRect: bounds)
        }

        /// Event location as fractions of the phone screen, origin top-left.
        private func phonePoint(_ event: NSEvent) -> CGPoint {
            let p = convert(event.locationInWindow, from: nil)
            let r = videoRect
            guard r.width > 0, r.height > 0 else { return .zero }
            let x = (p.x - r.minX) / r.width
            let y = isFlipped ? (p.y - r.minY) / r.height : 1 - (p.y - r.minY) / r.height
            return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
        }

        override var acceptsFirstResponder: Bool { controlling != nil }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { controlling != nil }

        override func resetCursorRects() {
            if session?.controlAvailable == true { addCursorRect(videoRect, cursor: .pointingHand) }
        }

        override func mouseDown(with event: NSEvent) {
            guard let s = controlling else { return super.mouseDown(with: event) }
            window?.makeFirstResponder(self)
            let p = phonePoint(event)
            s.sendPointer(.down, x: p.x, y: p.y, time: event.timestamp)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let s = controlling else { return super.mouseDragged(with: event) }
            let p = phonePoint(event)
            s.sendPointer(.move, x: p.x, y: p.y, time: event.timestamp)
        }

        override func mouseUp(with event: NSEvent) {
            guard let s = controlling else { return super.mouseUp(with: event) }
            let p = phonePoint(event)
            s.sendPointer(.up, x: p.x, y: p.y, time: event.timestamp)
        }

        /// Middle mouse button = Home.
        override func otherMouseDown(with event: NSEvent) {
            guard let s = controlling else { return super.otherMouseDown(with: event) }
            s.sendKey(.home)
        }

        override func scrollWheel(with event: NSEvent) {
            guard controlling != nil else { return super.scrollWheel(with: event) }
            // Android adds its own fling after each swipe, so skip the Mac's momentum events.
            if !event.momentumPhase.isEmpty { return }
            let r = videoRect
            guard r.width > 0, r.height > 0 else { return }
            let dx: CGFloat, dy: CGFloat
            if event.hasPreciseScrollingDeltas {
                // Trackpad: move the content the same distance the fingers moved over the mirrored screen.
                dx = event.scrollingDeltaX / r.width
                dy = event.scrollingDeltaY / r.height
            } else {
                // Mouse wheel: about 6% of the screen per notch.
                dx = event.scrollingDeltaX * 0.06
                dy = event.scrollingDeltaY * 0.06
            }
            lastScroll = ProcessInfo.processInfo.systemUptime
            if scrollStart == nil {
                scrollStart = phonePoint(event)
                scrollBegan = lastScroll
                scheduleScrollFlush()
            }
            scrollDelta.dx += dx
            scrollDelta.dy += dy
        }

        private func scheduleScrollFlush() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.scrollWindow) { [weak self] in self?.flushScroll() }
        }

        private func resetScroll() {
            scrollStart = nil
            scrollDelta = .zero
        }

        private func flushScroll() {
            guard let s = controlling, let start = scrollStart else { return resetScroll() }
            let now = ProcessInfo.processInfo.systemUptime
            if hypot(scrollDelta.dx, scrollDelta.dy) >= Self.minSwipe {
                let ms = Int(min(max(now - scrollBegan, 0.1), 0.4) * 1000)
                s.sendScroll(x: start.x, y: start.y, dx: scrollDelta.dx, dy: scrollDelta.dy, durationMs: ms)
                resetScroll()
            } else if now - lastScroll < 0.3 {
                // Still scrolling, but not far enough to be a swipe yet: keep collecting.
                scheduleScrollFlush()
            } else {
                // Scrolling stopped with only a tiny leftover. Sending it would land as a tap.
                resetScroll()
            }
        }

        override func keyDown(with event: NSEvent) {
            guard let s = controlling else { return super.keyDown(with: event) }
            let mods = event.modifierFlags.intersection([.command, .control])
            if !mods.isEmpty { return super.keyDown(with: event) } // leave ⌘ shortcuts to the menus
            switch event.keyCode {
            case 53: s.sendKey(.back)            // Esc
            case 51: s.sendKey(.backspace)       // Delete
            case 36, 76: s.sendKey(.enter)       // Return, keypad Enter
            case 115: s.sendKey(.home)           // Home
            default:
                let text = (event.characters ?? "").filter { ch in
                    ch == "\t" || !ch.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || (0xF700...0xF8FF).contains($0.value) }
                }
                if text.isEmpty { super.keyDown(with: event) } else { s.sendText(text) }
            }
        }

        /// ⌘V types the Mac's clipboard text into the phone.
        @objc func paste(_ sender: Any?) {
            guard let s = controlling, let text = NSPasteboard.general.string(forType: .string) else { return }
            s.sendText(text)
        }
    }
}
