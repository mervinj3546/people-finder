import Foundation
import Vision
import CoreML
import CoreGraphics
import ImageIO
import VideoToolbox

/// Detects faces with Apple Vision, aligns them to the ArcFace 112x112
/// 5-point template, and produces L2-normalized 512-d embeddings via CoreML.
final class FaceEngine {
    private let model: MLModel

    // Standard ArcFace 5-landmark template (112x112, top-left origin).
    private static let template: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963),  // left eye
        CGPoint(x: 73.5318, y: 51.5014),  // right eye
        CGPoint(x: 56.0252, y: 71.7366),  // nose
        CGPoint(x: 41.5493, y: 92.3655),  // mouth left
        CGPoint(x: 70.7299, y: 92.2041),  // mouth right
    ]

    init() throws {
        guard let url = Bundle.main.url(forResource: "ArcFace", withExtension: "mlmodelc") else {
            throw NSError(domain: "DadFinder", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "ArcFace.mlmodelc missing from app bundle"])
        }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        model = try MLModel(contentsOf: url, configuration: cfg)
    }

    /// Returns one embedding per detected face (may be empty).
    func embeddings(in cgImage: CGImage) throws -> [[Float]] {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])
        guard let faces = request.results, !faces.isEmpty else { return [] }

        let size = CGSize(width: cgImage.width, height: cgImage.height)
        var out: [[Float]] = []
        for face in faces {
            guard let pts = Self.fivePoints(face: face, imageSize: size) else { continue }
            // Skip tiny faces — too little signal to identify reliably.
            let bbox = face.boundingBox
            if min(bbox.width * size.width, bbox.height * size.height) < 36 { continue }
            guard let transform = Self.similarityTransform(from: pts, to: Self.template),
                  let crop = Self.warp(cgImage, transform: transform),
                  let pixelBuffer = Self.pixelBuffer(from: crop) else { continue }
            let input = try MLDictionaryFeatureProvider(dictionary: ["face": MLFeatureValue(pixelBuffer: pixelBuffer)])
            let result = try model.prediction(from: input)
            guard let arr = result.featureValue(for: "embedding")?.multiArrayValue else { continue }
            var v = [Float](repeating: 0, count: arr.count)
            for i in 0..<arr.count { v[i] = arr[i].floatValue }
            let norm = sqrt(v.reduce(0) { $0 + $1 * $1 })
            if norm > 0 { for i in 0..<v.count { v[i] /= norm } }
            out.append(v)
        }
        return out
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        var s: Float = 0
        for i in 0..<min(a.count, b.count) { s += a[i] * b[i] }
        return s
    }

    // MARK: - Landmarks

    /// Vision landmarks -> [leftEye, rightEye, nose, mouthL, mouthR] in pixel
    /// coords with a TOP-LEFT origin (Vision uses bottom-left; we flip y).
    private static func fivePoints(face: VNFaceObservation, imageSize: CGSize) -> [CGPoint]? {
        guard let lm = face.landmarks,
              let leftEye = lm.leftPupil ?? lm.leftEye,
              let rightEye = lm.rightPupil ?? lm.rightEye,
              let nose = lm.nose,
              let lips = lm.outerLips else { return nil }
        func mean(_ region: VNFaceLandmarkRegion2D) -> CGPoint {
            let pts = region.pointsInImage(imageSize: imageSize)
            let sum = pts.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
            return CGPoint(x: sum.x / CGFloat(pts.count), y: sum.y / CGFloat(pts.count))
        }
        let lipPts = lips.pointsInImage(imageSize: imageSize)
        guard let mouthL = lipPts.min(by: { $0.x < $1.x }),
              let mouthR = lipPts.max(by: { $0.x < $1.x }) else { return nil }
        let raw = [mean(leftEye), mean(rightEye), mean(nose), mouthL, mouthR]
        // Flip to top-left origin.
        return raw.map { CGPoint(x: $0.x, y: imageSize.height - $0.y) }
    }

    // MARK: - Alignment

    /// Least-squares similarity transform (scale+rotation+translation, Umeyama).
    static func similarityTransform(from src: [CGPoint], to dst: [CGPoint]) -> CGAffineTransform? {
        let n = CGFloat(src.count)
        guard src.count == dst.count, src.count >= 2 else { return nil }
        let srcMean = CGPoint(x: src.map(\.x).reduce(0, +) / n, y: src.map(\.y).reduce(0, +) / n)
        let dstMean = CGPoint(x: dst.map(\.x).reduce(0, +) / n, y: dst.map(\.y).reduce(0, +) / n)
        var a: CGFloat = 0, b: CGFloat = 0, srcVar: CGFloat = 0
        for i in 0..<src.count {
            let sx = src[i].x - srcMean.x, sy = src[i].y - srcMean.y
            let dx = dst[i].x - dstMean.x, dy = dst[i].y - dstMean.y
            a += sx * dx + sy * dy
            b += sx * dy - sy * dx
            srcVar += sx * sx + sy * sy
        }
        guard srcVar > 0 else { return nil }
        let ca = a / srcVar, cb = b / srcVar  // scale*cos, scale*sin
        let tx = dstMean.x - (ca * srcMean.x - cb * srcMean.y)
        let ty = dstMean.y - (cb * srcMean.x + ca * srcMean.y)
        return CGAffineTransform(a: ca, b: cb, c: -cb, d: ca, tx: tx, ty: ty)
    }

    /// Renders the source image through `transform` into a 112x112 crop.
    /// Both the transform and output use top-left origin, so we flip the
    /// context (CoreGraphics draws bottom-left).
    private static func warp(_ image: CGImage, transform: CGAffineTransform) -> CGImage? {
        let side = 112
        guard let ctx = CGContext(data: nil, width: side, height: side,
                                  bitsPerComponent: 8, bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.translateBy(x: 0, y: CGFloat(side))
        ctx.scaleBy(x: 1, y: -1)
        ctx.concatenate(transform)
        // Source image also needs top-left orientation: flip it in its own space.
        ctx.translateBy(x: 0, y: CGFloat(image.height))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    private static func pixelBuffer(from image: CGImage) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferCGImageCompatibilityKey: true,
                                      kCVPixelBufferCGBitmapContextCompatibilityKey: true]
        CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA,
                            attrs as CFDictionary, &pb)
        guard let buffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                  width: image.width, height: image.height,
                                  bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return buffer
    }
}

/// Downsampled image loading (fast for large JPEGs).
enum ImageLoader {
    static func load(url: URL, maxPixel: Int = 1800) -> CGImage? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,  // honor EXIF orientation
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary)
    }
}
