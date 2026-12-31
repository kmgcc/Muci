//
//  Log.swift
//  myPlayer2
//
//  kmgccc_player - Unified Logging System
//  Thread-safe and callable from any context without await.
//

import Foundation
import OSLog

// MARK: - Log Category

public enum LogCategory: String, CaseIterable, Sendable {
    case audio = "audio"
    case `import` = "import"
    case library = "library"
    case lyrics = "lyrics"
    case theme = "theme"
    case fullscreen = "fullscreen"
    case perf = "perf"
    case webview = "webview"
    case lddc = "lddc"
    case ui = "ui"
    case playback = "playback"
    case telemetry = "telemetry"
    case background = "background"
    case file = "file"
    case general = "general"
}

// MARK: - Log Level

enum LogLevel: Int, Sendable {
    case error = 0
    case warning = 1
    case info = 2
    case debug = 3
    case trace = 4
    
    nonisolated static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
    
    nonisolated var osLogType: OSLogType {
        switch self {
        case .error: return .error
        case .warning: return .default
        case .info: return .info
        case .debug, .trace: return .debug
        }
    }
    
    nonisolated var emoji: String {
        switch self {
        case .error: return "❌"
        case .warning: return "⚠️"
        case .info: return "ℹ️"
        case .debug: return "🔍"
        case .trace: return "·"
        }
    }
}

// MARK: - Log Configuration Storage

private nonisolated(unsafe) var _logConfigLock = NSLock()
private nonisolated(unsafe) var _logDebugEnabledCategories: Set<LogCategory> = []

public enum LogConfig {
    private nonisolated static let processEnvironment = ProcessInfo.processInfo.environment
    
    nonisolated static var minimumLevel: LogLevel {
        if let configuredLevel {
            return configuredLevel
        }
        return .warning
    }

