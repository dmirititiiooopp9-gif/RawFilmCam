import SwiftUI
import UIKit

private let panel = Color.black.opacity(0.75)
private let ink = Color(red: 1, green: 0.77, blue: 0.27)

private struct Key: View {
    let title: String
    var selected = false
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, _ selected: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.selected = selected
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .lineLimit(1).minimumScaleFactor(0.65)
                .padding(.horizontal, 6)
                .frame(minHeight: 32)
                .foregroundStyle(selected ? .black : Color.white)
                .background(selected ? ink : Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.43)
    }
}

struct CameraScreen: View {
    @StateObject private var camera = Camera()
    @Environment(\.scenePhase) private var phase
    @State private var fps = 24
    @State private var seconds = 2
    @State private var guide = Guide.full
    @State private var drawer: Drawer?
    private enum Drawer { case exposure, balance }
    private var s: Status { camera.status }
    private var v: Levels { camera.levels }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Preview(camera: camera, guide: guide, ready: s.ready).ignoresSafeArea()
            if camera.denied {
                VStack(spacing: 16) {
                    Text("Разрешите RawFilmCam доступ к камере и микрофону.")
                    Key("Открыть настройки", true) {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }.padding().background(panel)
            } else {
                VStack(spacing: 4) {
                    statusBar
                    HStack(spacing: 4) {
                        lensRail
                        Spacer(minLength: 0)
                        center
                        Spacer(minLength: 0)
                        recRail
                    }.frame(maxHeight: .infinity)
                    focusBar
                }.padding(.horizontal, 5).padding(.vertical, 3)
            }
        }
        .foregroundStyle(.white)
        .font(.system(size: 12, weight: .medium, design: .monospaced))
        .tint(ink)
        .onChange(of: phase, initial: true) { _, next in
            if next == .active { camera.activate() }
            else if next == .background { camera.deactivate() }
        }
    }

    private var statusBar: some View {
        let t = Int(s.elapsed)
        return HStack(spacing: 9) {
            Text("BAYER").foregroundStyle(ink)
            Text(s.space.map { String(format: "%.1f GB", Double($0) / 1e9) } ?? "– GB")
            Spacer()
            Text(String(format: "%02d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60))
                .foregroundStyle(s.recording ? Color.red : Color.white)
            Text("F \(s.frames)")
            Text("DROP: \(s.dropped)").foregroundStyle(Color.red)
            Spacer()
            if !s.silent && s.ready { Image(systemName: "speaker.wave.2.fill").foregroundStyle(ink) }
            Image(systemName: "battery.75percent")
            Text(camera.battery < 0 ? "–" : "\(camera.battery)%")
        }
        .lineLimit(1).minimumScaleFactor(0.7)
        .padding(.horizontal, 10).frame(height: 27)
        .background(panel, in: RoundedRectangle(cornerRadius: 6))
    }

    private var lensRail: some View {
        VStack(spacing: 5) {
            ForEach(Lens.allCases, id: \.self) { lens in
                Key(lens.rawValue, s.lens == lens) { camera.switchLens(lens) }
            }
            Divider().frame(width: 44)
            Key("\(fps) FPS") {
                switch fps {
                case 18: fps = 24
                case 24: fps = 25
                case 25: fps = 30
                default: fps = 18
                }
            }
        }
        .padding(6).background(panel, in: RoundedRectangle(cornerRadius: 8))
        .disabled(s.busy)
    }

    private var recRail: some View {
        VStack(spacing: 6) {
            Key(guide.rawValue, guide != .full) {
                switch guide {
                case .full: guide = .hd
                case .hd: guide = .scope
                case .scope: guide = .full
                }
            }
            Button {
                if s.recording { camera.stop() } else { camera.record(fps: fps) }
            } label: {
                ZStack {
                    Circle().strokeBorder(.white, lineWidth: 3).frame(width: 62, height: 62)
                    if s.finishing { ProgressView() }
                    else if s.recording {
                        RoundedRectangle(cornerRadius: 4).fill(.red).frame(width: 26, height: 26)
                    } else { Circle().fill(.red).frame(width: 50, height: 50) }
                }
            }
            .accessibilityLabel(s.recording ? "Остановить запись" : "Начать запись")
            .buttonStyle(.plain)
            .disabled(!s.recording && (!s.ready || s.metering || s.finishing))
            HStack(spacing: 4) {
                Key("EXP", drawer == .exposure) { drawer = drawer == .exposure ? nil : .exposure }
                Key("WB", drawer == .balance) { drawer = drawer == .balance ? nil : .balance }
            }
            Key(s.metering ? "Замер…" : "Auto / Lock", s.metering) { camera.autoOnce() }
                .disabled(!s.ready || s.metering || s.finishing)
        }.padding(6).background(panel, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private var center: some View {
        if let message = s.message {
            VStack(spacing: 8) {
                Text(message).multilineTextAlignment(.center)
                if s.ready { Key("OK", true) { camera.dismissMessage() } }
                else if !s.busy { Key("Повторить", true) { camera.switchLens(s.lens) } }
            }.padding().background(panel, in: RoundedRectangle(cornerRadius: 8))
        } else if !s.ready {
            ProgressView()
        } else if let drawer {
            VStack(spacing: 4) {
                if drawer == .exposure {
                    tune("ISO \(Int(v.iso.rounded()))", \.iso, v.isoLimits, step: 1)
                    tune("1/\(Int(v.speed.rounded()))", \.speed, v.speedLimits, step: 1)
                    HStack(spacing: 4) {
                        ForEach([48, 50, 60, 100, 120], id: \.self) { n in
                            Key("1/\(n)", v.speed.rounded() == Float(n)) { camera.adjust(\.speed, Float(n)) }
                                .disabled(!v.speedLimits.contains(Float(n)))
                        }
                    }
                } else {
                    tune("\(Int(v.kelvin)) K", \.kelvin, 2500...8000, step: 25)
                    tune("Tint \(Int(v.tint))", \.tint, -150...150, step: 1)
                }
            }.padding(8).frame(maxWidth: 440)
                .background(panel, in: RoundedRectangle(cornerRadius: 8))
                .disabled(s.metering || s.finishing)
        }
    }

    private func binding(_ key: WritableKeyPath<Levels, Float>) -> Binding<Float> {
        Binding(get: { camera.levels[keyPath: key] }, set: { value in
            if key == \Levels.focus { camera.marks.cancel() }
            camera.adjust(key, value)
        })
    }

    private func tune(_ label: String, _ key: WritableKeyPath<Levels, Float>,
                      _ range: ClosedRange<Float>, step: Float) -> some View {
        let value = v[keyPath: key]
        return HStack(spacing: 6) {
            Text(label).frame(width: 77, alignment: .leading).foregroundStyle(ink)
            Key("−") { camera.adjust(key, (value.rounded() - step).clamped(range)) }
            if key == \Levels.speed {
                Slider(value: Binding<Float>(get: { log2(v.speed) }, set: { n in
                    camera.adjust(key, exp2(n).rounded().clamped(range))
                }), in: log2(range.lowerBound)...log2(range.upperBound))
            } else {
                Slider(value: binding(key), in: range, step: step)
            }
            Key("+") { camera.adjust(key, (value.rounded() + step).clamped(range)) }
        }
    }

    private var focusBar: some View {
        let a = camera.marks.a
        let b = camera.marks.b
        let pulling = camera.marks.running
        return HStack(spacing: 6) {
            Text(String(format: "FOCUS %.3f", v.focus))
            Slider(value: binding(\.focus), in: 0...1)
            Key("Set A", a != nil) { camera.markFocus(isA: true) }
            Key("Set B", b != nil) { camera.markFocus(isA: false) }
            Key("\(seconds)s") { seconds = seconds % 3 + 1 }.disabled(pulling)
            Key(pulling ? "Stop" : "Pull A↔B", pulling) {
                if pulling { camera.marks.cancel() }
                else { camera.marks.pull(on: camera, seconds: seconds) }
            }.disabled(a == nil || b == nil || a == b)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(panel, in: RoundedRectangle(cornerRadius: 8))
        .disabled(!s.ready || !v.hasFocus || s.finishing)
    }
}
