import Foundation
import AppKit
import AVFoundation
import SwiftUI
import CoreGraphics

// Lock-screen elevated window space adapted from jonnyoo/glance (MIT)
// and Lakr233/SkyLightWindow (MIT).
// Gracefully degrades to `nil` if SkyLight private symbols are unavailable.
private final class SkyLightSpace {
    static let shared: SkyLightSpace? = SkyLightSpace()

    private let connection: Int32
    private let space: Int32

    private typealias F_SLSMainConnectionID = @convention(c) () -> Int32
    private typealias F_SLSSpaceCreate = @convention(c) (Int32, Int32, Int32) -> Int32
    private typealias F_SLSSpaceSetAbsoluteLevel = @convention(c) (Int32, Int32, Int32) -> Int32
    private typealias F_SLSShowSpaces = @convention(c) (Int32, CFArray) -> Int32
    private typealias F_SLSSpaceAddWindowsAndRemoveFromSpaces = @convention(c) (Int32, Int32, CFArray, Int32) -> Int32
    private typealias F_SLSRemoveWindowsFromSpaces = @convention(c) (Int32, CFArray, CFArray) -> Int32
    private typealias F_SLSGetWindowBounds = @convention(c) (Int32, Int32, UnsafeMutablePointer<CGRect>) -> Int32
    private typealias F_SLSMoveWindow = @convention(c) (Int32, Int32, UnsafePointer<CGPoint>) -> Int32

    private let addWindowsAndRemoveFromSpaces: F_SLSSpaceAddWindowsAndRemoveFromSpaces
    private let removeWindowsFromSpaces: F_SLSRemoveWindowsFromSpaces
    private let getWindowBounds: F_SLSGetWindowBounds?
    private let moveWindowPtr: F_SLSMoveWindow?

    private init?() {
        guard let handle = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight",
            RTLD_NOW
        ) else { return nil }

        guard
            let mainConnSym = dlsym(handle, "SLSMainConnectionID"),
            let spaceCreateSym = dlsym(handle, "SLSSpaceCreate"),
            let setLevelSym = dlsym(handle, "SLSSpaceSetAbsoluteLevel"),
            let showSpacesSym = dlsym(handle, "SLSShowSpaces"),
            let addRemoveSym = dlsym(handle, "SLSSpaceAddWindowsAndRemoveFromSpaces"),
            let removeSym = dlsym(handle, "SLSRemoveWindowsFromSpaces")
        else { return nil }

        let mainConnID = unsafeBitCast(mainConnSym, to: F_SLSMainConnectionID.self)
        let spaceCreate = unsafeBitCast(spaceCreateSym, to: F_SLSSpaceCreate.self)
        let setAbsoluteLevel = unsafeBitCast(setLevelSym, to: F_SLSSpaceSetAbsoluteLevel.self)
        let showSpaces = unsafeBitCast(showSpacesSym, to: F_SLSShowSpaces.self)
        addWindowsAndRemoveFromSpaces = unsafeBitCast(addRemoveSym, to: F_SLSSpaceAddWindowsAndRemoveFromSpaces.self)
        removeWindowsFromSpaces = unsafeBitCast(removeSym, to: F_SLSRemoveWindowsFromSpaces.self)
        getWindowBounds = dlsym(handle, "SLSGetWindowBounds").map { unsafeBitCast($0, to: F_SLSGetWindowBounds.self) }
        moveWindowPtr = dlsym(handle, "SLSMoveWindow").map { unsafeBitCast($0, to: F_SLSMoveWindow.self) }

