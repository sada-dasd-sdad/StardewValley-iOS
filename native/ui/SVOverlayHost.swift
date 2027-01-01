import CryptoKit
import QuartzCore
import Security
import SwiftUI
import UIKit

/// Landscape-locked hosting controller for modal Mod Manager & NexusMods Workshop sheets.
private final class SVLandscapeHostingController<Content: View>: UIHostingController<Content> {
    var onDismiss: (() -> Void)?
    private var didNotifyDismiss = false
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
    override var prefersStatusBarHidden: Bool { true }

    func invokeDismissOnce() {
        guard !didNotifyDismiss else { return }
        didNotifyDismiss = true
        onDismiss?()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            invokeDismissOnce()
        }
    }

    deinit {
        if !didNotifyDismiss, let cb = onDismiss {
            didNotifyDismiss = true
            DispatchQueue.main.async(execute: cb)
        }
    }
}

/// Passthrough UIView that routes touches inside registered SwiftUI HUD hit-rects to SwiftUI
/// and lets every other touch fall cleanly through to SDL2's EAGL view (reliable across all iOS versions).
final class SVPassthroughView: UIView {
    private var lastReportedBoundsSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        for sub in subviews {
            if sub.frame != bounds {
                sub.frame = bounds
            }
        }
        if let win = superview as? UIWindow, win.subviews.last !== self {
            win.bringSubviewToFront(self)
        }
        if bounds.size.width > 0 && bounds.size.height > 0 && bounds.size != lastReportedBoundsSize {
            lastReportedBoundsSize = bounds.size
            sv_sdl_notify_window_bounds_changed()
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let winPt = convert(point, to: nil)
        guard SVOverlayHost.shared.isPointInHud(winPt) else {
            return nil
        }
        let hit = super.hitTest(point, with: event)
        return (hit === self) ? nil : hit
    }
}

/// Isolated live telemetry store so 3-second FPS/RAM updates NEVER rebuild SVRootOverlayView or interrupt virtual controls.
final class SVTelemetryState: ObservableObject {
    static let shared = SVTelemetryState()

    @Published var liveMemoryShortText: String = ""
    @Published var liveMemoryFullText: String = ""
    @Published var liveMemoryRatio: Double = 0.0
    @Published var liveVramText: String = ""
    @Published var liveFps: Int = 0
    @Published var liveFrameMs: Int = 0
    @Published var isJitEnabled: Bool = false
    @Published var jitStatusText: String = "解释器模式（未开启 JIT）"
    @Published var maxDisplayFps: Int = 60
    @Published var thermalState: Int = 0
    @Published var effectiveTargetFps: Int = 60
    @Published var liveResolutionText: String = ""

    private init() {}
}

final class SVOverlayState: ObservableObject {
    static let shared = SVOverlayState()

