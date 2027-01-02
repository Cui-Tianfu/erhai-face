import AVFoundation
import CoreImage
import SwiftUI

final class Capture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "enroll.frames", qos: .userInitiated)
    let session = AVCaptureSession()
    let context = CIContext(options: [
        .useSoftwareRenderer: true, .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
    ])
    var exposure = FaceExposure()
    var guide: Guide?
    weak var ui: Screen?
    var last = Date.distantPast
    var stopped = false

    func begin() {
        queue.async {
            guard !self.stopped else { return }
            do {
                self.guide = try Guide(paths: Paths())
                let devices = AVCaptureDevice.DiscoverySession(
                    deviceTypes: [.builtInWideAngleCamera, .external],
                    mediaType: .video, position: .unspecified
                ).devices
                guard
                    let device = devices.first(where: {
                        $0.position == .front || $0.localizedName.localizedCaseInsensitiveContains("front")
                    })
                        ?? devices.first(where: { $0.deviceType == .builtInWideAngleCamera })
                else {
                    throw GuideError("找不到前置摄像头")
                }
                let input = try AVCaptureDeviceInput(device: device)
                let out = AVCaptureVideoDataOutput()
                out.alwaysDiscardsLateVideoFrames = true
                out.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                ]
                out.setSampleBufferDelegate(self, queue: self.queue)
                guard self.session.canAddInput(input) else { throw GuideError("无法连接前置摄像头") }
                self.session.addInput(input)
                guard self.session.canAddOutput(out) else { throw GuideError("无法读取摄像头画面") }
                self.session.addOutput(out)
                if let connection = out.connection(with: .video), connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
                self.last = Date()
                self.session.startRunning()
                self.watch()
            } catch { self.finish(error.localizedDescription) }
        }
    }
    func watch() {
        queue.asyncAfter(deadline: .now() + 1) {
            guard !self.stopped else { return }
            if Date().timeIntervalSince(self.last) > 5 {
                self.finish("未收到前摄画面。请退出其他相机应用，仍无画面时请重启平板。")
            } else {
                self.watch()
            }
        }
    }
    func stop() {
        stopped = true
        guide = nil
        session.stopRunning()
    }
    func finish(_ error: String?) {
        stop()
        DispatchQueue.main.async { self.ui?.finish(self, error) }
    }
    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard !stopped, Date().timeIntervalSince(last) > 0.075,
            let pb = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }
        last = Date()
        let ci = exposure.correct(pb, box: guide?.meteringBox)
        guard let img = context.createCGImage(ci, from: ci.extent), guide != nil else {
            finish("无法解析摄像头画面")
            return
        }
        let hint: String
        if let warning = exposure.clipping {
            guide!.meteringBox = nil
            hint = guide!.reject(warning)
        } else {
            hint = guide!.process(img)
        }
        let count = guide!.samples.count
        if guide!.step == nil {
            DispatchQueue.main.async {
                guard let ui = self.ui, ui.capture === self else { return }
                guard NSApp.isActive else {
                    ui.cancel()
                    return
                }
                ui.saving = true
                self.queue.async {
                    guard !self.stopped, var final = self.guide else { return }
                    do {
                        try final.save()
                        self.finish(nil)
                    } catch { self.finish(error.localizedDescription) }
                }
            }
            return
        }
        DispatchQueue.main.async {
            guard let ui = self.ui, ui.capture === self else { return }
            ui.image = img
            ui.hint = hint
            ui.count = count
        }
    }
}

