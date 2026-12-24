import SwiftUI

@main
struct AlphaRemoteApp: App {
    var body: some Scene { WindowGroup { RemoteView().preferredColorScheme(.dark) } }
}

struct RemoteView: View {
    @StateObject private var cam = Camera()
    @State private var interval = 5
    @State private var shots = 10
    @State private var lapse: Task<Void, Never>?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text(cam.status).font(.footnote).foregroundStyle(.secondary)
                liveView
                if cam.connected { controls } else {
                    Button("Connect") { Task { await cam.connect() } }.buttonStyle(.borderedProminent)
                }
            }.padding()
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
    }

    var liveView: some View {
        ZStack {
            Color.black
            if let f = cam.frame {
                Image(uiImage: f).resizable().scaledToFit()
                    .overlay(GeometryReader { g in
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture { p in
                                cam.run("setTouchAFPosition",
                                        [Double(p.x / g.size.width * 100), Double(p.y / g.size.height * 100)])
                            }
                    })
            }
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
                zoomButton("W −", "out")
                Button { Task { await cam.shoot() } } label: {
                    Image(systemName: "circle.inset.filled").font(.system(size: 72))
                }
                zoomButton("T +", "in")
            }
            Button(cam.recording ? "Stop video" : "Record video") { Task { await cam.toggleMovie() } }
                .tint(.red).buttonStyle(.bordered)

            ForEach(cam.settings.filter { !$0.options.isEmpty }) { s in
                HStack {
                    Text(s.label)
                    Spacer()
                    Menu(s.current) {
                        ForEach(s.options, id: \.self) { o in
                            Button(o) { cam.run("set" + s.id, [o]) }
                        }
                    }.buttonStyle(.bordered)
                }
            }
            if cam.evRange.lowerBound < cam.evRange.upperBound {
                Stepper("Exposure comp: \(String(format: "%+.1f", Double(cam.ev) / 3))",
                        value: Binding(get: { cam.ev }, set: { cam.ev = $0; cam.run("setExposureCompensation", [$0]) }),
                        in: cam.evRange)
            }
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
