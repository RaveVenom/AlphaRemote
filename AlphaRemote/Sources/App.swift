import SwiftUI

@main
struct AlphaRemoteApp: App {
    var body: some Scene { WindowGroup { RemoteView().preferredColorScheme(.dark).tint(.orange) } }
}

struct RemoteView: View {
    @StateObject private var cam = Camera()
    @Environment(\.scenePhase) private var phase
    @AppStorage("delay") private var delay = 0
    @AppStorage("grid") private var grid = false
    @AppStorage("save") private var save = true
    @AppStorage("focusFirst") private var focusFirst = false
    @AppStorage("peaking") private var peaking = false
    @AppStorage("zebra") private var zebra = false
    @AppStorage("histogram") private var histogram = false
    @State private var selected = "IsoSpeedRate"
    @State private var countdown: Task<Void, Never>?
    @State private var secondsLeft = 0
    @State private var showSettings = false
    @State private var showGallery = false
    @State private var warnVideo = false
    @AppStorage("videoWarned") private var videoWarned = false

    private let main = ["FNumber", "ShutterSpeed", "IsoSpeedRate", "ExposureCompensation",
                        "WhiteBalance", "ColorTemperatureForWhiteBalance", "FlashMode", "FlashCompensation"]

    var body: some View {
        GeometryReader { g in
            if g.size.width > g.size.height {
                HStack(spacing: 8) {
                    VStack(spacing: 6) { topBar; live }
                    ScrollView(showsIndicators: false) { panel }.frame(width: 310)
                }.padding(.horizontal, 8)
            } else {
                VStack(spacing: 10) {
                    topBar.padding(.horizontal)
                    live
                    ScrollView(showsIndicators: false) { panel.padding(.horizontal) }
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .onChange(of: phase, initial: true) { _, now in
            if now == .active {
                UIApplication.shared.isIdleTimerDisabled = true
                applyOverlays()
                cam.start()
            } else if now == .background {
                countdown?.cancel(); countdown = nil; secondsLeft = 0
                cam.stopLapse()
                cam.stop()
            }
        }
        .onChange(of: [peaking, zebra, histogram]) { _, _ in applyOverlays() }
        .sheet(isPresented: $showSettings) { SettingsView(cam: cam, main: main) }
        .alert("Video is experimental", isPresented: $warnVideo) {
            Button("Use Video") { videoWarned = true; cam.setMovieMode(true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It writes to the memory card. Use a spare card, or back up your photos first.")
        }
        .sheet(isPresented: $showGallery) { GalleryView(cam: cam) }
    }

    private func applyOverlays() { cam.overlays(peaking: peaking, zebra: zebra, histogram: histogram) }

    private var topBar: some View {
        HStack(spacing: 10) {
            Circle().fill(cam.connected ? .green : .orange).frame(width: 8, height: 8)
            Text(cam.status).lineLimit(1)
            if cam.recording == 2 {
                Text(String(format: "● %d:%02d", cam.recSeconds / 60, cam.recSeconds % 60)).bold().foregroundStyle(.red)
            }
            Spacer()
            FPSLabel(feed: cam.feed)
            if let b = cam.battery { Label("\(b)%", systemImage: b > 20 ? "battery.75percent" : "battery.25percent") }
        }
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }

    private var live: some View {
        LiveView(cam: cam, feed: cam.feed, lens: cam.lens, grid: grid, secondsLeft: secondsLeft,
                 videoWait: cam.movieMode && !cam.switching)
    }

    private var panel: some View {
        VStack(spacing: 14) {
            settingChips
            if let c = cam.control(selected) {
                Dial(control: c) { cam.choose(c.id, $0) }.id(c.id)
            }
            Picker("Mode", selection: Binding(get: { cam.movieMode }, set: { on in
                if on && !videoWarned { warnVideo = true } else { cam.setMovieMode(on) }
            })) {
                Text("Photo").tag(false)
                Text("Video").tag(true)
            }
            .pickerStyle(.segmented).disabled(cam.switching || cam.recording != 0)
            shutterRow
            LensRow(lens: cam.lens, value: \.zoom, name: "Zoom", low: "minus.magnifyingglass", high: "plus.magnifyingglass",
                    hold: { cam.zoom($0 ? "in" : "out", $1) }, move: { cam.slide("setZoomPosition", to: $0) })
            if let z = cam.control("ZoomSpeed") { SpeedRow(control: z) { cam.choose(z.id, $0) } }
            focusControls
            HStack(spacing: 8) {
                toggle("Grid", "grid", $grid)
                toggle("Peaking", "camera.metering.spot", $peaking)
                toggle("Zebra", "circle.lefthalf.striped.horizontal", $zebra)
                toggle("Histogram", "chart.bar.fill", $histogram)
            }
        }
        .padding(.vertical, 6)
        .disabled(!cam.connected)
        .opacity(cam.connected ? 1 : 0.45)
    }

    private var focusControls: some View {
        VStack(spacing: 8) {
            Picker("Focus", selection: Binding(get: { cam.manualFocus }, set: { cam.setManualFocus($0) })) {
                Text("Auto focus (AF)").tag(false)
                Text("Manual focus (MF)").tag(true)
            }
            .pickerStyle(.segmented).disabled(!cam.canUseManualFocus)
            if cam.manualFocus {
                Button { cam.autoFocusInManual() } label: {
                    Label("Autofocus once, stay in MF", systemImage: "scope").font(.footnote).frame(maxWidth: .infinity)
                }.buttonStyle(.bordered).disabled(cam.tuning)
                LensRow(lens: cam.lens, value: \.focus, name: "Focus", low: "person.fill", high: "mountain.2.fill",
                        hold: { cam.focusDrive($0 ? "far" : "near", $1) }, move: { cam.slide("setFocusPosition", to: $0) })
            } else if cam.connected && !cam.canUseManualFocus {
                Text("The camera isn't offering manual focus. Check the lens for an AF/MF switch.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var settingChips: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
            ForEach(main, id: \.self) { id in
                if let c = cam.control(id) {
                    Button { selected = id } label: {
                        VStack(spacing: 2) {
                            Text(c.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
                            Text(c.title(c.current)).font(.footnote.bold().monospacedDigit())
                                .lineLimit(1).minimumScaleFactor(0.6)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                        .background(selected == id ? Color.orange.opacity(0.3) : Color.white.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private var shutterRow: some View {
        HStack {
            Button { showGallery = true } label: {
                Group {
                    if let s = cam.shots.first { Image(uiImage: s.thumb).resizable().scaledToFill() }
                    else { Image(systemName: "photo.on.rectangle").foregroundStyle(.secondary) }
                }
                .frame(width: 50, height: 50).background(.white.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            Spacer()
            HoldButton(action: { cam.autoFocus($0) }) { Text("AF").bold().frame(width: 50, height: 50) }
            Spacer()
            Button(action: press) {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 76, height: 76)
                    RoundedRectangle(cornerRadius: cam.recording == 2 ? 6 : 32)
                        .fill(cam.movieMode || countdown != nil ? Color.red : Color.white)
                        .frame(width: cam.recording == 2 ? 32 : 64, height: cam.recording == 2 ? 32 : 64)
                    if cam.busy || cam.switching || cam.recording == 1 || cam.recording == 3 { ProgressView().tint(.black) }
                }
            }
            .buttonStyle(ShutterStyle())
            .sensoryFeedback(.impact, trigger: cam.busy) { _, now in now }
            Spacer()
            if cam.control("DriveMode")?.current.lowercased().contains("burst") == true {
                HoldButton(action: { cam.burst($0) }) {
                    Image(systemName: "square.stack.3d.down.right.fill").frame(width: 50, height: 50)
                }
            } else {
                Menu {
                    Picker("Self-timer", selection: $delay) {
                        Text("No timer").tag(0); Text("2 seconds").tag(2); Text("5 seconds").tag(5); Text("10 seconds").tag(10)
                    }
                } label: {
                    VStack(spacing: 1) {
                        Image(systemName: "timer")
                        if delay > 0 { Text("\(delay)s").font(.caption2) }
                    }.frame(width: 50, height: 50).background(.white.opacity(0.08), in: Circle())
                }
            }
            Spacer()
            Button { showSettings = true } label: {
                Image(systemName: "slider.horizontal.3").frame(width: 50, height: 50)
                    .background(.white.opacity(0.08), in: Circle())
            }
        }
    }

    private func toggle(_ name: String, _ icon: String, _ on: Binding<Bool>) -> some View {
        Button { on.wrappedValue.toggle() } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                Text(name).font(.caption2)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 8)
            .foregroundStyle(on.wrappedValue ? Color.orange : Color.secondary)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain)
    }

    private func press() {
        if cam.movieMode { cam.toggleRecord(); return }
        if let t = countdown { t.cancel(); countdown = nil; secondsLeft = 0; return }
        if delay == 0 { Task { await cam.shoot(focusFirst: focusFirst, save: save) }; return }
        countdown = Task {
            secondsLeft = delay
            while secondsLeft > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                secondsLeft -= 1
            }
            countdown = nil
            await cam.shoot(focusFirst: focusFirst, save: save)
        }
    }
}

struct ShutterStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct FPSLabel: View {
    @ObservedObject var feed: Feed
    var body: some View { if feed.hasImage { Text("\(feed.fps) fps") } }
}

// MARK: Live view

struct LiveView: View {
    let cam: Camera
    @ObservedObject var feed: Feed
    @ObservedObject var lens: Lens
    let grid: Bool
    let secondsLeft: Int
    let videoWait: Bool
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset = CGSize.zero
    @State private var baseOffset = CGSize.zero

    var body: some View {
        GeometryReader { g in
            ZStack {
                Color(white: 0.06)
                LiveImage(feed: feed).scaleEffect(scale).offset(offset)
                if !feed.hasImage {
                    if videoWait {
                        Text("Waiting for live view.\nIf nothing appears, use the camera's screen.")
                            .font(.footnote).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    } else { ProgressView() }
                }
                if grid { GridLines().stroke(.white.opacity(0.4), lineWidth: 1).allowsHitTesting(false) }
                if lens.af > 0 {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(lens.af == 2 ? Color.green : lens.af == 3 ? Color.red : Color.white, lineWidth: 2)
                        .frame(width: 70, height: 50)
                }
                if secondsLeft > 0 { Text("\(secondsLeft)").font(.system(size: 90, weight: .bold)).shadow(radius: 4) }
                VStack {
                    HStack {
                        Spacer()
                        if scale > 1 { Text(String(format: "%.1f×", Double(scale))).font(.caption.bold()).padding(6).background(.black.opacity(0.5), in: Capsule()) }
                    }
                    Spacer()
                    HStack {
                        if !feed.histogram.isEmpty {
                            Histogram(bins: feed.histogram).fill(.white.opacity(0.8)).frame(width: 110, height: 46)
                                .padding(4).background(.black.opacity(0.45))
                        }
                        Spacer()
                    }
                }.padding(8).allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { withAnimation(.snappy) { zoom(scale > 1 ? 1 : 3, g.size); baseScale = scale; baseOffset = offset } }
            .onTapGesture { cam.focusOnce() }
            .gesture(
                MagnifyGesture()
                    .onChanged { zoom(baseScale * $0.magnification, g.size) }
                    .onEnded { _ in baseScale = scale; baseOffset = offset }
                    .simultaneously(with: DragGesture()
                        .onChanged { v in
                            guard scale > 1 else { return }
                            offset = limit(CGSize(width: baseOffset.width + v.translation.width,
                                                  height: baseOffset.height + v.translation.height), g.size)
                        }
                        .onEnded { _ in baseOffset = offset })
            )
        }
        .aspectRatio(3 / 2, contentMode: .fit)
        .clipped()
    }

    private func zoom(_ s: CGFloat, _ size: CGSize) {
        scale = min(max(s, 1), 6)
        offset = limit(offset, size)
    }

    private func limit(_ o: CGSize, _ size: CGSize) -> CGSize {
        let x = size.width * (scale - 1) / 2, y = size.height * (scale - 1) / 2
        return CGSize(width: min(max(o.width, -x), x), height: min(max(o.height, -y), y))
    }
}

struct GridLines: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        for i in 1...2 {
            let x = r.width * CGFloat(i) / 3, y = r.height * CGFloat(i) / 3
            p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: r.height))
            p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: r.width, y: y))
        }
        return p
    }
}

struct Histogram: Shape {
    let bins: [Float]
    func path(in r: CGRect) -> Path {
        var p = Path()
        let w = r.width / CGFloat(max(bins.count, 1))
        for (i, b) in bins.enumerated() {
            let h = r.height * CGFloat(b)
            p.addRect(CGRect(x: CGFloat(i) * w, y: r.height - h, width: w, height: h))
        }
        return p
    }
}

// MARK: Controls

/// Swipe or tap to pick a value. It is sent once, when the dial settles.
struct Dial: View {
    let control: Control
    let pick: (String) -> Void
    @State private var position: CGFloat
    @State private var start: CGFloat?
    @GestureState private var touching = false
    private let width: CGFloat = 72

    init(control: Control, pick: @escaping (String) -> Void) {
        self.control = control
        self.pick = pick
        _position = State(initialValue: CGFloat(control.options.firstIndex(of: control.current) ?? 0))
    }

    var body: some View {
        GeometryReader { g in
            ZStack {
                ForEach(Array(control.options.enumerated()), id: \.offset) { i, v in
                    item(i, v, in: g.size)
                }
                Image(systemName: "triangle.fill").font(.system(size: 7)).foregroundStyle(.orange)
                    .position(x: g.size.width / 2, y: g.size.height - 5)
            }
            .contentShape(Rectangle())
            .onTapGesture { p in tap(p, in: g.size) }
            .gesture(drag)
        }
        .frame(height: 52)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .clipped()
        .sensoryFeedback(.selection, trigger: Int(position.rounded()))
        .onChange(of: touching) { _, now in if !now, start != nil { settle(position) } }
        .onChange(of: control) { _, c in
            guard start == nil else { return }
            withAnimation(.snappy) { position = CGFloat(c.options.firstIndex(of: c.current) ?? 0) }
        }
    }

    private func item(_ i: Int, _ v: String, in size: CGSize) -> some View {
        let offset: CGFloat = CGFloat(i) - position
        let away: CGFloat = abs(offset)
        let selected: Bool = away < 0.5
        let weight: Font.Weight = selected ? .bold : .regular
        let color: Color = selected ? .orange : .white
        let fade: Double = max(0.15, 1.0 - Double(away) * 0.25)
        let x: CGFloat = size.width / 2 + offset * width
        let y: CGFloat = size.height / 2
        return Text(control.title(v))
            .font(.callout.monospacedDigit().weight(weight))
            .foregroundStyle(color)
            .lineLimit(1).minimumScaleFactor(0.6)
            .opacity(fade)
            .frame(width: width - 6)
            .position(x: x, y: y)
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 6)
            .updating($touching) { _, s, _ in s = true }
            .onChanged { v in
                if start == nil { start = position }
                let from: CGFloat = start ?? position
                position = clamp(from - v.translation.width / width)
            }
            .onEnded { v in
                let from: CGFloat = start ?? position
                settle(from - v.predictedEndTranslation.width / width)
            }
    }

    private func tap(_ p: CGPoint, in size: CGSize) {
        let moved: CGFloat = (p.x - size.width / 2) / width
        settle(position + moved)
    }

    private func clamp(_ v: CGFloat) -> CGFloat { min(max(v, 0), CGFloat(max(control.options.count - 1, 0))) }

    private func settle(_ v: CGFloat) {
        start = nil
        let i = Int(clamp(v).rounded())
        withAnimation(.snappy) { position = CGFloat(i) }
        if control.options.indices.contains(i) { pick(control.options[i]) }
    }
}

/// Acts while held. Also releases if iOS cancels the touch.
struct HoldButton<Content: View>: View {
    let action: (Bool) -> Void
    @ViewBuilder let label: () -> Content
    @State private var down = false

    var body: some View {
        label()
            .background(down ? Color.orange.opacity(0.6) : Color.white.opacity(0.08), in: Circle())
            .overlay(TouchCatcher(change: touch))
            .onDisappear { touch(false) }
            .sensoryFeedback(.impact(weight: .light), trigger: down) { _, now in now }
    }

    private func touch(_ now: Bool) {
        guard now != down else { return }
        down = now
        action(now)
    }
}

/// Picks any speed the lens has. Sent when you let go.
struct SpeedRow: View {
    let control: Control
    let pick: (String) -> Void
    @State private var index: Double

    init(control: Control, pick: @escaping (String) -> Void) {
        self.control = control
        self.pick = pick
        _index = State(initialValue: Self.position(control))
    }

    private static func position(_ c: Control) -> Double { Double(c.options.firstIndex(of: c.current) ?? 0) }

    private var value: String {
        let i = Int(index.rounded())
        return control.options.indices.contains(i) ? control.options[i] : control.current
    }

    var body: some View {
        HStack(spacing: 10) {
            Text("Zoom speed").font(.caption2).foregroundStyle(.secondary)
            Slider(value: $index, in: 0...Double(max(control.options.count - 1, 1)), step: 1,
                   onEditingChanged: { editing in if !editing { pick(value) } })
            Text(control.title(value)).font(.footnote.bold().monospacedDigit()).frame(width: 50, alignment: .trailing)
        }
        .sensoryFeedback(.selection, trigger: index)
        .onChange(of: control) { _, c in index = Self.position(c) }
    }
}
/// Drag and let go: the lens makes one smooth move there. The slider stays put until the lens has stopped.
struct LensRow: View {
    @ObservedObject var lens: Lens
    let value: KeyPath<Lens, Int?>
    let name: String
    let low: String
    let high: String
    let hold: (Bool, Bool) -> Void   // (towards high, pressing)
    let move: (Int) -> Void
    @State private var shown = 0.0
    @State private var dragging = false
    @State private var target: Int?   // where the lens was told to go

    private struct Wait: Equatable { let target: Int?; let actual: Int? }
    private var actual: Int? { lens[keyPath: value] }

    private var label: String {
        let now = actual.map { "\($0)%" } ?? "position unknown until it moves"
        if dragging { return now + " → \(Int(shown.rounded()))%" }
        if let target { return now + " → \(target)%" }
        return now
    }

    var body: some View {
        HStack(spacing: 10) {
            HoldButton(action: { press(false, $0) }) { Image(systemName: low).frame(width: 46, height: 46) }
            VStack(spacing: 0) {
                HStack {
                    Text(name)
                    Spacer()
                    Text(label)
                }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                Slider(value: $shown, in: 0...100, onEditingChanged: { editing in
                    dragging = editing
                    if editing { target = nil; return }
                    let t = Int(shown.rounded())
                    target = t
                    move(t)
                })
            }
            HoldButton(action: { press(true, $0) }) { Image(systemName: high).frame(width: 46, height: 46) }
        }
        .onAppear { follow() }
        .onChange(of: actual) { _, _ in if target == nil { follow() } }
        .task(id: Wait(target: target, actual: actual)) {   // restarts whenever the lens moves
            guard target != nil else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { return }
            target = nil
            if let actual, abs(Double(actual) - shown) > 3 { follow() }
        }
    }

    private func press(_ towardsHigh: Bool, _ down: Bool) {
        target = nil
        hold(towardsHigh, down)
    }

    private func follow() {
        guard !dragging, let actual else { return }
        withAnimation(.linear(duration: 0.25)) { shown = Double(actual) }
    }
}
// MARK: Sheets

struct SettingsView: View {
    @ObservedObject var cam: Camera
    let main: [String]
    @Environment(\.dismiss) private var dismiss
    @AppStorage("save") private var save = true
    @AppStorage("focusFirst") private var focusFirst = false
    @AppStorage("interval") private var interval = 5
    @AppStorage("shots") private var shots = 10

    private let groups: [(String, [String])] = [
        ("Shooting", ["SceneMode", "DriveMode", "BurstDriveSpeed", "MeteringMode", "AutoExposureLock", "AntiHandBlurMode"]),
        ("Focus", ["FocusMode", "AutoFocusMode", "FocusAreaMode", "FaceDetectionMode"]),
        ("White balance", ["LightBalanceForWhiteBalance", "ColorCompensationForWhiteBalance"]),
        ("Look", ["ColorMode", "Contrast", "Saturation", "Sharpness", "DROMode", "HDRMode", "PictureEffect"]),
        ("Files", ["PictureStorageFormat", "ImageSize", "ImageAspectRatio"]),
        ("Live view", ["LiveviewSize"])]

    var body: some View {
        NavigationStack {
            Form {
                Section("iPhone") {
                    Toggle("Save photos to iPhone", isOn: $save)
                    Toggle("Autofocus before each photo", isOn: $focusFirst)
                }
                Section("Interval timer") {
                    Stepper("Every \(interval) s", value: $interval, in: 2...3600)
                    Stepper("\(shots) photos", value: $shots, in: 2...999)
                    if let left = cam.lapseLeft {
                        Button("Stop (\(left) left)", role: .destructive) { cam.stopLapse() }
                    } else {
                        Button("Start") { cam.startLapse(every: interval, count: shots, focusFirst: focusFirst, save: save) }
                            .disabled(!cam.connected)
                    }
                }
                ForEach(groups, id: \.0) { group in
                    let items = group.1.compactMap { cam.control($0) }
                    if !items.isEmpty {
                        Section {
                            ForEach(items) { c in
                                Picker(c.name, selection: Binding(get: { c.current }, set: { cam.choose(c.id, $0) })) {
                                    ForEach(c.options, id: \.self) { Text(c.title($0)).tag($0) }
                                }
                            }
                        } header: { Text(group.0) } footer: {
                            if group.0 == "Files" { Text("These change new photos and may stay set after you close the app.") }
                        }
                    }
                }
                Section {
                    Button(cam.tuning ? "Testing…" : "Find fastest focus speed") { cam.tuneFocus() }
                        .disabled(!cam.manualFocus || cam.tuning)
                    if !cam.focusReport.isEmpty { Text(cam.focusReport).font(.footnote.monospaced()).textSelection(.enabled) }
                } header: { Text("Focus motor") } footer: { Text("Switch to MF first. The lens moves back and forth, and the fastest timing is saved on the camera.") }
                if !cam.videoInfo.isEmpty {
                    Section { Text(cam.videoInfo).font(.footnote.monospaced()).textSelection(.enabled) }
                        header: { Text("Video check") }
                        footer: { Text("Video is experimental. This shows what the camera supports.") }
                }
                Section("Status") { Text(cam.status).foregroundStyle(.secondary) }
            }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

struct GalleryView: View {
    @ObservedObject var cam: Camera
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 4)], spacing: 4) {
                    ForEach(cam.shots) { s in
                        NavigationLink { PhotoView(cam: cam, shot: s) } label: {
                            Color.clear.aspectRatio(1, contentMode: .fit)
                                .overlay { Image(uiImage: s.thumb).resizable().scaledToFill() }
                                .clipped()
                        }
                    }
                }
            }
            .overlay { if cam.shots.isEmpty { ContentUnavailableView("No photos yet", systemImage: "photo", description: Text("Photos you take with this app appear here.")) } }
            .navigationTitle("This session").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

struct PhotoView: View {
    let cam: Camera
    let shot: Shot
    @State private var image: UIImage?

    var body: some View {
        Image(uiImage: image ?? shot.thumb).resizable().scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
            .task {
                let file = shot.file
                image = await Task.detached { Camera.preview(file, 2400) }.value
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { Task { await cam.save(shot.file) } } label: { Image(systemName: "square.and.arrow.down") }
                    ShareLink(item: shot.file)
                }
            }
    }
}
