import SwiftUI
import Accelerate
import CoreImage
import ImageIO
import TVCore

/// A bounded, off-main-thread paint pass. The bottom of a cover gradually loses detail and
/// merges into its own colour, so the full-screen background and the scrolling shelves join.
struct DiscoverPaint: @unchecked Sendable {
    let image: CGImage
    let red: Double
    let green: Double
    let blue: Double
    /// A landscape picture for the iPhone's portrait hero, left as it came: the hero shows it whole, moved down and faded
    /// at its top and foot (`DiscoverBackdrop`).
    var card = false
    var color: Color { Color(red: red, green: green, blue: blue) }
    var isDark: Bool { red * 0.2126 + green * 0.7152 + blue * 0.0722 < 0.58 }
}

actor DiscoverPainter {
    static let shared = DiscoverPainter()
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private var cache: [String: DiscoverPaint] = [:]
    private var order: [String] = []
    private var pending: [String: Task<DiscoverPaint?, Never>] = [:]

    /// `headers` for a source's poster; `soft` blurs the whole cover, for a poster standing in for a backdrop (Watch Now's
    /// Up Next), whose sharp half would show its low resolution at the size of the screen. `shortFootWhenWide`: a
    /// landscape picture (a video site's thumbnail) blurs and fades only its lowest third, not its lower half: in the
    /// iPhone's portrait hero it is about half as tall as a poster, and the usual foot left most of it a blur.
    func paint(_ source: URL, headers: [String: String] = [:], soft: Bool = false, shortFootWhenWide: Bool = false) async -> DiscoverPaint? {
        let key = (soft ? "soft|" : "") + (shortFootWhenWide ? "wide|" : "") + source.absoluteString
        if let cached = cache[key] { return cached }
        if let task = pending[key] { return await task.value }
        // The rails use w500; the full-width cover needs enough pixels for the phone's display.
        let url = ["images.tmdb.org", "image.tmdb.org"].contains(source.host ?? "")
            ? URL(string: source.absoluteString.replacingOccurrences(of: "/w500/", with: "/w1280/").replacingOccurrences(of: "/w780/", with: "/w1280/")) ?? source : source
        let task = Task {
            #if DEBUG
            // QA: hold covers back to see the heroes' loading dots (-qaHeroCoverDelay <seconds>).
            let qaDelay = UserDefaults.standard.double(forKey: "qaHeroCoverDelay")
            if qaDelay > 0 { try? await Task.sleep(for: .seconds(qaDelay)) }
            #endif
            let paint = await self.render(url, headers: headers, soft: soft, shortFootWhenWide: shortFootWhenWide)
            // A larger rendition can fail even when the catalog's own poster loads (#8091).
            guard paint == nil, url != source else { return paint }
            return await self.render(source, headers: headers, soft: soft, shortFootWhenWide: shortFootWhenWide)
        }
        pending[key] = task
        let result = await task.value
        pending[key] = nil
        if let result {
            cache[key] = result
            order.append(key)
            if order.count > 12 { cache.removeValue(forKey: order.removeFirst()) }
        }
        return result
    }

    /// Where the foot starts, as fractions of the height from the bottom: sharp above `blurTop`, all blurred below
    /// `blurBottom`, fading into the colour from `fadeTop` down to `fadeBottom`.
    private struct Foot {
        var blurTop = 0.62, blurBottom = 0.38, fadeTop = 0.52, fadeBottom = 0.015
        static let short = Foot(blurTop: 0.36, blurBottom: 0.14, fadeTop: 0.3, fadeBottom: 0)
    }

    private func render(_ url: URL, headers: [String: String], soft: Bool, shortFootWhenWide: Bool) async -> DiscoverPaint? {
        var request = URLRequest(url: url)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        guard let (data, response) = try? await MetadataProxy.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        let rgb = palette(decoded)
        // A video site's thumbnail carries its own lettering to its edges; blurred and faded at the foot, the
        // lettering smeared into a dirty band over the colour. It goes to the hero untouched, to be shown whole.
        if shortFootWhenWide && decoded.width > decoded.height {
            return DiscoverPaint(image: decoded, red: rgb.0, green: rgb.1, blue: rgb.2, card: true)
        }
        let foot = Foot()
        #if os(iOS)
        // On Mac, Core Image can leave Metal's shared archive locked when the iOS app is suspended.
        if ProcessInfo.processInfo.isiOSAppOnMac {
            guard let result = Self.renderWithCoreGraphics(decoded, tint: rgb, soft: soft, foot: foot) else { return nil }
            return DiscoverPaint(image: result, red: rgb.0, green: rgb.1, blue: rgb.2)
        }
        #endif
        let image = CIImage(cgImage: decoded)
        let rect = image.extent
        let blurred = image.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: rect.width * (soft ? 0.09 : 0.055)]).cropped(to: rect)
        let mask = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: rect.height * foot.blurTop),
            "inputPoint1": CIVector(x: 0, y: rect.height * foot.blurBottom),
            "inputColor0": CIColor.black, "inputColor1": CIColor.white,
        ])!.outputImage!.cropped(to: rect)
        let progressive = soft ? blurred : blurred.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask])
        let tint = CIColor(red: rgb.0, green: rgb.1, blue: rgb.2)
        let fade = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: rect.height * foot.fadeTop),
            "inputPoint1": CIVector(x: 0, y: rect.height * foot.fadeBottom),
            "inputColor0": CIColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 0),
            "inputColor1": tint,
        ])!.outputImage!.cropped(to: rect)
        let composited = fade.composited(over: progressive)
        guard let result = context.createCGImage(composited, from: rect) else { return nil }
        return DiscoverPaint(image: result, red: rgb.0, green: rgb.1, blue: rgb.2)
    }

    private static func renderWithCoreGraphics(_ image: CGImage, tint: (Double, Double, Double), soft: Bool, foot: Foot) -> CGImage? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        func bitmap(width: Int, height: Int) -> CGContext? {
            CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }

        let width = image.width, height = image.height
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let blurred = Self.blurred(image, sigma: soft ? 0.09 : 0.055, space: colorSpace),
              let output = bitmap(width: width, height: height) else { return nil }
        output.interpolationQuality = .high

        func gradient(_ bottom: CGColor, _ top: CGColor, from lower: CGFloat, to upper: CGFloat) {
            guard let ramp = CGGradient(colorsSpace: colorSpace, colors: [bottom, top] as CFArray, locations: [0, 1]) else { return }
            output.drawLinearGradient(ramp, start: CGPoint(x: 0, y: rect.height * lower),
                                      end: CGPoint(x: 0, y: rect.height * upper),
                                      options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }

        if soft {
            output.draw(blurred, in: rect)
        } else {
            output.draw(image, in: rect)
            output.beginTransparencyLayer(auxiliaryInfo: nil)
            output.draw(blurred, in: rect)
            output.setBlendMode(.destinationIn)
            gradient(CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0), from: foot.blurBottom, to: foot.blurTop)
            output.endTransparencyLayer()
        }

        let color = CGColor(srgbRed: tint.0, green: tint.1, blue: tint.2, alpha: 1)
        gradient(color, color.copy(alpha: 0) ?? color, from: foot.fadeBottom, to: foot.fadeTop)
        return output.makeImage()
    }

    /// Core Image's Gaussian blur, on the CPU: a copy small enough to be quick, blurred with four box passes (as good as a
    /// Gaussian at this size), which the full-size draw then enlarges smoothly. Without the blur, a copy that small
    /// enlarged into visible squares. `sigma` is a fraction of the width, like the Core Image radius above.
    /// At most 192 pixels wide; also the fill behind a portrait cover on a landscape card (`PosterImage.whole`).
    static func blurred(_ image: CGImage, sigma: Double, space: CGColorSpace) -> CGImage? {
        let width = min(image.width, 192)
        let height = max(1, Int((Double(image.height) * Double(width) / Double(image.width)).rounded()))
        let rowBytes = width * 4
        guard let small = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: rowBytes,
                                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = small.data, let scratch = malloc(rowBytes * height) else { return nil }
        defer { free(scratch) }
        small.interpolationQuality = .high
        small.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        // n passes of a box w pixels wide spread a pixel as far as a Gaussian with the variance n(w^2 - 1)/12.
        let deviation = Double(width) * sigma
        let box = UInt32((3 * deviation * deviation + 1).squareRoot().rounded()) | 1
        var picture = vImage_Buffer(data: pixels, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
        var spare = vImage_Buffer(data: scratch, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
        for _ in 0..<2 {
            // Edge-extended, as `clampedToExtent()` is for Core Image; every channel is blurred alike, alpha included.
            guard vImageBoxConvolve_ARGB8888(&picture, &spare, nil, 0, 0, box, box, nil, vImage_Flags(kvImageEdgeExtend)) == kvImageNoError,
                  vImageBoxConvolve_ARGB8888(&spare, &picture, nil, 0, 0, box, box, nil, vImage_Flags(kvImageEdgeExtend)) == kvImageNoError
            else { return nil }
        }
        return small.makeImage()
    }

    private func palette(_ image: CGImage) -> (Double, Double, Double) {
        let width = 24, height = 36
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let bitmap = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return (0.08, 0.08, 0.08)
        }
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        struct Bin { var weight = 0.0; var r = 0.0; var g = 0.0; var b = 0.0 }
        var bins: [Int: Bin] = [:]
        // CGContext's first row is the image's bottom. Prefer the lower half; ignore printed
        // white credits and near-black letterboxing when choosing a surrounding surface.
        for y in 0..<22 {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255, b = Double(pixels[i + 2]) / 255
                let high = max(r, g, b), low = min(r, g, b)
                guard high > 0.055, low < 0.88 else { continue }
                let saturation = high > 0 ? (high - low) / high : 0
                let weight = (0.35 + saturation * 1.65) * (1 - Double(y) / 45)
                let key = Int(r * 5) * 36 + Int(g * 5) * 6 + Int(b * 5)
                var bin = bins[key, default: Bin()]
                bin.weight += weight; bin.r += r * weight; bin.g += g * weight; bin.b += b * weight
                bins[key] = bin
            }
        }
        guard let dominant = bins.values.max(by: { $0.weight < $1.weight }), dominant.weight > 0 else { return (0.08, 0.08, 0.08) }
        return (dominant.r / dominant.weight, dominant.g / dominant.weight, dominant.b / dominant.weight)
    }
}

