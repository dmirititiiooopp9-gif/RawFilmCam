import AVFoundation
import Foundation

struct CameraFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct RawFrame {
    let slot: Int
    let requested: Double
    var timestamp: Double?
    var data: Data?
    var failure: String?
}

// One delegate per request. AVFoundation sends the terminal callback even
// when processing failed before a RAW photo became available.
final class PhotoRequest: NSObject, AVCapturePhotoCaptureDelegate {
    private var frame: RawFrame
    private let completion: (RawFrame) -> Void

    init(_ frame: RawFrame, completion: @escaping (RawFrame) -> Void) {
        self.frame = frame
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, photo.isRawPhoto, let buffer = photo.pixelBuffer,
              AVCapturePhotoOutput.isBayerRAWPixelFormat(CVPixelBufferGetPixelFormatType(buffer)),
              CVPixelBufferGetWidth(buffer) == 4032, CVPixelBufferGetHeight(buffer) == 3024 else {
            frame.failure = error?.localizedDescription ?? "Не получен Bayer RAW 4032×3024."
            return
        }
        let seconds = photo.timestamp.seconds
        if seconds.isFinite { frame.timestamp = seconds }
        frame.data = autoreleasepool { photo.fileDataRepresentation() }
        if frame.data?.isEmpty != false { frame.failure = "Ошибка формирования DNG." }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if let error { frame.failure = error.localizedDescription }
        completion(frame)
        frame.data = nil
    }
}

// The writer and all its mutable state are confined to the disk queue.
private final class FrameWriter {
    let folder: URL
    private let csv: FileHandle
    private var count = 0
    private var first: Double?
    private var last: Double?
    private var diskError: String?

    init(folder: URL) throws {
        self.folder = folder
        let url = folder.appendingPathComponent("frames.csv")
        try Data("file,slot,request_s,capture_since_rec_s,capture_since_first_s\n".utf8).write(to: url)
        csv = try FileHandle(forWritingTo: url)
        try csv.seekToEnd()
    }

    func save(_ frame: RawFrame, origin: Double?) -> (Bool, String?) {
        if let diskError { return (false, diskError) }
        guard frame.failure == nil, let bytes = frame.data else {
            return (false, frame.failure ?? "Нет данных RAW.")
        }
        let name = String(format: "frame_%05d.dng", count + 1)
        var saved = false
        do {
            try bytes.write(to: folder.appendingPathComponent(name), options: .atomic)
            count += 1
            saved = true
            if let time = frame.timestamp {
                if first == nil { first = time }
                last = time
            }
            func offset(_ from: Double?) -> String {
                guard let from, let time = frame.timestamp else { return "" }
                return String(time - from)
            }
            let line = "\(name),\(frame.slot),\(frame.requested),\(offset(origin)),\(offset(first))\n"
            try csv.write(contentsOf: Data(line.utf8))
            return (true, nil)
        } catch {
            diskError = error.localizedDescription
            return (saved, diskError)
        }
    }

    func finish(_ summary: String) throws {
        defer { try? csv.close() }
        let wav = try? AVAudioFile(forReading: folder.appendingPathComponent("audio.wav"))
        let duration = wav.map { String(Double($0.length) / $0.fileFormat.sampleRate) } ?? "unavailable"
        let span = (last ?? 0) - (first ?? 0)
        let info = summary + "\naudio_duration_s=\(duration)\ncapture_span_s=\(span)\n"
        try info.write(to: folder.appendingPathComponent("take_info.txt"), atomically: true, encoding: .utf8)
        try csv.synchronize()
        if wav == nil || wav?.length == 0 { throw CameraFailure("Проверьте audio.wav — нет звука.") }
    }
}

final class Take {
    static let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    static func freeBytes() -> Int64? {
        let values = try? documents.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacity.map { Int64($0) }
    }

    private let queue: DispatchQueue
    private let disk = DispatchQueue(label: "RawFilmCam.disk", qos: .userInitiated)
    private let output: AVCapturePhotoOutput
    private let raw: OSType
    private let writer: FrameWriter
    private let recorder: AVAudioRecorder
    private let header: String
    private let done: (String?) -> Void
    private var requests = [Int: PhotoRequest]()
    private var timer: DispatchSourceTimer?
    private var start = DispatchTime.now()
    private var origin: Double?
    private var stoppedAt: Double?
    private var problem: String?
    private var finishing = false
    let pipeline: FramePipeline<RawFrame>
    var stopping: Bool { stoppedAt != nil }
    var elapsed: Double {
        stoppedAt ?? Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
    }

