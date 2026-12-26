import SwiftUI
import UIKit
import CoreImage
import ImageIO
import Network

/// Puts frames straight on screen, so a new frame never redraws the controls.
@MainActor
final class Feed: ObservableObject {
    @Published var histogram: [Float] = []
    @Published var fps = 0
    @Published var hasImage = false
    weak var view: FrameView?
    private var last: CGImage?
    private var count = 0
    private var since = Date()

    func show(_ image: CGImage, histogram bins: [Float]?) {
        last = image
        view?.set(image)
        if !hasImage { hasImage = true }
        if let bins { histogram = bins }
        count += 1
        let elapsed = Date().timeIntervalSince(since)
        if elapsed >= 1 {
            fps = Int((Double(count) / elapsed).rounded())
            count = 0
            since = Date()
        }
    }

    func attach(_ v: FrameView) {
        view = v
        if let last { v.set(last) }
    }

    func clear() {
        last = nil
        view?.set(nil)
        hasImage = false
        histogram = []
        fps = 0
    }
}

final class FrameView: UIView {
    func set(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = image
        CATransaction.commit()
    }
}

struct LiveImage: UIViewRepresentable {
    let feed: Feed

    func makeUIView(context: Context) -> FrameView {
        let v = FrameView()
        v.layer.contentsGravity = .resizeAspect
        v.isUserInteractionEnabled = false
        feed.attach(v)
        return v
    }

    func updateUIView(_ v: FrameView, context: Context) {}
}

/// Decodes on its own queue. Frames that arrive while it is busy replace each other, so delay can't build up.
final class FrameDecoder {
    private let queue = DispatchQueue(label: "decode", qos: .userInteractive)
    private let lock = NSLock()
    private var waiting: Data?
    private var busy = false
    private var generation = 0
    private var peaking = false, zebra = false, histogram = false
    private var frames = 0
    private let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
    var onFrame: (@MainActor (CGImage, [Float]?) -> Void)?

    func options(peaking: Bool, zebra: Bool, histogram: Bool) {
        lock.lock()
        self.peaking = peaking; self.zebra = zebra; self.histogram = histogram
        lock.unlock()
    }

    /// Drops anything still being decoded.
    func reset() {
        lock.lock()
        waiting = nil
        generation += 1
        lock.unlock()
    }

    func submit(_ data: Data) {
        lock.lock()
        waiting = data
        let start = !busy
        busy = true
        lock.unlock()
        if start { queue.async { self.drain() } }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let data = waiting else { busy = false; lock.unlock(); return }
            waiting = nil
            let mine = generation
            let peak = peaking, zeb = zebra, hist = histogram
            lock.unlock()
            autoreleasepool {
                guard let image = decode(data) else { return }
                frames += 1
                let bins = hist && frames % 4 == 0 ? Self.bins(image) : nil
                let shown = peak || zeb ? overlay(image, peak: peak, zebra: zeb) : image
                DispatchQueue.main.sync {
                    lock.lock()
                    let current = mine == generation
                    lock.unlock()
                    if current { MainActor.assumeIsolated { onFrame?(shown, bins) } }
                }
            }
        }
    }

    private func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    private func overlay(_ image: CGImage, peak: Bool, zebra: Bool) -> CGImage {
        let original = CIImage(cgImage: image)
        let area = original.extent
        var out = original
        func paint(_ color: CIColor, _ mask: CIImage) {
            out = CIImage(color: color).cropped(to: area)
                .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: mask])
        }
        let grey = original.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        if peak {
            let edges = grey.clampedToExtent().applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 4])
                .cropped(to: area).applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.5])
            paint(CIColor(red: 1, green: 0.1, blue: 0.1), edges)
        }
        if zebra {
            paint(CIColor(red: 1, green: 0, blue: 1),
                  grey.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.96]))
        }
        return context.createCGImage(out, from: area) ?? image
    }

    /// Brightness histogram from a small copy of the frame, scaled 0...1.
    private static func bins(_ image: CGImage) -> [Float]? {
        let w = 96, h = 64
        var pixels = [UInt8](repeating: 0, count: w * h)
        let drawn = pixels.withUnsafeMutableBytes { p -> Bool in
            guard let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var out = [Float](repeating: 0, count: 64)
        for p in pixels { out[Int(p) / 4] += 1 }
        let top = max(out.max() ?? 1, 1)
        return out.map { ($0 / top).squareRoot() }
    }
}

