import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import IOKit
import IOKit.pwr_mgt

final class UnlockDaemon {
    private let paths: Paths
    private var isLocked = false
    private var lastLockTime: Date = .distantPast
    private var lastWakeAttemptTime: Date = .distantPast
    private var lockActivityTimer: DispatchSourceTimer?
    private var wasDisplayAsleepOnLock = false
    private var lastLockHIDIdle: TimeInterval = 0
    private var systemSleeping = false
    private var consecutivePasswordFailures = 0
    private var verifyInFlight = false
    private let verifyStateLock = NSLock()
    private var consecutiveCameraBusyErrors = 0
    private var cameraUnavailableUntil: Date = .distantPast
    private let maxPasswordFailures = 2
    private var cachedPassword: String?
    private let passwordLock = NSLock()
    private var cachedStore: TemplateStore?
    private var cachedStoreMtime: Date?
    private let storeLock = NSLock()
    private var cachedConfig: AppConfig?
    private var cachedConfigMtime: Date?
    private let configLock = NSLock()
    private let guiAuthQueue = DispatchQueue(label: "com.erhai.face.guiauth", qos: .utility)
    private var guiAuthTimer: DispatchSourceTimer?
    private var lastHandledGUIAuthKey: String?
    private var lastHandledGUIAuthVia: String?
    private var lastRejectedGUIAuthLog: String = ""
    private var lastCGWindowScanTime: Date = .distantPast
    private static let cgWindowScanInterval: TimeInterval = 1.2
    private let guiAuthKeyLock = NSLock()
    private static let trustedGUIAuthBundles: Set<String> = [
        "com.apple.SecurityAgent",
        "com.apple.SecurityAgentHelper.arm64",
        "com.apple.SecurityAgentHelper.x86_64",
        "com.apple.coreservices.uiagent",
        "com.apple.LocalAuthenticationRemoteService",
        "com.apple.LocalAuthentication.UIAgent",
        "com.apple.UserNotificationCenter",
        "com.apple.tcc.AuthorizationPromptService",
        "com.apple.mcx.MCXDiskAuthorization",
        "com.apple.settings.PrivacySecurity.extension"
    ]
    private static let trustedGUIAuthPathSuffixes: [String] = [
        "/SecurityAgent.bundle/Contents/MacOS/SecurityAgent",
        "/SecurityAgentHelper-arm64.xpc/Contents/MacOS/SecurityAgentHelper-arm64",
        "/SecurityAgentHelper-x86_64.xpc/Contents/MacOS/SecurityAgentHelper-x86_64",
        "/CoreServicesUIAgent.app/Contents/MacOS/CoreServicesUIAgent",
        "/LocalAuthenticationRemoteService.xpc/Contents/MacOS/LocalAuthenticationRemoteService",
        "/coreautha.bundle/Contents/MacOS/coreautha",
        "/UserNotificationCenter.app/Contents/MacOS/UserNotificationCenter",
        "/AuthorizationPromptService.app/Contents/MacOS/AuthorizationPromptService",
        "/MCXDiskAuthorization.app/Contents/MacOS/MCXDiskAuthorization",
        "/SecurityPrivacyExtension.appex/Contents/MacOS/SecurityPrivacyExtension"
    ]
    private static let trustedGUIAuthOwnerHints: [String] = [
        "SecurityAgent",
        "CoreServicesUIAgent",
        "LocalAuthentication",
        "coreautha",
        "UserNotificationCenter",
        "AuthorizationPrompt",
        "MCXDiskAuthorization",
        "SecurityPrivacy"
    ]
    private let warmAVF = WarmAVFCapture()
    private var rpcSocketFD: Int32 = -1
    private var powerRootPort: io_connect_t = 0
    private var powerNotifyPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0
    private var displayNotifiers: [io_object_t] = []
    private var earlyWakeStart: Date?
    private var earlyWakeSource: String = ""
    static let socketFilename = "verify.sock"

    // IOKit power message constants (verified against IOMessage.h)
    private static let msgDeviceWillPowerOff: UInt32 = 0xe0000210
    private static let msgDeviceWillPowerOn: UInt32 = 0xe0000215
    private static let msgDeviceHasPoweredOn: UInt32 = 0xe0000230
    private static let msgCanSystemSleep: UInt32 = 0xe0000270
    private static let msgSystemWillSleep: UInt32 = 0xe0000280
    private static let msgSystemHasPoweredOn: UInt32 = 0xe0000300
    private static let msgSystemWillPowerOn: UInt32 = 0xe0000320

    var socketPath: String {
        paths.configDir.appendingPathComponent(Self.socketFilename).path
    }

    init(paths: Paths) {
        self.paths = paths
    }

