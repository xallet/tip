import ApplicationServices
import ExtPluginGuest
import ExtSystem
import Foundation

@MainActor
final class SelectedWindow {
    private struct Target {
        let handle: Handle
        var info: WindowInfo
    }

    private struct Receipt {
        let handle: Handle
        let info: WindowInfo
        let geometry: CaptureGeometry
    }

    private struct Accessibility {
        let observation: ScopedAccessibilityObservation
        let handles: [Handle: AccessibilityElementHandle]
    }

    private let controller = SystemSurfaceController()
    private var candidates: [Handle: WindowInfo] = [:]
    private var target: Target?
    private var receipt: Receipt?
    private var accessibility: Accessibility?
    private var closed = false

    func invoke(_ call: Call) async throws -> Data {
        guard call.contract.name == contract.name, call.contract.version == contract.version else {
            throw RemoteError(code: "unsupported", message: "unknown window contract")
        }
        try call.checkDeadline()
        do {
            switch call.operation {
            case "discover": return try discover(call)
            case "bind": return try bind(call)
            case "describe":
                let request: WindowRequest = try call.decodePayload()
                let target = try refresh(request.window)
                return try encode(description(target))
            case "capture": return try await capture(call)
            case "input": return try input(call)
            case "ax-observe": return try observeAccessibility(call)
            case "ax-read":
                let request: AccessibilityReadRequest = try call.decodePayload()
                let (observation, element) = try resolve(request.window, request.element)
                let value = try observation.read(element: element, attribute: request.attribute,
                                                 timeout: timeout(call))
                return try encode(AccessibilityReadResult(value: value.map(AccessibilityValue.init)))
            case "ax-set":
                let request: AccessibilitySetRequest = try call.decodePayload()
                let (observation, element) = try resolve(request.window, request.element)
                try observation.set(element: element, attribute: request.attribute, value: request.value.native,
                                    timeout: timeout(call))
                return empty
            case "ax-perform":
                let request: AccessibilityPerformRequest = try call.decodePayload()
                let (observation, element) = try resolve(request.window, request.element)
                try observation.perform(element: element, action: request.action, timeout: timeout(call))
                return empty
            case "close":
                let request: WindowRequest = try call.decodePayload()
                _ = try boundTarget(request.window)
                try call.checkDeadline()
                retire()
                return empty
            default:
                throw RemoteError(code: "unsupported", message: "unknown window operation")
            }
        } catch let error as SurfaceControlError {
            throw controlFailure(error)
        } catch let error as AccessibilityControlError {
            throw accessibilityFailure(error)
        } catch let error as AccessibilityObservationError {
            throw RemoteError(code: error.code, message: "accessibility observation failed")
        } catch is DecodingError {
            throw RemoteError(code: "invalid", message: "invalid window request")
        }
    }

    private var empty: Data { Data("{}".utf8) }

    private func discover(_ call: Call) throws -> Data {
        let request: DiscoverRequest = try call.decodePayload()
        guard !closed else { throw stale }
        guard target == nil else { throw invalid("session already bound") }
        guard (1...Int(Int32.max)).contains(request.pid), (1...256).contains(request.limit) else {
            throw invalid("invalid discovery limits")
        }
        let windows = try controller.windows(pid: request.pid, limit: request.limit)
        try call.checkDeadline()
        let entries = windows.map { (Handle(), $0) }
        candidates = Dictionary(uniqueKeysWithValues: entries)
        return try encode(Discovery(windows: entries.map { WindowDescription(window: $0.0, info: $0.1) }))
    }

    private func bind(_ call: Call) throws -> Data {
        let request: WindowRequest = try call.decodePayload()
        guard !closed, let candidate = candidates[request.window] else { throw stale }
        let selected = Target(handle: request.window, info: try controller.currentWindow(candidate))
        let payload = try encode(description(selected))
        try call.checkDeadline()
        candidates.removeAll()
        target = selected
        return payload
    }