    private nonisolated static let configuredLevel: LogLevel? = {
        guard let rawValue = processEnvironment["KMGCCC_LOG_LEVEL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !rawValue.isEmpty
        else {
            return nil
        }

        switch rawValue {
        case "error":
            return .error
        case "warn", "warning":
            return .warning
        case "info":
            return .info
        case "debug":
            return .debug
        case "trace":
            return .trace
        default:
            return nil
        }
    }()

    nonisolated static let webViewDebugEnabled = processEnvironment["KMGCCC_DEBUG_WEBVIEW"] == "1"

    public nonisolated static let perfDebugEnabled = processEnvironment["KMGCCC_DEBUG_PERF"] == "1"

    public nonisolated static let miniPlayerFGDebugEnabled = processEnvironment["KMGCCC_DEBUG_MINIPLAYER_FG"] == "1"

    public nonisolated static let spectrumDebugEnabled = processEnvironment["KMGCCC_DEBUG_SPECTRUM"] == "1"

    nonisolated static var debugEnabledCategories: Set<LogCategory> {
        _logConfigLock.lock()
        defer { _logConfigLock.unlock() }
        return _logDebugEnabledCategories
    }
    
    private nonisolated(unsafe) static var _audioVerbose = false
    public nonisolated static var audioVerbose: Bool {
        get { _audioVerbose || processEnvironment["KMGCCC_DEBUG_AUDIO_VERBOSE"] == "1" }
        set { _audioVerbose = newValue }
    }

    private nonisolated(unsafe) static var _sampleBusDiagnosticsVerbose = false
    /// High-frequency sampleBus health counters. Off by default; enable only
    /// while investigating visualizer / LED freezes or tap starvation.
    nonisolated static var sampleBusDiagnosticsVerbose: Bool {
        get {
            #if SAMPLEBUS_DIAGNOSTICS
            return true
            #else
            return _sampleBusDiagnosticsVerbose
                || audioVerbose
                || processEnvironment["KMGCCC_DEBUG_SAMPLEBUS"] == "1"
                || processEnvironment["KMGCCC_DEBUG_SAMPLE_BUS"] == "1"
            #endif
        }
        set { _sampleBusDiagnosticsVerbose = newValue }
    }

    private nonisolated(unsafe) static var _gaplessVerbose = false
    /// Gapless playback diagnostics (prefetch / schedule / boundary commit / AAC
    /// trim / boundary probe). Off by default so normal Debug runs aren't flooded.
    /// Set this or `KMGCCC_DEBUG_GAPLESS_VERBOSE=1` to restore the full trace.
    public nonisolated static var gaplessVerbose: Bool {
        get { _gaplessVerbose || processEnvironment["KMGCCC_DEBUG_GAPLESS_VERBOSE"] == "1" }
        set { _gaplessVerbose = newValue }
    }

    private nonisolated(unsafe) static var _themeColorVerbose = false
    public nonisolated static var themeColorVerbose: Bool {
        get { _themeColorVerbose || processEnvironment["KMGCCC_DEBUG_THEME_COLOR_VERBOSE"] == "1" }
        set { _themeColorVerbose = newValue }
    }

    private nonisolated(unsafe) static var _playbackStatsVerbose = false
    public nonisolated static var playbackStatsVerbose: Bool {
        get { _playbackStatsVerbose || processEnvironment["KMGCCC_DEBUG_PLAYBACK_STATS_VERBOSE"] == "1" }
        set { _playbackStatsVerbose = newValue }
    }

    private nonisolated(unsafe) static var _mainThreadStallLoggingEnabled = false
    public nonisolated static var mainThreadStallLoggingEnabled: Bool {
        get { _mainThreadStallLoggingEnabled || processEnvironment["KMGCCC_DEBUG_MAIN_THREAD_STALL"] == "1" }
        set { _mainThreadStallLoggingEnabled = newValue }
    }

    private nonisolated(unsafe) static var _menuDiagnosticsVerbose = false
    public nonisolated static var menuDiagnosticsVerbose: Bool {
        get { _menuDiagnosticsVerbose || processEnvironment["KMGCCC_DEBUG_MENU_DIAGNOSTICS_VERBOSE"] == "1" }
        set { _menuDiagnosticsVerbose = newValue }
    }

    private nonisolated(unsafe) static var _trackArtworkCacheVerbose = false
    public nonisolated static var trackArtworkCacheVerbose: Bool {
        get {
            #if DEBUG
            return _trackArtworkCacheVerbose
                || processEnvironment["KMGCCC_DEBUG_TRACK_ARTWORK_CACHE"] == "1"
            #else
            return _trackArtworkCacheVerbose
            #endif
        }
        set { _trackArtworkCacheVerbose = newValue }
    }

    /// Development builds only: `KMGCCC_LOG_PUBLIC=1` writes message text as
    /// public so `log show`/`log stream` can read it from the command line
    /// (benchmarks, unattended automation). Release identity always redacts.
    nonisolated static let publicMessages: Bool = {
        Bundle.main.bundleIdentifier == "kmgccc.player.dev"
            && processEnvironment["KMGCCC_LOG_PUBLIC"] == "1"
    }()

    nonisolated static let printToConsole: Bool = {
        #if DEBUG
        return processEnvironment["KMGCCC_LOG_PRINT_TO_CONSOLE"] == "1"
        #else
        return false
        #endif
    }()
    
    nonisolated static func enableDebug(for categories: LogCategory...) {
        _logConfigLock.lock()
        defer { _logConfigLock.unlock() }
        _logDebugEnabledCategories.formUnion(categories)
    }
    
    nonisolated static func enableTrace(for categories: LogCategory...) {
        _logConfigLock.lock()
        defer { _logConfigLock.unlock() }
        _logDebugEnabledCategories.formUnion(categories)
    }
    
    nonisolated static func disableDebug(for categories: LogCategory...) {
        _logConfigLock.lock()
        defer { _logConfigLock.unlock() }
        for cat in categories {
            _logDebugEnabledCategories.remove(cat)
        }
    }
    
    nonisolated static func resetDebugCategories() {
        _logConfigLock.lock()
        defer { _logConfigLock.unlock() }
        _logDebugEnabledCategories.removeAll()
    }
    
    public nonisolated static func isCategoryEnabled(_ category: LogCategory) -> Bool {
        _logConfigLock.lock()
        defer { _logConfigLock.unlock() }
        return _logDebugEnabledCategories.contains(category)
    }
}

// MARK: - Logger Cache

private nonisolated(unsafe) var _loggerCache: [LogCategory: Logger] = [:]
private nonisolated(unsafe) var _loggerCacheLock = NSLock()

nonisolated private func _getLogger(for category: LogCategory) -> Logger {
    _loggerCacheLock.lock()
    defer { _loggerCacheLock.unlock() }
    
    if let cached = _loggerCache[category] {
        return cached
    }
    
    let newLogger = Logger(subsystem: "kmg.myplayer2", category: category.rawValue)
    _loggerCache[category] = newLogger
    return newLogger
}

// MARK: - Log

public enum Log {
    