        connection = mainConnID()
        // Flag `1` avoids Finder drawing desktop icons into the space.
        space = spaceCreate(connection, 1, 0)
        // Notification Center level at screen lock (400) renders above the lock screen.
        _ = setAbsoluteLevel(connection, space, 400)
        _ = showSpaces(connection, [space] as CFArray)
    }

    func delegate(_ window: NSWindow) {
        _ = addWindowsAndRemoveFromSpaces(connection, space, [window.windowNumber] as CFArray, 7)
    }

    func undelegate(_ window: NSWindow) {
        _ = removeWindowsFromSpaces(connection, [window.windowNumber] as CFArray, [space] as CFArray)
    }

    func windowBounds(_ window: NSWindow) -> CGRect? {
        guard let fn = getWindowBounds, window.windowNumber > 0 else { return nil }
        var rect = CGRect.zero
        let err = fn(connection, Int32(window.windowNumber), &rect)
        guard err == 0 else { return nil }
        return rect
    }

    @discardableResult
    func moveWindow(_ window: NSWindow, toTopLeft point: CGPoint) -> Bool {
        guard let fn = moveWindowPtr, window.windowNumber > 0 else { return false }
        var pt = point
        return fn(connection, Int32(window.windowNumber), &pt) == 0
    }
}

enum FaceHUDState: String {
    case scanning
    case success
    case failed
    case hide
}

enum GlanceMediaLocator {
    static func url(for filename: String) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = [
            URL(fileURLWithPath: "/usr/local/share/erhai-face/\(filename)")
        ]
        if let execURL = Bundle.main.executableURL {
            let dir = execURL.deletingLastPathComponent()
            candidates.append(dir.appendingPathComponent("../Resources/\(filename)").standardized)
            candidates.append(dir.appendingPathComponent("../share/erhai-face/\(filename)").standardized)
        }
        candidates.append(URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("Resources/\(filename)"))
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }
}

final class FaceHUDController {
    static let shared = FaceHUDController()
    static let notificationName = NSNotification.Name("com.erhai.face.hud")

    private var panel: NSPanel?
    private let model = FaceHUDModel()
    private var hideWorkItem: DispatchWorkItem?
    private var isDelegatedToLockSpace = false
    private let paths = Paths()
    var lastFrameLog: String = ""