    init(queue: DispatchQueue, output: AVCapturePhotoOutput, raw: OSType, fps: Int,
         header: String, done: @escaping (String?) -> Void) throws {
        self.queue = queue
        self.output = output
        self.raw = raw
        self.header = header
        self.done = done
        pipeline = FramePipeline(fps: fps)
        guard (Self.freeBytes() ?? 0) > 512_000_000 else {
            throw CameraFailure("Для старта нужно более 512 МБ свободного места.")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let root = Self.documents.appendingPathComponent("Takes", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let base = "Take_" + formatter.string(from: Date())
        var folder = root.appendingPathComponent(base)
        var suffix = 2
        while fm.fileExists(atPath: folder.path) {
            folder = root.appendingPathComponent("\(base)_\(suffix)")
            suffix += 1
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        writer = try FrameWriter(folder: folder)
        recorder = try AVAudioRecorder(url: folder.appendingPathComponent("audio.wav"), settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000.0, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        guard recorder.prepareToRecord() else { throw CameraFailure("Не удалось подготовить WAV.") }
    }

    func begin(session: AVCaptureSession) throws {
        guard output.captureReadiness == .ready else { throw CameraFailure("Камера ещё не готова.") }
        guard recorder.record() else { throw CameraFailure("Ошибка запуска микрофона.") }
        start = .now()
        if let clock = session.synchronizationClock {
            let time = CMClockGetTime(clock).seconds
            if time.isFinite { origin = time }
        }
        let source = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let interval = Int(1_000_000_000.0 / Double(pipeline.fps))
        source.schedule(deadline: start + .nanoseconds(interval + 300_000),
                        repeating: .nanoseconds(interval), leeway: .microseconds(200))
        source.setEventHandler { [weak self] in self?.tick() }
        timer = source
        source.resume()
        tick()
    }

    private func tick() {
        guard !stopping else { return }
        guard recorder.isRecording else { stop("Запись звука прервана."); return }
        let now = elapsed
        guard let job = pipeline.request(at: now, ready: output.captureReadiness == .ready) else { return }
        let settings = AVCapturePhotoSettings(rawPixelFormatType: raw, processedFormat: nil)
        settings.maxPhotoDimensions = output.maxPhotoDimensions
        settings.flashMode = .off
        if settings.isAutoStillImageStabilizationEnabled {
            settings.isAutoStillImageStabilizationEnabled = false
        }
        settings.isAutoVirtualDeviceFusionEnabled = false
        settings.isAutoContentAwareDistortionCorrectionEnabled = false
        settings.photoQualityPrioritization = .speed
        if output.isShutterSoundSuppressionSupported {
            settings.isShutterSoundSuppressionEnabled = true
        }
        let request = PhotoRequest(RawFrame(slot: job.slot, requested: now)) { [weak self] frame in
            self?.queue.async { [weak self] in self?.receive(frame, ticket: job.ticket) }
        }
        requests[job.ticket] = request
        output.capturePhoto(with: settings, delegate: request)
    }

    private func receive(_ frame: RawFrame, ticket: Int) {
        requests[ticket] = nil
        for item in pipeline.received(ticket: ticket, frame: frame) {
            disk.async { [self, origin] in
                let (saved, failure) = autoreleasepool { writer.save(item, origin: origin) }
                queue.async { [self] in
                    pipeline.finished(saved: saved)
                    if let failure { stop(failure) }
                    finalizeIfReady()
                }
            }
        }
    }

    func stop(_ reason: String? = nil) {
        if problem == nil { problem = reason }
        guard !stopping else { return }
        stoppedAt = elapsed
        timer?.cancel()
        timer = nil
        recorder.stop()
        pipeline.close(at: elapsed)
        finalizeIfReady()
    }

    private func finalizeIfReady() {
        guard stopping, pipeline.inFlight == 0, !finishing else { return }
        finishing = true
        if pipeline.written == 0 && problem == nil { problem = "Не записано ни одного кадра." }
        let summary = """
        \(header)
        format=Bayer RAW DNG 4032x3024
        audio=Linear PCM mono 48000 Hz 16 bit
        fps=\(pipeline.fps)
        writtenFrames=\(pipeline.written)
        droppedFrames=\(pipeline.droppedFrames)
        recording_duration_s=\(elapsed)
        video_duration_at_target_fps_s=\(Double(pipeline.written) / Double(pipeline.fps))
        average_saved_fps=\(Double(pipeline.written) / max(elapsed, 0.000001))
        error=\(problem ?? "none")
        """
        disk.async { [self, problem] in
            do {
                try writer.finish(summary)
                queue.async { [self] in done(problem) }
            } catch {
                queue.async { [self] in done(error.localizedDescription) }
            }
        }
    }
}
