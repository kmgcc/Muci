import AppKit
import Combine
import MuciChristmas
import MuciColor
import MuciInterface
import MuciModels
import MuciSkins
import SwiftUI

/// 迷你播放条右侧的圣诞季节装饰视图，直接嵌入主窗口视图树以保证与窗口像素级同步。
struct ChristmasMiniPlayerOverlay: View {
    let availableBarWidth: CGFloat

    @ObservedObject private var effects = SeasonalEffects.shared
    @ObservedObject private var fullscreen = FullscreenWindowManager.shared

    static let sceneRadius: CGFloat = 136
    static let minimumBarWidth: CGFloat = 460
    /// 场景中心（x = 0）距迷你播放条右边缘的距离。
    /// 播放条为高度 50pt 的胶囊（右端圆角半径 25pt），雪堆右端在 +0.506 * R ≈ 69pt，
    /// 94pt 刚好让雪堆在平直顶边最右端（25pt）自然收口，树和礼盒稳稳立于右侧平直顶边。
    static let trailingAnchorInset: CGFloat = 94
    static let capsuleCornerRadius: CGFloat = GlassStyleTokens.miniPlayerHeight / 2
    /// 左右外延余量：给滑过胶囊圆角边缘的雪块留出完整的弧线下落与淡出空间。
    static let horizontalEdgePadding: CGFloat = 32
    static let aboveFactor: CGFloat = 1.12
    static let belowFactor: CGFloat = 0.36

    static var canvasHeight: CGFloat {
        sceneRadius * (aboveFactor + belowFactor)
    }

    private var shouldMount: Bool {
        effects.isWithinSeasonWindow
            && availableBarWidth >= Self.minimumBarWidth
            && !fullscreen.isWindowedFullscreenActive
            && !fullscreen.isWindowMiniPlayerRetracted
    }

    var body: some View {
        if shouldMount {
            let width = availableBarWidth + 2 * Self.horizontalEdgePadding
            let height = Self.canvasHeight
            let offsetX = Self.horizontalEdgePadding
            let offsetY = -(Self.sceneRadius * Self.aboveFactor)
            ChristmasSceneRepresentable(barWidth: availableBarWidth)
                .frame(width: width, height: height)
                .offset(x: offsetX, y: offsetY)
        }
    }
}

private struct ChristmasSceneRepresentable: NSViewRepresentable {
    let barWidth: CGFloat

    func makeNSView(context: Context) -> ChristmasEmbeddedHostView {
        let view = ChristmasEmbeddedHostView()
        view.updateBarWidth(barWidth)
        return view
    }

    func updateNSView(_ nsView: ChristmasEmbeddedHostView, context: Context) {
        nsView.updateBarWidth(barWidth)
    }
}

/// 嵌入主窗口的圣诞场景宿主视图：
/// - 像素级跟随主窗口和迷你播放条移动，零错位、零抖动；
/// - 仅在树、挂饰、礼盒、积雪命中时接管鼠标事件，其余区域完全穿透；
/// - 支持 EDR 高光（RGBA16Float）和窗口拖动惯性抖雪。
@MainActor
final class ChristmasEmbeddedHostView: NSView {
    private let controller = ChristmasSeasonController()
    private let hostingView: NSHostingView<ChristmasOverlayCanvasView>

    init() {
        hostingView = NSHostingView(rootView: ChristmasOverlayCanvasView(display: controller.display))
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.masksToBounds = false
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        controller.attach(hostView: self, hostingView: hostingView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        MainActor.assumeIsolated {
            controller.detach()
        }
    }

    func updateBarWidth(_ width: CGFloat) {
        controller.updateBarWidth(width)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        controller.bind(window: window)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01, let superview else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        return controller.hitTest(localPoint: local, in: bounds) != nil ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        controller.handleMouseDown(localPoint: local, in: bounds)
    }

    override func mouseDragged(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        controller.handleMouseDragged(localPoint: local, in: bounds)
    }

    override func mouseUp(with event: NSEvent) {
        controller.endActiveInteraction()
    }
}

/// 在主窗口迷你播放条右侧驱动圣诞树、礼盒、挂饰与平直积雪物理模拟。
@MainActor
final class ChristmasSeasonController: NSObject {
    let display = ChristmasDisplay()

