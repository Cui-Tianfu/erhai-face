import CoreGraphics
import CoreVideo
import Foundation

@main
struct EnrollmentPreviewTests {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paths = Paths(configDirOverride: root.path)
        try paths.ensureConfigDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let cfg = AppConfig()
        precondition(FaceEngine.prepareOnnx(threads: cfg.onnxThreads), "Run make download-models first")
        let meter = EnrollmentMeter(cfg: cfg)
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, 640, 480, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixelBuffer)
        precondition(status == kCVReturnSuccess)
        let buffer = pixelBuffer!
        for luma in [16, 145] {
            CVPixelBufferLockBaseAddress(buffer, [])
            for i in 0...1 {
                let size = CVPixelBufferGetHeightOfPlane(buffer, i) * CVPixelBufferGetBytesPerRowOfPlane(buffer, i)
                memset(CVPixelBufferGetBaseAddressOfPlane(buffer, i), i == 0 ? Int32(luma) : 128, size)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let result = meter.read(buffer)
            precondition(result.vector == nil && result.hint.contains(luma == 16 ? "暗" : "未检测"))
        }

        let session = EnrollmentSession(paths: paths, label: "test")
        let context = CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = context.makeImage()!
        var vector = [Float](repeating: 0, count: 512)
        vector[0] = 1
        let reading = EnrollmentReading(hint: "", brightness: 0.4, width: 0.3, vector: vector)
        session.phase = .live
        session.shot = EnrollmentShot(
            image: image, reading: reading, time: ProcessInfo.processInfo.systemUptime - 5)
        session.snap()
        precondition(session.phase == .live, "Stale frames must not freeze")
        session.shot = EnrollmentShot(image: image, reading: reading)
        session.snap()
        precondition(session.phase == .review)
        session.stop()
        session.save()
        precondition(session.shot == nil && !FileManager.default.fileExists(atPath: paths.templatesFile.path))
        for _ in 0..<2 {
            session.phase = .live
            session.shot = EnrollmentShot(image: image, reading: reading)
            session.snap()
            session.save()
            session.save()
            precondition(session.phase == .saved)
        }
        let original = try Data(contentsOf: paths.templatesFile)
        precondition(paths.loadStore().templates.map(\.label) == ["test-1", "test-2"])
        for invalid in [
            EnrollmentReading(hint: "", brightness: 0.01, width: 0.4, vector: vector),
            EnrollmentReading(hint: "", brightness: 0.4, width: 0.4, vector: Array(vector.reversed())),
        ] {
            do {
                _ = try session.library.append(invalid)
                fatalError("Should reject dark or mismatched samples")
            } catch is EnrollmentError {}
        }
        let unchanged = try Data(contentsOf: paths.templatesFile)
        precondition(unchanged == original)
        let corrupt = Data("not json".utf8)
        try corrupt.write(to: paths.templatesFile)
        do {
            _ = try session.library.append(reading)
            fatalError("A malformed store must not be overwritten")
        } catch is DecodingError {}
        let after = try Data(contentsOf: paths.templatesFile)
        precondition(after == corrupt)
        print("Enrollment preview tests passed")
    }
}
