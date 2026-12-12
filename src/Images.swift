import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal

typealias Slide = [URL]

let imageExts: Set<String> = ["jpg", "jpeg", "png", "gif", "heic", "heif", "tiff", "tif", "bmp", "webp"]

func collectImages(from paths: [String]) -> [URL] {
    let fm = FileManager.default
    var result: [URL] = []
    for path in paths {
        let url = URL(fileURLWithPath: path)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else {
            fputs("wp: not found: \(path)\n", stderr)
            continue
        }
        if isDir.boolValue {
            result += ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
                .filter { imageExts.contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        } else if imageExts.contains(url.pathExtension.lowercased()) {
            result.append(url)
        }
    }
    return result
}

// Header-only aspect read; EXIF orientations 5–8 are rotated 90°.
func imageAspect(_ url: URL) -> CGFloat? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
          let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
          w > 0, h > 0 else { return nil }
    let orient = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    return (5...8).contains(orient) ? CGFloat(h / w) : CGFloat(w / h)
}

func readAspects(_ urls: [URL]) -> [URL: CGFloat] {
    guard !urls.isEmpty else { return [:] }
    var raw = [CGFloat?](repeating: nil, count: urls.count)
    raw.withUnsafeMutableBufferPointer { buf in
        DispatchQueue.concurrentPerform(iterations: urls.count) { buf[$0] = imageAspect(urls[$0]) }
    }
    var dict = Dictionary<URL, CGFloat>(minimumCapacity: urls.count)
    for (i, url) in urls.enumerated() where dict[url] == nil {
        if let a = raw[i] { dict[url] = a }
    }
    return dict
}

// Groups 1–3 portraits side-by-side closest to screenAspect (never stranding 1).
func buildSlides(_ urls: [URL], aspects: [URL: CGFloat], screenAspect: CGFloat) -> [Slide] {
    let portraits = urls.filter { (aspects[$0] ?? 1) < 1 }
    var groupAt: [URL: Slide] = [:]
    var i = 0
    while i < portraits.count {
        let rem = portraits.count - i
        let fit = { (n: Int) in abs(log(portraits[i..<i + n].reduce(0) { $0 + aspects[$1]! } / screenAspect)) }
        let n = (1...min(3, rem)).filter { $0 == 1 || rem - $0 != 1 }.min { fit($0) < fit($1) }!
        groupAt[portraits[i]] = Array(portraits[i..<i + n])
        i += n
    }
    return urls.compactMap { groupAt[$0] ?? ((aspects[$0] ?? 1) >= 1 ? [$0] : nil) }
}

func truncateFilename(_ name: String, maxLength: Int = 80) -> String {
    guard name.count > maxLength else { return name }
    let ext = (name as NSString).pathExtension
    let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
    let suffix = ext.isEmpty ? "" : ".\(ext)"
    let budget = maxLength - suffix.count - 1
    return budget > 0
        ? "\(base.prefix((budget + 1) / 2))…\(base.suffix(budget / 2))\(suffix)"
        : String(name.prefix(maxLength))
}

// Geometrically spaced intermediate blur sigmas between `from` and `to` (excluding `from`).
// Small deltas (e.g. 0 -> 10) return just `[to]` so no unnecessary stops are rendered.
func blurStops(from: Double, to: Double) -> [Double] {
    guard from != to else { return [to] }
    let lo = min(from, to)
    let hi = max(from, to)
    let floor = max(lo, 10)
    var mid: [Double] = []
    var cur = hi / 2
    while cur > floor && cur / max(lo, 1) >= 1.8 && mid.count < 4 {
        mid.append(cur.rounded())
        cur /= 2
    }
    return from < to ? mid.reversed() + [to] : mid + [to]
}