    @Published var isModManagerPresented: Bool = false
    @Published var isEditingLayout: Bool = false
    @Published var isHotkeyMenuVisible: Bool = false
    @Published var isHudHidden: Bool = false {
        didSet {
            if isHudHidden {
                SVDirectTouchUIView.resetAll()
                sv_sdl_reset_touches()
            }
        }
    }
    @Published var controllerConnected: Bool = false
    @Published var isGameMenuActive: Bool = false
    @Published var isMenuRightTapMode: Bool = false {
        didSet {
            sv_touch_set_menu_right_tap_mode(isMenuRightTapMode ? 1 : 0)
        }
    }
    @Published var showModHotkeys: Bool = true
    @Published var controlMode: Int = 0 { // 0=Hybrid, 1=VirtualPad, 2=TapToMove
        didSet {
            sv_touch_set_control_mode(Int32(controlMode))
            if controlMode == 2 {
                // 切到点触寻路：松掉可能卡住的摇杆输入
                sv_input_set_joystick(0, 0)
            }
            saveConfig()
            let logLine = "sv_touch: controlMode -> \(controlMode)"
            logLine.withCString { sv_bridge_log_line($0) }
        }
    }
    @Published var autoAttackEnabled: Bool = true {
        didSet {
            sv_touch_set_auto_attack(autoAttackEnabled ? 1 : 0)
            saveConfig()
        }
    }
    @Published var hudOpacity: Double = 0.72 { didSet { saveConfig() } }
    @Published var hudScale: Double = 1.0 { didSet { saveConfig() } }
    @Published var toastMessage: String? = nil
    @Published var loadingStatus: String = "正在初始化 Mono 与 SMAPI..."
    @Published var loadingProgress: Double = 0.02
    @Published var loadingElapsedSeconds: Int = 0
    @Published var loadingMemoryText: String = ""
    @Published var loadingMemoryRatio: Double = 0.0
    // 0 = 60 FPS standard, 1 = 120 FPS ProMotion, 2 = 40 FPS balanced cool, 3 = 30 FPS ultra power-save
    @Published var targetFpsMode: Int = 0 {
        didSet {
            sv_touch_set_target_fps_mode(Int32(targetFpsMode))
            saveConfig()
        }
    }
    @Published var autoThermalGuard: Bool = true {
        didSet {
            sv_touch_set_auto_thermal_guard(autoThermalGuard ? 1 : 0)
            saveConfig()
        }
    }
    @Published var renderResolutionMode: Int = 2 {
        didSet {
            if !isLoadingConfig {
                sv_touch_set_render_resolution_mode(Int32(renderResolutionMode))
            }
            saveConfig()
            if !isLoadingConfig {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.refreshLoadingMemoryLocked()
                }
            }
        }
    }
    // 0=HD 1x (Lossless fonts + lossless pixel sprites + 1x HD portraits, default),
    // 1=Ultra Lossless (<=8MB lossless RGBA8 + 1x HD sheets), 2=Memory Saver (500+ mod packs)
    @Published var textureQualityMode: Int = 1 {
        didSet {
            if !isLoadingConfig {
                sv_gl_set_texture_quality_mode(Int32(textureQualityMode))
            }
            saveConfig()
        }
    }
    // Live view/UI scale presets (applied immediately without restart):
    // 0=Auto, 1=Large/Close, 2=Handheld, 3=Wide, 4=UltraWide/PC, 5=Custom sliders
    @Published var viewScalePreset: Int = 0 {
        didSet {
            if !suppressViewScalePush {
                sv_touch_set_view_scale_preset(Int32(viewScalePreset), Float(customZoomLevel), Float(customUiScale))
            }
            saveConfig()
        }
    }
    @Published var customZoomLevel: Double = 1.15 {
        didSet {
            if !suppressViewScalePush {
                sv_touch_set_view_scale_preset(Int32(viewScalePreset), Float(customZoomLevel), Float(customUiScale))
            }
            saveConfig()
        }
    }
    @Published var customUiScale: Double = 1.00 {
        didSet {
            if !suppressViewScalePush {
                sv_touch_set_view_scale_preset(Int32(viewScalePreset), Float(customZoomLevel), Float(customUiScale))
            }
            saveConfig()
        }
    }

    private var toastTimer: Timer?
    private var loadingTimer: Timer?
    private var memoryHudTimer: Timer?
    private var loadingStartDate: Date = Date()
    private var isLoadingConfig: Bool = false
    private var suppressViewScalePush: Bool = false
    private static let backupDefaultsKey = "SVTouchConfigV1_Backup"

    private init() {
        loadConfig()
        sv_touch_set_control_mode(Int32(controlMode))
        sv_touch_set_auto_attack(autoAttackEnabled ? 1 : 0)
        sv_touch_set_target_fps_mode(Int32(targetFpsMode))
        sv_touch_set_auto_thermal_guard(autoThermalGuard ? 1 : 0)
        sv_touch_set_render_resolution_mode(Int32(renderResolutionMode))
        sv_gl_set_texture_quality_mode(Int32(textureQualityMode))
        sv_touch_set_view_scale_preset(Int32(viewScalePreset), Float(customZoomLevel), Float(customUiScale))
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            SVDirectTouchUIView.resetAll()
            sv_sdl_reset_touches()
        }
        DispatchQueue.main.async {
            if !self.loadingStatus.isEmpty {
                self.startLoadingTimerLocked()
            }
            self.startMemoryHudTimerLocked()
        }
    }

    func setLoadingStatus(_ status: String) {
        setLoadingProgress(nil, status: status)
    }

    func setLoadingProgress(_ progress: Double?, status: String) {
        let applyUpdate = {
            let wasEmpty = self.loadingStatus.isEmpty
            self.loadingStatus = status
            if status.isEmpty {
                self.loadingProgress = 1.0
                self.loadingTimer?.invalidate()
                self.loadingTimer = nil
            } else {
                if let p = progress {
                    let clamped = min(0.99, max(0.01, p))
                    self.loadingProgress = wasEmpty ? clamped : max(self.loadingProgress, clamped)
                }
                if self.loadingTimer == nil {
                    self.loadingStartDate = Date()
                    self.loadingElapsedSeconds = 0
                    self.startLoadingTimerLocked()
                } else {
                    self.loadingElapsedSeconds = max(0, Int(Date().timeIntervalSince(self.loadingStartDate)))
                    self.refreshLoadingMemoryLocked()
                }
            }
        }

        if Thread.isMainThread {
            // Update SwiftUI @Published properties synchronously and briefly pump CFRunLoop so
            // CoreAnimation/SwiftUI actually redraws on screen while SDL_main blocks in SMAPI C# loading.
            applyUpdate()
            if !status.isEmpty {
                SVOverlayHost.shared.pumpRunLoopDuringLoading()
            } else {
                SVOverlayHost.shared.pumpRunLoopDuringLoading(force: true)
            }
        } else {
            DispatchQueue.main.async(execute: applyUpdate)
        }
    }

    private func refreshLoadingMemoryLocked() {
        let tel = SVTelemetryState.shared
        var fp: Int32 = 0
        var total: Int32 = 0
        sv_bridge_get_memory_snapshot(&fp, &total)
        if total > 0 {
            let fpGb = Double(fp) / 1024.0
            let totalGb = Double(total) / 1024.0
            let ratio = min(1.0, max(0.0, Double(fp) / Double(total)))
            if !loadingStatus.isEmpty {
                let loadText = String(format: "%.1f/%.1fG", fpGb, totalGb)
                if loadingMemoryText != loadText { loadingMemoryText = loadText }
                if abs(loadingMemoryRatio - ratio) >= 0.005 { loadingMemoryRatio = ratio }
            }
            let shortText = String(format: "%.1fG", fpGb)
            let fullText = String(format: "%.2f / %.1f GB（剩余 %d MB）", fpGb, totalGb, max(0, Int(total - fp)))
            if tel.liveMemoryShortText != shortText { tel.liveMemoryShortText = shortText }
            if tel.liveMemoryFullText != fullText { tel.liveMemoryFullText = fullText }
            if abs(tel.liveMemoryRatio - ratio) >= 0.005 { tel.liveMemoryRatio = ratio }
        }
        var etc2Mb: Int32 = 0
        var rawMb: Int32 = 0
        sv_bridge_get_vram_snapshot(&etc2Mb, &rawMb)
        let vram = "ETC2 \(etc2Mb) MB + 无损 \(rawMb) MB"
        if tel.liveVramText != vram { tel.liveVramText = vram }
        var fps: Int32 = 0
        var frameMs: Int32 = 0
        sv_bridge_get_fps_snapshot(&fps, &frameMs)
        let newFps = Int(fps)
        let newMs = Int(frameMs)
        if tel.liveFps != newFps { tel.liveFps = newFps }
        if tel.liveFrameMs != newMs { tel.liveFrameMs = newMs }
        let jit = sv_bridge_is_jit_enabled() != 0
        if tel.isJitEnabled != jit { tel.isJitEnabled = jit }
        if let cstr = sv_bridge_get_jit_status_text() {
            let jitText = String(cString: cstr)
            if tel.jitStatusText != jitText { tel.jitStatusText = jitText }
        }
        let maxFps = max(60, Int(sv_sdl_get_max_display_fps()))
        if tel.maxDisplayFps != maxFps { tel.maxDisplayFps = maxFps }
        let thermal = Int(sv_bridge_get_thermal_state())
        if tel.thermalState != thermal { tel.thermalState = thermal }
        let effFps = Int(sv_bridge_get_effective_target_fps())
        if tel.effectiveTargetFps != effFps { tel.effectiveTargetFps = effFps }
        var dw: Int32 = 0
        var dh: Int32 = 0
        sv_touch_get_drawable_size(&dw, &dh)
        if dw > 0 && dh > 0 {
            let resStr = "\(dw) × \(dh)"
            if tel.liveResolutionText != resStr { tel.liveResolutionText = resStr }
        }
    }

    private func startMemoryHudTimerLocked() {
        memoryHudTimer?.invalidate()
        refreshLoadingMemoryLocked()
        memoryHudTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.refreshLoadingMemoryLocked()
        }
    }

    func refreshMemoryNow() {
        DispatchQueue.main.async { [weak self] in
            self?.refreshLoadingMemoryLocked()
        }
    }

    func requestMemoryPurge() {
        sv_bridge_request_memory_purge()
        showToast("🧹 正在深度释放内存...", duration: 2.2)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.refreshLoadingMemoryLocked()
        }
    }

    private func startLoadingTimerLocked() {
        loadingTimer?.invalidate()
        refreshLoadingMemoryLocked()
        loadingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.loadingStatus.isEmpty {
                self.loadingTimer?.invalidate()
                self.loadingTimer = nil
                return
            }
            self.loadingElapsedSeconds = max(0, Int(Date().timeIntervalSince(self.loadingStartDate)))
            self.refreshLoadingMemoryLocked()
        }
    }

    func showToast(_ message: String, duration: TimeInterval = 2.6) {
        DispatchQueue.main.async {
            self.toastMessage = message
            self.toastTimer?.invalidate()
            self.toastTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
                DispatchQueue.main.async { self?.toastMessage = nil }
            }
        }
    }

    private var configURL: URL {
        let docs = String(cString: sv_bridge_get_documents_dir())
        return URL(fileURLWithPath: docs).appendingPathComponent("sv_touch_config.json")
    }

    private struct TouchConfigDTO: Codable {
        var controlMode: Int
        var autoAttackEnabled: Bool
        var showModHotkeys: Bool
        var hudOpacity: Double
        var hudScale: Double
        var renderResolutionMode: Int?
        var textureQualityMode: Int?
        var viewScalePreset: Int?
        var customZoomLevel: Double?
        var customUiScale: Double?
        var targetFpsMode: Int?
        var autoThermalGuard: Bool?
        var clarityV2: Bool?
    }

    func applySyncedViewScaleFromGame(preset: Int, zoom: Double, ui: Double) {
        let clampedPreset = max(0, min(5, preset))
        let clampedZoom = max(0.75, min(2.0, zoom))
        let clampedUi = max(0.75, min(1.5, ui))
        suppressViewScalePush = true
        defer { suppressViewScalePush = false }
        viewScalePreset = clampedPreset
        customZoomLevel = clampedZoom
        customUiScale = clampedUi
    }

    func loadConfig() {
        let diskData = try? Data(contentsOf: configURL)
        let backupData = UserDefaults.standard.data(forKey: Self.backupDefaultsKey)
        guard let data = diskData ?? backupData,
              let dto = try? JSONDecoder().decode(TouchConfigDTO.self, from: data) else { return }

        isLoadingConfig = true
        suppressViewScalePush = true
        defer {
            isLoadingConfig = false
            suppressViewScalePush = false
        }

        controlMode = dto.controlMode
        autoAttackEnabled = dto.autoAttackEnabled
        showModHotkeys = dto.showModHotkeys
        hudOpacity = max(0.25, min(1.0, dto.hudOpacity))
        hudScale = max(0.7, min(1.4, dto.hudScale))
        if dto.clarityV2 == true {
            if let resMode = dto.renderResolutionMode, (0...4).contains(resMode) {
                renderResolutionMode = resMode
            }
            if let texMode = dto.textureQualityMode, (0...2).contains(texMode) {
                textureQualityMode = texMode
            }
        } else {
            // One-time clarity upgrade for fresh and existing installs: native full-res render + lossless textures.
            renderResolutionMode = 2
            textureQualityMode = 1
        }
        if let preset = dto.viewScalePreset, (0...5).contains(preset) {
            viewScalePreset = preset
        }
        if let z = dto.customZoomLevel {
            customZoomLevel = max(0.75, min(2.0, z))
        }
        if let u = dto.customUiScale {
            customUiScale = max(0.75, min(1.5, u))
        }
        if let fpsMode = dto.targetFpsMode, (0...3).contains(fpsMode) {
            targetFpsMode = fpsMode
        }
        if let thermalGuard = dto.autoThermalGuard {
            autoThermalGuard = thermalGuard
        }
        if diskData == nil || dto.clarityV2 != true {
            try? FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let upgraded = TouchConfigDTO(
                controlMode: controlMode,
                autoAttackEnabled: autoAttackEnabled,
                showModHotkeys: showModHotkeys,
                hudOpacity: hudOpacity,
                hudScale: hudScale,
                renderResolutionMode: renderResolutionMode,
                textureQualityMode: textureQualityMode,
                viewScalePreset: viewScalePreset,
                customZoomLevel: customZoomLevel,
                customUiScale: customUiScale,
                targetFpsMode: targetFpsMode,
                autoThermalGuard: autoThermalGuard,
                clarityV2: true
            )
            if let upgradedData = try? JSONEncoder().encode(upgraded) {
                try? upgradedData.write(to: configURL, options: .atomic)
                UserDefaults.standard.set(upgradedData, forKey: Self.backupDefaultsKey)
            }
        }
    }

    func saveConfig() {
        if isLoadingConfig { return }
        let dto = TouchConfigDTO(
            controlMode: controlMode,
            autoAttackEnabled: autoAttackEnabled,
            showModHotkeys: showModHotkeys,
            hudOpacity: hudOpacity,
            hudScale: hudScale,
            renderResolutionMode: renderResolutionMode,
            textureQualityMode: textureQualityMode,
            viewScalePreset: viewScalePreset,
            customZoomLevel: customZoomLevel,
            customUiScale: customUiScale,
            targetFpsMode: targetFpsMode,
            autoThermalGuard: autoThermalGuard,
            clarityV2: true
        )
        if let data = try? JSONEncoder().encode(dto) {
            try? FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: configURL, options: .atomic)
            UserDefaults.standard.set(data, forKey: Self.backupDefaultsKey)
        }
    }

    func resetDefaults() {
        controlMode = 0
        autoAttackEnabled = true
        showModHotkeys = true
        hudOpacity = 0.78
        hudScale = 1.0
        targetFpsMode = 0
        autoThermalGuard = true
        renderResolutionMode = 2
        textureQualityMode = 1
        viewScalePreset = 0
        customZoomLevel = 1.15
        customUiScale = 1.00
        isHudHidden = false
        SVTouchLayoutStore.shared.theme = .woodMinimal
        SVTouchLayoutStore.shared.hapticsEnabled = true
        SVTouchLayoutStore.shared.snapToGrid = true
        SVTouchLayoutStore.shared.applyPreset(.minimalGamepad)
        showToast("已恢复默认星露谷简约手柄与界面比例配置")
    }
}