    private weak var hostView: ChristmasEmbeddedHostView?
    private weak var hostingView: NSView?
    private weak var window: NSWindow?
    private let effects = SeasonalEffects.shared

    private enum Cadence: Equatable {
        case active, calmSnow, calmClear
        var interval: TimeInterval {
            switch self {
            case .active: 1.0 / 60.0
            case .calmSnow: 1.0 / 24.0
            case .calmClear: 1.0 / 6.0
            }
        }
        var tolerance: TimeInterval {
            switch self {
            case .active: 0.002
            case .calmSnow: 0.008
            case .calmClear: 0.030
            }
        }
    }

    private enum Interaction {
        case gift(Int)
        case ornament(Int, lastPoint: SIMD2<Double>, lastTime: TimeInterval)
        case snow(lastAngle: Double, lastPoint: SIMD2<Double>, lastTime: TimeInterval)
        case tree(tier: Int, lastPoint: SIMD2<Double>, lastTime: TimeInterval)
    }

    private let mode: ChristmasMode
    private let forcesScene: Bool
    private var barWidth: CGFloat = 600
    private var isSystemDark = false
    private var season: ChristmasSeason
    private var simulation = ChristmasScenePhysics(treeScale: ChristmasSceneRenderer.treeScale)
    private var animationTimer: Timer?
    private var calendarTimer: Timer?
    private var cadence: Cadence = .calmSnow
    private var lastTick: TimeInterval?
    private var lastHDRSample: TimeInterval = 0
    private var lastWeatherSample: TimeInterval = 0
    private var lastWindowOrigin: CGPoint?
    private var pendingDrag = CGVector.zero
    private var activeInteraction: Interaction?
    private var showingInteractiveCursor = false
    private var mouseMoveMonitor: Any?
    private var cancellables = Set<AnyCancellable>()
    private var appearanceObservation: NSKeyValueObservation?
    private var windowObservers: [NSObjectProtocol] = []