    private init() {
        let recenter: (Notification) -> Void = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, let panel = self.panel else { return }
                self.positionPanel(panel: panel, cfg: self.paths.loadConfig())
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main, using: recenter)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil, queue: .main, using: recenter)
    }

    static func postRemote(state: FaceHUDState, label: String? = nil) {
        var info: [String: String] = ["state": state.rawValue]
        if let label = label {
            info["label"] = label
        }
        DistributedNotificationCenter.default().postNotificationName(
            notificationName,
            object: nil,
            userInfo: info,
            deliverImmediately: true
        )
    }

    /// Pre-warm panel and AVPlayer video layers so the first unlock plays seamlessly.
    func preload() {
        DispatchQueue.main.async { [weak self] in
            self?.ensurePanel()
        }
    }

    func setLockSpaceActive(_ locked: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if locked {
                self.ensurePanel()
                guard let panel = self.panel else { return }
                if !self.isDelegatedToLockSpace {
                    SkyLightSpace.shared?.delegate(panel)
                    self.isDelegatedToLockSpace = true
                }
            } else if self.isDelegatedToLockSpace {
                if let old = self.panel {
                    SkyLightSpace.shared?.undelegate(old)
                    old.orderOut(nil)
                    old.close()
                }
                self.panel = nil
                self.isDelegatedToLockSpace = false
                // Recreate a clean normal-space desktop panel so `sudo` / `hud-demo` are always visible
                self.ensurePanel()
            }
        }
    }

    func show(state: FaceHUDState, label: String? = nil, autoHideAfter: TimeInterval? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.hideWorkItem?.cancel()
            self.hideWorkItem = nil

            if state == .hide {
                self.collapseAndHide()
                return
            }

            let locked = UnlockDaemon.isScreenCurrentlyLocked()
            if !locked && self.isDelegatedToLockSpace {
                if let old = self.panel {
                    SkyLightSpace.shared?.undelegate(old)
                    old.orderOut(nil)
                    old.close()
                }
                self.panel = nil
                self.isDelegatedToLockSpace = false
            }

            let cfg = self.paths.loadConfig()
            self.model.style = cfg.hudStyle
            self.model.scale = CGFloat(max(0.5, min(2.0, cfg.hudScale)))
            self.model.anchorPosition = cfg.hudPosition

            self.ensurePanel()
            guard let panel = self.panel else { return }

            if locked && !self.isDelegatedToLockSpace {
                SkyLightSpace.shared?.delegate(panel)
                self.isDelegatedToLockSpace = true
            }

            let target = self.positionPanel(panel: panel, cfg: cfg)
            panel.orderFrontRegardless()
            // Re-assert frame after SkyLight delegation / orderFront so WindowServer never pins it to (0,0)
            let wsRect = self.syncWindowServerFrame(panel: panel, target: target)
            self.lastFrameLog = "hud frame=\(panel.frame) ws=\(wsRect.map { "\($0)" } ?? "nil") locked=\(locked) delegated=\(self.isDelegatedToLockSpace) vis=\(panel.isVisible) target=\(target)"

            // Verify WindowServer bounds after the transaction commits; if a panel gets permanently
            // stuck at (0,0) in WindowServer while AppKit caches target frame, recreate it cleanly.
            let showPanelID = ObjectIdentifier(panel)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self = self,
                      let current = self.panel,
                      ObjectIdentifier(current) == showPanelID else { return }
                let nowCfg = self.paths.loadConfig()
                let nowTarget = self.computeTargetFrame(cfg: nowCfg)
                let expectedTL = self.toTopLeftPoint(nowTarget)
                let afterWS = self.syncWindowServerFrame(panel: current, target: nowTarget)
                if let ws = afterWS,
                   ws.width > 0, ws.height > 0,
                   (abs(ws.origin.x - expectedTL.x) > 2 || abs(ws.origin.y - expectedTL.y) > 2) {
                    let wasVisible = current.isVisible
                    self.recreatePanel(locked: UnlockDaemon.isScreenCurrentlyLocked(), cfg: nowCfg)
                    if let fresh = self.panel {
                        if wasVisible {
                            fresh.orderFrontRegardless()
                        }
                        let freshTarget = self.positionPanel(panel: fresh, cfg: nowCfg)
                        let freshWS = self.syncWindowServerFrame(panel: fresh, target: freshTarget)
                        self.lastFrameLog = "hud recreated frame=\(fresh.frame) ws=\(freshWS.map { "\($0)" } ?? "nil") locked=\(UnlockDaemon.isScreenCurrentlyLocked()) delegated=\(self.isDelegatedToLockSpace)"
                    }
                }
            }

            self.model.transition(to: state)

            if let delay = autoHideAfter {
                let item = DispatchWorkItem { [weak self] in
                    self?.collapseAndHide()
                }
                self.hideWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            }
        }
    }

    private func collapseAndHide() {
        guard let panel = panel else { return }
        model.collapse()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self = self else { return }
            if !self.model.isExpanded {
                panel.orderOut(nil)
            }
        }
    }

    private func recreatePanel(locked: Bool, cfg: AppConfig) {
        if let old = panel {
            if isDelegatedToLockSpace {
                SkyLightSpace.shared?.undelegate(old)
            }
            old.orderOut(nil)
            old.close()
        }
        panel = nil
        isDelegatedToLockSpace = false
        ensurePanel(cfg: cfg)
        if locked, let fresh = panel {
            SkyLightSpace.shared?.delegate(fresh)
            isDelegatedToLockSpace = true
            _ = positionPanel(panel: fresh, cfg: cfg)
        }
    }

    private func ensurePanel(cfg: AppConfig? = nil) {
        if panel != nil { return }

        let resolvedCfg = cfg ?? paths.loadConfig()
        // Large fixed canvas so even hudScale=2.0 on the 160x160 square + shadow never clips.
        let size = NSSize(width: 400, height: 400)
        // Always initialize directly at the target frame instead of (0,0) so WindowServer
        // never strands the window at the top-left corner if an initial setFrame is dropped.
        let target = computeTargetFrame(cfg: resolvedCfg, size: size)
        let p = NSPanel(
            contentRect: target,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isMovable = false
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        p.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        let hosting = NSHostingView(rootView: GlanceHUDView(model: model))
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.autoresizingMask = [.width, .height]
        hosting.sizingOptions = []
        p.contentView = hosting
        panel = p
        _ = positionPanel(panel: p, cfg: resolvedCfg)
    }

    private func computeTargetFrame(cfg: AppConfig, size: NSSize = NSSize(width: 400, height: 400)) -> NSRect {
        // Read live Quartz bounds: NSScreen.main follows focus and can retain
        // a stale external display origin after wake or rearrangement.
        let primary = CGMainDisplayID()
        let mainBounds = CGDisplayBounds(primary)
        var bounds = mainBounds
        if CGDisplayIsBuiltin(primary) == 0 {
            var displays = [CGDirectDisplayID](repeating: 0, count: 32)
            var count: UInt32 = 0
            if CGGetActiveDisplayList(UInt32(displays.count), &displays, &count) == .success,
               let internalID = displays.prefix(Int(count)).first(where: { CGDisplayIsBuiltin($0) != 0 }) {
                bounds = CGDisplayBounds(internalID)
            }
        }
        let frame = NSRect(x: bounds.minX, y: mainBounds.height - bounds.maxY,
                           width: bounds.width, height: bounds.height)
        let x = round(frame.midX - size.width / 2.0 + CGFloat(cfg.hudOffsetX))
        let y: CGFloat
        if cfg.hudPosition == "center" {
            y = round(frame.midY - size.height / 2.0 + CGFloat(cfg.hudOffsetY))
        } else {
            y = round(frame.maxY - size.height - CGFloat(cfg.hudOffsetY))
        }
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func toTopLeftPoint(_ appKitFrame: NSRect) -> CGPoint {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGPoint(x: appKitFrame.origin.x, y: primaryHeight - appKitFrame.maxY)
    }

    @discardableResult
    private func positionPanel(panel: NSPanel, cfg: AppConfig) -> NSRect {
        let target = computeTargetFrame(cfg: cfg)
        panel.setFrame(target, display: true)
        _ = syncWindowServerFrame(panel: panel, target: target)
        return target
    }

    @discardableResult
    private func syncWindowServerFrame(panel: NSPanel, target: NSRect) -> CGRect? {
        guard let sl = SkyLightSpace.shared else { return nil }
        let expectedTL = toTopLeftPoint(target)
        guard let ws = sl.windowBounds(panel) else { return nil }
        if ws.width > 0, ws.height > 0,
           (abs(ws.origin.x - expectedTL.x) > 2 || abs(ws.origin.y - expectedTL.y) > 2) {
            sl.moveWindow(panel, toTopLeft: expectedTL)
            return sl.windowBounds(panel)
        }
        return ws
    }
}

final class FaceHUDModel: ObservableObject {
    @Published var style: String = "original"
    @Published var scale: CGFloat = 1.0
    @Published var anchorPosition: String = "top"
    @Published var isExpanded: Bool = false
    @Published var media: GlanceScanMedia = .idle
    @Published var isUnlocked: Bool = false
    @Published var pulse: Bool = false
    @Published var depthProgress: CGFloat = 1.0
    @Published var entryRise: CGFloat = 16.0
    @Published var shakeOffset: CGFloat = 0

    private var unlockFlipWorkItem: DispatchWorkItem?
    private var pulseStartWorkItem: DispatchWorkItem?

    func transition(to state: FaceHUDState) {
        unlockFlipWorkItem?.cancel()
        unlockFlipWorkItem = nil
        pulseStartWorkItem?.cancel()
        pulseStartWorkItem = nil

        switch state {
        case .scanning:
            isUnlocked = false
            shakeOffset = 0
            media = .idle
            pulse = false
            // Match Glance's open spring (response 0.45, damping 0.75) + content swing-in
            withAnimation(.spring(response: 0.45, dampingFraction: 0.75)) {
                isExpanded = true
            }
            withAnimation(.spring(response: 0.45, dampingFraction: 0.90)) {
                depthProgress = 0.0
                entryRise = 0.0
            }
            // Start gentle breathing pulse once expansion settles (Glance scanPulseStartDelay)
            let pWork = DispatchWorkItem { [weak self] in
                guard let self = self, self.media == .idle && self.isExpanded else { return }
                withAnimation(.easeInOut(duration: 0.45).repeatForever(autoreverses: true)) {
                    self.pulse = true
                }
            }
            pulseStartWorkItem = pWork
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55, execute: pWork)

        case .success:
            if !isExpanded {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.80)) {
                    isExpanded = true
                }
                withAnimation(.spring(response: 0.36, dampingFraction: 0.90)) {
                    depthProgress = 0.0
                    entryRise = 0.0
                }
            }
            withAnimation(.easeOut(duration: 0.18)) {
                pulse = false
            }
            shakeOffset = 0
            media = .success
            let work = DispatchWorkItem { [weak self] in
                self?.isUnlocked = true
            }
            unlockFlipWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)

        case .failed:
            if !isExpanded {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.80)) {
                    isExpanded = true
                }
                withAnimation(.spring(response: 0.36, dampingFraction: 0.90)) {
                    depthProgress = 0.0
                    entryRise = 0.0
                }
            }
            isUnlocked = false
            withAnimation(.easeOut(duration: 0.18)) {
                pulse = false
            }
            media = .failure
            triggerShake()

        case .hide:
            collapse()
        }
    }

    func collapse() {
        unlockFlipWorkItem?.cancel()
        unlockFlipWorkItem = nil
        pulseStartWorkItem?.cancel()
        pulseStartWorkItem = nil
        pulse = false
        withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
            isExpanded = false
            depthProgress = 1.0
            entryRise = 16.0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) { [weak self] in
            guard let self = self, !self.isExpanded else { return }
            self.media = .idle
            self.isUnlocked = false
            self.shakeOffset = 0
        }
    }

    private func triggerShake() {
        let steps: [(CGFloat, TimeInterval)] = [(-8, 0.00), (8, 0.07), (-5, 0.14), (5, 0.21), (0, 0.28)]
        for (offset, delay) in steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                withAnimation(.easeInOut(duration: 0.06)) {
                    self?.shakeOffset = offset
                }
            }
        }
    }
}