final class SVOverlayHost {
    static let shared = SVOverlayHost()
    private weak var hostWindow: UIWindow?
    var hostWindowForLayout: UIWindow? { hostWindow }
    private var overlayContainer: SVPassthroughView?
    private var hostingController: UIHostingController<SVRootOverlayView>?
    private weak var presentedModManager: UIViewController?
    private weak var presentedEditorSheet: UIViewController?
    private var isPromptingText = false
    private var hudHitRects: [String: CGRect] = [:]
    private var gameLoopStarted = false
    private var lastPumpUptime: CFTimeInterval = 0
    private var isPumpingRunLoop = false

    // MARK: - Offline passcode gate (卡密验证)

    private var licenseGateWindow: UIWindow?

    func showLicenseGateIfNeeded(in window: UIWindow) {
        if SVLicenseGateModel.shared.isActivated { return }
        if let existing = licenseGateWindow {
            existing.frame = window.bounds
            existing.isHidden = false
            existing.makeKeyAndVisible()
            return
        }
        let gateWin = UIWindow(frame: window.bounds)
        gateWin.windowLevel = .alert + 1
        gateWin.backgroundColor = .black
        let hc = UIHostingController(rootView: SVLicenseGateView())
        hc.view.backgroundColor = .clear
        gateWin.rootViewController = hc
        licenseGateWindow = gateWin
        gateWin.isHidden = false
        gateWin.makeKeyAndVisible()
    }