final class Screen: ObservableObject {
    @Published var image: CGImage?
    @Published var bias = 0.0 {
        didSet {
            guard let session = capture else { return }
            session.queue.async { [bias] in session.exposure.bias = bias }
        }
    }
    @Published var count = 0
    @Published var total = Paths().loadStore().templates.count
    @Published var hint = "五个角度 · 完成后自动追加保存"
    @Published var capture: Capture?
    @Published var error = false
    @Published var denied = false
    @Published var saving = false
    @Published var testing = false
    @Published var passed: Bool?
    func testRecognition() {
        guard capture == nil, !saving, !testing, total > 0 else { return }
        testing = true
        passed = nil
        error = false
        hint = "请正对前置摄像头"
        let path = Paths().configDir.appendingPathComponent("verify.sock").path
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try RecognitionTest.run(socketPath: path) }
            DispatchQueue.main.async {
                self.testing = false
                switch result {
                case .success(let report):
                    self.passed = report.matched
                    self.hint = report.detail
                case .failure(let error):
                    self.passed = false
                    self.hint = error.localizedDescription
                }
            }
        }
    }
    var title: String {
        if testing { return "正在识别" }
        if let passed { return passed ? "识别成功" : "测试未通过" }
        if count == 5 { return "录入完成" }
        if capture == nil { return error ? "录入中断" : "准备录入" }
        return Step(rawValue: count)?.title ?? "正在保存"
    }
    @Published var pendingClear: ClearSamples?
    @Published var clearError: String?
    func requestClear() {
        guard capture == nil, !saving, !testing else { return }
        do {
            let request = try ClearSamples(paths: Paths())
            total = request.count
            if total > 0 { pendingClear = request }
        } catch { clearError = error.localizedDescription }
    }
    func clear(_ request: ClearSamples) {
        guard capture == nil, !saving, !testing else { return }
        do {
            try request.confirm()
            total = 0
            count = 0
            error = false
            passed = nil
            hint = "已清空所有样本，可重新录入"
        } catch {
            total = Paths().loadStore().templates.count
            clearError = error.localizedDescription
        }
    }
    func start() {
        guard capture == nil, !testing else { return }
        passed = nil
        count = 0
        error = false
        denied = false
        let session = Capture()
        capture = session
        session.ui = self
        session.exposure.bias = bias
        hint = "正在连接前置摄像头…"
        AVCaptureDevice.requestAccess(for: .video) { allowed in
            DispatchQueue.main.async {
                guard self.capture === session else { return }
                if allowed {
                    session.begin()
                } else {
                    self.denied = true
                    self.finish(session, "请在系统设置的「隐私与安全性 → 摄像头」允许访问")
                }
            }
        }
    }
    func cancel() {
        guard !saving, let session = capture else { return }
        capture = nil
        image = nil
        count = 0
        hint = "已取消，未保存本次样本"
        session.queue.async { session.stop() }
    }
    func finish(_ session: Capture, _ message: String?) {
        guard capture === session else { return }
        saving = false
        capture = nil
        image = nil
        error = message != nil
        total = Paths().loadStore().templates.count
        count = error ? 0 : 5
        hint = message ?? "已保存 5 个新样本，原有模板已保留"
    }
}

extension View {
    fileprivate func panel() -> some View {
        self.frame(maxWidth: .infinity)
            .background(
                Color(nsColor: .controlBackgroundColor).opacity(0.66), in: RoundedRectangle(cornerRadius: 13)
            )
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(Color(nsColor: .separatorColor), lineWidth: 0.8))
    }
}

private struct StepIcon: View {
    let step: Step
    let count: Int
    let guiding: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let done = step.rawValue < count
        let active = step.rawValue == count
        ZStack {
            Circle().fill(
                done ? Color.green : (active ? Color(nsColor: .systemBlue) : Color.primary.opacity(0.10)))
            if done {
                Image(systemName: "checkmark").fontWeight(.bold)
                    .transition(reduceMotion ? .identity : .scale(scale: 0.25).combined(with: .opacity))
            } else if active && guiding && !reduceMotion {
                Image(systemName: step == .front ? "viewfinder" : step.symbol)
                    .phaseAnimator([false, true]) { icon, outward in
                        let shift: CGFloat = outward ? 4 : -1
                        icon.scaleEffect(step == .front && outward ? 1.23 : 1)
                            .offset(
                                x: step == .left ? -shift : (step == .right ? shift : 0),
                                y: step == .up ? -shift : (step == .down ? shift : 0))
                    } animation: { _ in
                        .easeInOut(duration: step == .front ? 0.8 : 0.52)
                    }
            } else {
                Image(systemName: step.symbol)
            }
        }
        .font(.system(size: 16, weight: .medium))
        .foregroundStyle(done || active ? Color.white : Color.primary)
        .frame(width: 39, height: 39)
        .animation(reduceMotion || !done ? nil : .spring(duration: 0.4, bounce: 0.35), value: done)
        .accessibilityLabel(done ? "已完成" : (active ? "当前步骤" : "未完成"))
    }
}

