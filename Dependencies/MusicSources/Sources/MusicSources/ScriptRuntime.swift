import CryptoKit
import Foundation
@preconcurrency import JavaScriptCore

/// What the app gives a plugin. Secrets stay with the app: `setting` reads
/// them from wherever it keeps them.
public struct PluginServices: Sendable {
    public var setting: @Sendable (String) -> String
    public var load: @Sendable (String) -> String?
    public var save: @Sendable (String, String?) -> Void
    public var language: @Sendable () -> String
    public var log: @Sendable (_ level: String, _ message: String) -> Void

    public init(setting: @escaping @Sendable (String) -> String,
                load: @escaping @Sendable (String) -> String? = { _ in nil },
                save: @escaping @Sendable (String, String?) -> Void = { _, _ in },
                language: @escaping @Sendable () -> String = { Locale.preferredLanguages.first ?? "en" },
                log: @escaping @Sendable (String, String) -> Void = { _, _ in }) {
        self.setting = setting
        self.load = load
        self.save = save
        self.language = language
        self.log = log
    }
}

/// One plugin's script in its own JavaScriptCore context, on its own queue.
/// Nothing here touches the main thread. The context has no files, processes
/// or network beyond `fetch`, which `allows` decides on.
///
/// `@unchecked Sendable`: `context` and `calls` belong to `queue`.
final class ScriptRuntime: @unchecked Sendable {
    /// The functions the plugin exports.
    let exports: Set<String>

    private static let entryLimit: TimeInterval = 5
    private static let bodyLimit = 32 * 1024 * 1024

    private let queue: DispatchQueue
    private let context: JSContext
    private let session: URLSession
    private var calls: [Int: CheckedContinuation<Data, any Error>] = [:]
    private var nextCall = 1
    private var closed = false

    init(id: String, source: String, services: PluginServices, allows: @escaping @Sendable (URL) -> Bool) throws {
        let queue = DispatchQueue(label: "music-source.\(id)", qos: .userInitiated)
        guard let context = JSContext() else { throw SourceError.failed("no script engine") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: RedirectGuard(allows: allows), delegateQueue: nil)
        let module = try PluginModule(source)

        let exports: Set<String> = try queue.sync {
            context.name = "plugin \(id)"
            Self.limitRunTime(context)
            context.setObject(JSValue(newObjectIn: context), forKeyedSubscript: "__native" as NSString)
            let native = context.objectForKeyedSubscript("__native")!
            weak let engine = context
            let settle: @Sendable (Int, Bool, String) -> Void = { id, ok, text in
                queue.async { _ = engine?.objectForKeyedSubscript("__settle")?.call(withArguments: [id, ok, text]) }
            }
            let fetch: @convention(block) (Int, String) -> Void = { id, text in
                Self.fetch(text, session: session, allows: allows) { ok, answer in settle(id, ok, answer) }
            }
            let timer: @convention(block) (Int, Double) -> Void = { id, ms in
                queue.asyncAfter(deadline: .now() + ms / 1000) { settle(id, true, "null") }
            }
            let setting: @convention(block) (String) -> String = { services.setting($0) }
            let language: @convention(block) () -> String = { services.language() }
            let load: @convention(block) (String) -> String? = { services.load($0) }
            let save: @convention(block) (String, String) -> Void = { services.save($0, $1) }
            let forget: @convention(block) (String) -> Void = { services.save($0, nil) }
            let log: @convention(block) (String, String) -> Void = { services.log($0, $1) }
            let md5: @convention(block) (String) -> String = {
                Insecure.MD5.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined()
            }
            let randomHex: @convention(block) (Int) -> String = { count in
                (0..<max(1, min(count, 64))).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            }
            for (name, block) in [("fetch", fetch as Any), ("timer", timer), ("setting", setting), ("language", language), ("load", load),
                                  ("save", save), ("forget", forget), ("log", log), ("md5", md5), ("randomHex", randomHex)] {
                native.setObject(block, forKeyedSubscript: name as NSString)
            }
            return try Self.start(module, in: context, native: native)
        }
        self.exports = exports
        self.queue = queue
        self.context = context
        self.session = session
        queue.sync { [weak self] in
            let finish: @convention(block) (Int, Bool, String) -> Void = { id, ok, text in
                self?.finish(id, ok ? .success(Data(text.utf8)) : .failure(Self.error(text)))
            }
            context.setObject(finish, forKeyedSubscript: "__finish" as NSString)
        }
    }

    private static func start(_ module: PluginModule, in context: JSContext, native: JSValue) throws -> Set<String> {
        // `finish` reaches the runtime, which exists only after this returns.
        context.evaluateScript("__native.finish = (id, ok, text) => globalThis.__finish(id, ok, text)")
        context.evaluateScript(prelude)
        context.evaluateScript(module.script, withSourceURL: URL(fileURLWithPath: "index.js"))
        if let exception = context.exception {
            throw SourceError.failed("\(exception) (line \(exception.objectForKeyedSubscript("line")?.toString() ?? "?"))")
        }
        let names = context.evaluateScript("Object.keys(__exports).filter((k) => typeof __exports[k] === 'function')")
        return Set(names?.toArray() as? [String] ?? [])
    }

