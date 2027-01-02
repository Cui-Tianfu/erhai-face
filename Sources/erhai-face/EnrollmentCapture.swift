import AVFoundation
import AppKit
import CoreImage
import SwiftUI

struct EnrollmentError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
struct EnrollmentReading {
    var hint: String
    var brightness: Double? = nil
    var width: Double? = nil
    var box: CGRect? = nil
    var vector: [Float]? = nil
}
struct EnrollmentShot {
    let image: CGImage
    let reading: EnrollmentReading
    var time = ProcessInfo.processInfo.systemUptime
}

// Restricted to NV12 so the preview and the saved vector describe the very same frame.
struct EnrollmentMeter {
    let cfg: AppConfig

    func read(_ frame: CVPixelBuffer) -> EnrollmentReading {
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else {
            return EnrollmentReading(hint: "摄像头格式不兼容")
        }
        var r = EnrollmentReading(hint: "可以拍照")
        let result = FaceEngine.extract(from: frame, config: cfg) { box, light in
            r.box = box
            r.width = Double(box.width)
            r.brightness = light
        }
        switch result {
        case .noFace:
            r.hint = isDark(frame) ? "画面太暗，试试屏幕补光或面向灯光" : "未检测到人脸，请正对前置镜头"
        case .tooDark: r.hint = "脸部太暗，请面向光源或打开补光"
        case .tooSmall: r.hint = "距离太远，请靠近镜头"
        case .eyesMissing: r.hint = "未识别到双眼，请正对镜头"
        case .failed(let error): r.hint = error
        case .success(let face):
            guard let box = r.box, face.model == FaceEngine.onnxModelName else {
                return EnrollmentReading(hint: "请检查 ONNX 模型")
            }
            guard CGRect(x: 0, y: 0, width: 1, height: 1).contains(box) else {
                r.hint = "脸部超出画面，请后退或移到中央"
                return r
            }
            r.vector = face.embedding
            if face.meanBrightness < 0.20 { r.hint = "光线偏暗，可打开补光再拍" }
        }
        return r
    }

    // No face was found: sample central luma for advice only, never as a face score.
    private func isDark(_ frame: CVPixelBuffer) -> Bool {
        guard CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(frame, 0)?.assumingMemoryBound(to: UInt8.self) else {
            return false
        }
        let w = CVPixelBufferGetWidth(frame)
        let h = CVPixelBufferGetHeight(frame)
        let strideY = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        var total = 0
        var count = 0
        for row in stride(from: h / 4, to: 3 * h / 4, by: 16) {
            for x in stride(from: w / 4, to: 3 * w / 4, by: 16) {
                total += Int(y[row * strideY + x])
                count += 1
            }
        }
        return total < 46 * count
    }
}

struct EnrollmentLibrary {
    let paths: Paths
    let label: String
    func current() throws -> TemplateStore {
        if !FileManager.default.fileExists(atPath: paths.templatesFile.path) { return TemplateStore() }
        let store = try JSONDecoder().decode(TemplateStore.self, from: Data(contentsOf: paths.templatesFile))
        guard store.version == 1 else { throw EnrollmentError("样本库版本不兼容，未写入。") }
        return store
    }
    func append(_ reading: EnrollmentReading) throws -> Int {
        let config = paths.loadConfig()
        guard config.engine == "onnx", let vector = reading.vector, vector.count == 512,
            vector.allSatisfy({ $0.isFinite }), vector.reduce(0, { $0 + $1 * $1 }) > 0.9,
            (reading.brightness ?? 0) >= config.minMeanBrightness, (reading.width ?? 0) >= config.minFaceWidthRatio
        else { throw EnrollmentError("样本未达到当前录入标准，请重拍。") }
        var store = try current()
        if !store.templates.isEmpty {
            let match = FaceEngine.match(
                embedding: vector, revision: FaceEngine.onnxRevision, model: FaceEngine.onnxModelName,
                against: store.templates, config: config)
            guard match.matched else { throw EnrollmentError("与已有样本不匹配，未保存。请正对镜头，在光线均匀处重拍。") }
        }
        store.templates.append(
            FaceTemplate(
                id: String(UUID().uuidString.prefix(8)).lowercased(), label: "\(label)-\(store.templates.count+1)",
                createdAt: ISO8601DateFormatter().string(from: Date()), embeddingDim: vector.count,
                embeddingBase64: FaceTemplate.encodeVector(vector), revision: FaceEngine.onnxRevision,
                model: FaceEngine.onnxModelName))
        try paths.saveStore(store)
        return store.templates.count
    }
}

