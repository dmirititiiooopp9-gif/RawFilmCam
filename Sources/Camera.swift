import AVFoundation
import Combine
import UIKit

struct Status {
    var lens = Lens.wide
    var ready = false
    var metering = false
    var recording = false
    var finishing = false
    var silent = false
    var frames = 0
    var dropped = 0
    var elapsed = 0.0
    var space: Int64?
    var message: String?
    var busy: Bool { recording || finishing }
}

final class Camera: ObservableObject {
    let session = AVCaptureSession()
    @Published private(set) var status = Status()
    @Published var levels = Levels()
    @Published var denied = false
    @Published var battery = -1
    @Published var marks = FocusMarks()

    // UI properties above are used on main. Session, capture and device state
    // below are accessed on one serial queue, including the frame timer.
    private let queue = DispatchQueue(label: "RawFilmCam.capture", qos: .userInteractive)
    private let output = AVCapturePhotoOutput()
    private var state = Status()
    private var device: AVCaptureDevice?
    private var raw: OSType?
    private var take: Take?
    private var wanted = false
    private var meterID = 0
    private var focusID = 0
    private var observers = [NSObjectProtocol]()
    private var refresh: DispatchSourceTimer?
    private var requesting = false
    private var foreground = false
    private var backgroundID = UIBackgroundTaskIdentifier.invalid
    private var rotation: CGFloat = 0