    func hideLicenseGate() {
        licenseGateWindow?.isHidden = true
        licenseGateWindow = nil
        if let w = hostWindow {
            w.makeKeyAndVisible()
            ensureOverlayOnTop(in: w)
        }
    }

    func notifyGameLoopStarted() {
        gameLoopStarted = true
        if Thread.isMainThread {
            ensureOverlayOnTop(in: nil)
            DispatchQueue.main.async {
                self.ensureOverlayOnTop(in: nil)
            }
        } else {
            DispatchQueue.main.async {
                self.ensureOverlayOnTop(in: nil)
            }
        }
    }

    func pumpRunLoopDuringLoading(force: Bool = false) {
        guard Thread.isMainThread, !isPumpingRunLoop else { return }
        guard overlayContainer != nil else { return }
        if !gameLoopStarted {
            ensureOverlayOnTop(in: nil)
        }
        let now = CACurrentMediaTime()
        let minInterval: CFTimeInterval = gameLoopStarted ? 0.22 : 0.13
        if !force && (now - lastPumpUptime) < minInterval {
            return
        }
        lastPumpUptime = now
        isPumpingRunLoop = true
        defer { isPumpingRunLoop = false }
        CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.002, false)
    }

    private var lastHudKeysLog = ""

    func updateHudHitRects(_ rects: [String: CGRect]) {
        let apply = {
            self.hudHitRects = rects
            let keys = rects.keys.sorted().joined(separator: ",")
            if keys != self.lastHudKeysLog {
                self.lastHudKeysLog = keys
                let g = rects["gear"].map { "\(Int($0.origin.x)),\(Int($0.origin.y)) \(Int($0.size.width))x\(Int($0.size.height))" } ?? "nil"
                let line = "hudHitRects: keys=[\(keys)] gear=\(g)"
                line.withCString { sv_bridge_log_line($0) }
            }
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    func isPointInHud(_ windowPoint: CGPoint) -> Bool {
        if SVOverlayState.shared.isEditingLayout {
            return true
        }
        // 热键菜单弹窗是覆盖全屏的模态层：菜单显示期间所有触摸都交给 SwiftUI 层
        // （否则 isPointInHud=false → hitTest 返回 nil → 菜单按钮完全点不动）。
        if SVOverlayState.shared.isHotkeyMenuVisible {
            return true
        }
        for rect in hudHitRects.values {
            if !rect.isEmpty && rect.insetBy(dx: -2, dy: -2).contains(windowPoint) {
                return true
            }
        }
        // Fallback: if SwiftUI never delivered the gear rect, still accept the right-edge utility bar band.
        if let win = hostWindow, !SVOverlayState.shared.isHudHidden {
            let b = win.bounds
            let g = hudHitRects["gear"]
            if b.width > 0 && (g == nil || (g?.isEmpty ?? true)) {
                let band = CGRect(x: b.width - 72, y: 0, width: 72, height: b.height)
                if band.contains(windowPoint) { return true }
            }
        }
        return false
    }

    func ensureOverlayOnTop(in window: UIWindow?) {
        let doRaise = {
            let targetWin = window ?? self.hostWindow
            guard let win = targetWin, let container = self.overlayContainer else { return }
            self.hostWindow = win
            if container.superview !== win {
                container.removeFromSuperview()
                win.addSubview(container)
            }
            if container.frame != win.bounds {
                container.frame = win.bounds
                self.hostingController?.view.frame = container.bounds
            }
            container.isHidden = SVOverlayState.shared.isModManagerPresented || self.presentedEditorSheet != nil
            container.alpha = 1.0
            container.layer.zPosition = 10000
            if win.subviews.last !== container {
                win.bringSubviewToFront(container)
            }
        }
        if Thread.isMainThread {
            doRaise()
        } else {
            DispatchQueue.main.async(execute: doRaise)
        }
    }

    func attach(to window: UIWindow) {
        let doAttach = {
            self.showLicenseGateIfNeeded(in: window)
            if let existing = self.overlayContainer, self.hostWindow === window {
                if existing.superview !== window {
                    window.addSubview(existing)
                }
                existing.frame = window.bounds
                self.hostingController?.view.frame = existing.bounds
                existing.isHidden = false
                existing.layer.zPosition = 10000
                window.bringSubviewToFront(existing)
                return
            }

            self.hostWindow = window
            self.overlayContainer?.removeFromSuperview()
            self.hudHitRects.removeAll()

            let container = SVPassthroughView(frame: window.bounds)
            container.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.backgroundColor = .clear
            container.isMultipleTouchEnabled = true
            container.isExclusiveTouch = false
            container.layer.zPosition = 10000

            let rootView = SVRootOverlayView(state: SVOverlayState.shared)
            let hc = UIHostingController(rootView: rootView)
            hc.view.backgroundColor = .clear
            hc.view.isMultipleTouchEnabled = true
            hc.view.isExclusiveTouch = false
            hc.view.frame = container.bounds
            hc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]

            container.addSubview(hc.view)
            window.addSubview(container)
            window.bringSubviewToFront(container)

            self.overlayContainer = container
            self.hostingController = hc

            let b = window.bounds
            let msg = "SVOverlayHost: attached to window (\(Int(b.width))x\(Int(b.height)), subviews=\(window.subviews.count))"
            msg.withCString { sv_bridge_log_line($0) }
        }
        if Thread.isMainThread {
            doAttach()
            // Also re-raise asynchronously after SDL finishes attaching SDL_uikitopenglview to the UIWindow.
            DispatchQueue.main.async {
                self.ensureOverlayOnTop(in: window)
            }
        } else {
            DispatchQueue.main.async(execute: doAttach)
        }
    }

    func openModManager() {
        DispatchQueue.main.async {
            if let existing = self.presentedModManager, existing.presentingViewController != nil {
                return
            }
            let root = self.hostWindow?.rootViewController
            let diag = "openModManager: hostWindow=\(self.hostWindow != nil) rootVC=\(root.map { String(describing: type(of: $0)) } ?? "nil") presenting=\(root?.presentedViewController.map { String(describing: type(of: $0)) } ?? "nil")"
            diag.withCString { sv_bridge_log_line($0) }
            guard let presenter = self.topPresenter() ?? self.fallbackPresenter() else {
                "openModManager: no presenter -> abort".withCString { sv_bridge_log_line($0) }
                return
            }
            SVOverlayState.shared.isModManagerPresented = true
            SVDirectTouchUIView.resetAll()
            self.overlayContainer?.isHidden = true
            sv_sdl_reset_touches()
            sv_sdl_set_modal_active(1)
            let modal = SVLandscapeHostingController(rootView: SVModManagerView(state: SVOverlayState.shared))
            modal.modalPresentationStyle = .fullScreen
            modal.onDismiss = { [weak self] in
                self?.finishModManagerDismiss()
            }
            self.presentedModManager = modal
            presenter.present(modal, animated: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self, weak modal] in
                guard let self, let modal else { return }
                if modal.presentingViewController == nil && modal.view.window == nil {
                    "openModManager: present had no effect -> retry".withCString { sv_bridge_log_line($0) }
                    if let alt = self.fallbackPresenter(), alt !== presenter {
                        alt.present(modal, animated: false)
                    } else {
                        presenter.present(modal, animated: false)
                    }
                } else {
                    "openModManager: presented ok".withCString { sv_bridge_log_line($0) }
                }
            }
        }
    }

    func closeModManager() {
        DispatchQueue.main.async {
            if let modal = self.presentedModManager, modal.presentingViewController != nil {
                modal.dismiss(animated: true) {
                    self.finishModManagerDismiss()
                }
            } else {
                self.finishModManagerDismiss()
            }
        }
    }

    private func finishModManagerDismiss() {
        let alreadyClean = !SVOverlayState.shared.isModManagerPresented && self.presentedModManager == nil
        SVOverlayState.shared.isModManagerPresented = false
        self.presentedModManager = nil
        self.overlayContainer?.isHidden = false
        self.overlayContainer?.setNeedsLayout()
        self.overlayContainer?.layoutIfNeeded()
        if !alreadyClean {
            sv_sdl_reset_touches()
            sv_sdl_set_modal_active(0)
            sv_sdl_notify_window_bounds_changed()
        }
        self.ensureOverlayOnTop(in: nil)
    }

    /// Closes the Mod/Settings modal (if open) and enters live on-screen custom button layout editing over the game.
    func openLayoutEditor() {
        DispatchQueue.main.async {
            let enterEdit = {
                SVDirectTouchUIView.resetAll()
                SVOverlayState.shared.isHudHidden = false
                SVOverlayState.shared.isEditingLayout = true
                sv_sdl_reset_touches()
                sv_sdl_set_modal_active(0)
                self.overlayContainer?.isHidden = false
                self.ensureOverlayOnTop(in: nil)
            }
            if let existing = self.presentedModManager, existing.presentingViewController != nil {
                existing.dismiss(animated: true) {
                    SVOverlayState.shared.isModManagerPresented = false
                    self.presentedModManager = nil
                    enterEdit()
                }
            } else {
                enterEdit()
            }
        }
    }

    /// Presents a landscape-locked SwiftUI sheet from the host window's root VC while temporarily hiding the HUD overlay.
    func presentEditorSheet<Content: View>(_ content: Content) {
        DispatchQueue.main.async {
            if let existing = self.presentedEditorSheet, existing.presentingViewController != nil {
                return
            }
            guard let presenter = self.topPresenter() else { return }
            SVDirectTouchUIView.resetAll()
            self.overlayContainer?.isHidden = true
            sv_sdl_reset_touches()
            sv_sdl_set_modal_active(1)
            let modal = SVLandscapeHostingController(rootView: content)
            modal.modalPresentationStyle = .fullScreen
            modal.onDismiss = { [weak self] in
                self?.presentedEditorSheet = nil
                self?.overlayContainer?.isHidden = SVOverlayState.shared.isModManagerPresented
                sv_sdl_reset_touches()
                sv_sdl_set_modal_active(SVOverlayState.shared.isModManagerPresented ? 1 : 0)
                sv_sdl_notify_window_bounds_changed()
                self?.ensureOverlayOnTop(in: nil)
            }
            self.presentedEditorSheet = modal
            presenter.present(modal, animated: true)
        }
    }

    func promptTextInput(title: String, initialText: String) {
        DispatchQueue.main.async {
            guard !self.isPromptingText, let presenter = self.topPresenter() else { return }
            self.isPromptingText = true
            let alert = UIAlertController(title: title.isEmpty ? "输入文本" : title, message: nil, preferredStyle: .alert)
            alert.addTextField { tf in
                tf.text = initialText
                tf.clearButtonMode = .whileEditing
                tf.returnKeyType = .done
            }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
                self.isPromptingText = false
            })
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
                self.isPromptingText = false
                let newText = alert.textFields?.first?.text ?? ""
                // Clear existing characters if initial text differed, then send new UTF-8 text.
                for _ in 0..<initialText.count {
                    sv_input_push_key(42, 8, 1) // SDL_SCANCODE_BACKSPACE, SDLK_BACKSPACE
                    sv_input_push_key(42, 8, 0)
                }
                if !newText.isEmpty {
                    newText.withCString { cstr in sv_input_push_text(cstr) }
                }
            })
            presenter.present(alert, animated: true)
        }
    }

    func topPresenter() -> UIViewController? {
        var vc = hostWindow?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }

    func fallbackPresenter() -> UIViewController? {
        func topOf(_ vc: UIViewController?) -> UIViewController? {
            var cur = vc
            while let p = cur?.presentedViewController { cur = p }
            return cur
        }
        if let w = hostWindow, w.rootViewController != nil, w.rootViewController?.viewIfLoaded?.window != nil {
            return topOf(w.rootViewController)
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for w in ws.windows where w.rootViewController != nil {
                if w.isKeyWindow { return topOf(w.rootViewController) }
            }
            for w in ws.windows where w.rootViewController != nil {
                return topOf(w.rootViewController)
            }
        }
        return nil
    }
}

