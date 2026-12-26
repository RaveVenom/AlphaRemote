import SwiftUI
import Photos
import ImageIO

/// One camera setting and the values the camera says it allows.
struct Control: Identifiable, Equatable {
    let id: String
    var current: String
    var options: [String]
    var scale: Double   // above 0: values are steps of this size, e.g. 1/3 EV

    static let names = [
        "FNumber": "Aperture", "ShutterSpeed": "Shutter", "IsoSpeedRate": "ISO", "ExposureCompensation": "EV",
        "WhiteBalance": "WB", "SceneMode": "Exposure mode", "FocusMode": "Focus mode", "FlashMode": "Flash",
        "DriveMode": "Drive mode", "BurstDriveSpeed": "Burst speed", "AutoFocusMode": "AF type",
        "FocusAreaMode": "Focus area", "FaceDetectionMode": "Face detection", "MeteringMode": "Metering",
        "AutoExposureLock": "Exposure lock", "AntiHandBlurMode": "SteadyShot", "PictureStorageFormat": "File format",
        "ImageSize": "Image size", "ImageAspectRatio": "Aspect ratio", "ColorMode": "Creative style",
        "DROMode": "Dynamic range (DRO)", "HDRMode": "HDR", "PictureEffect": "Picture effect",
        "FlashCompensation": "Flash EV", "ColorTemperatureForWhiteBalance": "Colour temp",
        "LightBalanceForWhiteBalance": "WB shift: amber / blue", "ColorCompensationForWhiteBalance": "WB shift: green / magenta",
        "LiveviewSize": "Live view size", "ZoomSpeed": "Zoom speed"]

    var name: String { Self.names[id] ?? id }