    public nonisolated static func error(
        _ message: @autoclosure () -> String,
        category: LogCategory,
        file: String = #file,
        function: String = #function,
        line: Int = #line
    ) {
        _log(level: .error, message: message(), category: category)
    }
    
    public nonisolated static func warning(
        _ message: @autoclosure () -> String,
        category: LogCategory,
        file: String = #file,
        function: String = #function,
        line: Int = #line
    ) {
        _log(level: .warning, message: message(), category: category)
    }
    
    public nonisolated static func info(
        _ message: @autoclosure () -> String,
        category: LogCategory,
        file: String = #file,
        function: String = #function,
        line: Int = #line
    ) {
        _log(level: .info, message: message(), category: category)
    }
    
    public nonisolated static func debug(
        _ message: @autoclosure () -> String,
        category: LogCategory,
        file: String = #file,
        function: String = #function,
        line: Int = #line
    ) {
        _log(level: .debug, message: message(), category: category)
    }
    
    public nonisolated static func trace(
        _ message: @autoclosure () -> String,
        category: LogCategory,
        file: String = #file,
        function: String = #function,
        line: Int = #line
    ) {
        _log(level: .trace, message: message(), category: category)
    }
    
    nonisolated static func playback(
        _ message: @autoclosure () -> String,
        level: LogLevel = .info
    ) {
        switch level {
        case .error: error(message(), category: .playback)
        case .warning: warning(message(), category: .playback)
        case .info: info(message(), category: .playback)
        case .debug: debug(message(), category: .playback)
        case .trace: trace(message(), category: .playback)
        }
    }

    /// Dedicated output path for MiniPlayer foreground diagnostics.
    /// Bypasses Log's level/category gates — controlled solely by
    /// `KMGCCC_DEBUG_MINIPLAYER_FG=1` at process launch.
    public nonisolated static func miniPlayerFG(
        _ message: @autoclosure () -> String
    ) {
        guard LogConfig.miniPlayerFGDebugEnabled else { return }
        let msg = message()
        let logger = _getLogger(for: .ui)
        logger.info("\(msg)")
        if LogConfig.printToConsole {
            print(msg)
        }
    }

    /// Dedicated debug output for sampleBus counters. Uses the shared audio
    /// category and OSLog debug level, but is gated by a narrow opt-in flag so
    /// routine playback never prints high-frequency visualizer diagnostics.
    public nonisolated static func sampleBusDebug(
        _ message: @autoclosure () -> String
    ) {
        guard LogConfig.sampleBusDiagnosticsVerbose else { return }
        let msg = "\(LogLevel.debug.emoji)[\(LogCategory.audio.rawValue)] \(message())"
        let logger = _getLogger(for: .audio)
        logger.debug("\(msg)")
        if LogConfig.printToConsole {
            print(msg)
        }
    }
}

// MARK: - Internal Log Function

nonisolated private func _log(
    level: LogLevel,
    message: String,
    category: LogCategory
) {
    let passesMinimumLevel = level.rawValue <= LogConfig.minimumLevel.rawValue
    let passesExplicitDebugCategory = level.rawValue >= LogLevel.debug.rawValue
        && LogConfig.isCategoryEnabled(category)
    guard passesMinimumLevel || passesExplicitDebugCategory else { return }
    
    let prefix = "\(level.emoji)[\(category.rawValue)]"
    let formattedMessage = "\(prefix) \(message)"
    
    let logger = _getLogger(for: category)
    
    if LogConfig.publicMessages {
        switch level {
        case .error:
            logger.error("\(formattedMessage, privacy: .public)")
        case .warning:
            logger.warning("\(formattedMessage, privacy: .public)")
        case .info:
            logger.info("\(formattedMessage, privacy: .public)")
        case .debug, .trace:
            logger.debug("\(formattedMessage, privacy: .public)")
        }
    } else {
        switch level {
        case .error:
            logger.error("\(formattedMessage)")
        case .warning:
            logger.warning("\(formattedMessage)")
        case .info:
            logger.info("\(formattedMessage)")
        case .debug, .trace:
            logger.debug("\(formattedMessage)")
        }
    }
    
    if LogConfig.printToConsole {
        print(formattedMessage)
    }
}

// MARK: - Logger Extension for Warning

extension Logger {
    public nonisolated func warning(_ message: String) {
        log("\(message)")
    }
}