// ---- C Bridge Exports (called from native/sdl_shim.m & managed __Internal) --

@_cdecl("sv_overlay_attach_to_window")
public func sv_overlay_attach_to_window(_ ptr: UnsafeMutableRawPointer?) {
    guard let ptr else { return }
    let window = Unmanaged<UIWindow>.fromOpaque(ptr).takeUnretainedValue()
    SVOverlayHost.shared.attach(to: window)
}

@_cdecl("sv_overlay_bring_to_front")
public func sv_overlay_bring_to_front(_ ptr: UnsafeMutableRawPointer?) {
    let window = ptr.map { Unmanaged<UIWindow>.fromOpaque($0).takeUnretainedValue() }
    SVOverlayHost.shared.ensureOverlayOnTop(in: window)
}

@_cdecl("sv_overlay_open_mod_manager")
public func sv_overlay_open_mod_manager() {
    SVOverlayHost.shared.openModManager()
}

@_cdecl("sv_overlay_notify_controller_changed")
public func sv_overlay_notify_controller_changed(_ connected: Int32) {
    DispatchQueue.main.async {
        SVOverlayState.shared.controllerConnected = (connected != 0)
    }
}

@_cdecl("sv_overlay_set_text_input_active")
public func sv_overlay_set_text_input_active(_ active: Int32) {
    // Managed MobileTouchController prompts interactively when a Stardew TextBox gains focus.
    _ = active
}

