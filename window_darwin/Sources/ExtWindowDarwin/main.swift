import CryptoKit
import ExtPluginGuest
import Foundation

let contract = Contract(name: "ext.system.surface.session", version: "v1", operations: [
    Operation(name: "discover", surface: "observation"),
    Operation(name: "bind", surface: "action"),
    Operation(name: "describe", surface: "observation"),
    Operation(name: "capture", surface: "observation"),
    Operation(name: "input", surface: "action"),
    Operation(name: "ax-observe", surface: "observation"),
    Operation(name: "ax-read", surface: "observation"),
    Operation(name: "ax-set", surface: "action"),
    Operation(name: "ax-perform", surface: "action"),
    Operation(name: "close", surface: "action"),
])

// The JSON-lines worker waits for AppKit and ScreenCaptureKit on the main actor.
private final class Invocation: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    var result: Result<Data, Error>?
}

@MainActor private func serve(_ descriptor: Descriptor) throws {
    let session = SelectedWindow()
    let guest = try Guest(descriptor: descriptor, maxCallMilliseconds: 30_000) { call in
        let invocation = Invocation()
        Task { @MainActor in
            defer { invocation.ready.signal() }
            do {
                invocation.result = .success(try await session.invoke(call))
            } catch {
                invocation.result = .failure(error)
            }
        }
        invocation.ready.wait()
        guard let result = invocation.result else {
            throw RemoteError(code: "unavailable", message: "window worker failed")
        }
        return try result.get()
    }
    DispatchQueue.global(qos: .userInitiated).async {
        do {
            try JSONLine.serveStandardIO(guest)
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("window_darwin: \(error)\n".utf8))
            exit(1)
        }
    }
    RunLoop.main.run()
}

do {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0])
    let digest = SHA256.hash(data: try Data(contentsOf: executable, options: .mappedIfSafe))
    let revision = digest.map { String(format: "%02x", $0) }.joined()
    let descriptor = Descriptor(identity: Identity(id: "window_darwin", revision: revision, version: "1.0.0"),
                                contracts: [contract])
    switch Array(CommandLine.arguments.dropFirst()) {
    case ["descriptor"]:
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(descriptor))
        FileHandle.standardOutput.write(Data([0x0a]))
    case [], ["run"]:
        try MainActor.assumeIsolated { try serve(descriptor) }
    default:
        exit(2)
    }
} catch {
    FileHandle.standardError.write(Data("window_darwin: \(error)\n".utf8))
    exit(1)
}
