import Foundation

/// 预览由窗口持有；不改系统时钟，也不把预览值写进主题或同步配置。
public enum ChristmasMode: String, CaseIterable {
    case automatic, snow, day, night, off

    var previewOrAutomatic: Self { self == .off ? .automatic : self }

    func whenEnabled(_ enabled: Bool) -> Self { enabled ? self : .off }
}

/// 以本地公历为准，不依赖账户地区、系统外观或定位权限。
public struct ChristmasSeason: Equatable {
    public nonisolated let isActive: Bool
    public nonisolated let showsTree: Bool
    public nonisolated let night: Double
    /// 当地 YYYYMMDD。装饰在重绘、重启和切换光照时保持不变。
    public nonisolated let daySeed: UInt64

    private static let inactive = Self(isActive: false, showsTree: false, night: 0, daySeed: 0)
    private static let snowDays = 18...31
    private static let treeDay = 24
    private static let dawn = 360..<450      // 06:00–07:30
    private static let dusk = 990..<1080     // 16:30–18:00

    public static func resolve(
        at date: Date = Date(),
        mode: ChristmasMode = .automatic,
        timeZone: TimeZone = .autoupdatingCurrent,
        alwaysActive: Bool = false,
        systemDark: Bool? = nil
    ) -> Self {
        guard mode != .off else { return .inactive }
        let calendar = localCalendar(timeZone)
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day,
              alwaysActive || mode != .automatic || (month == 12 && snowDays.contains(day)) else { return .inactive }

        let night: Double
        switch mode {
        case .day: night = 0
        case .night: night = 1
        default:
            if mode == .automatic, let systemDark {
                night = systemDark ? 1 : 0
            } else {
                let minute = Double((parts.hour ?? 0) * 60 + (parts.minute ?? 0)) + Double(parts.second ?? 0) / 60
                night = 1 - smoothStep(minute, over: dawn) + smoothStep(minute, over: dusk)
            }
        }

        return Self(
            isActive: true,
            showsTree: mode == .automatic ? (alwaysActive || day >= treeDay) : mode != .snow,
            night: night,
            daySeed: UInt64(year * 10_000 + month * 100 + day)
        )
    }

    /// 调用方在唤醒、时钟或时区变化时另行重算。淡入时隔 30 秒更新；其他时间直接等下一处边界。
    public static func nextUpdate(
        after date: Date = Date(),
        mode: ChristmasMode = .automatic,
        timeZone: TimeZone = .autoupdatingCurrent,
        alwaysActive: Bool = false
    ) -> Date? {
        guard mode != .off else { return nil }
        let calendar = localCalendar(timeZone)
        if mode == .automatic && !resolve(at: date, mode: mode, timeZone: timeZone, alwaysActive: alwaysActive).isActive {
            return calendar.nextDate(
                after: date,
                matching: DateComponents(month: 12, day: snowDays.lowerBound, hour: 0, minute: 0, second: 0),
                matchingPolicy: .nextTime
            )
        }

        if mode == .automatic || mode == .snow {
            let minute = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
            for transition in [dawn, dusk] where minute < transition.upperBound {
                let inTwilight = transition.contains(minute)
                let boundary = inTwilight ? transition.upperBound : transition.lowerBound
                if let next = calendar.date(bySettingHour: boundary / 60, minute: boundary % 60, second: 0, of: date),
                   next > date {
                    return inTwilight ? min(date.addingTimeInterval(30), next) : next
                }
            }
        }

        // 按当地午夜换装，不能假设一天总有 86,400 秒。
        return calendar.dateInterval(of: .day, for: date)?.end
    }

    /// The overlay follows the calendar, not the saved preference.
    static func paletteID(preferred: String, year: Int?, overriddenYear: Int?) -> String {
        guard let year, year != overriddenYear else { return preferred }
        return "christmas"
    }