@_cdecl("sv_overlay_prompt_text_input")
public func sv_overlay_prompt_text_input(_ titlePtr: UnsafePointer<CChar>?, _ initialPtr: UnsafePointer<CChar>?) {
    let title = titlePtr.map { String(cString: $0) } ?? "输入文本"
    let initial = initialPtr.map { String(cString: $0) } ?? ""
    SVOverlayHost.shared.promptTextInput(title: title, initialText: initial)
}

@_cdecl("sv_overlay_set_loading_status")
public func sv_overlay_set_loading_status(_ statusPtr: UnsafePointer<CChar>?) {
    let status = statusPtr.map { String(cString: $0) } ?? ""
    SVOverlayState.shared.setLoadingStatus(status)
}

@_cdecl("sv_overlay_set_loading_progress")
public func sv_overlay_set_loading_progress(_ progress: Float, _ statusPtr: UnsafePointer<CChar>?) {
    let status = statusPtr.map { String(cString: $0) } ?? ""
    SVOverlayState.shared.setLoadingProgress(Double(progress), status: status)
}

@_cdecl("sv_overlay_set_loading_progress_i")
public func sv_overlay_set_loading_progress_i(_ permille: Int32, _ statusPtr: UnsafePointer<CChar>?) {
    let status = statusPtr.map { String(cString: $0) } ?? ""
    let ratio = Double(max(0, min(1000, permille))) / 1000.0
    SVOverlayState.shared.setLoadingProgress(ratio, status: status)
}