struct EnrollmentView: View {
    @StateObject var ui = Screen()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let blue = Color(nsColor: .systemBlue)
    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 11) {
                Image(systemName: "viewfinder").font(.system(size: 19, weight: .medium))
                    .foregroundStyle(blue).frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(blue.opacity(0.20), lineWidth: 0.8))
                Text("人脸录入").font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("已存 \(ui.total) 个样本").font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8).padding(.vertical, 3).background(
                        Color.primary.opacity(0.07), in: Capsule())
                Button {
                    ui.requestClear()
                } label: {
                    Image(systemName: "trash").font(.system(size: 14)).frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("清空所有人脸样本")
                .help("清空所有人脸样本")
                .disabled(ui.total == 0 || ui.capture != nil || ui.saving || ui.testing)
            }.padding(.bottom, 4)
            VStack(spacing: 10) {
                HStack {
                    Image(systemName: "video.fill").foregroundStyle(blue)
                    Text(ui.testing || ui.passed != nil ? "识别测试" : "实时预览").fontWeight(.semibold)
                    Spacer()
                    Text("\(ui.count) / 5").monospacedDigit().fontWeight(.semibold)
                }.font(.system(size: 13))
                ZStack {
                    Circle().fill(Color.primary.opacity(0.045)).padding(8)
                    if let img = ui.image {
                        let size = CGFloat(264)
                        let factor = size / CGFloat(min(img.width, img.height))
                        let w = factor * CGFloat(img.width)
                        let h = factor * CGFloat(img.height)
                        Image(decorative: img, scale: 1).resizable().scaleEffect(x: -1, y: 1)
                            .frame(width: w, height: h).frame(width: size, height: size).clipShape(Circle())
                    } else if ui.testing {
                        ProgressView().controlSize(.large)
                    } else if ui.passed == false {
                        Image(systemName: "exclamationmark.circle").font(.system(size: 84, weight: .light))
                            .foregroundStyle(.orange)
                    } else if ui.count == 5 || ui.passed == true {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 88)).foregroundStyle(.green)
                            .transition(reduceMotion ? .identity : .scale(scale: 0.55).combined(with: .opacity))
                    } else {
                        Image(systemName: ui.error ? "video.slash" : "person.crop.circle")
                            .font(.system(size: 84, weight: .light)).symbolRenderingMode(.hierarchical)
                            .foregroundStyle(ui.error ? Color.orange : blue)
                    }
                    Ellipse().stroke(.white.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, dash: [5, 6]))
                        .shadow(color: .black.opacity(0.65), radius: 1)
                        .frame(width: 154, height: 205).opacity(ui.image == nil ? 0 : 1)
                    ForEach(0..<5, id: \.self) { i in
                        let start = Double(i) * 0.2 + 0.006
                        let end = Double(i + 1) * 0.2 - 0.006
                        let complete = i < ui.count
                        let line = StrokeStyle(lineWidth: 6, lineCap: .round)
                        ZStack {
                            Circle().trim(from: start, to: end)
                                .stroke(
                                    i == ui.count && ui.capture != nil ? blue : Color.primary.opacity(0.10),
                                    style: line)
                            Circle().trim(from: start, to: complete ? end : start)
                                .stroke(Color.green, style: line)
                                .animation(
                                    reduceMotion || !complete ? nil : .easeOut(duration: 0.32), value: complete)
                        }.rotationEffect(.degrees(-90))
                    }
                }.frame(width: 280, height: 280)
                    .animation(
                        !reduceMotion && ui.count == 5 ? .spring(duration: 0.5, bounce: 0.3) : nil,
                        value: ui.count == 5)
                Text(ui.title)
                    .font(.system(size: 17, weight: .semibold))
                Text(ui.hint).font(.system(size: 12)).foregroundStyle(ui.error ? Color.primary : .secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                if ui.capture != nil {
                    HStack(spacing: 9) {
                        Image(systemName: "sun.min")
                        Slider(value: $ui.bias, in: -1...1, step: 0.05)
                            .accessibilityLabel("亮度补偿")
                        Image(systemName: "sun.max")
                        Button("自动") { ui.bias = 0 }.disabled(abs(ui.bias) < 0.001)
                    }.foregroundStyle(.secondary).controlSize(.small)
                }
            }.padding(14).panel()
            HStack(spacing: 0) {
                ForEach(Step.allCases, id: \.rawValue) { step in
                    VStack(spacing: 6) {
                        StepIcon(step: step, count: ui.count, guiding: ui.capture != nil && !ui.saving)
                        Text(["正面", "左转", "右转", "抬头", "低头"][step.rawValue])
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity)
                }
            }.padding(.vertical, 13).padding(.horizontal, 6).panel()
            HStack {
                if ui.denied {
                    Button("打开设置") {
                        NSWorkspace.shared.open(
                            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
                    }
                }
                if ui.capture != nil {
                    Button(ui.saving ? "正在保存…" : "取消录入") { ui.cancel() }
                        .disabled(ui.saving).keyboardShortcut(.cancelAction)
                } else {
                    if ui.total > 0 {
                        Button {
                            ui.testRecognition()
                        } label: {
                            Label(
                                ui.testing ? "识别中…" : (ui.passed == nil ? "测试识别" : "再次测试"),
                                systemImage: "person.crop.circle.badge.checkmark"
                            )
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity, minHeight: 32)
                            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(ui.testing)
                    }
                    Button {
                        if ui.count == 5 { NSApp.terminate(nil) } else { ui.start() }
                    } label: {
                        Label(
                            ui.count == 5 ? "完成" : (ui.error ? "重试" : "开始录入"),
                            systemImage: ui.count == 5
                                ? "checkmark" : (ui.error ? "arrow.clockwise" : "camera.viewfinder")
                        )
                        .font(.system(size: 13, weight: .semibold)).frame(maxWidth: .infinity, minHeight: 32)
                        .foregroundStyle(.white).background(blue, in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).keyboardShortcut(.defaultAction).disabled(ui.testing)
                }
            }.padding(11).panel()
        }
        .padding(14).frame(width: 386)
        .background(Color(nsColor: .windowBackgroundColor).overlay(Color.primary.opacity(0.055)))
        .alert(item: $ui.pendingClear) { request in
            Alert(
                title: Text("清空全部 \(request.count) 个人脸样本？"),
                message: Text("此操作无法撤销。重新录入前，锁屏、sudo 和系统授权都需要使用密码。"),
                primaryButton: .destructive(Text("清空所有样本")) { ui.clear(request) },
                secondaryButton: .cancel(Text("取消")))
        }
        .alert(
            "清空失败",
            isPresented: Binding(
                get: { ui.clearError != nil },
                set: { if !$0 { ui.clearError = nil } })
        ) {
            Button("好", role: .cancel) {}
        } message: {
            Text(ui.clearError ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            ui.total = Paths().loadStore().templates.count
        }
        .onDisappear { ui.cancel() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            ui.cancel()
        }
        .onReceive(
            DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))
        ) { _ in ui.cancel() }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
            let icon = NSImage(contentsOf: url)
        {
            NSApp.applicationIconImage = icon
            NSApp.dockTile.display()
        }
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main struct EnrollmentApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    var body: some Scene {
        Window("人脸录入", id: "enroll") { EnrollmentView() }
            .windowResizability(.contentSize)
            .windowStyle(.hiddenTitleBar)
    }
}
