import UIKit

struct FocusMarks {
    var a: Float?
    var b: Float?
    private var driver: PullDriver?
    var running: Bool { driver != nil }

    mutating func cancel() {
        driver?.stop()
        driver = nil
    }

    mutating func pull(on camera: Camera, seconds: Int) {
        guard let a, let b, a != b else { return }
        cancel()
        let nearA = abs(camera.levels.focus - a) <= abs(camera.levels.focus - b)
        let from = nearA ? a : b
        let to = nearA ? b : a
        driver = PullDriver(seconds: Double(seconds)) { [weak camera] t in
            guard let camera else { return }
            camera.adjust(\.focus, from + (to - from) * t)
            if t >= 1 { camera.marks.cancel() }
        }
    }
}

private final class PullDriver: NSObject {
    private var link: CADisplayLink?
    private let duration: Double
    private let update: (Float) -> Void
    private var start: Double?

    init(seconds: Double, update: @escaping (Float) -> Void) {
        self.duration = seconds
        self.update = update
        super.init()
        let display = CADisplayLink(target: self, selector: #selector(step(_:)))
        display.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link = display
        display.add(to: .main, forMode: .common)
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func step(_ display: CADisplayLink) {
        let origin = start ?? display.timestamp
        start = origin
        let t = Float(min(1, max(0, (display.timestamp - origin) / duration)))
        if t >= 1 { stop() }
        update(t * t * (3 - 2 * t))
    }
}