enum GlanceScanMedia: Equatable {
    case idle
    case success
    case failure

    var filename: String? {
        switch self {
        case .idle: return nil
        case .success: return "unlockanimation.mp4"
        case .failure: return "unsuccessfulunlockanimation.mp4"
        }
    }
}

private struct GlanceHUDView: View {
    @ObservedObject var model: FaceHUDModel

    var body: some View {
        VStack(spacing: 0) {
            if model.anchorPosition == "center" {
                Spacer(minLength: 0)
            }
            if model.style == "minimal" {
                minimalPill
            } else {
                originalSquare
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: model.anchorPosition == "center" ? .center : .top)
    }

    // Glance Original pill style, kept compact for the tablet screen:
    // rounded black island with the original 3D top-hinge tilt-in and breathing scan pulse.
    private var originalSquare: some View {
        let s = model.scale
        let openW: CGFloat = 132 * s
        let openH: CGFloat = 132 * s
        let closedW: CGFloat = 72 * s
        let closedH: CGFloat = 22 * s
        let pad: CGFloat = 18 * s
        let openRadius: CGFloat = 40 * s

        return ZStack {
            RoundedRectangle(
                cornerRadius: model.isExpanded ? openRadius : closedH / 2,
                style: .continuous
            )
            .fill(Color.black)
            .overlay(
                RoundedRectangle(
                    cornerRadius: model.isExpanded ? openRadius : closedH / 2,
                    style: .continuous
                )
                .strokeBorder(Color.white.opacity(model.isExpanded ? 0.10 : 0.0), lineWidth: 0.8)
            )
            .shadow(
                color: .black.opacity(model.isExpanded ? 0.50 : 0.0),
                radius: 18 * s,
                y: 7 * s
            )

            DepthGlanceScanView(media: model.media, depthProgress: model.depthProgress)
                .padding(pad)
                .scaleEffect(model.pulse ? 0.97 : 1.0)
                .opacity(model.isExpanded ? (model.pulse ? 0.65 : 1.0) : 0.0)
                .offset(y: -model.entryRise * s)
        }
        .frame(
            width: model.isExpanded ? openW : closedW,
            height: model.isExpanded ? openH : closedH
        )
        .opacity(model.isExpanded ? 1.0 : 0.0)
        .offset(x: model.shakeOffset, y: model.isExpanded ? 0 : -closedH)
    }

    // Glance Minimal pill style: 150x40 capsule with lock glyph on left and Face ID video on right.
    private var minimalPill: some View {
        let s = model.scale
        let openW: CGFloat = 156 * s
        let openH: CGFloat = 40 * s
        let closedW: CGFloat = 80 * s
        let closedH: CGFloat = 24 * s

        return ZStack {
            Capsule(style: .continuous)
                .fill(Color.black)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(model.isExpanded ? 0.10 : 0.0), lineWidth: 0.8)
                )
                .shadow(color: .black.opacity(model.isExpanded ? 0.45 : 0.0), radius: 14 * s, y: 6 * s)

            if model.isExpanded {
                HStack(spacing: 0) {
                    Image(systemName: model.isUnlocked ? "lock.open.fill" : "lock.fill")
                        .font(.system(size: 14 * s, weight: .semibold))
                        .foregroundStyle(model.isUnlocked ? Color(red: 0.25, green: 0.88, blue: 0.45) : .white)
                        .contentTransition(.symbolEffect(.replace))
                        .animation(.smooth(duration: 0.35), value: model.isUnlocked)
                        .frame(width: 34 * s)

                    Spacer(minLength: 0)

                    GlanceScanAnimationView(media: model.media, depthProgress: 0)
                        .padding(.vertical, 6 * s)
                        .frame(width: 34 * s)
                        .scaleEffect(model.pulse ? 0.97 : 1.0)
                        .opacity(model.pulse ? 0.65 : 1.0)
                }
                .padding(.horizontal, 12 * s)
                .transition(.opacity.combined(with: .scale(scale: 0.88)))
            }
        }
        .frame(
            width: model.isExpanded ? openW : closedW,
            height: model.isExpanded ? openH : closedH
        )
        .opacity(model.isExpanded ? 1.0 : 0.0)
        .offset(x: model.shakeOffset, y: model.isExpanded ? 0 : -closedH)
    }
}