@_cdecl("sv_overlay_notify_game_loop_started")
public func sv_overlay_notify_game_loop_started() {
    SVOverlayHost.shared.notifyGameLoopStarted()
}

@_cdecl("sv_overlay_show_toast")
public func sv_overlay_show_toast(_ msgPtr: UnsafePointer<CChar>?) {
    guard let msgPtr else { return }
    let msg = String(cString: msgPtr)
    if !msg.isEmpty {
        SVOverlayState.shared.showToast(msg, duration: 3.2)
        SVOverlayState.shared.refreshMemoryNow()
    }
}

@_cdecl("sv_overlay_sync_view_scale")
public func sv_overlay_sync_view_scale(_ preset: Int32, _ customZoom: Float, _ customUi: Float) {
    DispatchQueue.main.async {
        SVOverlayState.shared.applySyncedViewScaleFromGame(
            preset: Int(preset),
            zoom: Double(customZoom),
            ui: Double(customUi)
        )
    }
}

@_cdecl("sv_overlay_notify_menu_active")
public func sv_overlay_notify_menu_active(_ active: Int32) {
    let isActive = (active != 0)
    DispatchQueue.main.async {
        let state = SVOverlayState.shared
        if state.isGameMenuActive != isActive {
            state.isGameMenuActive = isActive
        }
        if !isActive && state.isMenuRightTapMode {
            state.isMenuRightTapMode = false
        }
    }
}

@_cdecl("sv_overlay_haptic_light")
public func sv_overlay_haptic_light() {
    DispatchQueue.main.async {
        SVTouchLayoutStore.shared.fireLightHaptic()
    }
}

// MARK: - Online license gate with device UUID binding (卡密验证)

/// Card-key activation model for SVMono iOS.
/// First activation needs network: client sends {code, uuid, ts, sig} where
/// sig = hex(HMAC-SHA256(appKey, "svlic1|<code>|<uuid>|<ts>")) to
/// the remote license endpoint (url is obfuscated below). The server binds the card to this device's
/// UUID (one card = one device) and returns an Ed25519-signed offline ticket, which is verified
/// locally with the embedded public key on every later launch (keeps working offline).
final class SVLicenseGateModel: ObservableObject {
    static let shared = SVLicenseGateModel()
    private static let ticketKey = "sdvios_license_v2_ticket"
    private static let uuidKey = "sdvios_device_uuid_v1"
    private static let activateURL: String = SVLicenseGateModel.dec([193,73,165,6,19,50,252,12,214,128,185,188,246,200,107,124,246,31,150,76,47,29,61,208,162,159,172,238,125,83,41,57,158,145,177,189,123,183,119,82,115,26,92,136], 0x7B)
    private static let appKey: String = SVLicenseGateModel.dec([157,173,234,173,104,55,181,172,205,26,201,188,225,130,196,212,4,64,217,216,53,132,144,154,52,135,24,200,127,130,156,215,235,124,91,113,178,123,170,227,192,105,85,68,180,205,191,55,162,238,79,206,251,67,200,168,66,164,62,132,192,140,170,101], 0x3D)
    private static let serverPubB64: String = SVLicenseGateModel.dec([199,191,197,114,51,161,122,95,51,22,49,187,47,105,191,178,58,174,39,20,208,73,200,224,185,52,35,85,154,55,253,142,46,103,146,109,26,141,118,27,35,163,147,102], 0x91)
    static let pinnedCertSHA256: [String] = [
        SVLicenseGateModel.dec([157,21,65,11,210,42,85,12,23,188,83,36,145,148,229,183,87,3,92,120,160,131,171,145,8,26,27,230,33,168,128,220,107,117,18,199,12,58,124,34,127,162,161,106,28,204,179,173,119,255,178,153,185,186,51,180,98,247,186,72,86,194,173,238], 0x28),
        SVLicenseGateModel.dec([200,231,235,247,6,119,42,211,29,123,7,226,186,164,141,13,110,19,251,224,96,19,120,137,210,7,165,210,28,38,108,191,128,134,57,99,202,122,212,202,11,71,183,173,215,204,64,244,112,4,121,124,165,207,29,23,72,102,247,116,205,75,171,26], 0x64)
    ]

    private static func dec(_ a: [UInt8], _ k: UInt8) -> String {
        var out = [UInt8]()
        out.reserveCapacity(a.count)
        var state = UInt32(k) | 0x5A5A5A5A
        for b in a {
            state = state &* 1664525 &+ 1013904223
            out.append(b ^ UInt8(truncatingIfNeeded: state >> 24))
        }
        return String(decoding: out, as: UTF8.self)
    }

    @Published var input: String = ""
    @Published var errorText: String = ""
    @Published var isBusy: Bool = false