    private func description(_ target: Target) -> WindowDescription {
        let permission = SystemPermissionObserver.observe()
        let windowScopeAvailable = SystemAccessibilityObserver.supportsWindowScope
        let accessibilityGranted = permission.accessibility.state == "ready"
        let eventPostingGranted = windowScopeAvailable && accessibilityGranted && CGPreflightPostEventAccess()
        let capture: WindowDescription.Features.Availability
        if #available(macOS 14, *) {
            capture = permission.screenRecording.state == "ready" ? .available : .denied
        } else {
            capture = .unsupported
        }
        let features = WindowDescription.Features(
            capture: capture, windowScopeAvailable: windowScopeAvailable,
            accessibilityGranted: accessibilityGranted, eventPostingGranted: eventPostingGranted
        )
        return WindowDescription(window: target.handle, info: target.info, features: features)
    }

    private func capture(_ call: Call) async throws -> Data {
        let request: CaptureRequest = try call.decodePayload()
        let deadline = try requestDeadline(call, requested: request.timeoutMS)
        let target = try refresh(request.window)
        guard (1...(16 * 1024 * 1024)).contains(request.maxBytes) else {
            throw invalid("invalid capture byte limit")
        }
        guard #available(macOS 14, *) else {
            throw RemoteError(code: "unsupported", message: "capture requires macOS 14 or later")
        }
        let options = try SurfaceCaptureOptions(maxPixels: request.maxPixels, maxBytes: request.maxBytes,
                                                timeout: deadline.remaining())
        let image = try await controller.capture(window: target.info, options: options)
        let handle = Handle()
        let geometry = CaptureGeometry(bounds: target.info.bounds, pixelWidth: image.width, pixelHeight: image.height)
        let result = try encode(Capture(window: target.handle, capture: handle, geometry: geometry, image: image))
        try checkCompletion(call, deadline: deadline)
        receipt = Receipt(handle: handle, info: target.info, geometry: geometry)
        return result
    }

    private func input(_ call: Call) throws -> Data {
        let request: InputRequest = try call.decodePayload()
        let deadline = try requestDeadline(call, requested: request.timeoutMS)
        let target = try refresh(request.window)
        guard let receipt, receipt.handle == request.capture, receipt.info.bounds == target.info.bounds else {
            throw stale
        }
        let input = request.input
        let options = try SurfaceControlOptions(maxTextLength: request.maxTextRunes)
        let native = SystemSurfaceController(options: options, beforeDelivery: {
            if DispatchTime.now() >= deadline.end { throw SurfaceControlError.timeout }
            try call.checkDeadline()
        })
        let window = receipt.info
        switch input.kind {
        case .move:
            let point = try receipt.geometry.localPoint(input.point)
            try native.move(window: window, x: point.x, y: point.y)
        case .click:
            let point = try receipt.geometry.localPoint(input.point)
            let buttonName = normalize(input.button ?? "")
            guard let button = buttonName.isEmpty ? .left : SurfacePointerButton(rawValue: buttonName) else {
                throw SurfaceControlError.invalidInput
            }
            try native.click(window: window, x: point.x, y: point.y, button: button)
        case .drag:
            let start = try receipt.geometry.localPoint(input.point)
            let end = try receipt.geometry.localPoint(input.end)
            try native.drag(window: window, from: start, to: end)
        case .scroll:
            let point = try receipt.geometry.localPoint(input.point)
            let x = input.deltaX ?? 0
            let y = input.deltaY ?? 0
            guard (-1_000_000...1_000_000).contains(x), (-1_000_000...1_000_000).contains(y) else {
                throw SurfaceControlError.invalidInput
            }
            try native.scroll(window: window, x: point.x, y: point.y, deltaX: x, deltaY: y)
        case .text, .key:
            // AppKit routes keys to the current key responder, even with an explicit window number.
            throw SurfaceControlError.unsupported
        }
        return empty
    }

    private func observeAccessibility(_ call: Call) throws -> Data {
        let request: AccessibilityObservationRequest = try call.decodePayload()
        let deadline = try requestDeadline(call, requested: request.timeoutMS)
        let target = try refresh(request.window)
        guard (1...512).contains(request.maxElements), (1...64).contains(request.maxDepth) else {
            throw invalid("invalid accessibility limits")
        }
        let options = try AccessibilityOptions(maxElements: request.maxElements, maxDepth: request.maxDepth,
                                               includeText: request.includeText,
                                               timeout: deadline.remaining())
        let scope = AccessibilityScope(pid: target.info.pid, processStartID: target.info.processStartID, window: target.info)
        let observation = try SystemAccessibilityObserver(options: options).observe(scope: scope)
        let handles = Dictionary(uniqueKeysWithValues: observation.elements.map { ($0.handle, Handle()) })
        var records: [AccessibilityElementRecord] = []
        records.reserveCapacity(observation.elements.count)
        for element in observation.elements {
            guard let handle = handles[element.handle] else {
                throw RemoteError(code: "unavailable", message: "missing accessibility element handle")
            }
            records.append(AccessibilityElementRecord(element: handle, parent: element.parent.flatMap { handles[$0] },
                attributes: element.attributes.mapValues(AccessibilityValue.init),
                actions: element.actions, writableAttributes: element.writableAttributes))
        }
        let result = try encode(AccessibilitySnapshotRecord(status: observation.status, elements: records))
        guard result.count <= 12 * 1024 * 1024 else {
            throw RemoteError(code: "limit", message: "accessibility response exceeds the wire limit")
        }
        let snapshot = Accessibility(observation: observation,
            handles: Dictionary(uniqueKeysWithValues: handles.map { ($0.value, $0.key) }))
        try checkCompletion(call, deadline: deadline)
        accessibility = snapshot
        return result
    }

    private func resolve(_ window: Handle, _ element: Handle) throws
        -> (ScopedAccessibilityObservation, AccessibilityElementHandle) {
        _ = try refresh(window)
        guard let accessibility, let handle = accessibility.handles[element] else { throw stale }
        return (accessibility.observation, handle)
    }

    private func refresh(_ handle: Handle) throws -> Target {
        var selection = try boundTarget(handle)
        do {
            let current = try controller.currentWindow(selection.info)
            if selection.info.bounds != current.bounds { receipt = nil }
            selection.info = current
            target = selection
            return selection
        } catch SurfaceControlError.staleReference {
            retire()
            throw stale
        }
    }

    private func boundTarget(_ handle: Handle) throws -> Target {
        guard let target, target.handle == handle else { throw stale }
        return target
    }

    private func retire() {
        closed = true
        candidates.removeAll()
        receipt = nil
        accessibility = nil
        target = nil
    }

    private func requestDeadline(_ call: Call, requested: Int) throws -> WindowRequestDeadline {
        let start = DispatchTime.now()
        return try WindowRequestDeadline(start: start, seconds: timeout(call, requested: requested))
    }

    private func checkCompletion(_ call: Call, deadline: WindowRequestDeadline) throws {
        _ = try deadline.remaining()
        guard call.remainingMilliseconds > 0 else { throw SurfaceControlError.timeout }
    }

    private func timeout(_ call: Call, requested: Int = 30_000) throws -> TimeInterval {
        guard (1...30_000).contains(requested) else { throw invalid("invalid timeout") }
        let remaining = Int(call.remainingMilliseconds)
        guard remaining > 0 else { throw SurfaceControlError.timeout }
        return Double(min(remaining, requested)) / 1_000
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private func normalize(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var stale: RemoteError {
        RemoteError(code: "stale", message: "window, capture, or element handle is stale")
    }

    private func invalid(_ message: String) -> RemoteError {
        RemoteError(code: "invalid", message: message)
    }

    private func controlFailure(_ error: SurfaceControlError) -> RemoteError {
        let code: String
        switch error {
        case .invalidLimit, .invalidInput: code = "invalid"
        case .permissionDenied: code = "denied"
        case .staleReference: code = "stale"
        case .notFocused: code = "not_focused"
        case .captureTooLarge: code = "limit"
        case .nativeFailure: code = "unavailable"
        case .unsupported: code = "unsupported"
        case .timeout: code = "timeout"
        case .canceled: code = "canceled"
        }
        return RemoteError(code: code, message: "window operation failed")
    }

    private func accessibilityFailure(_ error: AccessibilityControlError) -> RemoteError {
        let code: String
        switch error {
        case .invalidInput: code = "invalid"
        case .permissionDenied: code = "denied"
        case .staleReference, .outOfScope: code = "stale"
        case .unsupported: code = "unsupported"
        case .nativeFailure: code = "unavailable"
        }
        return RemoteError(code: code, message: "accessibility operation failed")
    }
}