final class EnrollmentStream: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let queue = DispatchQueue(label: "local.erhai.preview.video", qos: .userInitiated)
    private lazy var ci = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
    private var session: AVCaptureSession?
    private var meter: EnrollmentMeter?
    private var last: TimeInterval = 0
    private var deliver: ((Result<EnrollmentShot, Error>) -> Void)?
    private func prepare(_ cfg: AppConfig) throws {
        let cameras = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified
        ).devices
        guard
            let front = cameras.first(where: { $0.localizedName == "Front Camera" })
                ?? cameras.first(where: {
                    $0.position == .front || $0.localizedName.localizedCaseInsensitiveContains("front")
                })
        else { throw EnrollmentError("未找到前置摄像头，请确认 ErhaiCamera 可用。") }
        let s = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: front)
        guard s.canAddInput(input) else { throw EnrollmentError("前摄不可用，请先退出其他相机应用。") }
        s.addInput(input)
        let out = AVCaptureVideoDataOutput()
        out.alwaysDiscardsLateVideoFrames = true
        out.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        guard s.canAddOutput(out) else { throw EnrollmentError("无法建立相机预览。") }
        s.addOutput(out)
        if let c = out.connection(with: .video), c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = false
        }
        out.setSampleBufferDelegate(self, queue: queue)
        guard FaceEngine.prepareOnnx(threads: cfg.onnxThreads) else { throw EnrollmentError("无法载入 ONNX 模型。") }
        meter = EnrollmentMeter(cfg: cfg)
        session = s
    }
    func start(_ cfg: AppConfig, callback: @escaping (Result<EnrollmentShot, Error>) -> Void) {
        queue.async {
            do {
                try self.prepare(cfg)
                self.deliver = callback
                self.last = 0
                self.session?.startRunning()
                if self.session?.isRunning != true { throw EnrollmentError("前摄忙，请退出其他相机应用后再试。") }
            } catch { callback(.failure(error)) }
        }
    }
    func stop() {
        queue.async {
            self.deliver = nil
            if self.session?.isRunning == true { self.session?.stopRunning() }
            self.session = nil
        }
    }
    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let deliver, let meter, now - last >= 0.075, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }
        last = now
        autoreleasepool {
            let img = CIImage(cvPixelBuffer: buffer)
            let scale = min(1, 960 / img.extent.width)
            let small = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard
                let cg = ci.createCGImage(
                    small, from: small.extent, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            else { return }
            let reading = meter.read(buffer)
            deliver(.success(EnrollmentShot(image: cg, reading: reading, time: now)))
        }
    }
}

final class EnrollmentSession: ObservableObject {
    enum Phase { case idle, starting, live, review, saved, failed, denied }
    @Published var phase = Phase.idle
    @Published var shot: EnrollmentShot?
    @Published var detail = ""
    @Published var fill = false
    @Published var total = 0
    private(set) var didSave = false
    let library: EnrollmentLibrary
    let cfg: AppConfig
    private let stream = EnrollmentStream()
    // Discard callbacks already queued when the user froze a frame, retook it or closed the camera.
    private var generation = 0
    private var watch: Timer?
    init(paths: Paths, label: String) {
        library = EnrollmentLibrary(paths: paths, label: label)
        cfg = paths.loadConfig()
        do { total = try library.current().templates.count } catch {
            phase = .failed
            detail = "无法读取已有样本，请检查配置。"
        }
    }
    func start() {
        guard phase != .starting && phase != .live else { return }
        generation += 1
        let token = generation
        phase = .starting
        detail = ""
        shot = nil
        AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                guard allowed else {
                    self.phase = .denied
                    self.detail = "请在「隐私与安全性 → 摄像头」中允许当前终端或 erhai-face。"
                    return
                }
                self.stream.start(self.cfg) { [weak self] result in
                    DispatchQueue.main.async {
                        guard let self, self.generation == token else { return }
                        switch result {
                        case .success(let shot):
                            guard ProcessInfo.processInfo.systemUptime - shot.time < 0.5 else { return }
                            self.shot = shot
                            if self.phase != .live { self.phase = .live }
                        case .failure(let error): self.fail(error.localizedDescription)
                        }
                    }
                }
                let start = ProcessInfo.processInfo.systemUptime
                self.watch = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    guard let self else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - start > 180 {
                        self.stop()
                        self.detail = "预览已暂停，点击下方按钮重新开启。"
                    } else if now - (self.shot?.time ?? start) > (self.shot == nil ? 7.0 : 2.5) {
                        self.fail("前摄没有返回画面。请关掉其他相机应用后重试。")
                    }
                }
            }
        }
    }
    func stop(_ next: Phase = .idle) {
        generation += 1
        watch?.invalidate()
        watch = nil
        stream.stop()
        phase = next
        detail = ""
        if next != .review {
            shot = nil
            fill = false
        }
    }
    func fail(_ error: String) {
        stop(.failed)
        detail = error
    }
    func snap() {
        guard phase == .live, let shot, shot.reading.vector != nil,
            ProcessInfo.processInfo.systemUptime - shot.time < 0.5
        else { return }
        stop(.review)
        fill = false
    }
    func save() {
        guard phase == .review, let shot else { return }
        do {
            total = try library.append(shot.reading)
            didSave = true
            stop(.saved)
        } catch { detail = error.localizedDescription }
    }
}