final class SlideRenderer {
    private let cacheByteLimit = 128 * 1024 * 1024
    private let cache: NSCache<NSString, CGImage> = {
        let c = NSCache<NSString, CGImage>()
        c.totalCostLimit = 128 * 1024 * 1024
        return c
    }()
    private lazy var ciContext: CIContext = MTLCreateSystemDefaultDevice()
        .map { CIContext(mtlDevice: $0, options: [.cacheIntermediates: false]) }
        ?? CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])

    func key(_ slide: Slide, _ size: CGSize, _ sigma: Double) -> NSString {
        "\(slide.map(\.path).joined(separator: "\0"))|\(Int(size.width))x\(Int(size.height))|\(Int(sigma.rounded()))" as NSString
    }

    func cached(for key: NSString) -> CGImage? { cache.object(forKey: key) }
    func clearCache() { cache.removeAllObjects() }

    func store(_ cg: CGImage, for key: NSString) {
        let cost = cg.bytesPerRow * cg.height
        if cost <= cacheByteLimit { cache.setObject(cg, forKey: key, cost: cost) }
    }

    // Downscaling before large-sigma Gaussian blur is visually identical and ~10x faster/smaller.
    func render(_ slide: Slide, aspects: [CGFloat], pixelSize: CGSize, sigma: Double) -> CGImage? {
        let blurScale: CGFloat = sigma > 8 ? CGFloat(max(1.0 / 16.0, 12.0 / sigma)) : 1.0
        let work = CGSize(
            width: max(32, (pixelSize.width * blurScale).rounded()),
            height: max(32, (pixelSize.height * blurScale).rounded())
        )
        let sub = blurScale <= 0.125 ? 8 : blurScale <= 0.25 ? 4 : blurScale <= 0.5 ? 2 : 1
        let base = (slide.count == 1 && aspects[0] >= 1)
            ? thumb(slide[0], maxPx: max(work.width, work.height), sub: sub)
            : composite(slide, aspects: aspects, pixelSize: work, sub: sub)
        guard let cg = base else { return nil }
        guard sigma > 0 else { return cg }
        let ci = CIImage(cgImage: cg)
        let blurred = ci.clampedToExtent()
            .applyingGaussianBlur(sigma: sigma * Double(blurScale))
            .cropped(to: ci.extent)
        return ciContext.createCGImage(blurred, from: ci.extent)
    }

    func renderStops(_ slide: Slide, aspects: [CGFloat], pixelSize: CGSize, sigmas: [Double]) -> [CGImage]? {
        let sharpKey = key(slide, pixelSize, 0)
        guard let sharp = cached(for: sharpKey) ?? render(slide, aspects: aspects, pixelSize: pixelSize, sigma: 0) else {
            return nil
        }
        store(sharp, for: sharpKey)
        var out: [CGImage] = []
        out.reserveCapacity(sigmas.count)
        for s in sigmas {
            if s <= 0 {
                out.append(sharp)
            } else if let img = cached(for: key(slide, pixelSize, s)) ?? blur(sharp, sigma: s) {
                out.append(img)
            } else {
                return nil
            }
        }
        return out
    }

    private func blur(_ cg: CGImage, sigma: Double) -> CGImage? {
        let scale: CGFloat = sigma > 8 ? CGFloat(max(1.0 / 16.0, 12.0 / sigma)) : 1.0
        let source = CIImage(cgImage: cg)
        var bounds = source.extent
        // Extend before resampling so fractional edge pixels never sample transparency.
        var ci = source.clampedToExtent()
        if scale < 1 {
            let transform = CGAffineTransform(scaleX: scale, y: scale)
            bounds = bounds.applying(transform).integral
            ci = ci.transformed(by: transform)
        }
        let blurred = ci.applyingGaussianBlur(sigma: sigma * Double(scale))
        return ciContext.createCGImage(blurred, from: bounds)
    }

    private func thumb(_ src: CGImageSource, maxPx: CGFloat, sub: Int = 1) -> CGImage? {
        var opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxPx.rounded(.up))),
        ]
        if sub > 1 { opts[kCGImageSourceSubsampleFactor] = sub }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    private func thumb(_ url: URL, maxPx: CGFloat, sub: Int = 1) -> CGImage? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { thumb($0, maxPx: maxPx, sub: sub) }
    }

    private func placed(_ aspect: CGFloat, in box: CGRect, fill: Bool) -> CGRect {
        let s = (aspect > box.width / box.height) != fill
            ? CGSize(width: box.width, height: box.width / aspect)
            : CGSize(width: box.height * aspect, height: box.height)
        return CGRect(x: box.midX - s.width / 2, y: box.midY - s.height / 2, width: s.width, height: s.height)
    }

    private func composite(_ slide: Slide, aspects: [CGFloat], pixelSize: CGSize, sub: Int) -> CGImage? {
        let bgra = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil, width: Int(pixelSize.width), height: Int(pixelSize.height),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bgra
        ) else { return nil }
        let canvas = CGRect(origin: .zero, size: pixelSize)
        ctx.setFillColor(.black)
        ctx.fill(canvas)
        ctx.interpolationQuality = .high

        if slide.count == 1 {
            guard let src = CGImageSourceCreateWithURL(slide[0] as CFURL, nil) else { return nil }
            let aspect = aspects[0]
            if let small = thumb(src, maxPx: 256, sub: 4) {
                let ci = CIImage(cgImage: small)
                let blurred = ci.clampedToExtent().applyingGaussianBlur(sigma: 12).cropped(to: ci.extent)
                if let bg = ciContext.createCGImage(blurred, from: ci.extent) {
                    ctx.draw(bg, in: placed(aspect, in: canvas, fill: true))
                }
            }
            let rect = placed(aspect, in: canvas, fill: false)
            if let img = thumb(src, maxPx: max(rect.width, rect.height), sub: sub) {
                ctx.draw(img, in: rect)
            }
            return ctx.makeImage()
        }

        let total = aspects.reduce(0, +)
        var cum: CGFloat = 0
        for (url, aspect) in zip(slide, aspects) {
            let left = (pixelSize.width * cum / total).rounded()
            cum += aspect
            let slot = CGRect(x: left, y: 0, width: (pixelSize.width * cum / total).rounded() - left, height: pixelSize.height)
            let rect = placed(aspect, in: slot, fill: true)
            guard let img = thumb(url, maxPx: max(rect.width, rect.height), sub: sub) else { continue }
            ctx.saveGState()
            ctx.clip(to: slot)
            ctx.draw(img, in: rect)
            ctx.restoreGState()
        }
        return ctx.makeImage()
    }
}
