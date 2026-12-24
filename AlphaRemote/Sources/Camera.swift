import SwiftUI

struct Setting: Identifiable {
    let id: String   // API name, e.g. "IsoSpeedRate"
    let label: String
    var current = ""
    var options: [String] = []
}

@MainActor
final class Camera: ObservableObject {
    @Published var connected = false
    @Published var frame: UIImage?
    @Published var status = "Join the camera's Wi-Fi, then tap Connect"
    @Published var recording = false
    @Published var apis: Set<String> = []
    @Published var settings = [Setting(id: "FNumber", label: "Aperture"),
                               Setting(id: "ShutterSpeed", label: "Shutter"),
                               Setting(id: "IsoSpeedRate", label: "ISO")]
    @Published var ev = 0
    @Published var evRange = 0...0

    private let endpoint = URL(string: "http://192.168.122.1:8080/sony/camera")!
    private let stream = LiveStream()
    private var zoomTask: Task<Void, Never>?

    @discardableResult
    func call(_ method: String, _ params: [Any] = []) async throws -> [Any] {
        var r = URLRequest(url: endpoint, timeoutInterval: 15)
        r.httpMethod = "POST"
        r.httpBody = try JSONSerialization.data(withJSONObject:
            ["method": method, "params": params, "id": 1, "version": "1.0"])
        let (data, _) = try await URLSession.shared.data(for: r)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        if let e = json["error"] as? [Any] {
            throw NSError(domain: "Camera", code: e.first as? Int ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "\(method): \(e.last ?? "failed")"])
        }
        return json["result"] as? [Any] ?? []
    }

    func connect() async {
        status = "Connecting…"
        do {
            _ = try? await call("startRecMode")
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let list = try await call("getAvailableApiList")
            apis = Set(list.first as? [String] ?? [])
            if let url = try await call("startLiveview").first as? String, let u = URL(string: url) {
                stream.start(u) { [weak self] img in
                    Task { @MainActor in self?.frame = img }
                }
            }
            connected = true
            status = "Connected"
            while connected {
                await refresh()
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
        } catch {
            disconnect()
            status = error.localizedDescription
        }
    }

    func disconnect() {
        connected = false
        frame = nil
        stream.stop()
    }

    func refresh() async {
        if let l = try? await call("getAvailableApiList").first as? [String] { apis = Set(l) }
        for i in settings.indices {
            let name = settings[i].id
            if let r = try? await call("getAvailable" + name), r.count > 1 {
                settings[i].current = r[0] as? String ?? ""
                settings[i].options = r[1] as? [String] ?? []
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

    func zoom(_ direction: String, _ pressing: Bool) {
        let previous = zoomTask
        zoomTask = Task {
            await previous?.value   // "stop" must never overtake "start"
            do { try await call("actZoom", [direction, pressing ? "start" : "stop"]) }
            catch { status = error.localizedDescription }
        }
    }

    func shoot() async {
        do {
            try await call("actTakePicture")
            status = "Photo taken"
        } catch let e as NSError where e.code == 40403 {
            _ = try? await call("awaitTakePicture")   // long exposure still running
        } catch { status = error.localizedDescription }
    }

    func toggleMovie() async {
        do {
            try await call(recording ? "stopMovieRec" : "startMovieRec")
            recording.toggle()
        } catch { status = error.localizedDescription }
    }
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
        while buf.count >= 136 {
            let h = [UInt8](buf.prefix(16))
            if h[0] != 0xFF || h[8] != 0x24 || h[9] != 0x35 {
                buf = Data(buf.dropFirst()); continue
            }
            let size = Int(h[12]) << 16 | Int(h[13]) << 8 | Int(h[14])
            let total = 136 + size + Int(h[15])
            if buf.count < total { break }
            if h[1] == 1, let img = UIImage(data: Data(buf.dropFirst(136).prefix(size))) {
                onFrame?(img)
            }
            buf = Data(buf.dropFirst(total))
        }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        buf = Data()
    }
}
