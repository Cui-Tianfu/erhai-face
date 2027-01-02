import CoreGraphics
import CoreImage
import Darwin
import Foundation
import Vision

struct RecognitionTest: Decodable {
    let matched: Bool
    let reason: String
    let elapsedMs: Int

    var detail: String {
        let text: String
        switch reason {
        case "matched" where matched: text = "已匹配本机人脸样本"
        case "no_face": text = "未检测到人脸，请正对镜头"
        case "mismatch": text = "未匹配已有样本，请调整角度"
        case "too_dark": text = "光线太暗，请补光"
        case "face_too_small": text = "请靠近镜头"
        case "eyes_missing": text = "请露出双眼"
        case "camera_busy": text = "摄像头正忙，请稍后重试"
        case "camera_unavailable": text = "摄像头不可用，请检查前摄"
        case "paused": text = "人脸识别已暂停"
        case "no_templates": text = "没有可用样本，请先录入"
        default: text = "无法完成识别，请重试"
        }
        return elapsedMs > 0 ? "\(text) · \(elapsedMs) 毫秒" : text
    }

    // The daemon's verification-only endpoint never types a password.
    static func run(socketPath: String) throws -> Self {
        let unavailable = GuideError("无法连接人脸识别服务，请检查后台服务")
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw unavailable }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = socketPath.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw unavailable }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 8, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0,
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
        else { throw unavailable }
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let command = Data("VERIFY_JSON\n".utf8)
        guard result == 0, command.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == command.count
        else {
            throw unavailable
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while data.count < 8192 {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n < 0 && errno == EINTR { continue }
            if n < 0 { throw GuideError("识别超时，请稍后重试") }
            if n == 0 { break }
            data.append(contentsOf: buffer.prefix(n))
            if data.last == 10 { break }
        }
        guard let report = try? JSONDecoder().decode(Self.self, from: data) else {
            throw GuideError("识别服务返回异常，请重试")
        }
        return report
    }
}

// Meter the original NV12 pixels, never the previously corrected preview.
struct FaceExposure {
    var bias = 0.0
    var gamma: Double?
    var clipping: String?
    mutating func correct(_ pb: CVPixelBuffer, box: CGRect?) -> CIImage {
        let image = CIImage(cvPixelBuffer: pb)
        guard CVPixelBufferGetPlaneCount(pb) == 2,
            CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess
        else { return image }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let data = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) else {
            return image
        }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let face = box ?? CGRect(x: 0.34, y: 0.32, width: 0.32, height: 0.36)
        let roi = face.insetBy(dx: face.width * 0.22, dy: face.height * 0.18)
        var histogram = [Int](repeating: 0, count: 256)
        for j in 0..<32 {
            let y = min(h - 1, max(0, Int((1 - roi.maxY + roi.height * (CGFloat(j) + 0.5) / 32) * CGFloat(h))))
            for i in 0..<32 {
                let x = min(w - 1, max(0, Int((roi.minX + roi.width * (CGFloat(i) + 0.5) / 32) * CGFloat(w))))
                histogram[Int(data[y * stride + x])] += 1
            }
        }
        var sum = 0
        let median =
            histogram.firstIndex {
                sum += $0
                return sum >= 512
            } ?? 126
        let full = CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let level = (Double(median) - (full ? 0 : 16)) / (full ? 255 : 219)
        clipping = level < 0.035 ? "画面过暗，请补光" : (level > 0.965 ? "高光已丢失，请避开强光" : nil)
        let target = min(2.1, max(0.45, log(0.52) / log(min(0.96, max(0.04, level)))))
        let filtered = gamma.map { $0 * 0.72 + target * 0.28 } ?? target
        gamma = filtered
        let power = max(0.32, min(2.8, filtered * pow(2.0, -bias)))
        return image.applyingFilter("CIGammaAdjust", parameters: ["inputPower": power])
    }
}

struct Pose {
    let x, y: CGFloat
    var pitch: Double?
    init(_ x: CGFloat, _ y: CGFloat, pitch: Double? = nil) {
        self.x = x
        self.y = y
        self.pitch = pitch
    }

    // Coordinates in the unmirrored sensor image. Project onto the eye axis
    // and the eye-to-mouth axis to suppress translation, scale and roll.
    init?(_ points: [CGPoint]) {
        guard points.count == 5 else { return nil }
        let a = points[0]
        let b = points[1]
        let n = points[2]
        let dx = b.x - a.x
        let dy = b.y - a.y
        let d = hypot(dx, dy)
        guard d >= 25, dx > 0, abs(dy) / d < 0.23 else { return nil }
        let ex = (a.x + b.x) / 2
        let ey = (a.y + b.y) / 2
        let mx = (points[3].x + points[4].x) / 2
        let my = (points[3].y + points[4].y) / 2
        let length = (my - ey) * dx - (mx - ex) * dy
        guard length > d * d * 0.4 else { return nil }
        x = ((n.x - ex) * dx + (n.y - ey) * dy) / (d * d)
        y = ((n.y - ey) * dx - (n.x - ex) * dy) / length
    }
}