    static func isScreenCurrentlyLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool {
            return locked
        }
        if let lockedNum = dict["CGSSessionScreenIsLocked"] as? NSNumber {
            return lockedNum.boolValue
        }
        return false
    }

    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    func run() {
        isLocked = Self.isScreenCurrentlyLocked()
        log("unlock-daemon started (pid=\(getpid()), initialLocked=\(isLocked), axTrusted=\(Self.isAccessibilityTrusted(prompt: false)))")

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.handleLocked()
        }
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.handleUnlocked()
        }

        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleWake(source: "screensDidWake")
        }
        wsnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleWake(source: "didWake")
        }

        // Earliest wake signals (fire before NSWorkspace.didWake / screensDidWake)
        // so the ~307ms SC820CS camera warm-up overlaps with panel power-on.
        startEarlyPowerWakeMonitor()

        // Optional manual trigger notification: `erhai-face unlock-now`
        dnc.addObserver(forName: NSNotification.Name("com.erhai.face.unlockNow"), object: nil, queue: .main) { [weak self] _ in
            self?.handleWake(source: "manual")
        }
        dnc.addObserver(forName: NSNotification.Name("com.apple.screensaver.didstop"), object: nil, queue: .main) { [weak self] _ in
            self?.handleWake(source: "screensaverStop")
        }

        // Trigger TCC camera permission prompt owned by the daemon binary (`erhai-face request-camera`)
        dnc.addObserver(forName: NSNotification.Name("com.erhai.face.requestCamera"), object: nil, queue: .main) { [weak self] _ in
            self?.triggerCameraPermissionRequest(reason: "manual")
        }

        // Face ID HUD remote trigger (used by `erhai-face verify` / sudo PAM and `erhai-face hud-demo`)
        dnc.addObserver(forName: FaceHUDController.notificationName, object: nil, queue: .main) { note in
            let info = note.userInfo ?? [:]
            guard let stateStr = info["state"] as? String,
                  let state = FaceHUDState(rawValue: stateStr) else { return }
            let label = info["label"] as? String
            let autoHide: TimeInterval?
            switch state {
            case .scanning: autoHide = 7.0
            case .success:  autoHide = 1.65
            case .failed:   autoHide = 1.7
            case .hide:     autoHide = nil
            }
            if let screen = NSScreen.main ?? NSScreen.screens.first {
                self.log("hud-remote(\(state.rawValue)) screen=\(screen.frame)")
            }
            FaceHUDController.shared.show(state: state, label: label, autoHideAfter: autoHide)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                if !FaceHUDController.shared.lastFrameLog.isEmpty {
                    self.log(FaceHUDController.shared.lastFrameLog)
                }
            }
        }

        // Pre-warm Glance animation pill, Vision models (both CPU & GPU), Keychain, and AVF session
        FaceHUDController.shared.preload()
        FaceHUDController.shared.setLockSpaceActive(isLocked)
        dnc.addObserver(forName: NSNotification.Name("com.erhai.face.keychainChanged"), object: nil, queue: .main) { [weak self] _ in
            self?.reloadCachedPassword(reason: "keychainChanged")
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let t0 = Date()
            let cfg = self.paths.loadConfig()
            FaceEngine.warmUp(engine: cfg.engine, forceCPU: cfg.forceCPU, onnxThreads: cfg.onnxThreads)
            if cfg.engine != "onnx" && cfg.forceCPU {
                // Also pre-warm GPU path for instant unlocked `sudo` verification
                FaceEngine.warmUp(engine: cfg.engine, forceCPU: false, onnxThreads: cfg.onnxThreads)
            }
            let avfReady = self.warmAVF.prepareIfAuthorized()
            let camAuth = WarmAVFCapture.authorizationStatusString
            _ = self.loadCachedStore()
            self.log("warm-up done in \(Int(Date().timeIntervalSince(t0) * 1000))ms (engine=\(cfg.engine), onnx=\(FaceEngine.isOnnxAvailable), forceCPU=\(cfg.forceCPU), avfReady=\(avfReady), camAuth=\(camAuth))")
            if cfg.backend != "erhai" && camAuth == "notDetermined" {
                self.triggerCameraPermissionRequest(reason: "startup")
            }
            self.reloadCachedPassword(reason: "startup")
        }
        startVerifyRPCServer()
        startGUIAuthMonitor()
        if isLocked {
            startLockActivityMonitor()
        }

        NSApplication.shared.setActivationPolicy(.prohibited)
        RunLoop.main.run()
    }

    private func triggerCameraPermissionRequest(reason: String) {
        let before = WarmAVFCapture.authorizationStatusString
        log("camera permission request(\(reason)): current=\(before)")
        warmAVF.requestCameraAccessIfNeeded { [weak self] ready, after in
            self?.log("camera permission result(\(reason)): status=\(after) avfReady=\(ready)")
        }
    }

    private static func currentHIDIdleSeconds() -> TimeInterval {
        guard let anyEvent = CGEventType(rawValue: ~0) else { return 0 }
        return max(0, CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyEvent))
    }

    /// Lightweight lock-screen watcher (active ONLY while locked & not in full system sleep).
    /// Covers display-only wakes (e.g. keyboard/mouse waking the panel while PreventUserIdleSystemSleep
    /// blocks deep sleep) where IORegisterForSystemPower / screensDidWake / NativeGopDisplay stay silent.
    private func startLockActivityMonitor() {
        stopLockActivityMonitor()
        guard isLocked, !systemSleeping else { return }
        wasDisplayAsleepOnLock = (CGDisplayIsAsleep(CGMainDisplayID()) != 0)
        lastLockHIDIdle = Self.currentHIDIdleSeconds()

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            self?.pollLockActivity()
        }
        lockActivityTimer = timer
        timer.resume()
    }

    private func stopLockActivityMonitor() {
        lockActivityTimer?.cancel()
        lockActivityTimer = nil
    }

    private func pollLockActivity() {
        guard isLocked, !systemSleeping else {
            stopLockActivityMonitor()
            return
        }
        guard Self.isScreenCurrentlyLocked() else {
            isLocked = false
            stopLockActivityMonitor()
            return
        }
        let isAsleep = (CGDisplayIsAsleep(CGMainDisplayID()) != 0)
        let idle = Self.currentHIDIdleSeconds()
        let prevAsleep = wasDisplayAsleepOnLock
        let prevIdle = lastLockHIDIdle
        wasDisplayAsleepOnLock = isAsleep
        lastLockHIDIdle = idle

        guard !isVerifyInFlight,
              !paths.isPaused(),
              consecutivePasswordFailures < maxPasswordFailures else {
            return
        }

        if prevAsleep && !isAsleep {
            handleWake(source: "displayAwakePoll")
            return
        }

        if !isAsleep && prevIdle >= 2.0 && idle < 1.0 && idle < prevIdle &&
            Date().timeIntervalSince(lastWakeAttemptTime) >= 3.0 {
            handleWake(source: "hidWake")
        }
    }

    private func handleLocked() {
        isLocked = true
        lastLockTime = Date()
        // Immediately release the camera when locking so idle standby never keeps it active.
        warmAVF.cancel()
        FaceHUDController.shared.setLockSpaceActive(true)
        startLockActivityMonitor()
        log("screen locked")
    }

    private func handleUnlocked() {
        isLocked = false
        stopLockActivityMonitor()
        consecutivePasswordFailures = 0
        // Keep lock space briefly if a success animation is playing out, then undelegate
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            if !(self?.isLocked ?? false) {
                FaceHUDController.shared.setLockSpaceActive(false)
            }
        }
        log("screen unlocked")
    }

    private func startEarlyPowerWakeMonitor() {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var notifyPort: IONotificationPortRef?
        let rootPort = IORegisterForSystemPower(
            selfPtr,
            &notifyPort,
            { refcon, _, messageType, messageArg in
                guard let refcon = refcon else { return }
                let daemon = Unmanaged<UnlockDaemon>.fromOpaque(refcon).takeUnretainedValue()
                daemon.handleSystemPowerMessage(messageType: messageType, messageArg: messageArg)
            },
            &powerNotifier
        )
        powerRootPort = rootPort
        powerNotifyPort = notifyPort

        if let np = notifyPort {
            let rlSrc = IONotificationPortGetRunLoopSource(np).takeUnretainedValue()
            CFRunLoopAddSource(CFRunLoopGetMain(), rlSrc, .commonModes)

            // Register display-level power interest so display-only wakes (without full system sleep)
            // also pre-start the camera early.
            for clsName in ["IODisplayWrangler", "NativeGopDisplay"] {
                guard let matching = IOServiceMatching(clsName) else { continue }
                var iter: io_iterator_t = 0
                let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter)
                guard kr == KERN_SUCCESS else { continue }
                defer { IOObjectRelease(iter) }
                while true {
                    let svc = IOIteratorNext(iter)
                    if svc == 0 { break }
                    defer { IOObjectRelease(svc) }
                    if clsName == "NativeGopDisplay" {
                        // Only watch the built-in panel that supports display power messages
                        let prop = IORegistryEntryCreateCFProperty(svc, "sm8750-display-power-messages" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                        if (prop as? Bool) != true { continue }
                    }
                    var notifier: io_object_t = 0
                    let cb: IOServiceInterestCallback = { refcon, _, messageType, _ in
                        guard let refcon = refcon else { return }
                        let daemon = Unmanaged<UnlockDaemon>.fromOpaque(refcon).takeUnretainedValue()
                        daemon.handleDisplayPowerMessage(messageType: messageType)
                    }
                    let added = IOServiceAddInterestNotification(np, svc, kIOGeneralInterest, cb, selfPtr, &notifier)
                    if added == KERN_SUCCESS && notifier != 0 {
                        displayNotifiers.append(notifier)
                    }
                }
            }
        }
        log("early power-wake monitor active (rootPort=\(rootPort != 0), displayHooks=\(displayNotifiers.count))")
    }

    private func handleSystemPowerMessage(messageType: UInt32, messageArg: UnsafeMutableRawPointer?) {
        switch messageType {
        case Self.msgCanSystemSleep, Self.msgSystemWillSleep:
            if messageType == Self.msgSystemWillSleep {
                warmAVF.cancel()
                DispatchQueue.main.async { [weak self] in
                    self?.systemSleeping = true
                    self?.stopLockActivityMonitor()
                }
            }
            if powerRootPort != 0 {
                IOAllowPowerChange(powerRootPort, Int(bitPattern: messageArg))
            }
        case Self.msgSystemWillPowerOn:
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.systemSleeping = false
                if Self.isScreenCurrentlyLocked() {
                    self.isLocked = true
                    self.startLockActivityMonitor()
                }
                self.handleEarlyWake(source: "ioWillPowerOn")
            }
        case Self.msgSystemHasPoweredOn:
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.systemSleeping = false
                if Self.isScreenCurrentlyLocked() {
                    self.isLocked = true
                    self.startLockActivityMonitor()
                }
                self.handleWake(source: "ioHasPoweredOn")
            }
        default:
            break
        }
    }

    private func handleDisplayPowerMessage(messageType: UInt32) {
        switch messageType {
        case Self.msgDeviceWillPowerOff:
            warmAVF.cancel()
        case Self.msgDeviceWillPowerOn:
            DispatchQueue.main.async { [weak self] in
                self?.handleEarlyWake(source: "displayWillOn")
            }
        case Self.msgDeviceHasPoweredOn:
            DispatchQueue.main.async { [weak self] in
                self?.handleWake(source: "displayOn")
            }
        default:
            break
        }
    }

    private var isVerifyInFlight: Bool {
        verifyStateLock.lock()
        defer { verifyStateLock.unlock() }
        return verifyInFlight
    }

    private func tryBeginVerify() -> Bool {
        verifyStateLock.lock()
        defer { verifyStateLock.unlock() }
        if verifyInFlight { return false }
        verifyInFlight = true
        return true
    }

    private func endVerify() {
        verifyStateLock.lock()
        verifyInFlight = false
        verifyStateLock.unlock()
    }

    private func remainingCameraBackoff() -> TimeInterval {
        verifyStateLock.lock()
        defer { verifyStateLock.unlock() }
        return max(0, cameraUnavailableUntil.timeIntervalSinceNow)
    }

    private func recordCameraSuccess() {
        verifyStateLock.lock()
        consecutiveCameraBusyErrors = 0
        cameraUnavailableUntil = .distantPast
        verifyStateLock.unlock()
    }

    private func recordCameraBusy(detail: String) {
        verifyStateLock.lock()
        consecutiveCameraBusyErrors += 1
        let count = consecutiveCameraBusyErrors
        let cooldown: TimeInterval
        switch count {
        case 1: cooldown = 15
        case 2: cooldown = 45
        default: cooldown = 120
        }
        cameraUnavailableUntil = Date().addingTimeInterval(cooldown)
        verifyStateLock.unlock()
        log("camera busy (#\(count)): backing off \(Int(cooldown))s (\(detail)); if persistent across wake/probe, Sm8750Camera may have latched gHardwareUnsafe and require a reboot")
    }

    private func handleEarlyWake(source: String) {
        if isVerifyInFlight { return }
        guard Self.isScreenCurrentlyLocked() else { return }
        isLocked = true
        earlyWakeStart = Date()
        earlyWakeSource = source
        handleWake(source: source)
    }

    private func handleWake(source: String) {
        let actuallyLocked = Self.isScreenCurrentlyLocked()
        isLocked = actuallyLocked
        guard actuallyLocked else {
            if !source.hasPrefix("display") {
                log("wake(\(source)): screen not locked, skip")
            }
            return
        }
        if isVerifyInFlight {
            if let early = earlyWakeStart, !earlyWakeSource.isEmpty, source != earlyWakeSource {
                let leadMs = Int(Date().timeIntervalSince(early) * 1000)
                log("wake(\(source)): already in flight (headStart=\(leadMs)ms from \(earlyWakeSource))")
            }
            return
        }
        if paths.isPaused() {
            log("wake(\(source)): paused, skip")
            return
        }
        if consecutivePasswordFailures >= maxPasswordFailures {
            log("wake(\(source)): reached max password failures (\(maxPasswordFailures)), waiting for manual unlock")
            return
        }
        let backoff = remainingCameraBackoff()
        if source != "manual" && backoff > 0 {
            log("wake(\(source)): camera busy backoff (\(Int(ceil(backoff)))s left), skip")
            FaceHUDController.shared.show(state: .failed, label: "摄像头忙", autoHideAfter: 1.5)
            return
        }

        let cfg = paths.loadConfig()
        let sinceLock = Date().timeIntervalSince(lastLockTime)
        if source != "manual" && sinceLock < cfg.lockCooldownSeconds {
            let delay = cfg.lockCooldownSeconds - sinceLock
            log(String(format: "wake(%@): within lock cooldown, delaying %.1fs", source, delay))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.1) { [weak self] in
                self?.attemptUnlock(source: "\(source)-after-cooldown")
            }
            return
        }

        // Start recognition immediately on wake (camera warm-up itself already takes ~307ms)
        attemptUnlock(source: source)
    }

    /// Runs a tiny Unix-domain socket RPC (`~/.config/erhai-face/verify.sock`, mode 0600)
    /// so `sudo` PAM verifies through the already-warm daemon (warm Vision + GPU + AVF stream).
    private func startVerifyRPCServer() {
        try? paths.ensureConfigDir()
        let sockPath = socketPath
        unlink(sockPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("rpc socket create failed: errno=\(errno)")
            return
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = sockPath.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { ptr in
            bytes.withUnsafeBytes { src in
                ptr.copyMemory(from: src)
            }
        }

        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, len)
            }
        }
        guard bindRes == 0 else {
            log("rpc bind failed: errno=\(errno)")
            close(fd)
            return
        }
        chmod(sockPath, 0o600)
        guard listen(fd, 4) == 0 else {
            log("rpc listen failed: errno=\(errno)")
            close(fd)
            return
        }
        rpcSocketFD = fd
        log("rpc listening at \(sockPath)")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let self = self, self.rpcSocketFD >= 0 {
                let client = accept(fd, nil, nil)
                if client < 0 { continue }
                DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                    defer { close(client) }
                    guard let self = self else { return }
                    var buf = [UInt8](repeating: 0, count: 64)
                    let n = recv(client, &buf, buf.count, 0)
                    guard n > 0 else { return }
                    let cmd = String(bytes: buf[0..<n], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard cmd == "VERIFY" || cmd == "VERIFY_JSON" else {
                        self.sendRPC(client, "ERR bad_cmd\n")
                        return
                    }
                    let result = self.runRPCVerify()
                    if cmd == "VERIFY_JSON" {
                        self.sendRPC(client, result.toJSON() + "\n")
                    } else {
                        switch result.outcome {
                        case .matched:
                            self.sendRPC(client, "OK \(result.detail)\n")
                        case .cameraUnavailable:
                            self.sendRPC(client, "BUSY \(result.detail)\n")
                        case .mismatch, .aborted:
                            self.sendRPC(client, "FAIL \(result.detail)\n")
                        }
                    }
                }
            }
        }
    }

    private func sendRPC(_ fd: Int32, _ text: String) {
        text.withCString { ptr in
            _ = send(fd, ptr, strlen(ptr), 0)
        }
    }

    private enum MatchOutcome {
        case matched
        case mismatch
        case cameraUnavailable
        case aborted
    }

    private struct MatchResult {
        var outcome: MatchOutcome
        var reason: String
        var detail: String
        var label: String = ""
        var distance: Double? = nil
        var cosine: Double = -1.0
        var attempts: Int = 0
        var elapsedMs: Int = 0
        var via: String = "rpc"

        func toJSON() -> String {
            let obj: [String: Any] = [
                "matched": outcome == .matched,
                "reason": reason,
                "detail": detail,
                "label": label,
                "distance": distance.map { $0 as Any } ?? NSNull(),
                "cosine": cosine,
                "attempts": attempts,
                "elapsedMs": elapsedMs,
                "via": via
            ]
            if let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
               let s = String(data: data, encoding: .utf8) {
                return s
            }
            return "{\"matched\":false,\"reason\":\"encode_error\"}"
        }
    }

    /// Unlocked verification path (`sudo` / CLI `verify`): uses warm GPU Vision + serialized warm AVF stream.
    private func runRPCVerify() -> MatchResult {
        guard !paths.isPaused() else {
            return MatchResult(outcome: .aborted, reason: "paused", detail: "paused")
        }
        let store = loadCachedStore()
        guard !store.templates.isEmpty else {
            return MatchResult(outcome: .aborted, reason: "no_templates", detail: "no_templates")
        }
        guard tryBeginVerify() else {
            return MatchResult(outcome: .cameraUnavailable, reason: "camera_busy", detail: "verify_in_flight")
        }
        defer { endVerify() }

        let cfg = paths.loadConfig()
        let locked = Self.isScreenCurrentlyLocked()
        let useCPU = locked ? cfg.forceCPU : false
        let tStart = Date()

        FaceHUDController.shared.show(state: .scanning, label: "正在识别面容", autoHideAfter: 6.0)
        let result = performFastMatch(
            source: "rpc",
            store: store,
            cfg: cfg,
            useCPU: useCPU,
            tStart: tStart,
            stopIfUnlocked: false
        )
        switch result.outcome {
        case .matched:
            FaceHUDController.shared.show(state: .success, label: "验证通过", autoHideAfter: 1.4)
        case .cameraUnavailable:
            FaceHUDController.shared.show(state: .failed, label: "摄像头忙", autoHideAfter: 1.6)
        case .mismatch, .aborted:
            FaceHUDController.shared.show(state: .failed, label: "未识别", autoHideAfter: 1.3)
        }
        return result
    }

    /// Unified fast verification using warm AVFoundation stream (zero subprocess, zero PNG, 3-33ms retries),
    /// with bounded fallback to erhai-camera that stops immediately on busy/permission errors.
    private func performFastMatch(
        source: String,
        store: TemplateStore,
        cfg: AppConfig,
        useCPU: Bool,
        tStart: Date,
        stopIfUnlocked: Bool
    ) -> MatchResult {
        let backoff = remainingCameraBackoff()
        if source != "manual" && backoff > 0 {
            let msg = "camera_busy_cooldown:\(Int(ceil(backoff)))s"
            return MatchResult(
                outcome: .cameraUnavailable,
                reason: "camera_busy",
                detail: msg,
                elapsedMs: Int(Date().timeIntervalSince(tStart) * 1000),
                via: "cooldown"
            )
        }

        var matchedResult = false
        var lastReason = "no_face"
        var lastInfo = "no_face"
        var lastLabel = ""
        var bestDist: Double? = nil
        var bestCos = -1.0
        var attemptNum = 0

        let tryAVF = (cfg.backend != "erhai") && warmAVF.isAuthorized
        if tryAVF {
            let avfOK = warmAVF.runPixelBufferStream(maxFrames: 10, timeout: min(4.0, cfg.timeoutSeconds)) { [weak self] pb, capMs in
                guard let self = self else { return true }
                if stopIfUnlocked && !Self.isScreenCurrentlyLocked() {
                    lastReason = "already_unlocked"
                    lastInfo = "already_unlocked"
                    return true
                }
                attemptNum += 1
                let tVis = Date()
                let res = FaceEngine.extract(from: pb, config: cfg, requireQuality: false, forceCPUOverride: useCPU)
                let visMs = Int(Date().timeIntervalSince(tVis) * 1000)
                let totalMs = Int(Date().timeIntervalSince(tStart) * 1000)
                switch res {
                case .success(let face):
                    let m = FaceEngine.match(embedding: face.embedding, revision: face.revision, model: face.model, against: store.templates, config: cfg)
                    self.log(String(format: "attempt(%@-avf) #%d: cap=%dms vis=%dms total=%dms eng=%@ cpu=%@ dist=%.4f cos=%.4f thr=%.4f match=%@",
                                    source, attemptNum, capMs, visMs, totalMs, face.model, useCPU ? "Y" : "N",
                                    m.bestDistance, m.bestCosine, m.threshold, m.matched ? "YES" : "NO"))
                    bestDist = m.bestDistance
                    bestCos = m.bestCosine
                    lastLabel = m.bestTemplate?.label ?? ""
                    lastReason = m.matched ? "matched" : "mismatch"
                    lastInfo = String(format: "%.4f %.4f", m.bestDistance, m.bestCosine)
                    if m.matched {
                        matchedResult = true
                        return true
                    }
                case .noFace:
                    lastReason = "no_face"
                    lastInfo = "no_face"
                    if attemptNum == 1 {
                        self.log("attempt(\(source)-avf) #1: cap=\(capMs)ms vis=\(visMs)ms total=\(totalMs)ms no face")
                    }
                case .tooSmall(let r):
                    lastReason = "face_too_small"
                    lastInfo = String(format: "too_small:%.2f", r)
                case .tooDark(let b):
                    lastReason = "too_dark"
                    lastInfo = String(format: "too_dark:%.2f", b)
                case .eyesMissing:
                    lastReason = "eyes_missing"
                    lastInfo = "eyes_missing"
                case .failed(let msg):
                    lastReason = "extract_failed"
                    lastInfo = msg
                }
                return false
            }
            if avfOK {
                recordCameraSuccess()
                return MatchResult(
                    outcome: matchedResult ? .matched : (lastReason == "already_unlocked" ? .aborted : .mismatch),
                    reason: lastReason,
                    detail: lastInfo,
                    label: lastLabel,
                    distance: bestDist,
                    cosine: bestCos,
                    attempts: attemptNum,
                    elapsedMs: Int(Date().timeIntervalSince(tStart) * 1000),
                    via: "rpc-avf"
                )
            }
            log("attempt(\(source)): AVF stream unavailable, probing erhai-camera once")
        }

        // Fallback: erhai-camera subprocess.
        // If AVF already failed to open the stream, probe erhai-camera only once to avoid hammering a wedged driver.
        let attempts = tryAVF ? 1 : max(1, cfg.maxWakeAttempts)
        var gotAnyFrame = false
        for i in 1...attempts {
            if stopIfUnlocked && !Self.isScreenCurrentlyLocked() {
                return MatchResult(
                    outcome: .aborted,
                    reason: "already_unlocked",
                    detail: "already_unlocked",
                    attempts: i - 1,
                    elapsedMs: Int(Date().timeIntervalSince(tStart) * 1000),
                    via: "rpc-erhai"
                )
            }
            guard !paths.isPaused() else {
                return MatchResult(
                    outcome: .aborted,
                    reason: "paused",
                    detail: "paused",
                    attempts: i - 1,
                    elapsedMs: Int(Date().timeIntervalSince(tStart) * 1000),
                    via: "rpc-erhai"
                )
            }
            do {
                let (img, capMs) = try CameraCapture.captureFrame(
                    backend: .erhai,
                    warmupFrames: cfg.warmupFrames,
                    timeout: cfg.timeoutSeconds
                )
                gotAnyFrame = true
                recordCameraSuccess()
                let tVis = Date()
                let res = FaceEngine.extract(from: img, config: cfg, requireQuality: false, forceCPUOverride: useCPU)
                let visMs = Int(Date().timeIntervalSince(tVis) * 1000)
                let totalMs = Int(Date().timeIntervalSince(tStart) * 1000)
                switch res {
                case .success(let face):
                    let m = FaceEngine.match(embedding: face.embedding, revision: face.revision, model: face.model, against: store.templates, config: cfg)
                    log(String(format: "attempt(%@) #%d: cap=%dms vis=%dms total=%dms eng=%@ cpu=%@ dist=%.4f cos=%.4f thr=%.4f match=%@",
                                   source, i, capMs, visMs, totalMs, face.model, useCPU ? "Y" : "N",
                                   m.bestDistance, m.bestCosine, m.threshold, m.matched ? "YES" : "NO"))
                    bestDist = m.bestDistance
                    bestCos = m.bestCosine
                    lastLabel = m.bestTemplate?.label ?? ""
                    lastReason = m.matched ? "matched" : "mismatch"
                    lastInfo = String(format: "%.4f %.4f", m.bestDistance, m.bestCosine)
                    if m.matched {
                        return MatchResult(
                            outcome: .matched,
                            reason: "matched",
                            detail: lastInfo,
                            label: lastLabel,
                            distance: bestDist,
                            cosine: bestCos,
                            attempts: i,
                            elapsedMs: totalMs,
                            via: "rpc-erhai"
                        )
                    }
                case .noFace:
                    lastReason = "no_face"
                    lastInfo = "no_face"
                    log("attempt(\(source)) #\(i): cap=\(capMs)ms vis=\(visMs)ms total=\(totalMs)ms no face")
                case .tooSmall(let r):
                    lastReason = "face_too_small"
                    lastInfo = String(format: "too_small:%.2f", r)
                case .tooDark(let b):
                    lastReason = "too_dark"
                    lastInfo = String(format: "too_dark:%.2f", b)
                case .eyesMissing:
                    lastReason = "eyes_missing"
                    lastInfo = "eyes_missing"
                case .failed(let msg):
                    lastReason = "extract_failed"
                    lastInfo = msg
                }
                if i < attempts {
                    Thread.sleep(forTimeInterval: 0.85)
                }
            } catch {
                lastInfo = error.localizedDescription
                log("attempt(\(source)) #\(i): camera error \(error.localizedDescription)")
                if let camErr = error as? CameraError, camErr.isBusy {
                    recordCameraBusy(detail: error.localizedDescription)
                    return MatchResult(
                        outcome: .cameraUnavailable,
                        reason: "camera_busy",
                        detail: lastInfo,
                        attempts: i,
                        elapsedMs: Int(Date().timeIntervalSince(tStart) * 1000),
                        via: "rpc-erhai"
                    )
                }
                if CameraError.isFatalForRetry(error) {
                    return MatchResult(
                        outcome: .cameraUnavailable,
                        reason: "camera_unavailable",
                        detail: lastInfo,
                        attempts: i,
                        elapsedMs: Int(Date().timeIntervalSince(tStart) * 1000),
                        via: "rpc-erhai"
                    )
                }
                if !gotAnyFrame && i < attempts {
                    Thread.sleep(forTimeInterval: 0.85)
                }
            }
        }
        return MatchResult(
            outcome: gotAnyFrame ? .mismatch : .cameraUnavailable,
            reason: gotAnyFrame ? lastReason : "camera_unavailable",
            detail: lastInfo,
            label: lastLabel,
            distance: bestDist,
            cosine: bestCos,
            attempts: attempts,
            elapsedMs: Int(Date().timeIntervalSince(tStart) * 1000),
            via: "rpc-erhai"
        )
    }

    private func loadCachedConfig() -> AppConfig {
        let attrs = try? FileManager.default.attributesOfItem(atPath: paths.configFile.path)
        let mtime = attrs?[.modificationDate] as? Date
        configLock.lock()
        defer { configLock.unlock() }
        if let cached = cachedConfig, cachedConfigMtime == mtime {
            return cached
        }
        let loaded = paths.loadConfig()
        cachedConfig = loaded
        cachedConfigMtime = mtime
        return loaded
    }

    private func startGUIAuthMonitor() {
        let timer = DispatchSource.makeTimerSource(queue: guiAuthQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: .milliseconds(300), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            self?.checkForGUIAuthPrompt()
        }
        guiAuthTimer = timer
        timer.resume()
        log("gui-auth monitor active (allowlist=\(Self.trustedGUIAuthBundles.count))")
    }

    private static func procPath(for pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        return String(cString: buf)
    }

    private func trustedAuthIdentity(for pid: pid_t) -> (bundleID: String, execPath: String)? {
        guard pid > 0 else { return nil }
        let app = NSRunningApplication(processIdentifier: pid)
        let bundleID = app?.bundleIdentifier
        guard let execPath = app?.executableURL?.path ?? Self.procPath(for: pid),
              execPath.hasPrefix("/System/") else {
            return nil
        }
        if let bid = bundleID, Self.trustedGUIAuthBundles.contains(bid) {
            return (bundleID: bid, execPath: execPath)
        }
        if Self.trustedGUIAuthPathSuffixes.contains(where: { execPath.hasSuffix($0) }) {
            let label = bundleID ?? URL(fileURLWithPath: execPath).lastPathComponent
            return (bundleID: label, execPath: execPath)
        }
        return nil
    }

    private func secureFieldInfo(from el: AXUIElement) -> (pid: pid_t, key: String)? {
        var roleObj: CFTypeRef?
        var subroleObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleObj) == .success,
              let role = roleObj as? String else {
            return nil
        }
        let subrole: String? = (AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &subroleObj) == .success)
            ? (subroleObj as? String)
            : nil
        let isSecure = (role == (kAXTextFieldRole as String) && subrole == "AXSecureTextField")
            || role == "AXSecureTextField"
        guard isSecure else { return nil }

        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success, pid > 0 else {
            return nil
        }

        var pos = CGPoint.zero
        var size = CGSize.zero
        var posVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posVal) == .success,
           let pv = posVal, CFGetTypeID(pv) == AXValueGetTypeID() {
            AXValueGetValue(pv as! AXValue, .cgPoint, &pos)
        }
        var sizeVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeVal) == .success,
           let sv = sizeVal, CFGetTypeID(sv) == AXValueGetTypeID() {
            AXValueGetValue(sv as! AXValue, .cgSize, &size)
        }
        let key = "\(pid):\(Int(pos.x / 20)):\(Int(pos.y / 20)):\(Int(size.width / 20)):\(Int(size.height / 20))"
        return (pid: pid, key: key)
    }

    private func evaluateFocusedCandidate(_ el: AXUIElement, via: String) -> (pid: pid_t, bundleID: String, key: String, via: String)? {
        guard let info = secureFieldInfo(from: el) else { return nil }
        if let identity = trustedAuthIdentity(for: info.pid) {
            guiAuthKeyLock.lock()
            lastRejectedGUIAuthLog = ""
            guiAuthKeyLock.unlock()
            return (pid: info.pid, bundleID: identity.bundleID, key: info.key, via: via)
        }
        // Rate-limited debug log for untrusted Apple secure fields (never logs values/titles)
        let app = NSRunningApplication(processIdentifier: info.pid)
        let bid = app?.bundleIdentifier ?? ""
        if bid.hasPrefix("com.apple.") || paths.loadConfig().daemonDebug {
            let execPath = app?.executableURL?.path ?? Self.procPath(for: info.pid) ?? ""
            let isSys = execPath.hasPrefix("/System/")
            let safeBid = bid.hasPrefix("com.apple.") ? bid : "<non-apple>"
            let sig = "\(via):\(info.pid):\(safeBid):sys=\(isSys)"
            guiAuthKeyLock.lock()
            let shouldLog = (sig != lastRejectedGUIAuthLog)
            if shouldLog {
                lastRejectedGUIAuthLog = sig
            }
            guiAuthKeyLock.unlock()
            if shouldLog {
                log("gui-auth: skipped secure field via=\(via) pid=\(info.pid) bundle=\(safeBid) isSystem=\(isSys)")
            }
        }
        return nil
    }

    private func focusedTrustedAuthField(forceWindowScan: Bool = false) -> (target: (pid: pid_t, bundleID: String, key: String, via: String)?, skippedWindowScan: Bool) {
        // Tier 1: system-wide focused UI element
        let systemWide = AXUIElementCreateSystemWide()
        var focusedObj: CFTypeRef?
        let sysErr = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj)
        if sysErr == .success, let focused = focusedObj {
            if let hit = evaluateFocusedCandidate(focused as! AXUIElement, via: "systemWide") {
                return (hit, false)
            }
        }

        // Tier 2: frontmost application (workaround when systemWide returns kAXErrorCannotComplete -25204)
        if let front = NSWorkspace.shared.frontmostApplication {
            let appEl = AXUIElementCreateApplication(front.processIdentifier)
            var frontObj: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &frontObj) == .success,
               let ff = frontObj {
                if let hit = evaluateFocusedCandidate(ff as! AXUIElement, via: "frontmost") {
                    return (hit, false)
                }
            }
        }

        // Tier 3: visible on-screen windows owned by trusted system auth agents
        // (covers modal/floating panels & XPC view services when host app remains frontmost).
        // Throttled during steady-state polling to avoid unnecessary WindowServer IPC overhead.
        let now = Date()
        let shouldScanWindows: Bool
        if forceWindowScan {
            shouldScanWindows = true
        } else {
            guiAuthKeyLock.lock()
            if now.timeIntervalSince(lastCGWindowScanTime) >= Self.cgWindowScanInterval {
                lastCGWindowScanTime = now
                shouldScanWindows = true
            } else {
                shouldScanWindows = false
            }
            guiAuthKeyLock.unlock()
        }
        guard shouldScanWindows else { return (nil, true) }

        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            var checked = Set<pid_t>()
            let selfPID = getpid()
            for w in list {
                let pid = w[kCGWindowOwnerPID as String] as? Int32 ?? 0
                if pid <= 0 || pid == selfPID || checked.contains(pid) { continue }
                let layer = w[kCGWindowLayer as String] as? Int ?? 0
                let owner = w[kCGWindowOwnerName as String] as? String ?? ""
                let ownerLooksAuth = Self.trustedGUIAuthOwnerHints.contains { owner.localizedCaseInsensitiveContains($0) }
                guard layer != 0 || ownerLooksAuth else { continue }
                checked.insert(pid)
                guard trustedAuthIdentity(for: pid) != nil else { continue }
                let appEl = AXUIElementCreateApplication(pid)
                var appFocObj: CFTypeRef?
                if AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &appFocObj) == .success,
                   let af = appFocObj {
                    if let hit = evaluateFocusedCandidate(af as! AXUIElement, via: "cgWindow") {
                        return (hit, false)
                    }
                }
            }
        }
        return (nil, false)
    }

    private func checkForGUIAuthPrompt() {
        guard !Self.isScreenCurrentlyLocked() else {
            guiAuthKeyLock.lock()
            lastHandledGUIAuthKey = nil
            lastHandledGUIAuthVia = nil
            guiAuthKeyLock.unlock()
            return
        }
        guard !isVerifyInFlight,
              !paths.isPaused(),
              Self.isAccessibilityTrusted(prompt: false) else {
            return
        }
        let cfg = loadCachedConfig()
        guard cfg.guiAuthEnabled else { return }

        let scan = focusedTrustedAuthField()
        guard let target = scan.target else {
            guiAuthKeyLock.lock()
            if !scan.skippedWindowScan || lastHandledGUIAuthVia != "cgWindow" {
                lastHandledGUIAuthKey = nil
                lastHandledGUIAuthVia = nil
            }
            guiAuthKeyLock.unlock()
            return
        }

        guiAuthKeyLock.lock()
        let alreadyHandled = (lastHandledGUIAuthKey == target.key)
        if !alreadyHandled {
            lastHandledGUIAuthKey = target.key
            lastHandledGUIAuthVia = target.via
        }
        guiAuthKeyLock.unlock()
        guard !alreadyHandled else { return }

        DispatchQueue.main.async { [weak self] in
            self?.attemptGUIAuth(target: target, cfg: cfg)
        }
    }

    private func attemptGUIAuth(target: (pid: pid_t, bundleID: String, key: String, via: String), cfg: AppConfig) {
        guard !Self.isScreenCurrentlyLocked(), !paths.isPaused() else { return }
        guard remainingCameraBackoff() <= 0 else { return }
        let store = loadCachedStore()
        guard !store.templates.isEmpty, PasswordKeychain.exists() else { return }
        guard tryBeginVerify() else { return }

        let tStart = Date()
        log("gui-auth: detected \(target.bundleID) (pid=\(target.pid), via=\(target.via))")
        FaceHUDController.shared.show(state: .scanning, label: "正在识别面容", autoHideAfter: 6.0)

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self = self else { return }
            defer { self.endVerify() }
            let result = self.performFastMatch(
                source: "gui-auth",
                store: store,
                cfg: cfg,
                useCPU: false,
                tStart: tStart,
                stopIfUnlocked: false
            )
            guard !Self.isScreenCurrentlyLocked(),
                  let nowTarget = self.focusedTrustedAuthField(forceWindowScan: true).target,
                  nowTarget.pid == target.pid,
                  nowTarget.bundleID == target.bundleID else {
                FaceHUDController.shared.show(state: .hide)
                self.log("gui-auth: focus left \(target.bundleID), aborted without typing")
                return
            }
            switch result.outcome {
            case .matched:
                FaceHUDController.shared.show(state: .success, label: "验证通过", autoHideAfter: 1.4)
                self.typeCachedPasswordIntoFocusedField(context: "gui-auth:\(target.bundleID)(pid=\(target.pid))")
            case .cameraUnavailable:
                FaceHUDController.shared.show(state: .failed, label: "摄像头忙", autoHideAfter: 1.6)
            case .mismatch, .aborted:
                FaceHUDController.shared.show(state: .failed, label: "未识别", autoHideAfter: 1.3)
            }
        }
    }

    private func typeCachedPasswordIntoFocusedField(context: String) {
        var password: String?
        var keyMs = 0
        passwordLock.lock()
        password = cachedPassword
        passwordLock.unlock()

        if password == nil || password?.isEmpty == true {
            let tKey = Date()
            let (maybePwd, status) = PasswordKeychain.loadWithStatus()
            keyMs = Int(Date().timeIntervalSince(tKey) * 1000)
            guard let loaded = maybePwd, !loaded.isEmpty else {
                log("[\(context)] failed to read password from Keychain (OSStatus=\(status), keyMs=\(keyMs))")
                return
            }
            password = loaded
            passwordLock.lock()
            cachedPassword = loaded
            passwordLock.unlock()
        }
        guard let pwd = password, !pwd.isEmpty else { return }
        typeUnicodeString(pwd)
        Thread.sleep(forTimeInterval: 0.015)
        sendKeyCode(36) // Return
        log("[\(context)] typed credentials via CGEvent (keyMs=\(keyMs))")
    }

    private func loadCachedStore() -> TemplateStore {
        let attrs = try? FileManager.default.attributesOfItem(atPath: paths.templatesFile.path)
        let mtime = attrs?[.modificationDate] as? Date
        storeLock.lock()
        defer { storeLock.unlock() }
        if let cached = cachedStore, cachedStoreMtime == mtime {
            return cached
        }
        let loaded = paths.loadStore()
        cachedStore = loaded
        cachedStoreMtime = mtime
        return loaded
    }

    private func attemptUnlock(source: String) {
        guard Self.isScreenCurrentlyLocked() else { return }
        guard !paths.isPaused() else {
            clearCachedPassword()
            return
        }

        let store = loadCachedStore()
        guard !store.templates.isEmpty else {
            log("attempt(\(source)): no enrolled face templates")
            return
        }
        guard PasswordKeychain.exists() else {
            log("attempt(\(source)): no password stored in Keychain (run `erhai-face set-password`)")
            return
        }
        guard Self.isAccessibilityTrusted(prompt: false) else {
            log("attempt(\(source)): Accessibility permission not granted")
            return
        }
        guard tryBeginVerify() else { return }

        let cfg = paths.loadConfig()
        let wakeStart = Date()
        lastWakeAttemptTime = wakeStart
        log("attempt(\(source)): started (warmup=\(cfg.warmupFrames), backend=\(cfg.backend), avfAuth=\(warmAVF.isAuthorized))")
        // Launch capture immediately on userInteractive QoS in parallel with showing HUD
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self = self else { return }
            defer {
                self.endVerify()
                DispatchQueue.main.async {
                    self.earlyWakeStart = nil
                    self.earlyWakeSource = ""
                }
            }
            let result = self.performFastMatch(
                source: source,
                store: store,
                cfg: cfg,
                useCPU: cfg.forceCPU,
                tStart: wakeStart,
                stopIfUnlocked: true
            )
            switch result.outcome {
            case .matched:
                FaceHUDController.shared.show(state: .success, label: "已解锁", autoHideAfter: 1.5)
                self.performPasswordEntry(wakeFirst: cfg.wakeLockFieldBeforeTyping)
            case .cameraUnavailable:
                if Self.isScreenCurrentlyLocked() {
                    FaceHUDController.shared.show(state: .failed, label: "摄像头忙", autoHideAfter: 1.6)
                } else {
                    FaceHUDController.shared.show(state: .hide)
                }
            case .mismatch:
                if Self.isScreenCurrentlyLocked() {
                    FaceHUDController.shared.show(state: .failed, label: "未识别", autoHideAfter: 1.5)
                } else {
                    FaceHUDController.shared.show(state: .hide)
                }
            case .aborted:
                FaceHUDController.shared.show(state: .hide)
            }
        }
        FaceHUDController.shared.show(state: .scanning, label: "正在识别面容", autoHideAfter: 8.0)
    }

    private func reloadCachedPassword(reason: String) {
        guard !paths.isPaused(), PasswordKeychain.exists() else {
            clearCachedPassword()
            return
        }
        let t0 = Date()
        let (pwd, status) = PasswordKeychain.loadWithStatus()
        let dt = Int(Date().timeIntervalSince(t0) * 1000)
        passwordLock.lock()
        cachedPassword = (pwd?.isEmpty == false) ? pwd : nil
        passwordLock.unlock()
        log("keychain cache(\(reason)): ok=\(pwd != nil) status=\(status) dt=\(dt)ms")
    }

    private func clearCachedPassword() {
        passwordLock.lock()
        cachedPassword = nil
        passwordLock.unlock()
    }

    private func performPasswordEntry(wakeFirst: Bool) {
        guard Self.isScreenCurrentlyLocked() else { return }
        // If an early power-wake matched before the display panel finished lighting up,
        // wait briefly (<=400ms) for the display to wake so loginwindow receives every keystroke.
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
            let tWait = Date()
            while CGDisplayIsAsleep(CGMainDisplayID()) != 0 && Date().timeIntervalSince(tWait) < 0.4 {
                Thread.sleep(forTimeInterval: 0.01)
            }
            let waitMs = Int(Date().timeIntervalSince(tWait) * 1000)
            if CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
                log("display still asleep after \(waitMs)ms, skipping password typing")
                return
            }
            log("waited \(waitMs)ms for display wake before typing")
            guard Self.isScreenCurrentlyLocked() else { return }
        }
        var password: String?
        var keyMs = 0
        passwordLock.lock()
        password = cachedPassword
        passwordLock.unlock()

        if password == nil || password?.isEmpty == true {
            let tKey = Date()
            let (maybePwd, status) = PasswordKeychain.loadWithStatus()
            keyMs = Int(Date().timeIntervalSince(tKey) * 1000)
            guard let loaded = maybePwd, !loaded.isEmpty else {
                log("failed to read password from Keychain (OSStatus=\(status), keyMs=\(keyMs))")
                return
            }
            password = loaded
            passwordLock.lock()
            cachedPassword = loaded
            passwordLock.unlock()
        }

        guard let pwd = password, !pwd.isEmpty else { return }

        if wakeFirst {
            sendKeyCode(56)
            Thread.sleep(forTimeInterval: 0.015)
        }

        guard Self.isScreenCurrentlyLocked() else { return }
        typeUnicodeString(pwd)
        Thread.sleep(forTimeInterval: 0.010)
        sendKeyCode(36) // Return
        log("typed unlock credentials via CGEvent (keyMs=\(keyMs))")

        // Verify unlock succeeded so we don't spam wrong password on future wakes
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self = self else { return }
            if Self.isScreenCurrentlyLocked() {
                self.consecutivePasswordFailures += 1
                self.log("warning: screen still locked after unlock attempt (\(self.consecutivePasswordFailures)/\(self.maxPasswordFailures))")
            } else {
                self.consecutivePasswordFailures = 0
                self.log("unlock confirmed")
            }
        }
    }

    private func typeUnicodeString(_ str: String) {
        let src = CGEventSource(stateID: .hidSystemState)
        for scalar in str.unicodeScalars {
            var utf16 = Array(String(scalar).utf16)
            if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
    }

    private func sendKeyCode(_ keyCode: CGKeyCode) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    private func log(_ msg: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(msg)\n"
        if let data = line.data(using: .utf8) {
            try? paths.ensureConfigDir()
            let logURL = paths.daemonLogFile
            if FileManager.default.fileExists(atPath: logURL.path),
               let handle = try? FileHandle(forWritingTo: logURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: logURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: logURL.path)
            }
        }
        if paths.loadConfig().daemonDebug {
            fputs(line, stderr)
        }
    }
}