/// Splits the live view stream into JPEG frames and hands over only the newest.
final class LiveStream: NSObject, URLSessionDataDelegate {
    let decoder = FrameDecoder()
    private var session: URLSession?
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        return q
    }()
    private var buf = Data()   // only touched on `queue`

    func start(_ url: URL) {
        stop()
        queue.addOperation { self.buf = Data() }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let s = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        session = s
        s.dataTask(with: url).resume()
    }

    func stop() {
        session?.invalidateAndCancel()
        session = nil
        decoder.reset()
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard s === session else { return }
        buf.append(data)
        var newest: Data?
        var at = buf.startIndex
        while buf.endIndex - at >= 136 {
            if buf[at] != 0xFF || buf[at + 8] != 0x24 || buf[at + 9] != 0x35 { at += 1; continue }
            let size = Int(buf[at + 12]) << 16 | Int(buf[at + 13]) << 8 | Int(buf[at + 14])
            let end = at + 136 + size + Int(buf[at + 15])
            if buf.endIndex < end { break }
            if buf[at + 1] == 1 { newest = Data(buf[(at + 136)..<(at + 136 + size)]) }
            at = end
        }
        if at > buf.startIndex { buf = Data(buf[at...]) }
        if let newest { decoder.submit(newest) }
    }
}

/// One line to the camera that stays open, so lens commands arrive without connecting first.
@MainActor
final class LensLink {
    var onUpdate: (([String: Any]) -> Void)?
    private var connection: NWConnection?
    private var buffer = Data()
    private var heard = Date.distantPast
    private var started = Date.distantPast
    private var ping: Task<Void, Never>?

    var alive: Bool { connection != nil && Date().timeIntervalSince(heard) < 3 }

    /// Reconnects if the line has gone quiet.
    func keepAlive() {
        if !alive && Date().timeIntervalSince(started) > 4 { start() }
    }

    private func start() {
        stop()
        started = Date()
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        let c = NWConnection(host: "192.168.122.1", port: 8080, using: NWParameters(tls: nil, tcp: tcp))
        connection = c
        c.start(queue: .main)
        write("LENS / HTTP/1.0\r\n\r\n")
        receive(c)
        ping = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                self?.write("ping\n")
            }
        }
    }

    func stop() {
        ping?.cancel()
        ping = nil
        connection?.cancel()
        connection = nil
        buffer = Data()
        heard = .distantPast
        started = .distantPast
    }

    func send(_ command: String) { write(command + "\n") }

    private func write(_ text: String) {
        connection?.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
    }

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, finished, error in
            MainActor.assumeIsolated {
                guard let self, self.connection === c else { return }
                if let data { self.read(data) }
                if finished || error != nil { self.heard = .distantPast } else { self.receive(c) }
            }
        }
    }

    private func read(_ data: Data) {
        heard = Date()
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer[buffer.startIndex..<end])
            buffer = Data(buffer[buffer.index(after: end)...])
            if let d = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { onUpdate?(d) }
        }
    }
}

/// Reports touches the moment they start and end, even inside a scrolling area.
struct TouchCatcher: UIViewRepresentable {
    let change: (Bool) -> Void

    final class Coordinator: NSObject {
        var change: (Bool) -> Void
        init(_ change: @escaping (Bool) -> Void) { self.change = change }

        @objc func touched(_ g: UILongPressGestureRecognizer) {
            switch g.state {
            case .began: change(true)
            case .ended, .cancelled, .failed: change(false)
            default: break
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(change) }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        let g = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.touched(_:)))
        g.minimumPressDuration = 0
        v.addGestureRecognizer(g)
        return v
    }

    func updateUIView(_ v: UIView, context: Context) {
        context.coordinator.change = change
        v.isUserInteractionEnabled = context.environment.isEnabled
    }
}