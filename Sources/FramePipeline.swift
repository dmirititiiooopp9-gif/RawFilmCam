import Foundation

// Accessed only from the serial capture queue. A ticket stays occupied until
// its final write completes, including time spent waiting for earlier frames.
final class FramePipeline<Frame> {
    let fps: Int
    private var nextSlot = 0
    private var issued = 0
    private var nextWrite = 0
    private var waiting: [Int: Frame] = [:]
    private(set) var inFlight = 0
    private(set) var droppedFrames = 0
    private(set) var written = 0

    init(fps: Int) { self.fps = fps }

    func request(at seconds: Double, ready: Bool) -> (ticket: Int, slot: Int)? {
        let slot = Int(max(0, seconds) * Double(fps))
        guard slot >= nextSlot else { return nil }
        droppedFrames += slot - nextSlot
        nextSlot = slot + 1
        guard ready, inFlight < 4 else {
            droppedFrames += 1
            return nil
        }
        inFlight += 1
        defer { issued += 1 }
        return (issued, slot)
    }

    func close(at seconds: Double) {
        let count = Int(ceil(max(0, seconds) * Double(fps)))
        droppedFrames += max(0, count - nextSlot)
        nextSlot = max(count, nextSlot)
    }

    func received(ticket: Int, frame: Frame) -> [Frame] {
        waiting[ticket] = frame
        var batch = [Frame]()
        while let first = waiting.removeValue(forKey: nextWrite) {
            batch.append(first)
            nextWrite += 1
        }
        return batch
    }

    func finished(saved: Bool) {
        precondition(inFlight > 0)
        inFlight -= 1
        if saved { written += 1 } else { droppedFrames += 1 }
    }
}