    func title(_ v: String) -> String {
        if id == "ZoomSpeed", let n = Double(v) {
            let x = n * scale
            return String(format: "%gx", (x * 100).rounded() / 100)
        }
        if scale > 0, let n = Double(v) { return n == 0 ? "0" : String(format: "%+.1f", n * scale) }
        switch id {
        case "FNumber": return "f/" + v
        case "ColorTemperatureForWhiteBalance": return v + "K"
        case "LiveviewSize": return v == "320" ? "Small (faster)" : "Large (sharper)"
        case "ShutterSpeed", "IsoSpeedRate", "ImageAspectRatio": return v
        default:
            return Int(v) != nil ? v
                : v.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

/// Lens state changes often, so it is kept apart from the other controls.
@MainActor
final class Lens: ObservableObject {
    @Published var zoom: Int?
    @Published var focus: Int?
    @Published var af = 0   // 0 idle, 1 searching, 2 focused, 3 failed

    func update(_ d: [String: Any]) {
        let z = (d["zoom"] as? Int).flatMap { $0 >= 0 ? $0 : nil }
        let f = (d["focus"] as? Int).flatMap { $0 >= 0 ? $0 : nil }
        let a = d["af"] as? Int ?? 0
        if z != zoom { zoom = z }
        if f != focus { focus = f }
        if a != af { af = a }
    }
}

struct Shot: Identifiable {
    let id = UUID()
    let file: URL
    let thumb: UIImage
}

@MainActor
final class Camera: ObservableObject {
    @Published var connected = false
    @Published var status = "Join the camera's Wi-Fi"
    @Published var controls: [Control] = []
    @Published var battery: Int?
    @Published var busy = false
    @Published var shots: [Shot] = []
    @Published var lapseLeft: Int?
    @Published var videoInfo = ""
    @Published var movieMode = false
    @Published var switching = false
    @Published var recording = 0   // 0 ready, 1 starting, 2 recording, 3 stopping
    @Published var recSeconds = 0
    private var recError = ""
    private var modeBusy = false
    @Published var tuning = false
    @Published var focusReport = ""
    let feed = Feed()
    let lens = Lens()

    private let base = "http://192.168.122.1:8080"
    private let stream = LiveStream()
    private let link = LensLink()
    private var recBusy = false
    private var loop: Task<Void, Never>?
    private var lastFrame = Date.distantPast
    private var pending: [String: Int] = [:]   // settings being changed: ignore older values from the camera

    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpMaximumConnectionsPerHost = 4
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    init() {
        stream.decoder.onFrame = { [weak self] image, bins in
            guard let self, self.loop != nil else { return }
            self.lastFrame = Date()
            self.feed.show(image, histogram: bins)
        }
        link.onUpdate = { [weak self] d in
            guard let self, self.loop != nil else { return }
            let before = (self.lens.zoom, self.lens.focus)
            self.lens.update(d)
            if before != (self.lens.zoom, self.lens.focus) { self.watchUntil = Date().addingTimeInterval(1) }
            if !self.recBusy && !self.switching { self.updateVideo(d) }
        }
    }

    // MARK: Requests

    @discardableResult
    func call(_ method: String, _ params: [Any] = [], timeout: TimeInterval = 10) async throws -> [Any] {
        var r = URLRequest(url: URL(string: base + "/sony/camera")!, timeoutInterval: timeout)
        r.httpMethod = "POST"
        r.httpBody = try JSONSerialization.data(withJSONObject: ["method": method, "params": params, "id": 1, "version": "1.0"])
        let (data, _) = try await session.data(for: r)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        if let e = json["error"] as? [Any] {
            throw NSError(domain: "Camera", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(e.last ?? "Camera error")"])
        }
        return json["result"] as? [Any] ?? []
    }

    // MARK: Connection

    func start() {
        guard loop == nil else { return }
        status = "Looking for camera…"
        loop = Task {
            var tick = 0
            while !Task.isCancelled {
                if connected { link.keepAlive() }
                if connected && (switching || tuning || Date() < watchUntil) {   // keep the camera free while the lens moves
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    continue
                }
                do {
                    if !connected {
                        try await loadControls()
                        if Task.isCancelled { return }
                        openStream()
                        connected = true
                        status = "Connected"
                        tick = 0
                        videoInfo = (try? await call("getVideoInfo").first as? String) ?? ""
                    }
                    try await loadState()
                    tick += 1
                    if tick % 10 == 0 { try await loadControls() }
                    if Task.isCancelled { return }
                    if Date().timeIntervalSince(lastFrame) > 5 { openStream() }
                } catch {
                    if Task.isCancelled { return }
                    let text = error.localizedDescription
                    status = text.contains("Not supported yet") ? "Install camera app version 19 or newer"
                        : connected ? "Connection lost, reconnecting…" : "Looking for camera… Join its Wi-Fi"
                    connected = false
                    link.stop()
                    stream.stop()
                    feed.clear()
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        link.stop()
        stream.stop()
        feed.clear()
        connected = false
    }

    private func openStream() {
        lastFrame = Date()
        stream.start(URL(string: base + "/liveview")!)
    }

    func overlays(peaking: Bool, zebra: Bool, histogram: Bool) {
        stream.decoder.options(peaking: peaking, zebra: zebra, histogram: histogram)
        if !histogram { feed.histogram = [] }
    }

    private func loadControls() async throws {
        let raw = try await call("getControls").first as? [[String: Any]] ?? []
        let new = raw.compactMap { d -> Control? in
            guard let id = d["id"] as? String, let now = d["current"] as? String, var all = d["options"] as? [String] else { return nil }
            if !all.contains(now) { all.insert(now, at: 0) }
            var c = Control(id: id, current: now, options: all, scale: (d["scale"] as? NSNumber)?.doubleValue ?? 0)
            if pending[id] != nil, let mine = control(id)?.current { c.current = mine }
            return c
        }
        if new != controls { controls = new }
    }

    private func loadState() async throws {
        guard let d = try await call("getState").first as? [String: Any] else { return }
        lens.update(d)
        updateVideo(d)
        if let b = d["battery"] as? Int, b != battery { battery = b }
        for (id, v) in d["values"] as? [String: String] ?? [:] where pending[id] == nil {
            if let i = controls.firstIndex(where: { $0.id == id }), controls[i].current != v { controls[i].current = v }
        }
    }

    // MARK: Settings

    func control(_ id: String) -> Control? { controls.first { $0.id == id } }

    func choose(_ id: String, _ value: String) {
        guard let i = controls.firstIndex(where: { $0.id == id }), controls[i].current != value else { return }
        controls[i].current = value   // show it right away
        let turn = (pending[id] ?? 0) + 1
        pending[id] = turn
        Task {
            var failure: String?
            // Kelvin only counts in the camera's colour temperature mode, so switch to it first
            if id == "ColorTemperatureForWhiteBalance", let wb = control("WhiteBalance"), !wb.current.lowercased().contains("temp"),
               let mode = wb.options.first(where: { $0.lowercased().contains("temp") }) {
                _ = try? await call("setControl", ["WhiteBalance", mode])
            }
            do { try await call("setControl", [id, value], timeout: 20) } catch { failure = error.localizedDescription }
            guard pending[id] == turn else { return }   // a newer choice took over
            pending[id] = nil
            if id == "LiveviewSize" { lastFrame = Date() }
            try? await loadControls()   // show what the camera really accepted
            if let failure { status = failure }
            else if let now = control(id), now.current != value { status = "\(now.name) stayed at \(now.title(now.current))" }
            else { status = "Connected" }
        }
    }

    // MARK: Lens

    var canUseManualFocus: Bool { control("FocusMode")?.options.contains("manual") == true }
    var manualFocus: Bool { control("FocusMode")?.current == "manual" }

    func setManualFocus(_ on: Bool) {
        guard on != manualFocus, let c = control("FocusMode") else { return }
        if on { choose("FocusMode", "manual") }
        else if let af = c.options.contains("auto") ? "auto" : c.options.first(where: { $0 != "manual" }) { choose("FocusMode", af) }
    }

    private var targets: [String: Int] = [:]
    private var sending: Set<String> = []

    /// Sends the spot where the slider was let go. Only the newest target matters.
    func slide(_ method: String, to value: Int) {
        watchLens(5)
        if link.alive { link.send((method == "setZoomPosition" ? "zoomto " : "focusto ") + "\(value)"); return }
        targets[method] = value
        guard !sending.contains(method) else { return }
        sending.insert(method)
        Task {
            while let v = targets.removeValue(forKey: method) {
                do { try await call(method, [v]) } catch { status = error.localizedDescription }
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            sending.remove(method)
        }
    }

    private var watchUntil = Date.distantPast
    private var watching = false

    /// Reads the lens position often, but only while it may be moving.
    private func watchLens(_ seconds: Double) {
        watchUntil = max(watchUntil, Date().addingTimeInterval(seconds))
        guard !watching else { return }
        watching = true
        Task {
            while Date() < watchUntil {
                if link.alive { try? await Task.sleep(nanoseconds: 200_000_000); continue }   // news arrives by itself
                let before = (lens.zoom, lens.focus)
                if let d = try? await call("getLens", timeout: 3).first as? [String: Any] { lens.update(d) }
                if before != (lens.zoom, lens.focus) { watchUntil = max(watchUntil, Date().addingTimeInterval(1.5)) }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            watching = false
        }
    }

    private var buttons: Task<Void, Never>?

    /// Runs button presses in order, so "stop" never overtakes "start".
    private func queue(_ method: String, _ params: [Any] = []) {
        let previous = buttons
        buttons = Task {
            await previous?.value
            do { try await call(method, params) } catch { status = error.localizedDescription }
        }
    }

    func zoom(_ direction: String, _ pressing: Bool) {
        if link.alive { link.send("zoom " + (pressing ? direction : "stop")) }
        else { queue("actZoom", [direction, pressing ? "start" : "stop"]) }
        watchLens(pressing ? 8 : 1)
    }

    func focusDrive(_ direction: String, _ pressing: Bool) {
        if link.alive { link.send("focus " + (pressing ? direction : "stop")) }
        else { queue("actFocusDrive", [direction, pressing ? "start" : "stop"]) }
        watchLens(pressing ? 8 : 1)
    }

    func autoFocus(_ pressing: Bool) {
        queue(pressing ? "actHalfPressShutter" : "cancelHalfPressShutter")
        watchLens(pressing ? 5 : 1)
    }

    /// Autofocuses, then returns to manual focus. Much quicker than stepping a long way.
    func autoFocusInManual() {
        guard connected, manualFocus, !tuning, let c = control("FocusMode"), c.options.contains("auto") else { return }
        tuning = true
        status = "Autofocusing…"
        Task {
            var message = "Couldn't autofocus"
            do {
                try await call("setControl", ["FocusMode", "auto"])
                try await call("actHalfPressShutter")
                for _ in 0..<25 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    if let d = try? await call("getLens", timeout: 2).first as? [String: Any] { lens.update(d) }
                    if lens.af != 1 { break }
                }
                if lens.af == 2 { message = "Focused, now fine-tune" }
            } catch { message = error.localizedDescription }
            _ = try? await call("cancelHalfPressShutter")
            do { try await call("setControl", ["FocusMode", "manual"]) } catch { message = "Couldn't return to MF" }
            try? await loadControls()
            status = message
            tuning = false
        }
    }

    private var focusTask: Task<Void, Never>?

    /// Focuses, shows the result briefly, then lets go.
    func focusOnce() {
        guard connected else { return }
        focusTask?.cancel()
        autoFocus(true)
        focusTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if Task.isCancelled { return }
            autoFocus(false)
        }
    }

    func burst(_ pressing: Bool) { queue("actBurst", [pressing ? "start" : "stop"]) }

    // MARK: Video

    private func updateVideo(_ d: [String: Any]) {
        let movie = d["movie"] as? Bool ?? false, rec = d["rec"] as? Int ?? 0
        let seconds = d["recSeconds"] as? Int ?? 0, problem = d["recError"] as? String ?? ""
        modeBusy = d["modeBusy"] as? Bool ?? false
        if movie != movieMode { movieMode = movie }
        if rec != recording { recording = rec }
        if seconds != recSeconds { recSeconds = seconds }
        if problem != recError {
            recError = problem
            if !problem.isEmpty { status = problem }
        }
    }

    func setMovieMode(_ on: Bool) {
        guard connected, !switching, recording == 0, on != movieMode else { return }
        switching = true
        status = on ? "Switching to video…" : "Switching to photo…"
        Task {
            var failure: String?
            stream.stop()
            feed.clear()
            do { try await call("setShootMode", [on ? "movie" : "still"], timeout: 25) } catch { failure = error.localizedDescription }
            modeBusy = failure == nil
            for _ in 0..<50 where modeBusy {   // the camera finishes the change a little later
                try? await Task.sleep(nanoseconds: 300_000_000)
                if let d = try? await call("getLens", timeout: 3).first as? [String: Any] { updateVideo(d) }
            }
            if failure == nil && !recError.isEmpty { failure = recError }
            try? await loadState()
            try? await loadControls()
            if connected { openStream() }
            status = failure ?? "Connected"
            switching = false
        }
    }

    func tuneFocus() {
        guard connected, manualFocus, !tuning else { return }
        tuning = true
        focusReport = "Testing… the lens will move for about 12 seconds"
        Task {
            do { focusReport = try await call("tuneFocus", timeout: 40).first as? String ?? "No result" }
            catch { focusReport = error.localizedDescription }
            tuning = false
        }
    }

    func toggleRecord() {
        guard connected, movieMode, !switching, recording == 0 || recording == 2 else { return }
        let start = recording == 0
        recording = start ? 1 : 3
        recBusy = true
        Task {
            defer { recBusy = false }
            var failure: String?
            do { try await call("actRecord", [start ? "start" : "stop"], timeout: 15) } catch { failure = error.localizedDescription }
            for _ in 0..<40 {
                if let d = try? await call("getLens", timeout: 3).first as? [String: Any] { updateVideo(d) }
                if recording == 0 || recording == 2 { break }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            if let failure { status = failure }
            else if recError.isEmpty { status = recording == 2 ? "Recording" : "Recording stopped" }
        }
    }

    // MARK: Photos

    func shoot(focusFirst: Bool, save: Bool) async {
        guard !busy, connected, !movieMode else { return }
        busy = true
        defer { busy = false }
        do {
            if focusFirst {
                try await call("actHalfPressShutter")
                for _ in 0..<15 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    if let d = try? await call("getLens", timeout: 2).first as? [String: Any] { lens.update(d) }
                    if lens.af != 1 { break }
                }
            }
            defer { if focusFirst { queue("cancelHalfPressShutter") } }
            let result = try await call("actTakePicture", timeout: 45)
            guard let link = (result.first as? [String])?.first, let url = URL(string: link) else {
                status = "Shutter sent, but the camera returned no JPEG"
                return
            }
            status = "Copying photo…"
            let (data, _) = try await session.data(from: url)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("photo-\(UUID().uuidString).jpg")
            try data.write(to: file)
            guard let thumb = Self.preview(file, 400) else { status = "The photo didn't copy correctly"; return }
            shots.insert(Shot(file: file, thumb: thumb), at: 0)
            status = "Photo taken"
            if save { await self.save(file) }
        } catch { status = error.localizedDescription }
    }

    func save(_ file: URL) async {
        let allowed = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard allowed == .authorized || allowed == .limited else { status = "Allow Photos access in Settings to save"; return }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: file, options: nil)
            }
            status = "Saved to Photos"
        } catch { status = "Couldn't save: \(error.localizedDescription)" }
    }

    /// Smaller copy for the screen, so full-size photos don't fill the memory.
    nonisolated static func preview(_ file: URL, _ size: Int) -> UIImage? {
        guard let s = CGImageSourceCreateWithURL(file as CFURL, nil),
              let i = CGImageSourceCreateThumbnailAtIndex(s, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: size] as CFDictionary) else { return nil }
        return UIImage(cgImage: i)
    }

    // MARK: Interval timer

    private var lapse: Task<Void, Never>?

    func startLapse(every seconds: Int, count: Int, focusFirst: Bool, save: Bool) {
        stopLapse()
        lapseLeft = count
        lapse = Task {
            for n in 0..<count {
                let began = Date()
                await shoot(focusFirst: focusFirst, save: save)
                if Task.isCancelled { return }
                lapseLeft = count - n - 1
                if n == count - 1 { break }
                let wait = max(0, Double(seconds) - Date().timeIntervalSince(began))
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                if Task.isCancelled { return }
            }
            lapseLeft = nil
            lapse = nil
        }
    }

    func stopLapse() {
        lapse?.cancel()
        lapse = nil
        lapseLeft = nil
    }
}