    /// Calls an exported function; arguments and answer are JSON.
    func call(_ name: String, _ arguments: Data, timeout: TimeInterval) async throws -> Data {
        let id = queue.sync { defer { nextCall += 1 }; return nextCall }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !closed else { return continuation.resume(throwing: CancellationError()) }
                    guard !Task.isCancelled else { return continuation.resume(throwing: CancellationError()) }
                    calls[id] = continuation
                    queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(id, .failure(SourceError.timedOut)) }
                    context.exception = nil
                    context.objectForKeyedSubscript("__invoke")?.call(withArguments: [id, name, String(decoding: arguments, as: UTF8.self)])
                    // Only a script stopped for running too long gets here.
                    if context.exception != nil { finish(id, .failure(SourceError.timedOut)) }
                }
            }
        } onCancel: {
            queue.async { [weak self] in self?.finish(id, .failure(CancellationError())) }
        }
    }

    /// Ends every call; the plugin answers nothing after this.
    func close() {
        queue.async { [self] in
            closed = true
            session.invalidateAndCancel()
            for id in Array(calls.keys) { finish(id, .failure(CancellationError())) }
        }
    }

    private func finish(_ id: Int, _ result: Result<Data, any Error>) {
        calls.removeValue(forKey: id)?.resume(with: result)
    }

    private static func error(_ text: String) -> SourceError {
        struct Answer: Decodable { var message: String; var code: String? }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: Data(text.utf8)) else { return .failed(text) }
        switch answer.code {
        case "signIn": return .signIn(answer.message)
        case "setup": return .setup(answer.message)
        case "unavailable": return .unavailable(answer.message)
        case "unreachable": return .unreachable(answer.message)
        case "hostNotAllowed": return .hostNotAllowed(answer.message)
        default: return .failed(answer.message)
        }
    }

    // MARK: Network

    private struct Request: Decodable {
        var url: String
        var method: String
        var headers: [String: String]
        var body: String?
    }

    private static func fetch(_ text: String, session: URLSession, allows: @Sendable (URL) -> Bool,
                              answer: @escaping @Sendable (Bool, String) -> Void) {
        @Sendable func json(_ object: [String: Any]) -> String {
            (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
        }
        guard let request = try? JSONDecoder().decode(Request.self, from: Data(text.utf8)), let url = URL(string: request.url) else {
            return answer(false, json(["message": "invalid address", "code": "setup"]))
        }
        guard allows(url) else {
            return answer(false, json(["message": url.host() ?? "", "code": "hostNotAllowed"]))
        }
        var http = URLRequest(url: url)
        http.httpMethod = request.method
        http.httpBody = request.body.map { Data($0.utf8) }
        for (name, value) in request.headers { http.setValue(value, forHTTPHeaderField: name) }
        session.dataTask(with: http) { data, response, error in
            guard let response = response as? HTTPURLResponse, let data else {
                // The error's own text; never the address, which may carry a sign-in token.
                return answer(false, json(["message": error?.localizedDescription ?? "no answer", "code": "unreachable"]))
            }
            guard data.count <= bodyLimit else { return answer(false, json(["message": "answer too large"])) }
            var headers: [String: String] = [:]
            for (name, value) in response.allHeaderFields { headers["\(name)".lowercased()] = "\(value)" }
            answer(true, json(["status": response.statusCode, "url": response.url?.absoluteString ?? "",
                               "headers": headers, "body": String(decoding: data, as: UTF8.self)]))
        }.resume()
    }

    // MARK: Time limit

    private typealias ShouldTerminate = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
    private typealias SetLimit = @convention(c) (JSContextGroupRef?, Double, ShouldTerminate?, UnsafeMutableRawPointer?) -> Void

    /// Stops a script that never returns. The function ships without a public
    /// header, so it is looked up; without it such a script holds its own
    /// queue, and calls still end at their timeout.
    private static func limitRunTime(_ context: JSContext) {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else { return }
        unsafeBitCast(symbol, to: SetLimit.self)(JSContextGetGroup(context.jsGlobalContextRef), entryLimit, { _, _ in true }, nil)
    }
}

/// Follows a redirect only to a host the plugin may reach, and leaves
/// credentials behind when the host changes.
final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    private let allows: @Sendable (URL) -> Bool
    init(allows: @escaping @Sendable (URL) -> Bool) { self.allows = allows }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        redirected(request, from: response.url)
    }

    func redirected(_ request: URLRequest, from origin: URL?) -> URLRequest? {
        guard let url = request.url, allows(url) else { return nil }
        guard url.host() != origin?.host() || url.port != origin?.port || url.scheme != origin?.scheme else { return request }
        var request = request
        for name in ["Authorization", "Cookie"] { request.setValue(nil, forHTTPHeaderField: name) }
        return request
    }
}

/// JavaScriptCore has no public way to load an ES module, so the `export`s of
/// a single-file plugin are turned into an object. Line numbers stay as they
/// are in the file.
struct PluginModule {
    let script: String

    init(_ source: String) throws {
        if source.contains(#/(?m)^\s*import[\s{*"']/#) { throw SourceError.failed("plugins are one file; bundle the imports") }
        var exported: [(name: String, local: String)] = []
        var body = source.replacing(#/(?m)^export\s+((?:async\s+)?function\*?|const|let|class)\s+([A-Za-z_$][\w$]*)/#) { match in
            exported.append((String(match.2), String(match.2)))
            return "\(match.1) \(match.2)"
        }
        body = body.replacing(#/(?m)^export\s*\{([^}]*)\}\s*;?/#) { match in
            for item in match.1.split(separator: ",") {
                let words = item.split(whereSeparator: \.isWhitespace).map(String.init)
                if words.count == 1 { exported.append((words[0], words[0])) }
                if words.count == 3, words[1] == "as" { exported.append((words[2], words[0])) }
            }
            return String(repeating: "\n", count: match.0.count(where: \.isNewline))
        }
        let object = exported.map { "\"\($0.name)\": \($0.local)" }.joined(separator: ", ")
        script = "globalThis.__exports = (function () { \"use strict\"; \(body)\nreturn { \(object) }; })();"
    }
}