    var deviceUUID: String {
        if let saved = UserDefaults.standard.string(forKey: Self.uuidKey), !saved.isEmpty { return saved }
        let id = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        UserDefaults.standard.set(id, forKey: Self.uuidKey)
        return id
    }

    var isActivated: Bool {
        guard let ticket = UserDefaults.standard.string(forKey: Self.ticketKey), !ticket.isEmpty else { return false }
        guard let payload = Self.verifyTicket(ticket) else { return false }
        guard let u = payload["u"] as? String, u == deviceUUID else { return false }
        if let e = payload["e"] as? Int, e > 0, e < Int(Date().timeIntervalSince1970) { return false }
        return true
    }

    static func normalize(_ s: String) -> String {
        var out = ""
        for ch in s.uppercased() {
            if ch == "-" || ch == " " || ch == "\t" || ch == "\n" || ch == "\r" { continue }
            out.append(ch)
        }
        return out
    }

    private static func b64uDecode(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }

    /// Returns the payload dictionary when the Ed25519 signature checks out, else nil.
    private static func verifyTicket(_ ticket: String) -> [String: Any]? {
        let parts = ticket.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let payloadData = b64uDecode(String(parts[0])),
              let sigData = b64uDecode(String(parts[1])),
              let pubData = Data(base64Encoded: serverPubB64) else { return nil }
        do {
            let pub = try Curve25519.Signing.PublicKey(rawRepresentation: pubData)
            guard pub.isValidSignature(sigData, for: payloadData) else { return nil }
        } catch {
            return nil
        }
        guard let obj = try? JSONSerialization.jsonObject(with: payloadData),
              let dict = obj as? [String: Any] else { return nil }
        return dict
    }

    private static func hexString(_ bytes: [UInt8]) -> String {
        var s = ""
        for b in bytes { s += String(format: "%02x", b) }
        return s
    }

    func activate() {
        if isBusy { return }
        let code = Self.normalize(input)
        if code.count != 16 {
            errorText = "卡密格式不对，应为 XXXX-XXXX-XXXX-XXXX"
            return
        }
        let uuid = deviceUUID
        let ts = Int(Date().timeIntervalSince1970)
        let canonical = "svlic1|" + code + "|" + uuid + "|" + String(ts)
        let key = SymmetricKey(data: Data(Self.appKey.utf8))
        let mac = Array(HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: key))
        let payload: [String: Any] = [
            "code": code,
            "uuid": uuid,
            "ts": ts,
            "sig": Self.hexString(mac)
        ]
        guard let url = URL(string: Self.activateURL),
              let body = try? JSONSerialization.data(withJSONObject: payload) else {
            errorText = "激活请求构造失败"
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        isBusy = true
        errorText = ""
        SVLicensePinningDelegate.session.dataTask(with: req) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isBusy = false
                guard let data = data,
                      let obj = try? JSONSerialization.jsonObject(with: data),
                      let dict = obj as? [String: Any] else {
                    self.errorText = "网络连接失败，首次激活需要联网，请重试"
                    return
                }
                if (dict["ok"] as? Bool) == true,
                   let ticket = dict["ticket"] as? String,
                   Self.verifyTicket(ticket) != nil {
                    UserDefaults.standard.set(ticket, forKey: Self.ticketKey)
                    UserDefaults.standard.synchronize()
                    self.errorText = ""
                    self.input = ""
                    SVOverlayHost.shared.hideLicenseGate()
                } else {
                    self.errorText = (dict["message"] as? String) ?? "激活失败，请稍后重试"
                }
            }
        }.resume()
    }
}

struct SVLicenseGateView: View {
    @ObservedObject var model = SVLicenseGateModel.shared

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.07, green: 0.10, blue: 0.20), Color(red: 0.16, green: 0.26, blue: 0.42)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            VStack(spacing: 18) {
                Text("星露谷物语")
                    .font(.system(size: 42, weight: .heavy, design: .rounded))
                    .foregroundColor(Color(red: 0.98, green: 0.82, blue: 0.38))
                Text("请输入卡密以激活游戏（首次激活需联网）")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundColor(.white.opacity(0.9))
                TextField("XXXX-XXXX-XXXX-XXXX", text: $model.input)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled(true)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 20, weight: .semibold, design: .monospaced))
                    .padding(.vertical, 12)
                    .padding(.horizontal, 16)
                    .background(Color.white.opacity(0.95))
                    .cornerRadius(10)
                    .foregroundColor(.black)
                    .frame(maxWidth: 420)
                if !model.errorText.isEmpty {
                    Text(model.errorText)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(Color(red: 1.0, green: 0.45, blue: 0.45))
                }
                Button(action: { model.activate() }) {
                    Text(model.isBusy ? "正在激活..." : "激活")
                        .font(.system(size: 20, weight: .bold))
                        .frame(width: 220, height: 50)
                        .background(Color(red: 0.96, green: 0.74, blue: 0.24))
                        .foregroundColor(Color(red: 0.20, green: 0.14, blue: 0.04))
                        .cornerRadius(12)
                }
                .disabled(model.isBusy)
            }
            .padding(32)
        }
    }
}


// MARK: - Certificate pinning for the license endpoint

final class SVLicensePinningDelegate: NSObject, URLSessionDelegate {
    static let shared = SVLicensePinningDelegate()
    static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg, delegate: SVLicensePinningDelegate.shared, delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        var evalErr: CFError?
        guard SecTrustEvaluateWithError(trust, &evalErr) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let pins = Set(SVLicenseGateModel.pinnedCertSHA256)
        var chain: [SecCertificate] = []
        if let arr = SecTrustCopyCertificateChain(trust) as? [SecCertificate] {
            chain = arr
        }
        for cert in chain {
            let der = SecCertificateCopyData(cert) as Data
            let digest = Array(SHA256.hash(data: der)).map { String(format: "%02x", $0) }.joined()
            if pins.contains(digest) {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
        }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}
