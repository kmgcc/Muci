import AppKit
import Combine
import Foundation
import MuciChristmas
import MuciFoundation

/// 季节装饰的偏好、节期窗口调度与关闭按钮状态。场景由 `ChristmasSeasonController` 呈现。
///
/// 默认开启：用户更新后不会立即显示，安静等待当地公历 12 月 18 日自动点亮；
/// 非节期期间不挂载任何渲染或模拟视图。关闭按钮每次启动在装饰首次出现后
/// 保留 10 分钟，期间未点击便自动收起。
@MainActor
final class SeasonalEffects: ObservableObject {
    static let shared = SeasonalEffects()

    static let enabledDefaultsKey = "seasonalChristmasEnabled"
    static let userSaltDefaultsKey = "seasonalChristmasUserSalt"
    static let closeButtonLifetime: TimeInterval = 10 * 60

    /// 每台设备持久化的随机盐，使不同用户在同一天轮换到的预制挂饰与礼盒组合各不相同，
    /// 同时同一天内重启或切换昼夜保持一致，次日当地午夜自动轮换。
    let userSalt: UInt64

    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledDefaultsKey)
            if isEnabled { isHeldBackInTestMode = false } else { hideCloseButton() }
            refreshSeasonWindow()
        }
    }

    /// 当地公历是否处于季节装饰窗口（12 月 18–31 日），或 Debug 启动参数显式强制开启。
    /// 非节期时为 false，确保播放条不挂载任何装饰宿主视图与物理模拟。
    @Published private(set) var isWithinSeasonWindow = false

    @Published private(set) var showsCloseButton = false

    /// 由控制器按日期与偏好更新。
    private(set) var isSeasonActive = false

    /// 测试模式下不自动出现；在设置中打开开关即视为主动要求。
    private var isHeldBackInTestMode = AppTestMode.isEnabled

    private var closeButtonOffered = false
    private var closeTimer: Timer?
    private var windowScheduleTimer: Timer?
    private var observers: [NSObjectProtocol] = []

    /// 仅在 Debug 构建中读取本次启动命令行参数（argumentDomain），不持久化、不带参数绝不生效。
    static var debugLaunchMode: ChristmasMode {
        #if DEBUG
        let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        let raw = (args["MuciChristmasMode"] as? String) ?? ""
        return ChristmasMode(rawValue: raw) ?? .automatic
        #else
        return .automatic
        #endif
    }

    static var isDebugForced: Bool {
        #if DEBUG
        let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if let flag = args["MuciChristmasForce"] {
            if let boolVal = flag as? Bool { return boolVal }
            if let numVal = flag as? NSNumber { return numVal.boolValue }
            if let strVal = flag as? String {
                let lower = strVal.lowercased()
                return lower == "yes" || lower == "true" || lower == "1"
            }
        }
        return false
        #else
        return false
        #endif
    }

    private init() {
        let defaults = UserDefaults.standard
        isEnabled = defaults.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true
        if let saved = defaults.object(forKey: Self.userSaltDefaultsKey) as? NSNumber,
           saved.uint64Value != 0 {
            userSalt = saved.uint64Value
        } else {
            let generated = UInt64.random(in: 1...UInt64.max)
            if !AppTestMode.isEnabled {
                defaults.set(NSNumber(value: generated), forKey: Self.userSaltDefaultsKey)
            }
            userSalt = generated
        }
        installCalendarObservers()
        refreshSeasonWindow()
    }

    func setSeasonActive(_ active: Bool) {
        isSeasonActive = active
        if active {
            offerCloseButtonIfNeeded()
        } else {
            hideCloseButton()
        }
    }

    /// 点击关闭按钮：记住偏好，设置中可重新开启。
    func dismissByUser() {
        isEnabled = false
    }

    private func installCalendarObservers() {
        let center = NotificationCenter.default
        for name in [Notification.Name.NSCalendarDayChanged,
                     Notification.Name.NSSystemClockDidChange,
                     Notification.Name.NSSystemTimeZoneDidChange] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshSeasonWindow() }
            }
            observers.append(token)
        }
        let workspaceToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSeasonWindow() }
        }
        observers.append(workspaceToken)
    }

    /// 决定节期窗口使用的模式。测试模式只压下自动出现的装饰，启动参数显式指定时照常显示。
    static func windowMode(
        isEnabled: Bool, isForced: Bool, launchMode: ChristmasMode, isHeldBack: Bool
    ) -> ChristmasMode {
        guard isEnabled || isForced else { return .off }
        if isHeldBack, !isForced, launchMode == .automatic { return .off }
        return launchMode
    }

    private func refreshSeasonWindow() {
        let now = Date()
        let forced = Self.isDebugForced
        let mode = Self.windowMode(
            isEnabled: isEnabled, isForced: forced,
            launchMode: Self.debugLaunchMode, isHeldBack: isHeldBackInTestMode
        )
        let resolved = ChristmasSeason.resolve(at: now, mode: mode, alwaysActive: forced)
        if isWithinSeasonWindow != resolved.isActive {
            isWithinSeasonWindow = resolved.isActive
        }
        if !resolved.isActive {
            setSeasonActive(false)
        }

        windowScheduleTimer?.invalidate()
        windowScheduleTimer = nil
        if let next = ChristmasSeason.nextUpdate(after: now, mode: mode, alwaysActive: forced) {
            let timer = Timer(fire: max(next, now.addingTimeInterval(0.5)), interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshSeasonWindow() }
            }
            timer.tolerance = 5
            RunLoop.main.add(timer, forMode: .common)
            windowScheduleTimer = timer
        }
    }

    private func offerCloseButtonIfNeeded() {
        guard isEnabled, isSeasonActive, !closeButtonOffered else { return }
        closeButtonOffered = true
        showsCloseButton = true
        let timer = Timer(timeInterval: Self.closeButtonLifetime, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideCloseButton() }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        closeTimer = timer
    }

    private func hideCloseButton() {
        closeTimer?.invalidate()
        closeTimer = nil
        if showsCloseButton { showsCloseButton = false }
    }
}