enum Step: Int, CaseIterable {
    case front, left, right, up, down
    var title: String { ["正对镜头", "慢慢向左转头", "慢慢向右转头", "轻轻抬头", "轻轻低头"][rawValue] }
    var symbol: String { ["scope", "arrow.left", "arrow.right", "arrow.up", "arrow.down"][rawValue] }
    func guidance(_ pose: Pose, origin: Pose) -> String? {
        let dx = pose.x - origin.x
        let dy = pose.y - origin.y
        switch self {
        case .front: return abs(pose.x) < 0.10 && (0.38...0.76).contains(pose.y) ? nil : title
        case .left: return (0.13...0.42).contains(dx) && abs(dy) < 0.12 ? nil : title
        case .right: return (0.13...0.42).contains(-dx) && abs(dy) < 0.12 ? nil : title
        case .up, .down:
            guard abs(dx) < 0.16 else { return "先把脸转回正中" }
            // Vision reports positive radians for a downward nod. Calibrate to
            // the front sample so the tablet's viewing angle cancels out.
            let sign = self == .up ? -1.0 : 1.0
            if let angle = pose.pitch, let base = origin.pitch {
                let degrees = sign * (angle - base) * 180 / Double.pi
                if degrees > 25 { return "幅度过大，请稍微回正" }
                if degrees >= 7 { return nil }
                if degrees < -4 { return self == .up ? "方向相反，请抬起下巴" : "方向相反，请收回下巴" }
                return "\(self == .up ? "抬头" : "低头") \(max(0,Int(degrees)))° / 7°"
            }
            return (0.045...0.30).contains(sign * dy) ? nil : title
        }
    }
}

struct GuideError: LocalizedError {
    let message: String
    init(_ s: String) { message = s }
    var errorDescription: String? { message }
}

struct ClearSamples: Identifiable {
    let id = UUID()
    private let snapshot: Data
    let count: Int
    private let paths: Paths

    init(paths: Paths) throws {
        self.paths = paths
        snapshot = try Data(contentsOf: paths.templatesFile)
        count = try JSONDecoder().decode(TemplateStore.self, from: snapshot).templates.count
    }

    func confirm() throws {
        guard try Data(contentsOf: paths.templatesFile) == snapshot else {
            throw GuideError("样本已变动，请核对数量后重新操作。")
        }
        var store = try JSONDecoder().decode(TemplateStore.self, from: snapshot)
        store.templates.removeAll()
        try paths.saveStore(store)
    }
}

struct Guide {
    var paths: Paths
    let config: AppConfig
    let baseline: Data?
    var store: TemplateStore
    var samples: [FaceTemplate] = []
    var origin: Pose?
    var meteringBox: CGRect?
    var step: Step? { Step(rawValue: samples.count) }
    var candidates: [(Float, Pose, FaceTemplate)] = []
    var lastFrame = Date.distantPast

    init(paths: Paths) throws {
        self.paths = paths
        config = paths.loadConfig()
        guard config.engine == "onnx", FaceEngine.isOnnxAvailable else {
            throw GuideError("需要 ONNX 引擎和已安装的人脸模型。")
        }
        if FileManager.default.fileExists(atPath: paths.templatesFile.path) {
            let bytes = try Data(contentsOf: paths.templatesFile)
            baseline = bytes
            store = try JSONDecoder().decode(TemplateStore.self, from: bytes)
        } else {
            baseline = nil
            store = TemplateStore()
        }
    }

    mutating func save() throws {
        guard samples.count == Step.allCases.count else { throw GuideError("录入尚未完成") }
        let current =
            FileManager.default.fileExists(atPath: paths.templatesFile.path)
            ? try Data(contentsOf: paths.templatesFile) : nil
        guard current == baseline else { throw GuideError("录入期间模板库已变更，请重新开始。") }
        store.templates += samples
        try paths.saveStore(store)
    }

    mutating func reject(_ message: String) -> String {
        candidates.removeAll()
        return message
    }

