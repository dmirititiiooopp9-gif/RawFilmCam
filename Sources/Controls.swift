import AVFoundation

enum Lens: String, CaseIterable {
    case ultra = "0.5×"
    case wide = "1×"
    case tele = "3×"

    var type: AVCaptureDevice.DeviceType {
        switch self {
        case .ultra: return .builtInUltraWideCamera
        case .wide: return .builtInWideAngleCamera
        case .tele: return .builtInTelephotoCamera
        }
    }
}

struct Levels {
    var iso: Float = 100
    var speed: Float = 48
    var kelvin: Float = 5500
    var tint: Float = 0
    var focus: Float = 0.5
    var isoLimits: ClosedRange<Float> = 25...1600
    var speedLimits: ClosedRange<Float> = 1...4000
    var hasFocus = false
    var hasTap = false

    init() {}

    init(device d: AVCaptureDevice) {
        let f = d.activeFormat
        isoLimits = f.minISO...f.maxISO
        speedLimits = Float(1 / f.maxExposureDuration.seconds)...Float(1 / f.minExposureDuration.seconds)
        iso = d.iso.clamped(isoLimits)
        speed = Float(1 / d.exposureDuration.seconds).clamped(speedLimits)
        let temp = d.temperatureAndTintValues(for: d.deviceWhiteBalanceGains)
        kelvin = temp.temperature.clamped(2500...8000)
        tint = temp.tint.clamped(-150...150)
        focus = d.lensPosition.clamped(0...1)
        hasFocus = d.isFocusModeSupported(.locked) && d.isLockingFocusWithCustomLensPositionSupported
        hasTap = d.isFocusPointOfInterestSupported && d.isFocusModeSupported(.autoFocus)
    }
}

extension Float {
    func clamped(_ range: ClosedRange<Float>) -> Float {
        guard isFinite else { return range.lowerBound }
        return Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

extension AVCaptureDevice {
    func configure(_ changes: () -> Void) throws {
        try lockForConfiguration()
        defer { unlockForConfiguration() }
        changes()
    }

    func applyExposure(_ value: Levels) {
        let f = activeFormat
        var time = CMTime(seconds: 1 / Double(value.speed), preferredTimescale: 1_000_000_000)
        if CMTimeCompare(time, f.minExposureDuration) < 0 { time = f.minExposureDuration }
        if CMTimeCompare(time, f.maxExposureDuration) > 0 { time = f.maxExposureDuration }
        setExposureModeCustom(duration: time, iso: value.iso.clamped(f.minISO...f.maxISO),
                              completionHandler: nil)
    }

    func applyWhiteBalance(_ value: Levels) {
        let temp = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
            temperature: value.kelvin, tint: value.tint)
        func limited(_ gains: AVCaptureDevice.WhiteBalanceGains) -> AVCaptureDevice.WhiteBalanceGains {
            let limits: ClosedRange<Float> = 1...maxWhiteBalanceGain
            return .init(redGain: gains.redGain.clamped(limits),
                         greenGain: gains.greenGain.clamped(limits),
                         blueGain: gains.blueGain.clamped(limits))
        }
        let gains = limited(deviceWhiteBalanceGains(for: temp))
        let xy = chromaticityValues(for: gains)
        let adjusted = limited(deviceWhiteBalanceGains(for: xy))
        setWhiteBalanceModeLocked(with: adjusted, completionHandler: nil)
    }
}
