import SwiftUI

@main
struct AlphaRemoteApp: App {
    var body: some Scene { WindowGroup { RemoteView().preferredColorScheme(.dark) } }
}

struct RemoteView: View {
    @StateObject private var cam = Camera()
    @AppStorage("interval") private var interval = 5
    @AppStorage("shots") private var shots = 10
    @AppStorage("delay") private var delay = 0
    @AppStorage("grid") private var grid = false
    @AppStorage("save") private var save = true
    @State private var countdown: Task<Void, Never>?
    @State private var secondsLeft = 0
    @State private var lapse: Task<Void, Never>?

    var body: some View {
        GeometryReader { g in
            if g.size.width > g.size.height {
                HStack(spacing: 12) {
                    liveView.frame(maxWidth: .infinity, maxHeight: .infinity)
                    ScrollView { panel }.frame(width: 280)
                }
            } else {
                ScrollView { VStack(spacing: 16) { liveView; panel }.padding() }
            }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
    }

    var panel: some View {
        VStack(spacing: 16) {
            Text(cam.status).font(.footnote).foregroundStyle(.secondary)
            if cam.connected { controls } else {
                Button("Connect") { Task { await cam.connect() } }.buttonStyle(.borderedProminent)
            }
        }
    }

    func press() {
        if let t = countdown { t.cancel(); countdown = nil; secondsLeft = 0; return }
        countdown = Task {
            secondsLeft = delay
            while secondsLeft > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                secondsLeft -= 1
            }
            await cam.shoot()
            countdown = nil
        }
    }

    @ViewBuilder
    func dial(_ i: Int) -> some View {
        let s = cam.settings[i]
        VStack(alignment: .leading, spacing: 6) {
            Text(s.options.isEmpty ? "\(s.label): not available now" : s.label)
                .font(.caption).foregroundStyle(.secondary)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(s.options, id: \.self) { o in
                            Button(o) { cam.choose(i, o) }
                                .buttonStyle(.bordered)
                                .tint(o == s.current ? .yellow : .gray)
                                .id(o)
                        }
                    }
                }
                .onAppear { proxy.scrollTo(s.current, anchor: .center) }
                .onChange(of: s.current) { _, v in withAnimation { proxy.scrollTo(v, anchor: .center) } }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    var hud: some View {
        VStack {
            HStack {
                Label(cam.battery, systemImage: "battery.100")
                Spacer()
                if let z = cam.zoomLevel, z >= 0 { Text("Zoom \(z)%") }
                Spacer()
                if let n = cam.shotsLeft { Text("\(n) shots left") }
            }
            Spacer()
            HStack(spacing: 14) {
                ForEach(cam.settings.filter { !$0.options.isEmpty && $0.id != "FlashMode" }) { s in
                    Text(s.id == "FNumber" ? "f/\(s.current)" : s.id == "IsoSpeedRate" ? "ISO \(s.current)" : s.current)
                }
                if cam.recording { Text("● REC").foregroundStyle(.red) }
            }
        }
        .font(.caption.monospacedDigit()).foregroundStyle(.white)
        .shadow(color: .black, radius: 2).padding(6).allowsHitTesting(false)
    }

    func holdButton(_ title: String, _ action: @escaping (Bool) -> Void) -> some View {
        Text(title).font(.footnote.bold()).padding(.vertical, 12).frame(maxWidth: .infinity)
            .background(.blue.opacity(0.35), in: Capsule())
            .onLongPressGesture(minimumDuration: 600, maximumDistance: 80, perform: {},
                                onPressingChanged: action)
    }

