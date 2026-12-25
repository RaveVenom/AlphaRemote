import SwiftUI
import Photos

struct Setting: Identifiable {
    let id: String   // API name, e.g. "IsoSpeedRate"
    let label: String
    var current = ""
    var options: [String] = []
}

@MainActor
final class Camera: ObservableObject {
    @Published var connected = false
    let feed = Feed()
    @Published var status = "Join the camera's Wi-Fi, then tap Connect"
    @Published var recording = false
    @Published var apis: Set<String> = []
    @Published var settings = [Setting(id: "FNumber", label: "Aperture"),
                               Setting(id: "ShutterSpeed", label: "Shutter"),
                               Setting(id: "IsoSpeedRate", label: "ISO"),
                               Setting(id: "WhiteBalance", label: "White balance"),
                               Setting(id: "FlashMode", label: "Flash")]
    @Published var ev = 0
    @Published var battery = "—"
    @Published var zoomLevel: Int?
    @Published var shotsLeft: Int?
    @Published var focusLevel: Int?
    @Published var evRange = 0...0

    private let endpoint = URL(string: "http://192.168.122.1:8080/sony/camera")!
    private let stream = LiveStream()
    private var running = false
    private var lastFrame = Date()
    private var zoomTask: Task<Void, Never>?

    @discardableResult
    func call(_ method: String, _ params: [Any] = [], timeout: TimeInterval = 15, version: String = "1.0") async throws -> [Any] {
        var r = URLRequest(url: endpoint, timeoutInterval: timeout)
        r.httpMethod = "POST"
        r.httpBody = try JSONSerialization.data(withJSONObject:
            ["method": method, "params": params, "id": 1, "version": version])
        let (data, _) = try await URLSession.shared.data(for: r)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        if let e = json["error"] as? [Any] {
            throw NSError(domain: "Camera", code: e.first as? Int ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "\(method): \(e.last ?? "failed")"])
        }
        return json["result"] as? [Any] ?? []
    }

    func connect() async {
        guard !running else { return }
        running = true
        status = "Looking for camera…"
        while true {
            do {
                if !connected {
                    _ = try? await call("startRecMode", timeout: 5)
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
                // Throws when the camera stops answering
                let list = try await call("getAvailableApiList", timeout: 5)
                apis = Set(list.first as? [String] ?? [])
                if !connected || Date().timeIntervalSince(lastFrame) > 5 {
                    try await startView()
                    connected = true
                    status = "Connected"
                }
                if status == "Connected" { _ = try? await call("setPostviewImageSize", ["Original"]) }
                await refresh()
            } catch {
                if connected { status = "Connection lost, reconnecting…" }
                connected = false
                feed.image = nil
                stream.stop()
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func startView() async throws {
        lastFrame = Date()
        if let url = try await call("startLiveview", timeout: 5).first as? String, let u = URL(string: url) {
            stream.start(u) { [weak self] img in
                Task { @MainActor in
                    self?.feed.image = img
                    self?.lastFrame = Date()
                }
            }
        }
    }

    func readStatus() async {
        var result = try? await call("getEvent", [false], timeout: 5, version: "1.2")
        if result == nil { result = try? await call("getEvent", [false], timeout: 5) }
        let items = (result ?? []).flatMap { ($0 as? [Any]) ?? [$0] }.compactMap { $0 as? [String: Any] }
        for d in items {
            switch d["type"] as? String {
            case "focusInformation": focusLevel = d["position"] as? Int
            case "zoomInformation": zoomLevel = d["zoomPosition"] as? Int
            case "batteryInfo":
                if let b = (d["batteryInfo"] as? [[String: Any]])?.first,
                   let n = b["levelNumer"] as? Int, let m = b["levelDenom"] as? Int, n >= 0, m > 0 {
                    battery = "\(n * 100 / m)%"
                }
            case "storageInformation": shotsLeft = d["numberOfRecordableImages"] as? Int
            default: break
            }
        }
    }

    func choose(_ i: Int, _ value: String) {
        let name = settings[i].id
        settings[i].current = value   // show it right away
        let params: [Any] = name == "WhiteBalance" ? [value, false, -1] : [value]
        Task {
            do { try await call("set" + name, params) }
            catch { status = error.localizedDescription; await refresh() }
        }
    }

    func refresh() async {
        await readStatus()
        if let l = try? await call("getAvailableApiList").first as? [String] { apis = Set(l) }
        for i in settings.indices {
            let name = settings[i].id
            if let r = try? await call("getAvailable" + name), r.count > 1 {
                if name == "WhiteBalance" {
                    settings[i].current = (r[0] as? [String: Any])?["whiteBalanceMode"] as? String ?? ""
                    let modes = (r[1] as? [[String: Any]] ?? []).compactMap { $0["whiteBalanceMode"] as? String }
                    settings[i].options = modes.filter { $0 != "Color Temperature" }
                } else {
                    settings[i].current = r[0] as? String ?? ""
                    settings[i].options = r[1] as? [String] ?? []
                }
            } else {
                settings[i].options = []
            }
        }
        if let r = try? await call("getAvailableExposureCompensation") as? [Int], r.count > 2, r[2] <= r[1] {
            ev = r[0]
            evRange = r[2]...r[1]
        }
    }

    func run(_ method: String, _ params: [Any] = []) {
        Task {
            do { try await call(method, params); status = "Connected"; await refresh() }
            catch { status = error.localizedDescription }
        }
    }

    private func queue(_ method: String, _ params: [Any]) {
        let previous = zoomTask
        zoomTask = Task {
            await previous?.value   // "stop" must never overtake "start"
            do { try await call(method, params) }
            catch { status = error.localizedDescription }
        }
    }

    private var zooming = false
    func zoom(_ direction: String, _ pressing: Bool) {
        zooming = pressing
        queue("actZoom", [direction, pressing ? "start" : "stop"])
        if pressing {
            Task {
                while zooming && connected {
                    await readStatus()
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
        }
    }

    func focusDrive(_ direction: String, _ pressing: Bool) {
        queue("actFocusDrive", [direction, pressing ? "start" : "stop"])
        focusing = pressing
        if pressing {
            Task {
                while focusing && connected {
                    await readStatus()
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
        }
    }

    private var focusing = false
    func slide(_ method: String, to value: Int) {
        queue(method, [value])
        Task {
            for _ in 0..<16 where connected {
                try? await Task.sleep(nanoseconds: 300_000_000)
                await readStatus()
            }
        }
    }

    func focus(_ pressing: Bool) {
        queue(pressing ? "actHalfPressShutter" : "cancelHalfPressShutter", [])
    }

    func shoot() async {
        do {
            let result: [Any]
            do { result = try await call("actTakePicture") }
            catch let e as NSError where e.code == 40403 {   // long exposure still running
                result = try await call("awaitTakePicture", timeout: 40)
            }
            status = "Photo taken"
            if UserDefaults.standard.object(forKey: "save") as? Bool ?? true,
               let link = (result.first as? [String])?.first, let url = URL(string: link) {
                Task { await save(url) }
            }
        } catch { status = error.localizedDescription }
    }

    private func save(_ url: URL) async {
        do {
            status = "Saving to iPhone…"
            let (data, _) = try await URLSession.shared.data(from: url)
            _ = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }
            status = "Saved to Photos"
        } catch { status = "Couldn't save: \(error.localizedDescription)" }
    }

    func toggleMovie() async {
        do {
            try await call(recording ? "stopMovieRec" : "startMovieRec")
            recording.toggle()
        } catch { status = error.localizedDescription }
    }
}

/// Separate from Camera so new frames don't redraw all the controls.
final class Feed: ObservableObject {
    @Published var image: UIImage?
}

/// Splits Sony's live view stream into JPEG frames.
final class LiveStream: NSObject, URLSessionDataDelegate {
    private var session: URLSession?
    private var buf = Data()
    private var onFrame: ((UIImage) -> Void)?

    func start(_ url: URL, onFrame: @escaping (UIImage) -> Void) {
        stop()
        self.onFrame = onFrame
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: q)
        session?.dataTask(with: url).resume()
    }

    func stop() {
        session?.invalidateAndCancel()
        session = nil
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard s === session else { return }
        buf.append(data)
        var newest: Data?   // only draw the latest frame
        while buf.count >= 136 {
            let h = [UInt8](buf.prefix(16))
            if h[0] != 0xFF || h[8] != 0x24 || h[9] != 0x35 {
                buf = Data(buf.dropFirst()); continue
            }
            let size = Int(h[12]) << 16 | Int(h[13]) << 8 | Int(h[14])
            let total = 136 + size + Int(h[15])
            if buf.count < total { break }
            if h[1] == 1 { newest = Data(buf.dropFirst(136).prefix(size)) }
            buf = Data(buf.dropFirst(total))
        }
        if let jpg = newest, let img = UIImage(data: jpg) { onFrame?(img) }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        buf = Data()
    }
}