    init() {
        let center = NotificationCenter.default
        for name in [AVCaptureSession.wasInterruptedNotification, AVCaptureSession.runtimeErrorNotification,
                     AVCaptureSession.interruptionEndedNotification] {
            observers.append(center.addObserver(forName: name, object: session, queue: nil) { [weak self] note in
                self?.queue.async { [weak self] in
                    guard let self, self.wanted else { return }
                    if name == AVCaptureSession.interruptionEndedNotification {
                        if self.take == nil { self.open(self.state.lens) }
                    } else {
                        let description = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription
                        self.state.ready = false
                        self.state.message = description ?? "Сеанс камеры прерван."
                        self.take?.stop(self.state.message)
                        self.publish()
                    }
                }
            })
        }
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                           object: nil, queue: nil) { [weak self] note in
            if (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue {
                self?.stop("Прерывание аудиосеанса.")
            }
        })
        observers.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                           object: nil, queue: nil) { [weak self] _ in
            self?.stop("iOS сообщила о нехватке памяти.")
        })
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        refresh?.cancel()
    }

    @MainActor func activate() {
        foreground = true
        guard !requesting else { return }
        requesting = true
        Task { @MainActor in
            let video = await AVCaptureDevice.requestAccess(for: .video)
            let audio = await AVCaptureDevice.requestAccess(for: .audio)
            requesting = false
            guard foreground else { return }
            denied = !video || !audio
            guard !denied else { return }
            UIDevice.current.isBatteryMonitoringEnabled = true
            UIApplication.shared.isIdleTimerDisabled = true
            queue.async { [self] in
                wanted = true
                if refresh == nil {
                    let source = DispatchSource.makeTimerSource(queue: queue)
                    source.schedule(deadline: .now(), repeating: .milliseconds(500))
                    source.setEventHandler { [weak self] in self?.monitor() }
                    refresh = source
                    source.resume()
                }
                if take == nil && !state.ready { open(state.lens) }
            }
        }
    }

    @MainActor func deactivate() {
        foreground = false
        marks.cancel()
        UIApplication.shared.isIdleTimerDisabled = false
        UIDevice.current.isBatteryMonitoringEnabled = false
        if backgroundID == .invalid {
            backgroundID = UIApplication.shared.beginBackgroundTask(withName: "Finish DNG") { [weak self] in
                self?.endBackground()
            }
        }
        queue.async { [self] in
            wanted = false
            refresh?.cancel()
            refresh = nil
            if let take { take.stop(); publish() } else { shutdown() }
        }
    }

    @MainActor private func endBackground() {
        if backgroundID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundID)
            backgroundID = .invalid
        }
    }

    private func shutdown() {
        meterID += 1
        focusID += 1
        state.ready = false
        state.metering = false
        session.stopRunning()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        publish()
        DispatchQueue.main.async { self.endBackground() }
    }

    private func monitor() {
        state.space = Take.freeBytes()
        if let free = state.space, free < 256_000_000 { take?.stop("Осталось менее 256 МБ.") }
        if ProcessInfo.processInfo.thermalState == .critical { take?.stop("Критический нагрев устройства.") }
        publish()
        DispatchQueue.main.async {
            let level = UIDevice.current.batteryLevel
            self.battery = level < 0 ? -1 : Int((level * 100).rounded())
        }
    }

    private func publish() {
        if let take {
            state.frames = take.pipeline.written
            state.dropped = take.pipeline.droppedFrames
            state.elapsed = take.elapsed
        }
        state.finishing = take?.stopping == true
        state.recording = take != nil && !state.finishing
        let value = state
        DispatchQueue.main.async { self.status = value }
    }

    func switchLens(_ lens: Lens) {
        guard !status.busy else { return }
        marks.cancel()
        queue.async { [self] in
            guard wanted, take == nil else { return }
            open(lens)
        }
    }

    private func open(_ lens: Lens) {
        state.ready = false
        state.metering = false
        state.message = nil
        state.lens = lens
        meterID += 1
        focusID += 1
        publish()
        raw = nil
        device = nil
        session.stopRunning()
        do {
            session.automaticallyConfiguresApplicationAudioSession = false
            guard let d = AVCaptureDevice.default(lens.type, for: .video, position: .back) else {
                throw CameraFailure("Физическая камера \(lens.rawValue) недоступна.")
            }
            try install(d)
            guard d.isExposureModeSupported(.custom), d.isWhiteBalanceModeSupported(.locked),
                  d.isLockingWhiteBalanceWithCustomDeviceGainsSupported else {
                throw CameraFailure("На этой камере недоступна ручная экспозиция или ББ.")
            }
            session.startRunning()
            guard session.isRunning else { throw CameraFailure("Не удалось запустить камеру.") }
            guard let format = output.availableRawPhotoPixelFormatTypes.first(where: {
                AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
            }) else { throw CameraFailure("Камера \(lens.rawValue) не предлагает Bayer RAW.") }
            device = d
            raw = format
            state.ready = true
            state.silent = output.isShutterSoundSuppressionSupported
            DispatchQueue.main.async {
                self.marks.cancel()
                self.marks = FocusMarks()
            }
            meter(initial: true)
        } catch {
            state.message = error.localizedDescription
            publish()
        }
    }

    private func install(_ d: AVCaptureDevice) throws {
        let input = try AVCaptureDeviceInput(device: d)
        do {
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            for item in session.outputs { session.removeOutput(item) }
            for item in session.inputs { session.removeInput(item) }
            guard session.canAddInput(input) else { throw CameraFailure("Ошибка подключения камеры.") }
            session.addInput(input)
            guard session.canSetSessionPreset(.photo) else { throw CameraFailure("Режим Photo недоступен.") }
            session.sessionPreset = .photo
            guard session.canAddOutput(output) else { throw CameraFailure("Выход Photo недоступен.") }
            session.addOutput(output)
        }
        // A preset may select a new activeFormat when the transaction commits.
        if output.isAppleProRAWSupported { output.isAppleProRAWEnabled = false }
        output.maxPhotoQualityPrioritization = .speed
        guard let size = d.activeFormat.supportedMaxPhotoDimensions.first(where: {
            $0.width == 4032 && $0.height == 3024
        }) else { throw CameraFailure("Нет формата 4032×3024. Выберите другую камеру.") }
        output.maxPhotoDimensions = size
    }

    func autoOnce() { queue.async { [self] in meter(initial: false) } }

    private func meter(initial: Bool) {
        guard let d = device, state.ready else { return }
        meterID += 1
        let id = meterID
        do {
            try d.configure {
                if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
                if initial && d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus }
            }
            state.metering = true
            publish()
            queue.asyncAfter(deadline: .now() + 1) { [self] in
                guard meterID == id, device === d else { return }
                state.metering = false
                do {
                    try d.configure {
                        d.setExposureModeCustom(duration: AVCaptureDevice.currentExposureDuration,
                                                iso: AVCaptureDevice.currentISO, completionHandler: nil)
                        d.whiteBalanceMode = .locked
                        if initial && d.isFocusModeSupported(.locked) { d.focusMode = .locked }
                    }
                    let snapshot = Levels(device: d)
                    DispatchQueue.main.async {
                        let focus = self.levels.focus
                        self.levels = snapshot
                        if !initial { self.levels.focus = focus }
                    }
                } catch {
                    if initial { state.ready = false }
                    state.message = error.localizedDescription
                }
                publish()
            }
        } catch {
            if initial { state.ready = false }
            state.metering = false
            state.message = error.localizedDescription
            publish()
        }
    }

    func adjust(_ key: WritableKeyPath<Levels, Float>, _ value: Float) {
        levels[keyPath: key] = value
        let current = levels
        queue.async { [self] in
            guard let d = device, state.ready else { return }
            do {
                try d.configure {
                    if key == \Levels.focus {
                        focusID += 1
                        if d.isLockingFocusWithCustomLensPositionSupported {
                            d.setFocusModeLocked(lensPosition: value.clamped(0...1), completionHandler: nil)
                        }
                    } else if !state.metering {
                        if key == \Levels.iso || key == \Levels.speed { d.applyExposure(current) }
                        else { d.applyWhiteBalance(current) }
                    }
                }
            } catch { state.message = error.localizedDescription; publish() }
        }
    }

    func markFocus(isA: Bool) {
        marks.cancel()
        queue.async { [self] in
            guard let d = device, state.ready else { return }
            let position = d.lensPosition.clamped(0...1)
            DispatchQueue.main.async {
                if isA { self.marks.a = position }
                else { self.marks.b = position }
            }
        }
    }

    func tap(_ point: CGPoint) {
        guard levels.hasTap, status.ready else { return }
        marks.cancel()
        queue.async { [self] in
            guard let d = device, d.isFocusPointOfInterestSupported, d.isFocusModeSupported(.autoFocus) else { return }
            focusID += 1
            do {
                try d.configure {
                    d.focusPointOfInterest = point
                    d.focusMode = .autoFocus
                }
                pollFocus(d, id: focusID, retries: 22)
            } catch { state.message = error.localizedDescription; publish() }
        }
    }

    private func pollFocus(_ d: AVCaptureDevice, id: Int, retries: Int) {
        queue.asyncAfter(deadline: .now() + 0.08) { [self] in
            guard id == focusID, device === d else { return }
            if retries > 0 && (d.isAdjustingFocus || d.focusMode != .locked) {
                pollFocus(d, id: id, retries: retries - 1)
                return
            }
            do {
                if d.isFocusModeSupported(.locked) { try d.configure { d.focusMode = .locked } }
                let position = d.lensPosition
                DispatchQueue.main.async { self.levels.focus = position }
            } catch { state.message = error.localizedDescription; publish() }
        }
    }

    func setRotation(_ degrees: CGFloat) { queue.async { self.rotation = degrees } }

    func record(fps: Int) {
        queue.async { [self] in
            guard wanted, state.ready, !state.metering, take == nil, let d = device, let raw else { return }
            do {
                state.message = nil
                guard ProcessInfo.processInfo.thermalState != .critical else {
                    throw CameraFailure("Дайте iPhone остыть перед записью.")
                }
                guard session.isRunning, !session.isInterrupted, output.captureReadiness == .ready else {
                    throw CameraFailure("Камера ещё не готова.")
                }
                let audio = AVAudioSession.sharedInstance()
                try audio.setCategory(.playAndRecord, mode: .videoRecording)
                try audio.setPreferredSampleRate(48_000)
                try audio.setActive(true)
                if let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(rotation) {
                    connection.videoRotationAngle = rotation
                }
                let header = """
                camera=\(state.lens.rawValue) \(d.deviceType.rawValue)
                ISO_start=\(d.iso)
                exposure_start_s=\(d.exposureDuration.seconds)
                lens_position_start=\(d.lensPosition)
                rotation_deg=\(rotation)
                """
                let clip = try Take(queue: queue, output: output, raw: raw, fps: fps, header: header) { [weak self] error in
                    self?.finished(error)
                }
                try clip.begin(session: session)
                take = clip
            } catch {
                state.message = error.localizedDescription
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
            publish()
        }
    }

    func stop(_ message: String? = nil) {
        queue.async { [self] in take?.stop(message); publish() }
    }

    private func finished(_ error: String?) {
        publish()
        take = nil
        state.message = error
        publish()
        if !wanted { shutdown() }
        else {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            DispatchQueue.main.async { self.endBackground() }
            if !session.isRunning || !state.ready {
                state.ready = false
                if state.message == nil { state.message = "Возобновите сеанс камеры." }
                publish()
            }
        }
    }

    func dismissMessage() {
        queue.async { self.state.message = nil; self.publish() }
    }
}