    var gridLines: some View {
        GeometryReader { g in
            Path { p in
                for i in 1...2 {
                    let x = g.size.width * CGFloat(i) / 3, y = g.size.height * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: g.size.height))
                    p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: g.size.width, y: y))
                }
            }.stroke(.white.opacity(0.5), lineWidth: 1)
        }.allowsHitTesting(false)
    }

    var liveView: some View {
        ZStack {
            Color.black
            LiveImage(feed: cam.feed) { f in
                Image(uiImage: f).resizable().scaledToFit()
                    .overlay(GeometryReader { g in
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture { p in
                                cam.run("setTouchAFPosition",
                                        [Double(p.x / g.size.width * 100), Double(p.y / g.size.height * 100)])
                            }
                    })
                    .overlay { if grid { gridLines } }
            }
            if secondsLeft > 0 { Text("\(secondsLeft)").font(.system(size: 90, weight: .bold)) }
            if cam.connected { hud }
        }.aspectRatio(3 / 2, contentMode: .fit)
    }

    func zoomButton(_ title: String, _ direction: String) -> some View {
        Text(title).font(.title2.bold()).padding(14)
            .background(.gray.opacity(0.3), in: Capsule())
            .onLongPressGesture(minimumDuration: 600, maximumDistance: 80, perform: {},
                                onPressingChanged: { cam.zoom(direction, $0) })
    }

    var controls: some View {
        VStack(spacing: 16) {
            HStack(spacing: 30) {
                Button { press() } label: {
                    Image(systemName: "circle.inset.filled").font(.system(size: 72))
                }
            }
            Button(cam.recording ? "Stop video" : "Record video") { Task { await cam.toggleMovie() } }
                .tint(.red).buttonStyle(.bordered)

            HStack(spacing: 10) {
                zoomButton("W −", "out")
                LensSlider(position: cam.zoomLevel) { cam.slide("setZoomPosition", to: $0) }
                zoomButton("T +", "in")
            }
            HStack(spacing: 10) {
                holdButton("Near") { cam.focusDrive("near", $0) }.frame(width: 70)
                LensSlider(position: cam.focusLevel) { cam.slide("setFocusPosition", to: $0) }
                holdButton("Far") { cam.focusDrive("far", $0) }.frame(width: 70)
            }
            holdButton("Auto focus") { cam.focus($0) }
            ForEach(cam.settings.indices, id: \.self) { i in
                dial(i)
            }
            if cam.evRange.lowerBound < cam.evRange.upperBound {
                Stepper("Exposure comp: \(String(format: "%+.1f", Double(cam.ev) / 3))",
                        value: Binding(get: { cam.ev }, set: { cam.ev = $0; cam.run("setExposureCompensation", [$0]) }),
                        in: cam.evRange)
            }
            Picker("Self-timer", selection: $delay) {
                Text("No timer").tag(0); Text("2s").tag(2); Text("10s").tag(10)
            }.pickerStyle(.segmented)
            Toggle("Grid lines", isOn: $grid)
            Toggle("Save photos to iPhone", isOn: $save)
            Divider()
            Stepper("Every \(interval)s", value: $interval, in: 2...600)
            Stepper("\(shots) photos", value: $shots, in: 2...999)
            Button(lapse == nil ? "Start interval timer" : "Stop timer") {
                if let t = lapse { t.cancel(); lapse = nil; return }
                lapse = Task {
                    for _ in 0..<shots {
                        let start = Date()
                        await cam.shoot()
                        let wait = max(0, Double(interval) - Date().timeIntervalSince(start))
                        try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                        if Task.isCancelled { return }
                    }
                    lapse = nil
                }
            }.buttonStyle(.bordered)
        }
    }
}

/// Follows the lens position; drag and let go to move the lens there.
struct LensSlider: View {
    let position: Int?
    let move: (Int) -> Void
    @State private var value = 0.0
    @State private var dragging = false

    var body: some View {
        Slider(value: $value, in: 0...100, onEditingChanged: { editing in
            dragging = editing
            if !editing { move(Int(value)) }
        })
        .onAppear { value = Double(position ?? 0) }
        .onChange(of: position) { _, p in
            if !dragging, let p { withAnimation { value = Double(p) } }
        }
    }
}

struct LiveImage<Content: View>: View {
    @ObservedObject var feed: Feed
    let content: (UIImage) -> Content

    var body: some View {
        if let image = feed.image { content(image) }
    }
}