private struct DepthGlanceScanView: View, Animatable {
    let media: GlanceScanMedia
    var depthProgress: CGFloat

    var animatableData: CGFloat {
        get { depthProgress }
        set { depthProgress = newValue }
    }

    var body: some View {
        GlanceScanAnimationView(media: media, depthProgress: depthProgress)
    }
}

private struct GlanceScanAnimationView: NSViewRepresentable {
    let media: GlanceScanMedia
    var depthProgress: CGFloat = 0

    func makeNSView(context: Context) -> GlanceScanHostView {
        let v = GlanceScanHostView()
        v.apply(media: media)
        v.applyDepth(progress: depthProgress, force: true)
        return v
    }

    func updateNSView(_ nsView: GlanceScanHostView, context: Context) {
        nsView.apply(media: media)
        nsView.applyDepth(progress: depthProgress)
    }
}

private final class GlanceScanHostView: NSView {
    private final class PreparedVideo {
        let media: GlanceScanMedia
        let player: AVPlayer
        let layer = AVPlayerLayer()

        init(media: GlanceScanMedia, url: URL) {
            self.media = media
            player = AVPlayer(url: url)
            player.isMuted = true
            player.actionAtItemEnd = .none
            layer.videoGravity = .resizeAspect
            layer.isHidden = true
            layer.player = player
        }

