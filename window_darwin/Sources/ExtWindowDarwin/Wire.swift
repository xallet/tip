import ExtSystem
import Foundation

struct Handle: Codable, Hashable {
    private let id: UUID

    init() { id = UUID() }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let id = UUID(uuidString: text), id.uuidString.lowercased() == text else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "invalid handle")
        }
        self.id = id
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(id.uuidString.lowercased())
    }
}

struct DiscoverRequest: Decodable {
    let pid: Int
    let limit: Int
}

struct WindowRequest: Decodable {
    let window: Handle
}

struct CaptureRequest: Decodable {
    let window: Handle
    let maxPixels: Int
    let maxBytes: Int
    let timeoutMS: Int

    enum CodingKeys: String, CodingKey {
        case window
        case maxPixels = "max_pixels"
        case maxBytes = "max_bytes"
        case timeoutMS = "timeout_ms"
    }
}

struct InputRequest: Decodable {
    let window: Handle
    let capture: Handle
    let input: Input
    let maxTextRunes: Int
    let timeoutMS: Int

    enum CodingKeys: String, CodingKey {
        case window, capture, input
        case maxTextRunes = "max_text_runes"
        case timeoutMS = "timeout_ms"
    }

    struct Input: Decodable {
        let kind: Kind
        let point: SurfacePoint?
        let end: SurfacePoint?
        let button: String?
        let deltaX: Int?
        let deltaY: Int?

        enum Kind: String, Decodable {
            case move = "pointer-move"
            case click = "pointer-click"
            case drag = "pointer-drag"
            case scroll = "pointer-scroll"
            case text = "keyboard-text"
            case key = "keyboard-key"
        }

        enum CodingKeys: String, CodingKey {
            case kind, point, end, button
            case deltaX = "delta_x"
            case deltaY = "delta_y"
        }
    }
}

struct WindowDescription: Encodable {
    let window: Handle
    let id: String
    let pid: Int
    let bounds: SurfaceBounds
    let features: Features?

    init(window: Handle, info: WindowInfo, features: Features? = nil) {
        self.window = window
        id = info.id
        pid = info.pid
        bounds = info.bounds
        self.features = features
    }

    struct Features: Encodable {
        enum Availability: String, Encodable { case available, denied, unsupported }
        let capture: Availability
        let pointer: Availability
        let keyboard: Availability
        let accessibility: Availability

        init(capture: Availability, windowScopeAvailable: Bool,
             accessibilityGranted: Bool, eventPostingGranted: Bool) {
            self.capture = capture
            keyboard = .unsupported
            guard windowScopeAvailable else {
                pointer = .unsupported
                accessibility = .unsupported
                return
            }
            pointer = accessibilityGranted && eventPostingGranted ? .available : .denied
            accessibility = accessibilityGranted ? .available : .denied
        }
    }
}

struct Discovery: Encodable {
    let windows: [WindowDescription]
}

struct CaptureGeometry: Encodable {
    let bounds: SurfaceBounds
    let pixelWidth: Int
    let pixelHeight: Int

    enum CodingKeys: String, CodingKey {
        case bounds
        case pixelWidth = "pixel_width"
        case pixelHeight = "pixel_height"
    }

    func localPoint(_ pixel: SurfacePoint?) throws -> SurfacePoint {
        guard let pixel, (0..<pixelWidth).contains(pixel.x), (0..<pixelHeight).contains(pixel.y) else {
            throw SurfaceControlError.invalidInput
        }
        return SurfacePoint(
            x: Int((Double(pixel.x) * Double(bounds.width) / Double(pixelWidth)).rounded(.down)),
            y: Int((Double(pixel.y) * Double(bounds.height) / Double(pixelHeight)).rounded(.down))
        )
    }
}

struct Capture: Encodable {
    let window: Handle
    let capture: Handle
    let geometry: CaptureGeometry
    let image: SurfaceCapture
}

