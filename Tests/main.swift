import Foundation

for fps in [18, 24, 25, 30] {
    let p = FramePipeline<Int>(fps: fps)
    let t = { (i: Int) in (Double(i) + 0.1) / Double(fps) }
    for i in 0..<4 {
        precondition(p.request(at: t(i), ready: true)?.ticket == i)
    }
    precondition(p.received(ticket: 2, frame: 2).isEmpty)
    precondition(p.received(ticket: 1, frame: 1).isEmpty)
    precondition(p.request(at: t(4), ready: true) == nil)
    precondition(p.received(ticket: 0, frame: 0) == [0, 1, 2])
    precondition(p.request(at: t(5), ready: true) == nil)
    p.finished(saved: true)
    precondition(p.request(at: t(8), ready: false) == nil)
    precondition(p.request(at: t(8), ready: true) == nil)
    precondition(p.request(at: t(9), ready: true)?.slot == 9)
    precondition(p.received(ticket: 4, frame: 4).isEmpty)
    precondition(p.received(ticket: 3, frame: 3) == [3, 4])
    for success in [true, false, true, true] { p.finished(saved: success) }
    p.close(at: 1)
    precondition(p.inFlight == 0 && p.written == 4 && p.droppedFrames == fps - 4)
}
print("FramePipeline OK")
