//
//  DevCapture
//
//  Capture-tool companion for kmgccc_player Agent test runs. It reads a window
//  image through ScreenCaptureKit and never activates an app, moves the cursor
//  or takes over the foreground. Build and run through Tools/DevCapture/build.sh.
//

import AppKit
import Foundation
import ScreenCaptureKit

@main
struct DevCapture {
    enum Failure: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            switch self { case .message(let text): return text }
        }
    }

    static func main() async {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        do {
            try await run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(("dev-capture: \(error)\n").data(using: .utf8) ?? Data())
            exit(1)
        }
    }

    static func run(_ arguments: [String]) async throws {
        guard let command = arguments.first else { throw Failure.message(usage) }
        let options = try Options(Array(arguments.dropFirst()))
        switch command {
        case "windows":
            let pid = try options.requiredInt("pid")
            let windows = try await windows(pid: pid)
            if options.flag("json") {
                let rows = windows.map { window -> [String: Any] in
                    [
                        "windowID": window.windowID,
                        "title": window.title ?? "",
                        "width": window.frame.width,
                        "height": window.frame.height,
                        "x": window.frame.origin.x,
                        "y": window.frame.origin.y,
                        "layer": window.windowLayer,
                    ]
                }
                let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
                print(String(data: data, encoding: .utf8) ?? "[]")
            } else {
                for window in windows {
                    print("\(window.windowID)\t\(Int(window.frame.width))x\(Int(window.frame.height))\t\(window.title ?? "")")
                }
            }

        case "capture":
            let pid = try options.requiredInt("pid")
            let output = options.required("out")
            let window = try await selectWindow(pid: pid, options: options)
            let image = try await capture(window: window, scale: options.double("scale") ?? 2)
            try write(image: image, to: URL(fileURLWithPath: output), jpeg: output.hasSuffix(".jpg") || output.hasSuffix(".jpeg"))
            print("captured \(Int(image.width))x\(Int(image.height)) -> \(output)")

        case "frames":
            let pid = try options.requiredInt("pid")
            let directory = options.required("out-dir")
            let count = try options.requiredInt("count")
            let intervalMs = max(options.int("interval-ms") ?? 100, 16)
            let window = try await selectWindow(pid: pid, options: options)
            let scale = options.double("scale") ?? 2
            let format = options.value("format") ?? "jpg"
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            var log = ""
            var target = ContinuousClock.now
            for index in 0..<count {
                let started = Date()
                let uptime = ProcessInfo.processInfo.systemUptime
                let image = try await capture(window: window, scale: scale)
                let name = String(format: "frame-%06d.%@", index, format)
                let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
                try write(image: image, to: url, jpeg: format == "jpg" || format == "jpeg")
                log += "{\"index\":\(index),\"uptime\":\(uptime),\"wall\":\(started.timeIntervalSince1970),\"file\":\"\(name)\",\"width\":\(Int(image.width)),\"height\":\(Int(image.height))}\n"
                target = target.advanced(by: .milliseconds(intervalMs))
                let now = ContinuousClock.now
                if target > now {
                    try? await Task.sleep(until: target, clock: .continuous)
                } else {
                    target = now
                }
            }
            try log.write(to: URL(fileURLWithPath: directory).appendingPathComponent("frames.jsonl"), atomically: true, encoding: .utf8)
            print("captured \(count) frames at \(intervalMs)ms -> \(directory)")

        default:
            throw Failure.message(usage)
        }
    }

    static let usage = """
    usage:
      dev-capture windows --pid <pid> [--json]
      dev-capture capture --pid <pid> --out <file.png|jpg> [--window <id>|--title <text>] [--scale 2]
      dev-capture frames --pid <pid> --out-dir <dir> --count <n> [--interval-ms 100] [--window <id>|--title <text>] [--scale 2] [--format jpg]
    """

    static func windows(pid: Int) async throws -> [SCWindow] {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw Failure.message(
                "ScreenCaptureKit is unavailable (\(error)). Grant Screen Recording to the terminal running the Agent."
            )
        }
        return content.windows
            .filter { Int($0.owningApplication?.processID ?? 0) == pid }
            .filter { $0.frame.width >= 200 && $0.frame.height >= 120 }
            .sorted { lhs, rhs in
                let left = lhs.frame.width * lhs.frame.height
                let right = rhs.frame.width * rhs.frame.height
                return left > right
            }
    }

    static func selectWindow(pid: Int, options: Options) async throws -> SCWindow {
        let windows = try await windows(pid: pid)
        guard !windows.isEmpty else {
            throw Failure.message("No capturable window for pid \(pid).")
        }
        if let raw = options.value("window"), let id = UInt32(raw) {
            guard let window = windows.first(where: { $0.windowID == id }) else {
                throw Failure.message("No window \(id) for pid \(pid).")
            }
            return window
        }
        if let title = options.value("title") {
            guard let window = windows.first(where: { ($0.title ?? "").contains(title) }) else {
                throw Failure.message("No window whose title contains \(title).")
            }
            return window
        }
        return windows[0]
    }

    static func capture(window: SCWindow, scale: Double) async throws -> CGImage {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        configuration.width = max(Int(window.frame.width * scale), 1)
        configuration.height = max(Int(window.frame.height * scale), 1)
        configuration.showsCursor = false
        configuration.captureResolution = .best
        do {
            return try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
        } catch {
            throw Failure.message("Capture failed: \(error)")
        }
    }

    static func write(image: CGImage, to url: URL, jpeg: Bool) throws {
        let representation = NSBitmapImageRep(cgImage: image)
        let type: NSBitmapImageRep.FileType = jpeg ? .jpeg : .png
        let properties: [NSBitmapImageRep.PropertyKey: Any] = jpeg
            ? [.compressionFactor: 0.88]
            : [:]
        guard let data = representation.representation(using: type, properties: properties) else {
            throw Failure.message("Could not encode image.")
        }
        try data.write(to: url)
    }
}

struct Options {
    private var values: [String: String] = [:]
    private var flags: Set<String> = []

    init(_ arguments: [String]) throws {
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            guard argument.hasPrefix("--") else {
                throw DevCapture.Failure.message("Unexpected argument \(argument).")
            }
            let key = String(argument.dropFirst(2))
            if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") {
                values[key] = arguments[index + 1]
                index += 2
            } else {
                flags.insert(key)
                index += 1
            }
        }
    }

    func value(_ key: String) -> String? { values[key] }
    func flag(_ key: String) -> Bool { flags.contains(key) }
    func required(_ key: String) -> String {
        guard let value = values[key] else {
            fatalError("missing --\(key)")
        }
        return value
    }
    func int(_ key: String) -> Int? { values[key].flatMap(Int.init) }
    func double(_ key: String) -> Double? { values[key].flatMap(Double.init) }
    func requiredInt(_ key: String) throws -> Int {
        guard let value = int(key) else {
            throw DevCapture.Failure.message("--\(key) needs an integer.")
        }
        return value
    }
}
