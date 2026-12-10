import Dispatch
import ExtSystem
import Foundation

struct WindowRequestDeadline {
    let end: DispatchTime

    init(start: DispatchTime, seconds: TimeInterval) {
        end = start + seconds
    }

    func remaining(at now: DispatchTime = .now()) throws -> TimeInterval {
        if Task.isCancelled { throw SurfaceControlError.canceled }
        guard now < end else { throw SurfaceControlError.timeout }
        return TimeInterval(end.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
    }
}