    override init() {
        mode = SeasonalEffects.debugLaunchMode
        forcesScene = SeasonalEffects.isDebugForced
        season = ChristmasSeason.resolve(at: Date(), mode: mode, alwaysActive: forcesScene)
        super.init()

        display.radius = ChristmasMiniPlayerOverlay.sceneRadius
        display.groundInset = ChristmasMiniPlayerOverlay.sceneRadius * ChristmasMiniPlayerOverlay.belowFactor
        display.originFromTrailing = ChristmasMiniPlayerOverlay.horizontalEdgePadding + ChristmasMiniPlayerOverlay.trailingAnchorInset

        effects.$isEnabled.removeDuplicates().dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.updateSeason() } }
            .store(in: &cancellables)
    }

    func updateBarWidth(_ width: CGFloat) {
        guard width.isFinite, width >= ChristmasMiniPlayerOverlay.minimumBarWidth else { return }
        guard abs(width - barWidth) > 0.5 else { return }
        barWidth = width
        applyBarBounds()
    }

    private func applyBarBounds() {
        let r = Double(ChristmasMiniPlayerOverlay.sceneRadius)
        let corner = Double(ChristmasMiniPlayerOverlay.capsuleCornerRadius)
        let trailing = Double(ChristmasMiniPlayerOverlay.trailingAnchorInset)
        let leftEdge = -max(0.55, (Double(barWidth) - trailing - corner) / r)
        let rightEdge = max(0.35, (trailing - corner) / r)
        let cornerR = corner / r
        simulation.setBarBounds(leftEdge: leftEdge, rightEdge: rightEdge, cornerRadius: cornerR)
        display.animation = simulation.frame(showsTree: season.showsTree)
    }

    func attach(hostView: ChristmasEmbeddedHostView, hostingView: NSView) {
        self.hostView = hostView
        self.hostingView = hostingView
        HomeWindowLayoutState.shared.miniPlayerSeasonalHitTest = { [weak self] windowContentPoint in
            guard let self, let host = self.hostView, let window = host.window,
                  let contentView = window.contentView, !host.isHidden else { return false }
            let local = host.convert(windowContentPoint, from: contentView)
            guard host.bounds.contains(local) else { return false }
            return self.hitTest(localPoint: local, in: host.bounds) != nil
        }
    }

    func detach() {
        HomeWindowLayoutState.shared.miniPlayerSeasonalHitTest = nil
        bind(window: nil)
        cancellables.removeAll()
        calendarTimer?.invalidate()
        calendarTimer = nil
        stopAnimation()
        endActiveInteraction()
        removeMouseMonitor()
    }

    func bind(window newWindow: NSWindow?) {
        guard newWindow !== window else { return }
        clearWindowObservers()
        window = newWindow
        lastWindowOrigin = newWindow?.frame.origin

        guard let window = newWindow else {
            stopAnimation()
            endActiveInteraction()
            removeMouseMonitor()
            display.drawsEDR = false
            display.edrHeadroom = 1
            return
        }

        isSystemDark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        let center = NotificationCenter.default
        let addObserver: (Notification.Name, Any?, @escaping @MainActor () -> Void) -> Void = { [weak self] name, obj, block in
            let token = center.addObserver(forName: name, object: obj, queue: .main) { _ in
                MainActor.assumeIsolated {
                    guard self != nil else { return }
                    block()
                }
            }
            self?.windowObservers.append(token)
        }

        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didDeminiaturizeNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
            addObserver(name, window) { [weak self] in self?.reconcile() }
        }
        for name in [NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification] {
            addObserver(name, window) { [weak self] in self?.stopAnimation() }
        }
        addObserver(NSWindow.didMoveNotification, window) { [weak self] in self?.sampleWindowMove() }
        addObserver(NSWindow.didChangeScreenNotification, window) { [weak self] in
            DisplayHDRCapability.invalidateCache()
            self?.syncHDR()
        }
        addObserver(NSWindow.didChangeScreenProfileNotification, window) { [weak self] in
            DisplayHDRCapability.invalidateCache()
            self?.syncHDR()
        }
        addObserver(NSApplication.didChangeScreenParametersNotification, nil) { [weak self] in
            DisplayHDRCapability.invalidateCache()
            self?.syncHDR()
        }
        addObserver(NSScreen.colorSpaceDidChangeNotification, nil) { [weak self] in
            DisplayHDRCapability.invalidateCache()
            self?.syncHDR()
        }
        addObserver(NSApplication.didUnhideNotification, nil) { [weak self] in self?.reconcile() }
        addObserver(NSApplication.didHideNotification, nil) { [weak self] in self?.stopAnimation() }
        for name in [Notification.Name.NSCalendarDayChanged, Notification.Name.NSSystemClockDidChange,
                     Notification.Name.NSSystemTimeZoneDidChange] {
            addObserver(name, nil) { [weak self] in self?.updateSeason() }
        }

        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification] {
            let token = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateSeason() }
            }
            windowObservers.append(token)
        }

        appearanceObservation = window.observe(\.effectiveAppearance, options: [.new]) { [weak self] win, _ in
            let dark = win.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            Task { @MainActor [weak self] in
                guard let self, self.isSystemDark != dark else { return }
                self.isSystemDark = dark
                self.updateSeason()
            }
        }

        updateSeason()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.syncHDR() }
    }

    private func clearWindowObservers() {
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        let center = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        for token in windowObservers {
            center.removeObserver(token)
            workspace.removeObserver(token)
        }
        windowObservers.removeAll()
    }

    // MARK: - Window drag impulse

    private func sampleWindowMove() {
        guard let window else { return }
        let origin = window.frame.origin
        if animationTimer != nil, let last = lastWindowOrigin, display.radius > 1 {
            pendingDrag.dx += (origin.x - last.x) / display.radius
            pendingDrag.dy += (origin.y - last.y) / display.radius
            if cadence != .active { startAnimation(cadence: .active) }
        }
        lastWindowOrigin = origin
    }

    // MARK: - Season & HDR

    private var effectiveMode: ChristmasMode { effects.isEnabled || forcesScene ? mode : .off }

    private func resolvedSnowfallIntensity(at date: Date, daySeed: UInt64) -> Double {
        let modeNow = effectiveMode
        guard modeNow != .off else { return 0 }
        // Debug 强制模式下始终保持可见降雪，不因巧合落入每日停雪间隙而误判无雪。
        if forcesScene { return 1.0 }
        return ChristmasSeason.snowfallIntensity(at: date, mode: modeNow, daySeed: daySeed)
    }

    private func dailyLayoutSeed(for daySeed: UInt64) -> UInt64 {
        daySeed ^ (effects.userSalt &* 0x9E37_79B9_7F4A_7C15)
    }

    private func updateSeason() {
        let date = Date()
        let old = season
        let modeNow = effectiveMode
        season = ChristmasSeason.resolve(at: date, mode: modeNow, alwaysActive: forcesScene, systemDark: isSystemDark)
        effects.setSeasonActive(season.isActive)
        let snowfall = resolvedSnowfallIntensity(at: date, daySeed: season.daySeed)
        let layoutSeed = dailyLayoutSeed(for: season.daySeed)
        if !old.isActive && season.isActive {
            simulation = ChristmasScenePhysics(
                seed: layoutSeed,
                treeScale: ChristmasSceneRenderer.treeScale,
                initialSnowfallIntensity: snowfall
            )
            applyBarBounds()
        } else {
            simulation.setSnowfallIntensity(snowfall)
            applyBarBounds()
        }
        lastWeatherSample = ProcessInfo.processInfo.systemUptime
        display.season = season
        display.layoutSeed = layoutSeed
        simulation.setDay(layoutSeed)
        simulation.setTreeVisible(season.showsTree)
        display.animation = simulation.frame(showsTree: season.showsTree)

        calendarTimer?.invalidate()
        calendarTimer = nil
        if let next = ChristmasSeason.nextUpdate(after: date, mode: modeNow, alwaysActive: forcesScene) {
            let timer = Timer(fire: max(next, date.addingTimeInterval(0.1)), interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateSeason() }
            }
            timer.tolerance = 0.3
            RunLoop.main.add(timer, forMode: .common)
            calendarTimer = timer
        }
        reconcile()
    }

    /// 夜间灯珠与星芯的 EDR 高光：沿用「音频可视化 HDR」开关与屏幕的真 HDR 判定。
    private func syncHDR() {
        guard let layer = hostingView?.layer ?? hostView?.layer else { return }
        let eligible = AppSettings.shared.audioVisualizationHDREnabled
            && DisplayHDRCapability.evaluate(screen: window?.screen).allowsHDRHighlight
        let canDraw = eligible && season.isActive && season.showsTree && season.night > 0.03
        if canDraw != display.drawsEDR {
            layer.contentsFormat = canDraw ? .RGBA16Float : .RGBA8Uint
            layer.wantsExtendedDynamicRangeContent = canDraw
            display.drawsEDR = canDraw
        }
        let headroom = canDraw ? Double(window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1) : 1
        let bounded = headroom.isFinite ? min(2.2, max(1, headroom)) : 1
        if abs(display.edrHeadroom - bounded) > 0.015 { display.edrHeadroom = bounded }
        lastHDRSample = ProcessInfo.processInfo.systemUptime
    }

    private func reconcile() {
        let active = season.isActive
        hostView?.isHidden = !active
        guard active, let window, window.isVisible, !window.isMiniaturized, !NSApp.isHidden else {
            stopAnimation()
            removeMouseMonitor()
            return
        }
        syncHDR()
        installMouseMonitorIfNeeded()
        let animated = window.occlusionState.contains(.visible)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated { startAnimation() } else { stopAnimation() }
    }

    // MARK: - Animation

    private func startAnimation(cadence: Cadence = .calmSnow) {
        if animationTimer != nil, self.cadence == cadence { return }
        animationTimer?.invalidate()
        self.cadence = cadence
        let timer = Timer(timeInterval: cadence.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.animate() }
        }
        timer.tolerance = cadence.tolerance
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
        animationTimer = timer
    }

    private func stopAnimation() {
        animationTimer?.invalidate()
        animationTimer = nil
        lastTick = nil
        pendingDrag = .zero
    }

    private func animate() {
        if activeInteraction != nil, (NSEvent.pressedMouseButtons & 1) == 0 {
            endActiveInteraction()
        }
        let isActive = activeInteraction != nil || pendingDrag != .zero || simulation.hasActiveMotion
        let desired: Cadence = isActive
            ? .active
            : (display.animation.snow.particles.isEmpty ? .calmClear : .calmSnow)
        if desired != cadence { startAnimation(cadence: desired) }

        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = max(0, now - (lastTick ?? now - cadence.interval))
        lastTick = now
        if now - lastHDRSample >= (display.drawsEDR ? 1 : 5) { syncHDR() }
        if now - lastWeatherSample >= 2 {
            lastWeatherSample = now
            simulation.setSnowfallIntensity(resolvedSnowfallIntensity(at: Date(), daySeed: season.daySeed))
        }
        let movement = pendingDrag
        pendingDrag = .zero
        simulation.advance(dt: elapsed, windowDeltaX: Double(movement.dx), windowDeltaY: Double(movement.dy),
                           showsTree: season.showsTree)
        display.animation = simulation.frame(showsTree: season.showsTree)
    }

    // MARK: - Coordinate conversion & interaction

    private func localToScene(_ point: CGPoint, in bounds: CGRect) -> SIMD2<Double>? {
        let r = Double(display.radius)
        guard r > 1 else { return nil }
        let groundY = Double(display.groundInset)
        let originX = Double(bounds.width - display.originFromTrailing)
        // NSView 默认非翻转坐标系（原点在左下，+y 向上）
        return SIMD2(
            (Double(point.x) - originX) / r,
            1.0 + (Double(point.y) - groundY) / r
        )
    }

    func hitTest(localPoint: CGPoint, in bounds: CGRect) -> ChristmasScenePhysics.HitTarget? {
        guard season.isActive, let pt = localToScene(localPoint, in: bounds) else { return nil }
        return simulation.hitTest(discPoint: pt, showsTree: season.showsTree)
    }

    private func installMouseMonitorIfNeeded() {
        guard mouseMoveMonitor == nil else { return }
        mouseMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            self?.updateHoverCursor(event: event)
            return event
        }
    }

    private func removeMouseMonitor() {
        if let monitor = mouseMoveMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMoveMonitor = nil
        }
        if showingInteractiveCursor {
            NSCursor.arrow.set()
            showingInteractiveCursor = false
        }
    }

    private func updateHoverCursor(event: NSEvent) {
        guard activeInteraction == nil, NSApp.isActive,
              let hostView, let window, event.window === window, !hostView.isHidden else {
            if showingInteractiveCursor && activeInteraction == nil {
                NSCursor.arrow.set()
                showingInteractiveCursor = false
            }
            return
        }
        let local = hostView.convert(event.locationInWindow, from: nil)
        let hit = hostView.bounds.contains(local) ? hitTest(localPoint: local, in: hostView.bounds) : nil
        switch hit {
        case .gift, .ornament:
            NSCursor.openHand.set()
            showingInteractiveCursor = true
        default:
            if showingInteractiveCursor {
                NSCursor.arrow.set()
                showingInteractiveCursor = false
            }
        }
    }

    func handleMouseDown(localPoint: CGPoint, in bounds: CGRect) {
        guard let pt = localToScene(localPoint, in: bounds) else { return }
        let hit = simulation.hitTest(discPoint: pt, showsTree: season.showsTree)
        if hit != nil, animationTimer != nil { startAnimation(cadence: .active) }
        let now = ProcessInfo.processInfo.systemUptime
        switch hit {
        case .gift(let index):
            activeInteraction = .gift(index)
            simulation.beginGiftDrag(index: index, at: pt)
            NSCursor.closedHand.set()
            showingInteractiveCursor = true
        case .ornament(let index):
            activeInteraction = .ornament(index, lastPoint: pt, lastTime: now)
            simulation.pullOrnament(index: index, toward: pt, dt: 1.0 / 60.0)
            NSCursor.closedHand.set()
            showingInteractiveCursor = true
        case .snow(let angle):
            activeInteraction = .snow(lastAngle: angle, lastPoint: pt, lastTime: now)
            simulation.disturbSnow(fromAngle: angle, toAngle: angle, velocity: .zero)
        case .tree(let tier):
            activeInteraction = .tree(tier: tier, lastPoint: pt, lastTime: now)
            simulation.pullTree(tier: tier, horizontal: 0.16, vertical: -0.03, shakeStrain: 0)
        case nil:
            break
        }
    }

    func handleMouseDragged(localPoint: CGPoint, in bounds: CGRect) {
        guard let current = activeInteraction, let pt = localToScene(localPoint, in: bounds) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        switch current {
        case .gift:
            simulation.updateGiftDrag(to: pt)
        case .ornament(let index, let lastPt, let lastT):
            let dt = max(1.0 / 240.0, min(0.05, now - lastT))
            simulation.pullOrnament(index: index, toward: pt, dt: dt)
            let vx = min(4.0, max(-4.0, (pt.x - lastPt.x) / dt))
            if abs(vx) > 0.4 {
                simulation.pullTree(tier: 1, horizontal: -vx * dt * 0.65, vertical: 0, shakeStrain: 0)
            }
            activeInteraction = .ornament(index, lastPoint: pt, lastTime: now)
        case .snow(let lastAngle, let lastPt, let lastT):
            let dt = max(1.0 / 240.0, min(0.05, now - lastT))
            let angle = ChristmasGround.isFlat ? pt.x : atan2(pt.x, max(0.05, pt.y))
            let vel = SIMD2(
                min(5.0, max(-5.0, (pt.x - lastPt.x) / dt)),
                min(5.0, max(-5.0, (pt.y - lastPt.y) / dt))
            )
            simulation.disturbSnow(fromAngle: lastAngle, toAngle: angle, velocity: vel)
            activeInteraction = .snow(lastAngle: angle, lastPoint: pt, lastTime: now)
        case .tree(let tier, let lastPt, let lastT):
            let dt = max(1.0 / 240.0, min(0.05, now - lastT))
            let vx = min(6.0, max(-6.0, (pt.x - lastPt.x) / dt))
            let vy = min(4.0, max(-4.0, (pt.y - lastPt.y) / dt))
            let strain = max(0, abs(vx) - 1.55) * dt * 4.6
            simulation.pullTree(tier: tier, horizontal: -vx * dt * 1.45, vertical: vy * dt * 0.42, shakeStrain: strain)
            activeInteraction = .tree(tier: tier, lastPoint: pt, lastTime: now)
        }
    }

    func endActiveInteraction() {
        guard let current = activeInteraction else { return }
        if case .gift = current { simulation.endGiftDrag() }
        activeInteraction = nil
        if showingInteractiveCursor {
            NSCursor.arrow.set()
            showingInteractiveCursor = false
        }
    }
}