    /// 每日降雪节奏（本地 24 小时）：大部分时间在轻雪与柔和阵雪之间自然起伏，
    /// 一天中穿插 7 段约 35–55 分钟的停雪放晴间隙（带 3.5 分钟渐停/渐起过渡），
    /// 按 `daySeed` 每日微调起止时刻与时长。手动预览模式固定返回 1.0。
    public static func snowfallIntensity(
        at date: Date = Date(),
        mode: ChristmasMode = .automatic,
        daySeed: UInt64,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> Double {
        guard mode != .off else { return 0 }
        guard mode == .automatic else { return 1 }
        let calendar = localCalendar(timeZone)
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        let minute = Double((parts.hour ?? 0) * 60 + (parts.minute ?? 0))
            + Double(parts.second ?? 0) / 60.0
        return snowfallIntensity(atMinute: minute, daySeed: daySeed)
    }

    static func snowfallIntensity(atMinute minute: Double, daySeed: UInt64) -> Double {
        let m = minute.truncatingRemainder(dividingBy: 1440)
        let t = m < 0 ? m + 1440 : m
        let ramp = 3.5

        // 7 段全天自然停雪放晴间隙（累计约 5 小时，约占全天 21%）：
        // 凌晨静歇 / 拂晓微晴 / 上午放晴 / 午间停雪 / 午后小憩 / 晚饭后静夜 / 深夜放晴
        let templates: [(center: Double, halfSpan: Double, jitter: Double)] = [
            (162, 27, 16),  // ~02:15–03:10 凌晨静歇
            (325, 20, 14),  // ~05:05–05:45 拂晓微晴（晨雪前）
            (590, 20, 15),  // ~09:30–10:10 上午放晴
            (775, 26, 16),  // ~12:30–13:20 午间停雪
            (945, 20, 14),  // ~15:25–16:05 午后小憩（黄昏暮雪前）
            (1172, 18, 14), // ~19:15–19:50 晚饭后静夜
            (1365, 20, 15)  // ~22:25–23:05 深夜放晴
        ]

        var clearFactor = 1.0
        for (i, slot) in templates.enumerated() {
            let h1 = weatherNoise(daySeed &+ UInt64(i &* 97 &+ 13))
            let h2 = weatherNoise(daySeed &+ UInt64(i &* 193 &+ 41))
            let center = slot.center + (h1 * 2 - 1) * slot.jitter
            let half = slot.halfSpan * (0.86 + 0.28 * h2)
            let start = center - half
            let end = center + half
            if t >= start && t <= end {
                return 0
            } else if t > start - ramp && t < start {
                let u = (start - t) / ramp
                clearFactor = min(clearFactor, u * u * (3 - 2 * u))
            } else if t > end && t < end + ramp {
                let u = (t - end) / ramp
                clearFactor = min(clearFactor, u * u * (3 - 2 * u))
            }
        }

        // 自然起伏的降雪密度：黄昏与晚间稍丰盈、午后较轻盈、深夜静谧。
        let phase = weatherNoise(daySeed &+ 701) * 2 * .pi
        let wave = 0.84
            + 0.20 * sin(t * (2 * .pi / 230.0) + phase)
            + 0.12 * cos(t * (2 * .pi / 115.0) - phase * 0.7)
        let eveningLift = 0.20 * exp(-pow((t - 1110) / 180.0, 2)) // ~16:30–21:30 暮雪与夜雪
        let afternoonSoft = -0.14 * exp(-pow((t - 840) / 150.0, 2)) // ~12:00–16:00 午后偏轻
        let base = min(1.32, max(0.38, wave + eveningLift + afternoonSoft))
        return base * clearFactor
    }

    private static func weatherNoise(_ seed: UInt64) -> Double {
        var v = seed &+ 0x9E37_79B9_7F4A_7C15
        v = (v ^ (v >> 30)) &* 0xBF58_476D_1CE4_E5B9
        v = (v ^ (v >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((v ^ (v >> 31)) & 0xffff) / 65535.0
    }

    private static func localCalendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    private static func smoothStep(_ minute: Double, over window: Range<Int>) -> Double {
        let t = min(1, max(0, (minute - Double(window.lowerBound)) / Double(window.count)))
        return t * t * (3 - 2 * t)
    }
}