struct AccessibilityObservationRequest: Decodable {
    let window: Handle
    let maxElements: Int
    let maxDepth: Int
    let includeText: Bool
    let timeoutMS: Int

    enum CodingKeys: String, CodingKey {
        case window
        case maxElements = "max_elements"
        case maxDepth = "max_depth"
        case includeText = "include_text"
        case timeoutMS = "timeout_ms"
    }
}

struct AccessibilityReadRequest: Decodable {
    let window: Handle
    let element: Handle
    let attribute: String
}

struct AccessibilitySetRequest: Decodable {
    let window: Handle
    let element: Handle
    let attribute: String
    let value: AccessibilityValue
}

struct AccessibilityPerformRequest: Decodable {
    let window: Handle
    let element: Handle
    let action: String
}

struct AccessibilitySnapshotRecord: Encodable {
    let status: SurfaceCollectionStatus
    let elements: [AccessibilityElementRecord]
}

struct AccessibilityElementRecord: Encodable {
    let element: Handle
    let parent: Handle?
    let attributes: [String: AccessibilityValue]
    let actions: [String]
    let writableAttributes: [String]

    enum CodingKeys: String, CodingKey {
        case element, parent, attributes, actions
        case writableAttributes = "writable_attributes"
    }
}

struct AccessibilityReadResult: Encodable {
    let value: AccessibilityValue?

    enum CodingKeys: String, CodingKey { case value }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(value, forKey: .value)
    }
}

struct AccessibilityValue: Codable {
    let native: AccessibilityAttributeValue

    init(_ native: AccessibilityAttributeValue) { self.native = native }

    private enum Kind: String, Codable {
        case string, boolean, number, point, size, range
    }

    private enum CodingKeys: String, CodingKey {
        case kind, value, x, y, width, height, location, length
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try values.decode(Kind.self, forKey: .kind)
        let fields: Set<CodingKeys>
        switch kind {
        case .string, .boolean, .number: fields = [.kind, .value]
        case .point: fields = [.kind, .x, .y]
        case .size: fields = [.kind, .width, .height]
        case .range: fields = [.kind, .location, .length]
        }
        guard Set(values.allKeys) == fields else {
            throw DecodingError.dataCorruptedError(forKey: .kind, in: values,
                                                   debugDescription: "fields do not match accessibility value kind")
        }
        switch kind {
        case .string:
            native = .string(try values.decode(String.self, forKey: .value))
        case .boolean:
            native = .boolean(try values.decode(Bool.self, forKey: .value))
        case .number:
            native = .number(try values.decode(Double.self, forKey: .value))
        case .point:
            native = .point(x: try values.decode(Double.self, forKey: .x),
                            y: try values.decode(Double.self, forKey: .y))
        case .size:
            native = .size(width: try values.decode(Double.self, forKey: .width),
                           height: try values.decode(Double.self, forKey: .height))
        case .range:
            native = .range(location: try values.decode(Int.self, forKey: .location),
                             length: try values.decode(Int.self, forKey: .length))
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch native {
        case .string(let text):
            try values.encode(Kind.string, forKey: .kind)
            try values.encode(text, forKey: .value)
        case .boolean(let flag):
            try values.encode(Kind.boolean, forKey: .kind)
            try values.encode(flag, forKey: .value)
        case .number(let number):
            try values.encode(Kind.number, forKey: .kind)
            try values.encode(number, forKey: .value)
        case .point(let x, let y):
            try values.encode(Kind.point, forKey: .kind)
            try values.encode(x, forKey: .x)
            try values.encode(y, forKey: .y)
        case .size(let width, let height):
            try values.encode(Kind.size, forKey: .kind)
            try values.encode(width, forKey: .width)
            try values.encode(height, forKey: .height)
        case .range(let location, let length):
            try values.encode(Kind.range, forKey: .kind)
            try values.encode(location, forKey: .location)
            try values.encode(length, forKey: .length)
        }
    }
}
