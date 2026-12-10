// A macOS fixture for exact-window input and Accessibility delivery.
// The packaged adapter never reads this fixture's control or observation files.
import AppKit
import CoreGraphics

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let stateURL = directory.appendingPathComponent("state.json")
let commandURL = directory.appendingPathComponent("command.json")

final class Marker: NSView {
    let name: String
    let marker: NSRect
    let field: NSTextField
    var downs = 0
    var hits = 0
    var presses = 0
    var keys = 0
    var generation = 0
    var pointerCounts: [String: Int] = [:]
    var pointerPoints: [String: [Int]] = [:]
    var movePoints: [[Int]] = []
    var scrollDelta: [CGFloat] = []
    private var button: NSButton?

    init(_ name: String) {
        self.name = name
        self.marker = NSRect(x: name == "A" ? 40 : 145, y: name == "A" ? 30 : 50, width: 36, height: 36)
        self.field = NSTextField(string: "Initial \(name)")
        super.init(frame: .zero)
        field.frame = NSRect(x: 15, y: 140, width: 180, height: 24)
        field.setAccessibilityIdentifier("fixture.field.\(name)")
        addSubview(field)
        replaceButton()
        NotificationCenter.default.addObserver(
            self, selector: #selector(textChanged(_:)), name: NSControl.textDidChangeNotification, object: field)
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override var acceptsFirstResponder: Bool { true }

    func replaceButton() {
        let replacement = NSButton(title: "Press \(name)", target: self, action: #selector(press))
        replacement.frame = NSRect(x: 14, y: 106, width: 100, height: 26)
        replacement.setAccessibilityIdentifier("fixture.button.\(name)")
        if let button {
            replaceSubview(button, with: replacement)
        } else {
            addSubview(replacement)
        }
        button = replacement
        generation += 1
    }

    @objc private func press() {
        presses += 1
        delegate.write()
    }

    @objc private func textChanged(_ notification: Notification) {
        delegate.write()
    }

    override func mouseDown(with event: NSEvent) {
        downs += 1
        if marker.contains(convert(event.locationInWindow, from: nil)) { hits += 1 }
        recordPointer("down", event)
    }

    override func mouseUp(with event: NSEvent) { recordPointer("up", event) }
    override func mouseMoved(with event: NSEvent) { recordPointer("move", event) }
    override func mouseDragged(with event: NSEvent) { recordPointer("drag", event) }
    override func scrollWheel(with event: NSEvent) {
        scrollDelta = [event.scrollingDeltaX, event.scrollingDeltaY]
        recordPointer("scroll", event)
    }

    private func recordPointer(_ kind: String, _ event: NSEvent) {
        guard let window else { return }
        let point = [Int(event.locationInWindow.x), Int(window.frame.height - event.locationInWindow.y)]
        pointerPoints[kind] = point
        pointerCounts[kind, default: 0] += 1
        if kind == "move" { movePoints = Array((movePoints + [point]).suffix(64)) }
        delegate.write()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).setFill()
        marker.fill()
    }
}

final class Fixture: NSObject, NSApplicationDelegate {
    private var windows: [String: NSWindow] = [:]
    private var views: [String: Marker] = [:]
    private var lastCommand: String?
    private var capturedMarker: [String: Int]?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let screen = NSScreen.main else { exit(1) }
        for (index, name) in ["A", "B"].enumerated() {
            let visible = screen.visibleFrame
            createWindow(name, content: NSRect(x: visible.minX + 40 + CGFloat(index * 280),
                                               y: visible.midY - 100, width: 230, height: 180))
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  let window = self.windows.first(where: { $0.value.windowNumber == event.windowNumber }) else {
                return event
            }
            self.views[window.key]?.keys += 1
            self.write()
            return event
        }
        NSApp.activate(ignoringOtherApps: true)
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.step()
        }
        write()
    }

    private func createWindow(_ name: String, content: NSRect) {
        let window = NSWindow(contentRect: content, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Ext selected window fixture \(name)"
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        let view = Marker(name)
        window.contentView = view
        window.makeFirstResponder(view)
        views[name] = view
        windows[name] = window
        window.makeKeyAndOrderFront(nil)
    }

    private func step() {
        guard FileManager.default.fileExists(atPath: directory.path) else { NSApp.terminate(nil); return }
        if let data = try? Data(contentsOf: commandURL),
           let command = try? JSONDecoder().decode(Command.self, from: data),
           command.id != lastCommand,
           let window = windows[command.window],
           let view = views[command.window] {
            switch command.operation {
            case "focus":
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            case "move":
                window.setFrameOrigin(NSPoint(x: window.frame.minX + 35, y: window.frame.minY + 17))
            case "replace":
                view.replaceButton()
            case "replace-window":
                // Present the new window while the old one still owns its native ID.
                createWindow(command.window, content: window.contentRect(forFrameRect: window.frame))
                window.close()
            case "sample":
                capturedMarker = markerInCapture()
            case "state":
                break
            case "close":
                window.close()
                windows.removeValue(forKey: command.window)
                views.removeValue(forKey: command.window)
            default:
                exit(2)
            }
            lastCommand = command.id
        }
        write()
    }

    private func markerInCapture() -> [String: Int]? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("capture.png")),
              let image = NSBitmapImageRep(data: data) else { return nil }
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        for y in 0..<image.pixelsHigh {
            for x in 0..<image.pixelsWide {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      color.redComponent > 0.8, color.greenComponent < 0.35, color.blueComponent < 0.35 else {
                    continue
                }
                minX = min(minX, x)
                minY = min(minY, y)
                maxX = max(maxX, x)
                maxY = max(maxY, y)
            }
        }
        guard maxX >= 0 else { return nil }
        return ["x": (minX + maxX) / 2, "y": (minY + maxY) / 2]
    }

    func write() {
        var entries: [String: Any] = [:]
        for (name, window) in windows {
            guard let view = views[name],
                  let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(window.windowNumber))
                    as? [[String: Any]],
                  let bounds = rows.first?[kCGWindowBounds as String] as? [String: Double] else { continue }
            let marker = view.convert(NSPoint(x: view.marker.midX, y: view.marker.midY), to: nil)
            let text = view.field.currentEditor()?.string ?? view.field.stringValue
            entries[name] = [
                "bounds": ["x": bounds["X"], "y": bounds["Y"],
                           "width": bounds["Width"], "height": bounds["Height"]].compactMapValues { $0 },
                "marker": ["x": marker.x, "y": window.frame.height - marker.y],
                "key": window.isKeyWindow,
                "windowNumber": window.windowNumber,
                "downs": view.downs, "hits": view.hits, "presses": view.presses, "keys": view.keys,
                "pointerCounts": view.pointerCounts, "pointerPoints": view.pointerPoints, "movePoints": view.movePoints,
                "scrollDelta": view.scrollDelta,
                "buttonGeneration": view.generation, "text": text,
            ]
        }
        var state: [String: Any] = [
            "pid": Int(getpid()), "active": NSApp.isActive, "windows": entries,
            "command": lastCommand ?? "",
        ]
        state["capturedMarker"] = capturedMarker
        if let data = try? JSONSerialization.data(withJSONObject: state) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }

    private struct Command: Decodable {
        let id: String
        let window: String
        let operation: String
    }
}

let app = NSApplication.shared
let delegate = Fixture()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