    mutating func accept(_ face: ExtractedFace, pose: Pose, sharpness: Float) -> String {
        guard let step else { return "采集完成" }
        guard face.model == FaceEngine.onnxModelName, face.embedding.count == 512,
            face.embedding.allSatisfy(\.isFinite), (face.captureQuality ?? 0) >= 0.82,
            sharpness >= 45
        else { return reject("画面模糊，请保持稳定") }
        if let hint = step.guidance(pose, origin: origin ?? pose) { return reject(hint) }
        func matches(_ templates: [FaceTemplate]) -> Bool {
            FaceEngine.match(
                embedding: face.embedding, revision: face.revision, model: face.model,
                against: templates, config: config
            ).matched
        }
        if step == .front && !store.templates.isEmpty && !matches(store.templates) {
            return reject("与已有模板不匹配，请由原用户正对镜头")
        }
        if let front = samples.first, !matches([front]) { return reject("与正面样本不一致，请稍微转回") }
        let now = Date()
        if now.timeIntervalSince(lastFrame) > 0.6 { candidates.removeAll() }
        lastFrame = now
        let template = FaceTemplate(
            id: String(UUID().uuidString.prefix(8)).lowercased(),
            label: "引导录入-\(step.title)", createdAt: ISO8601DateFormatter().string(from: now),
            embeddingDim: 512, embeddingBase64: FaceTemplate.encodeVector(face.embedding),
            revision: face.revision, model: face.model)
        if let first = candidates.first, !matches([first.2]) { candidates.removeAll() }
        candidates.append((sharpness, pose, template))
        guard candidates.count >= 3, let best = candidates.max(by: { $0.0 < $1.0 }) else {
            return "保持不动 · \(candidates.count)/3"
        }
        if step == .front {
            origin = best.1
            let angles = candidates.compactMap { $0.1.pitch }.sorted()
            if !angles.isEmpty { origin?.pitch = angles[angles.count / 2] }
        }
        samples.append(best.2)
        candidates.removeAll()
        return self.step?.title ?? "正在保存"
    }

    static func sharpness(_ image: CGImage, box: CGRect) -> Float {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let rect = CGRect(x: box.minX * w, y: box.minY * h, width: box.width * w, height: box.height * h)
        guard let crop = image.cropping(to: rect.insetBy(dx: rect.width * 0.15, dy: rect.height * 0.18)) else {
            return 0
        }
        let n = 112
        var gray = [UInt8](repeating: 0, count: n * n)
        gray.withUnsafeMutableBytes { bytes in
            let ctx = CGContext(
                data: bytes.baseAddress, width: n, height: n, bitsPerComponent: 8,
                bytesPerRow: n, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            ctx?.draw(crop, in: CGRect(x: 0, y: 0, width: n, height: n))
        }
        var energy = 0
        for y in 1..<(n - 1) {
            for x in 1..<(n - 1) {
                let i = y * n + x
                let v =
                    4 * Int(gray[i]) - Int(gray[i - 1]) - Int(gray[i + 1]) - Int(gray[i - n]) - Int(gray[i + n])
                energy += v * v
            }
        }
        return Float(energy) / Float((n - 2) * (n - 2))
    }

    mutating func process(_ image: CGImage) -> String {
        meteringBox = nil
        let request = VNDetectFaceRectanglesRequest()
        request.revision = VNDetectFaceRectanglesRequestRevision3
        if let devices = try? request.supportedComputeStageDevices[.main],
            let cpu = devices.first(where: {
                if case .cpu = $0 { return true }
                return false
            })
        {
            request.setComputeDevice(cpu, for: .main)
        }
        do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return reject("人脸检测失败，请重试") }
        guard let faces = request.results, let f = faces.first else { return reject("请将脸移入取景框") }
        guard faces.count == 1 else { return reject("请确保画面中只有一个人") }
        let box = f.boundingBox
        meteringBox = box
        guard abs(box.midX - 0.5) < 0.18, abs(box.midY - 0.5) < 0.22 else {
            return reject("请将脸移到画面中央")
        }
        guard box.height >= 0.22 else { return reject("请靠近一些") }
        guard box.height <= 0.77 else { return reject("请稍微后退") }
        let result = FaceEngine.extract(from: image, config: config)
        if case .tooDark = result { return reject("光线太暗，请补充正面照明") }
        guard case .success(let face) = result, let detected = face.detectorBox,
            box.contains(CGPoint(x: detected.midX, y: 1 - detected.midY)),
            var pose = Pose(face.keypoints)
        else { return reject("请保持头部端正，露出五官") }
        pose.pitch = f.pitch?.doubleValue
        guard (0.15...0.92).contains(face.meanBrightness) else { return reject("请调整光线，避免逆光") }
        return accept(face, pose: pose, sharpness: Self.sharpness(image, box: detected))
    }
}