        var hasFailed: Bool {
            player.status == .failed || player.currentItem?.status == .failed
        }
    }

    private var videos: [GlanceScanMedia: PreparedVideo] = [:]
    private let contentLayer = CALayer()
    private let stillLayer = CALayer()
    // Black-backed replacement mark used while the original MP4 still shows its
    // old logo phase (opening frames, and the dim-logo tail of the failure clip).
    private let markLayer = CALayer()
    private let depthShadeLayer = CAGradientLayer()
    private var currentMedia: GlanceScanMedia?
    private var readyObservation: NSKeyValueObservation?
    private var fallbackWork: DispatchWorkItem?
    private var logoWork: DispatchWorkItem?
    private var hueFilter: CIFilter?
    private var depthProgress: CGFloat = 0
    private let hasStillAsset: Bool

    override init(frame frameRect: NSRect) {
        // The lock-screen HUD mark lives in hud-mark.png. It is the same blue
        // smiling-face/bracket mark as the app icon, but transparent and without
        // the white rounded tile so it sits inside the original Glance animation.
        if let url = GlanceMediaLocator.url(for: "hud-mark.png"),
           let img = NSImage(contentsOf: url) {
            stillLayer.contents = img
            markLayer.contents = img
            hasStillAsset = true
        } else {
            hasStillAsset = false
        }
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        layerUsesCoreImageFilters = true
        layer?.addSublayer(contentLayer)

        stillLayer.contentsGravity = .resizeAspect
        contentLayer.addSublayer(stillLayer)

        markLayer.backgroundColor = NSColor.black.cgColor
        markLayer.contentsGravity = .resizeAspect
        markLayer.isHidden = true
        contentLayer.addSublayer(markLayer)

        depthShadeLayer.isHidden = true
        contentLayer.addSublayer(depthShadeLayer)

        for m in [GlanceScanMedia.success, .failure] {
            _ = preparedVideo(for: m)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.frame = bounds
        stillLayer.frame = contentLayer.bounds
        markLayer.frame = contentLayer.bounds
        depthShadeLayer.frame = contentLayer.bounds
        for v in videos.values {
            v.layer.frame = contentLayer.bounds
        }
        CATransaction.commit()
        applyDepth(progress: depthProgress, force: true)
    }

    private func updateFilters(blurRadius: CGFloat) {
        var filters: [CIFilter] = []
        if let hue = hueFilter {
            filters.append(hue)
        }
        if blurRadius > 0.01, let blur = CIFilter(name: "CIGaussianBlur") {
            blur.setValue(blurRadius, forKey: kCIInputRadiusKey)
            filters.append(blur)
        }
        contentLayer.filters = filters.isEmpty ? nil : filters
    }

    /// Top-hinged 3D perspective tilt matching Glance Original (`60°`, perspective `300`, blur cutoff `0.35`).
    func applyDepth(progress rawProgress: CGFloat, force: Bool = false) {
        let progress = min(max(rawProgress, 0), 1)
        guard force || progress != depthProgress else { return }
        depthProgress = progress

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let flipped = contentLayer.contentsAreFlipped()
        let height = contentLayer.bounds.height
        guard progress > 0, height > 0 else {
            contentLayer.transform = CATransform3DIdentity
            depthShadeLayer.isHidden = true
            updateFilters(blurRadius: 0)
            return
        }

        let hingeOffset = flipped ? -height / 2 : height / 2
        let angle = 60.0 * .pi / 180.0 * progress * (flipped ? -1 : 1)
        var t = CATransform3DMakeTranslation(0, -hingeOffset, 0)
        t = CATransform3DConcat(t, CATransform3DMakeRotation(angle, 1, 0, 0))
        t = CATransform3DConcat(t, CATransform3DMakeTranslation(0, hingeOffset, 0))
        var persp = CATransform3DIdentity
        persp.m34 = -1.0 / 300.0
        contentLayer.transform = CATransform3DConcat(t, persp)

        let bottomShade = 0.75 * progress
        depthShadeLayer.colors = [
            NSColor.black.withAlphaComponent(0).cgColor,
            NSColor.black.withAlphaComponent(bottomShade).cgColor
        ]
        depthShadeLayer.startPoint = CGPoint(x: 0.5, y: flipped ? 0 : 1)
        depthShadeLayer.endPoint = CGPoint(x: 0.5, y: flipped ? 1 : 0)
        depthShadeLayer.isHidden = false

        let cutoff: CGFloat = 0.35
        let blurAmount = max(0, (progress - cutoff) / (1 - cutoff))
        updateFilters(blurRadius: 3.0 * blurAmount)
    }

    func apply(media: GlanceScanMedia) {
        guard media != currentMedia else { return }
        currentMedia = media
        readyObservation = nil
        fallbackWork?.cancel()
        fallbackWork = nil
        logoWork?.cancel()
        logoWork = nil

        // Keep the original MP4 motion, but move its blue hue to green for
        // success and orange for failure so the result state is unmistakable.
        switch media {
        case .idle:
            hueFilter = nil
        case .success:
            hueFilter = CIFilter(name: "CIHueAdjust")
            hueFilter?.setValue(-1.34, forKey: kCIInputAngleKey)
        case .failure:
            hueFilter = CIFilter(name: "CIHueAdjust")
            hueFilter?.setValue(2.76, forKey: kCIInputAngleKey)
        }
        applyDepth(progress: depthProgress, force: true)

        let target = media.filename == nil ? nil : preparedVideo(for: media)
        for v in videos.values where v !== target {
            rewind(v)
        }
        guard let target = target else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            stillLayer.isHidden = !hasStillAsset
            markLayer.isHidden = true
            CATransaction.commit()
            return
        }

        let begin: () -> Void = { [weak self, weak target] in
            guard let self = self, let target = target, self.currentMedia == target.media else { return }
            self.readyObservation = nil
            self.fallbackWork?.cancel()
            self.fallbackWork = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            target.layer.isHidden = false
            self.stillLayer.isHidden = true
            // Cover the opening logo frames of the original MP4 with our new
            // mark before the video becomes visible, so the old logo never shows.
            self.markLayer.isHidden = false
            CATransaction.commit()
            target.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            target.player.play()
            self.startLogoTracking(media: target.media, player: target.player)
        }

        if target.layer.isReadyForDisplay {
            begin()
            return
        }
        readyObservation = target.layer.observe(\.isReadyForDisplay, options: [.new]) { _, change in
            guard change.newValue == true else { return }
            DispatchQueue.main.async { begin() }
        }
        let fb = DispatchWorkItem { begin() }
        fallbackWork = fb
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: fb)
    }

    private func startLogoTracking(media: GlanceScanMedia, player: AVPlayer) {
        logoWork?.cancel()
        let task = DispatchWorkItem { [weak self, weak player] in
            self?.syncLogoOverlay(media: media, player: player)
        }
        logoWork = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: task)
    }

    private func syncLogoOverlay(media: GlanceScanMedia, player: AVPlayer?) {
        guard let player = player, currentMedia == media else { return }
        let t = player.currentTime().seconds
        // Success: our mark replaces the first logo phase, then the original
        // orb/check animation takes over. Failure: after the orb the clip
        // returns to a dim logo; replace that tail as well.
        switch media {
        case .success:
            markLayer.isHidden = t > 0.10
        case .failure:
            markLayer.isHidden = t > 0.10 && t < 0.46
        case .idle:
            markLayer.isHidden = true
        }
        guard t < 2.2, currentMedia == media else { return }
        let next = DispatchWorkItem { [weak self, weak player] in
            self?.syncLogoOverlay(media: media, player: player)
        }
        logoWork = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: next)
    }

    private func rewind(_ video: PreparedVideo) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.layer.isHidden = true
        CATransaction.commit()
        video.player.pause()
        if video.player.currentTime() != .zero {
            video.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    private func preparedVideo(for media: GlanceScanMedia) -> PreparedVideo? {
        if let v = videos[media], !v.hasFailed {
            return v
        }
        videos[media]?.layer.removeFromSuperlayer()
        videos[media] = nil
        guard let fname = media.filename,
              let url = GlanceMediaLocator.url(for: fname) else {
            return nil
        }
        let v = PreparedVideo(media: media, url: url)
        v.layer.frame = contentLayer.bounds
        contentLayer.insertSublayer(v.layer, below: depthShadeLayer)
        // Keep the replacement-mark layer above every prepared video layer.
        contentLayer.insertSublayer(markLayer, above: v.layer)
        videos[media] = v
        return v
    }
}
