import AVFoundation
import AppKit
import SwiftUI

private let mint = Color(red: 0.37, green: 0.92, blue: 0.79)
private let ink = Color(red: 0.052, green: 0.077, blue: 0.099)
private let muted = Color.white.opacity(0.67)
struct EnrollmentButton: View {
    let name: String, icon: String
    var main = false
    var active = true
    let tap: () -> Void
    var body: some View {
        Button(action: tap) {
            Label(name, systemImage: icon).font(.system(size: 16, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 50)
                .foregroundStyle(main ? ink : .white)
                .background(main ? mint : Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!active).opacity(active ? 1 : 0.45)
    }
}
struct EnrollmentFrame: View {
    let shot: EnrollmentShot
    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let h = g.size.height
            Image(decorative: shot.image, scale: 1).resizable().scaleEffect(x: -1, y: 1)
                .frame(width: w, height: h)
            if let box = shot.reading.box {
                RoundedRectangle(cornerRadius: 22).stroke(
                    shot.reading.vector != nil ? mint : Color.orange, lineWidth: 2
                )
                .frame(width: max(1, w * box.width), height: max(1, h * box.height)).position(
                    x: w * (1 - box.midX), y: h * box.midY)
            }
        }.aspectRatio(CGFloat(shot.image.width) / CGFloat(shot.image.height), contentMode: .fit)
    }
}
struct GaugeRow: View {
    let icon: String, label: String, limit: Double, value: Double?
    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Label(label, systemImage: icon).font(.system(size: 14, weight: .medium))
                Spacer()
                Text(value.map { String(format: "%.0f%%", $0 * 100) } ?? "—").monospacedDigit().font(
                    .system(size: 16, weight: .semibold))
            }
            GeometryReader { g in
                let w = g.size.width
                Capsule().fill(Color.white.opacity(0.13))
                Capsule().fill((value ?? 0) >= limit ? mint : .orange).frame(width: w * min(1, max(0, value ?? 0)))
                Capsule().fill(.white).frame(width: 2, height: 11).offset(x: w * limit, y: -2.5)
            }.frame(height: 6)
            Text("最低 \(Int((limit*100).rounded()))%").font(.caption).foregroundStyle(muted).frame(
                maxWidth: .infinity, alignment: .leading)
        }
    }
}
struct EnrollmentView: View {
    @ObservedObject var state: EnrollmentSession
    var r: EnrollmentReading? { state.shot?.reading }
    var title: String {
        switch state.phase {
        case .idle: return "准备拍照"
        case .live: return r?.vector == nil ? "调整位置或光线" : "可以拍照"
        case .review: return "确认这张照片"
        case .saved: return "已添加 1 个样本"
        case .starting: return "正在开启前摄"
        case .denied: return "需要相机权限"
        case .failed: return "预览已停止"
        }
    }
    var hint: String {
        if !state.detail.isEmpty { return state.detail }
        switch state.phase {
        case .review: return "看清脸部细节后再保存。不满意可以重拍。"
        case .saved: return "已保存人脸特征，照片已丢弃。可以关闭窗口或换个角度再拍。"
        case .live: return r?.hint == "可以拍照" ? "请确认框内只有你本人，然后点击拍照。" : (r?.hint ?? "请正对前摄")
        case .starting: return "请允许摄像头权限，等画面出现后再拍。"
        default: return "面对光源，确保镜头前只有你本人。点击按钮开始预览。"
        }
    }
    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "faceid").font(.system(size: 24, weight: .medium)).foregroundStyle(mint)
                Text("人脸录入").font(.system(size: 21, weight: .semibold))
                Spacer()
                Text("已存 \(state.total) 个样本").font(.system(size: 14)).foregroundStyle(muted)
            }.padding(.top, 4)
            HStack(spacing: 22) {
                ZStack {
                    Color.black.opacity(0.58)
                    if let shot = state.shot {
                        EnrollmentFrame(shot: shot)
                    } else if state.phase == .starting {
                        ProgressView().controlSize(.large)
                    } else {
                        VStack(spacing: 18) {
                            Image(
                                systemName: state.phase == .saved
                                    ? "checkmark.circle.fill" : "person.crop.rectangle.dashed"
                            ).font(.system(size: 72, weight: .light)).foregroundStyle(mint)
                            Text(state.phase == .saved ? "保存成功" : "前置摄像头已关闭").font(
                                .system(size: 16, weight: .medium)
                            ).foregroundStyle(muted)
                        }
                    }
                }.overlay(alignment: .topLeading) {
                    if state.shot != nil {
                        Label(
                            state.phase == .review ? "回看 · 尚未保存" : "实时预览",
                            systemImage: state.phase == .review ? "photo" : "video.fill"
                        ).font(.system(size: 13, weight: .medium)).padding(.horizontal, 12).padding(.vertical, 8)
                            .background(.black.opacity(0.62), in: Capsule()).padding(14)
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 20))
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(title).font(.system(size: 21, weight: .semibold))
                        Text(hint).font(.system(size: 14)).lineSpacing(4).foregroundStyle(
                            state.detail.isEmpty ? muted : .orange
                        ).fixedSize(horizontal: false, vertical: true)
                    }
                    GaugeRow(
                        icon: "sun.max", label: "脸部亮度", limit: state.cfg.minMeanBrightness, value: r?.brightness)
                    GaugeRow(
                        icon: "viewfinder", label: "脸宽占画面", limit: state.cfg.minFaceWidthRatio, value: r?.width)
                    Spacer(minLength: 0)
                    controls
                }.frame(width: 238).padding(.vertical, 6)
            }
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                Text("仅在本机处理 · 保存时追加人脸特征，不保存照片")
                Spacer()
                if state.phase == .live {
                    Button("关闭相机") { state.stop() }.buttonStyle(.plain).foregroundStyle(mint).padding(
                        .horizontal, 8)
                }
            }.font(.system(size: 13)).foregroundStyle(muted).frame(height: 24)
        }.padding(22).foregroundStyle(.white).background(ink).padding(state.fill ? 26 : 0).background(
            state.fill ? Color.white : ink
        ).preferredColorScheme(.dark)
    }
    @ViewBuilder var controls: some View {
        VStack(spacing: 12) {
            switch state.phase {
            case .live:
                EnrollmentButton(
                    name: state.fill ? "关闭屏幕补光" : "屏幕补光", icon: state.fill ? "sun.max.fill" : "sun.max"
                ) { state.fill.toggle() }
                EnrollmentButton(name: "拍照", icon: "camera.fill", main: true, active: r?.vector != nil) {
                    state.snap()
                }
            case .review:
                EnrollmentButton(name: "重拍", icon: "arrow.counterclockwise") { state.start() }
                EnrollmentButton(name: "保存这张", icon: "checkmark", main: true) { state.save() }
            case .denied:
                EnrollmentButton(name: "摄像头设置", icon: "gearshape") {
                    NSWorkspace.shared.open(
                        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
                }
                EnrollmentButton(name: "重试", icon: "arrow.clockwise", main: true) { state.start() }
            case .starting: EnrollmentButton(name: "取消", icon: "xmark") { state.stop() }
            case .saved:
                EnrollmentButton(name: "再拍一张", icon: "camera") { state.start() }
                EnrollmentButton(name: "完成", icon: "checkmark", main: true) { NSApp.terminate(nil) }
            default: EnrollmentButton(name: "开启相机", icon: "video.fill", main: true) { state.start() }
            }
        }
    }
}
final class EnrollmentWindow: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let session: EnrollmentSession
    init(paths: Paths, label: String) { session = EnrollmentSession(paths: paths, label: label) }
    var window: NSWindow!
    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let item = NSMenuItem()
        let sub = NSMenu()
        sub.addItem(withTitle: "退出人脸录入", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = sub
        menu.addItem(item)
        NSApp.mainMenu = menu
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 606),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Erhai Face"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        let host = NSHostingView(rootView: EnrollmentView(state: session))
        host.sizingOptions = []
        window.contentView = host
        window.contentMinSize = NSSize(width: 760, height: 576)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let ws = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ] {
            ws.addObserver(self, selector: #selector(pause(_:)), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(pause(_:)), name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
    }
    @objc func pause(_ note: Notification) { session.stop() }
    func windowDidMiniaturize(_ notification: Notification) { session.stop() }
    func applicationDidHide(_ notification: Notification) { session.stop() }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        session.stop()
        // Return to the CLI so it can distinguish a cancelled enrollment from a saved sample.
        NSApp.stop(nil)
        return .terminateCancel
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
extension EnrollmentWindow {
    static func run(paths: Paths, label: String) -> Int32 {
        let app = NSApplication.shared
        let delegate = EnrollmentWindow(paths: paths, label: label)
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
        return delegate.session.didSave ? 0 : 1
    }
}