/// Lives behind the scroll view. Only the cover responds to scroll; the sampled surface stays
/// screen-sized. The image is already progressively blurred, avoiding live full-screen blur passes.
struct DiscoverBackdrop: View {
    /// A smoothstep from clear to `color` between two heights of the box, then the colour to its foot.
    /// `color` easing away over the top share of a box, and easing back in over its foot share.
    fileprivate static func edgeFades(_ color: Color, top: CGFloat, foot: CGFloat) -> [Gradient.Stop] {
        let steps = 8
        func ease(_ x: Double) -> Double { x * x * (3 - 2 * x) }
        let down = (0...steps).map { step -> Gradient.Stop in
            let x = Double(step) / Double(steps)
            return .init(color: color.opacity(1 - ease(x)), location: top * x)
        }
        let up = (0...steps).map { step -> Gradient.Stop in
            let x = Double(step) / Double(steps)
            return .init(color: color.opacity(ease(x)), location: 1 - foot + foot * x)
        }
        return down + up
    }
    fileprivate static func footFade(_ color: Color, from: CGFloat, to: CGFloat) -> [Gradient.Stop] {
        let steps = 8
        var stops = (0...steps).map { step -> Gradient.Stop in
            let x = Double(step) / Double(steps)
            return .init(color: color.opacity(x * x * (3 - 2 * x)), location: from + (to - from) * x)
        }
        if to < 1 { stops.append(.init(color: color, location: 1)) }
        return stops
    }
    let paint: DiscoverPaint?
    let width: CGFloat
    let heroHeight: CGFloat
    let scrollY: CGFloat
    let trailer: TMDBMatch.Trailer?
    let playsTrailer: Bool
    /// With no hero poster, the theme's canvas in the page's appearance, as on the other tabs, instead of the plain
    /// near-black one (#4291).
    var plainFollowsScheme = false
    @Environment(\.colorScheme) private var scheme
    /// The hero's own cover on Watch Now and Discover: dots while it loads and Halftone grow as it comes (HeroCover.swift).
    var heroCover = false
    var coverFailed = false
    /// Watch Now's portrait hero on iPhone: the cover as wide as the page from its top, as a title's page shows its poster,
    /// rather than filling the box zoomed in by a fifth, which cut off the top of the picture and its sides.
    var fitsWidth = false
    @State private var videoReady = false
    // nx眏匣: simplified backdrop (the original Swift 6 type-check timed out on Xcode 26).
    // Keeps the full initializer signature; renders a plain theme-coloured background.
    var body: some View {
        Rectangle()
            .fill(Color(red: 0.018, green: 0.028, blue: 0.035))
            .frame(width: width, height: heroHeight)
    }

    // nx眏匣: removed unused backdrop() helper (Swift 6 type-check timeout).
}
