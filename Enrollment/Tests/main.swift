import CoreImage
import Foundation
import Vision

let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: dir) }
let paths = Paths(configDirOverride: dir.path)
for (matched, reason, expected) in [
    (true, "matched", "已匹配"), (false, "no_face", "未检测到"), (false, "camera_busy", "正忙"),
] {
    let json = Data("{\"matched\":\(matched),\"reason\":\"\(reason)\",\"elapsedMs\":360}".utf8)
    let result = try JSONDecoder().decode(RecognitionTest.self, from: json)
    precondition(result.matched == matched && result.detail.contains(expected) && result.detail.contains("360"))
}
precondition((try? RecognitionTest.run(socketPath: dir.appendingPathComponent("missing.sock").path)) == nil)
print("Passed: recognition test results, timing, offline service")
var guide = try Guide(paths: paths)
func face(_ index: Int) -> ExtractedFace {
    var v = [Float](repeating: 0, count: 512)
    v[index] = 1
    return ExtractedFace(
        embedding: v, revision: 100, model: FaceEngine.onnxModelName, faceWidthRatio: 0.35,
        meanBrightness: 0.6, hasEyes: true, captureQuality: 0.97, yawDegrees: nil, rollDegrees: nil)
}
func feed(_ pose: Pose, index: Int = 0, sharpness: Float = 80) {
    for _ in 0..<3 { _ = guide.accept(face(index), pose: pose, sharpness: sharpness) }
}
let front = Pose(0, 0.55)
feed(front, sharpness: 2)
precondition(guide.samples.isEmpty)
feed(front)
feed(front)
feed(Pose(0.18, 0.55), index: 1)
precondition(guide.samples.count == 1)
precondition((try? guide.save()) == nil && !FileManager.default.fileExists(atPath: paths.templatesFile.path))
for p in [Pose(0.18, 0.55), Pose(-0.16, 0.55), Pose(0, 0.44), Pose(0, 0.66)] { feed(p) }
try guide.save()
precondition(paths.loadStore().templates.count == 5)
guide = try Guide(paths: paths)
feed(front, index: 1)
precondition(guide.samples.isEmpty)
precondition(
    try! FileManager.default.attributesOfItem(atPath: paths.templatesFile.path)[.posixPermissions] as? Int == 0o600
)
print("Passed: blur, pose, identity, partial save, full save, permissions, existing user")
let request = try ClearSamples(paths: paths)
precondition(request.count == 5 && paths.loadStore().templates.count == 5)
var modified = paths.loadStore()
modified.templates[0].label = "changed"
try paths.saveStore(modified)
precondition((try? request.confirm()) == nil && paths.loadStore().templates.count == 5)
try ClearSamples(paths: paths).confirm()
let cleared = try JSONDecoder().decode(TemplateStore.self, from: Data(contentsOf: paths.templatesFile))
precondition(cleared.templates.isEmpty)
print("Passed: preview without deletion, stale confirmation rejected, clear all")
if let file = CommandLine.arguments.dropFirst().first {
    let ci = CIImage(contentsOf: URL(fileURLWithPath: file), options: [.applyOrientationProperty: true])!
    let cg = CIContext(options: [.useSoftwareRenderer: true]).createCGImage(ci, from: ci.extent)!
    print(guide.process(cg))
    precondition(guide.meteringBox != nil)
    guard case .success(let f) = FaceEngine.extract(from: cg, config: guide.config),
        let box = f.detectorBox
    else { fatalError("Missing face") }
    if var pose = Pose(f.keypoints) {
        let detection = VNDetectFaceRectanglesRequest()
        detection.revision = VNDetectFaceRectanglesRequestRevision3
        try VNImageRequestHandler(cgImage: cg).perform([detection])
        pose.pitch = detection.results?.first?.pitch?.doubleValue
        precondition(pose.pitch != nil)
        print("Pose", pose, "sharpness", Guide.sharpness(cg, box: box), "brightness", f.meanBrightness)
    } else {
        precondition(guide.samples.isEmpty)
        print("Rejected pose: eye separation or tilt outside accepted range", f.keypoints.prefix(2))
    }
}
let base = Pose(0, 0.56, pitch: 0.07)
precondition(Step.up.guidance(base, origin: base) != nil)
precondition(Step.up.guidance(Pose(0, 0.56, pitch: -0.09), origin: base) == nil)
precondition(Step.up.guidance(Pose(0, 0.56, pitch: 0.23), origin: base) != nil)
precondition(Step.down.guidance(Pose(0, 0.56, pitch: 0.23), origin: base) == nil)
precondition(Step.up.guidance(Pose(0.25, 0.56, pitch: -0.09), origin: base) != nil)
print("Relative pitch and wrong-direction checks passed")
for y in [16, 52, 130, 200, 235] {
    var buffer: CVPixelBuffer?
    precondition(
        CVPixelBufferCreate(nil, 128, 128, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
            == kCVReturnSuccess)
    let pb = buffer!
    CVPixelBufferLockBaseAddress(pb, [])
    for plane in 0...1 {
        memset(
            CVPixelBufferGetBaseAddressOfPlane(pb, plane), plane == 0 ? Int32(y) : 128,
            CVPixelBufferGetBytesPerRowOfPlane(pb, plane) * CVPixelBufferGetHeightOfPlane(pb, plane))
    }
    CVPixelBufferUnlockBaseAddress(pb, [])
    var meter = FaceExposure()
    let output = meter.correct(pb, box: nil)
    let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CIContext(options: [.workingColorSpace: rgb, .useSoftwareRenderer: true])
    var px = [UInt8](repeating: 0, count: 4)
    ctx.render(
        output, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8,
        colorSpace: rgb)
    print("Luma", y, "→", px[0])
    precondition((meter.clipping != nil) == (y == 16 || y == 235))
    if y == 52 { precondition(px[0] > 65) }
    if y == 200 { precondition(px[0] < 190) }
}