@MainActor
final class ChristmasDisplay: ObservableObject {
    @Published var radius: CGFloat = ChristmasMiniPlayerOverlay.sceneRadius
    @Published var groundInset: CGFloat = ChristmasMiniPlayerOverlay.sceneRadius * ChristmasMiniPlayerOverlay.belowFactor
    @Published var originFromTrailing: CGFloat = ChristmasMiniPlayerOverlay.horizontalEdgePadding + ChristmasMiniPlayerOverlay.trailingAnchorInset
    @Published var season = ChristmasSeason.resolve(mode: .off)
    @Published var layoutSeed: UInt64 = 0
    @Published var animation = ChristmasScenePhysics().frame(showsTree: false)
    @Published var drawsEDR = false
    @Published var edrHeadroom = 1.0
}

private struct ChristmasOverlayCanvasView: View {
    @ObservedObject var display: ChristmasDisplay

    var body: some View {
        let radius = display.radius
        let inset = display.groundInset
        let originFromTrailing = display.originFromTrailing
        let season = display.season
        let animation = display.animation
        let edrHeadroom = display.edrHeadroom
        Canvas(colorMode: display.drawsEDR ? .extendedLinear : .nonLinear) { context, size in
            guard season.isActive else { return }
            ChristmasSceneRenderer.draw(
                in: &context,
                center: CGPoint(x: size.width - originFromTrailing, y: size.height - inset + radius),
                radius: radius,
                snow: animation.snow,
                showsTree: season.showsTree,
                night: season.night,
                daySeed: Int(truncatingIfNeeded: display.layoutSeed),
                time: animation.time,
                podProgress: 0,
                edrHeadroom: edrHeadroom,
                treeMotion: animation.tree,
                giftSnow: animation.giftSnow,
                ornaments: animation.ornaments,
                settled: animation.settled
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
