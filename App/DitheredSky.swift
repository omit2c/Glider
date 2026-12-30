import CoreGraphics
import Foundation

struct DitheredSky {
    static let cell: CGFloat = 2
    static let iconSize: CGFloat = 176
    static let iconHeight: CGFloat = 0.38
    static let landing: Double = 4.2
    static let settled: Double = 4.4

    static func sharpness(at time: Double) -> Double { ease(3.88, settled, time) }

    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let rgba = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    private static let thresholds: [UInt8] = [
         0, 48, 12, 60,  3, 51, 15, 63,
        32, 16, 44, 28, 35, 19, 47, 31,
         8, 56,  4, 52, 11, 59,  7, 55,
        40, 24, 36, 20, 43, 27, 39, 23,
         2, 50, 14, 62,  1, 49, 13, 61,
        34, 18, 46, 30, 33, 17, 45, 29,
        10, 58,  6, 54,  9, 57,  5, 53,
        42, 26, 38, 22, 41, 25, 37, 21
    ].map { $0 * 4 + 2 }

    private let storage = Storage()
    private let flock: [Flight]
    private let sprites: [[CGImage]]
    private let farSprites: [[CGImage]]
    private let horizon = radialTile(gradient([(0x2F9BBD, 0.39), (0x2F9BBD, 0.15), (0x2F9BBD, 0)], at: [0, 0.48, 1]))
    private let ring = gradient([(0xBFE6F0, 0), (0xBFE6F0, 0.86), (0xBFE6F0, 0.41), (0x2F9BBD, 0)],
                                at: [0, 0.44, 0.68, 1])
    private let bloom = gradient([(0xBFE6F0, 0.75), (0xBFE6F0, 0.42), (0x2F9BBD, 0)])
    private let ember = gradient([(0xFF6A3D, 0.87), (0xFF6A3D, 0)])
    private let reveal = gradient([(0xFFFFFF, 1), (0xFFFFFF, 0)])
    private let trailInk = [color(0x2F9BBD), color(0xBFE6F0), color(0xFF6A3D)]

    init() {
        var seed = Seed()
        flock = (0..<108).map { Flight($0, seed: &seed) }.sorted { $0.depth < $1.depth }
        let inks = [0x2F9BBD, 0xBFE6F0, 0xFF6A3D]
        sprites = inks.map { ink in (0..<4).map { Self.sprite($0, ink: ink) } }
        farSprites = [inks[0], inks[2]].map { ink in (0..<3).map { Self.sprite($0, ink: ink, distant: true) } }
    }

    func frame(at time: Double, size: CGSize, icon: CGImage) -> CGImage? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let width = Int(ceil(size.width / Self.cell)), height = Int(ceil(size.height / Self.cell))
        guard let ctx = storage.surface(width, height) else { return nil }
        let center = CGPoint(x: size.width / 2, y: size.height * Self.iconHeight)
        let t = time.isFinite ? max(0, time) : 0
        let box = CGRect(x: 0, y: 0, width: CGFloat(width) * Self.cell, height: CGFloat(height) * Self.cell)
        let drifting = t > 3.92

        ctx.clear(box)
        if drifting {
            drawDrift(ctx, t, size)
            storage.quantize(width, height, ink: Int(82 * ease(3.92, Self.settled, t)))
            if t < Self.settled { ctx.clear(box) }
        }
        if t < Self.settled {
            if t < 2.64 { drawHorizon(ctx, t, size) }
            if t > 2.57 { drawLandingLight(ctx, t, size, center) }
            if t < 3.87 { drawFlock(ctx, t, size, center) }
            if t > 3.42 { drawIcon(ctx, t, center, icon: storage.smallIcon(icon)) }
            storage.quantize(width, height, over: drifting)
        }
        return storage.image(width, height)
    }

    private func drawHorizon(_ ctx: CGContext, _ t: Double, _ size: CGSize) {
        let opacity = ease(0.06, 0.75, t) * (1 - ease(1.37, 2.64, t))
        let crest = ease(0.06, 1.15, t)
        let halfWidth = size.width * 1.029, halfHeight = size.height * 0.49
        let y = size.height * (1.35 - 0.32 * crest)
        ctx.saved {
            ctx.setAlpha(opacity)
            ctx.image(horizon, in: CGRect(x: size.width * 0.46 - halfWidth, y: y - halfHeight,
                                          width: 2 * halfWidth, height: 2 * halfHeight))
        }
    }

    private func drawFlock(_ ctx: CGContext, _ t: Double, _ size: CGSize, _ center: CGPoint) {
        for flight in flock where flight.wake && t > flight.join + 0.05 && t < flight.end + 0.22 {
            let time = min(t, flight.end)
            let reach = 0.32 - 0.10 * ease(flight.join, flight.end, time)
            let head = flight.point(time, size, center)
            let gain = ease(flight.join + 0.05, flight.join + 0.28, t)
                * (1 - ease(flight.end - 0.04, flight.end + 0.22, t))
            ctx.setStrokeColor(trailInk[flight.ink])
            ctx.setLineCap(.round)
            var first = head
            for band in 0..<2 {
                let taper = 1 - Double(band) * 0.43
                ctx.setAlpha(gain * taper * flight.light * 0.72)
                ctx.setLineWidth((1.1 + 0.026 * flight.span) * taper)
                ctx.move(to: first)
                for sample in 1...5 {
                    let lag = reach * Double(band * 5 + sample) / 10
                    first = flight.point(time - lag - max(0, t - time), size, center)
                    ctx.addLine(to: first)
                }
                ctx.strokePath()
            }
        }
        ctx.setAlpha(1)
        for flight in flock where t >= flight.start && t < flight.end {
            let pose = flight.pose(t, size, center)
            let span = flight.span * pose.scale
            guard pose.point.x > -span, pose.point.x < size.width + span,
                  pose.point.y > -span, pose.point.y < size.height + span else { continue }
            let image = flight.depth == 0 ? farSprites[flight.ink == 2 ? 1 : 0][flight.kind] : sprites[flight.ink][flight.kind]
            draw(ctx, image, pose.point, span: span, bank: pose.bank, turn: pose.turn, light: pose.light)
        }
    }

    private func drawLandingLight(_ ctx: CGContext, _ t: Double, _ size: CGSize, _ center: CGPoint) {
        let pulse = min(1, max(0, (t - 3.36) / 1.02))
        let strength = ease(0, 0.14, pulse) * (1 - ease(0.17, 0.77, pulse))
        if strength > 0 {
            let reach = hypot(size.width / 2, size.height * (1 - Self.iconHeight))
            let radius = 20 + reach * (1 - pow(1 - pulse, 1.55))
            let halfWidth = 24 - 8 * pulse
            ctx.setAlpha(strength * 0.89)
            ctx.drawRadialGradient(ring, startCenter: center, startRadius: max(0, radius - halfWidth),
                                   endCenter: center, endRadius: radius + halfWidth, options: [])
        }
        let arrival = ease(2.57, 3.54, t) * (1 - ease(3.55, 3.98, t))
        if arrival > 0 {
            let radius = 43 + 77 * ease(2.57, 3.56, t)
            let warm = CGPoint(x: center.x + 14, y: center.y - 7)
            ctx.setAlpha(arrival * 0.72)
            ctx.drawRadialGradient(bloom, startCenter: center, startRadius: 0, endCenter: center,
                                   endRadius: radius, options: [])
            ctx.setAlpha(arrival * 0.49)
            ctx.drawRadialGradient(ember, startCenter: warm, startRadius: 0, endCenter: warm,
                                   endRadius: radius * 0.41, options: [])
        }
        ctx.setAlpha(1)
    }

    private func drawIcon(_ ctx: CGContext, _ t: Double, _ center: CGPoint, icon: CGImage) {
        let span = Self.iconSize
        let box = CGRect(x: center.x - span / 2, y: center.y - span / 2, width: span, height: span)
        let radius = 21 + 144 * ease(3.42, 4.01, t)
        ctx.saved {
            ctx.clip(to: box)
            ctx.setAlpha(ease(3.42, 3.68, t) * (1 - ease(4.22, Self.settled, t)))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.image(icon, in: box)
            ctx.setBlendMode(.destinationIn)
            ctx.drawRadialGradient(reveal, startCenter: center, startRadius: max(0, radius - 42),
                                   endCenter: center, endRadius: radius, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            ctx.endTransparencyLayer()
        }
    }

    private func drawDrift(_ ctx: CGContext, _ t: Double, _ size: CGSize) {
        for i in 0..<10 {
            let flight = flock[i]
            let angle = t * (0.08 + flight.turn * 0.025) + flight.angle
            let side: Double = i < 5 ? -1 : 1
            let x = size.width * (0.5 + side * (0.159 + Double(i % 5) * 0.070) + 0.017 * cos(angle))
            let y = size.height * (0.12 + 0.35 * abs(sin(flight.angle)) + 0.041 * sin(angle))
            draw(ctx, sprites[0][i % 2], CGPoint(x: x, y: y), span: 32 + Double(i % 4) * 4.5,
                 bank: 0.18 * cos(angle), turn: 0.92 + 0.08 * cos(angle * 0.8), light: 0.83)
        }
    }

    private func draw(_ ctx: CGContext, _ image: CGImage, _ point: CGPoint, span: Double, bank: Double, turn: Double, light: Double) {
        ctx.saved {
            ctx.translateBy(x: point.x, y: point.y)
            ctx.rotate(by: bank)
            ctx.scaleBy(x: 1, y: -1)
            ctx.setAlpha(light)
            // The sprite already contains the antialiased edges and the grid will supply the texture.
            ctx.interpolationQuality = .none
            let width = span * turn
            ctx.draw(image, in: CGRect(x: -width / 2, y: -span / 2, width: width, height: span))
        }
    }

    private struct Flight {
        let kind, ink, depth: Int
        let wake: Bool
        let start, join, end, angle, turn, bend, entry, radius, span, light, tilt, inward, laneOffset, entrySlope: Double

        init(_ index: Int, seed: inout Seed) {
            let hero = index >= 80 && index % 8 == 0
            depth = index < 38 ? 0 : (index < 87 && !hero ? 1 : 2)
            let shape = (index + Int(seed.next() * 3)) % 3
            kind = shape == 0 && depth > 0 && index.isMultiple(of: 2) ? 3 : shape
            ink = index % 8 == 3 ? 2 : (depth == 0 ? 0 : 1)
            let early = index.isMultiple(of: 5)
            entrySlope = early ? 1.9 : 0.79
            start = 0.24 + seed.next() * (early ? 0.33 : (depth == 2 ? 0.89 : 0.68))
            join = 2.19 + seed.next() * 0.47
            end = 3.34 + seed.next() * 0.31
            angle = Double(index) * 2.39996323 + (seed.next() - 0.5) * 0.45
            turn = 0.70 + seed.next() * 1.35
            bend = (seed.next() - 0.5) * 0.83
            let x = cos(angle), y = sin(angle)
            entry = 1.115 * min(0.5 / (0.63 * abs(x)), (y < 0 ? 0.38 : 0.62) / (0.91 * abs(y)))
            radius = entry * ((early ? 0.11 : 0.20) + seed.next() * (early ? 0.44 : 0.52))
            let scale = seed.next()
            span = hero ? 239 + 37 * scale : [25, 68, 136][depth] + scale * [14, 33, 62][depth]
            light = [0.68, 0.97, 1][depth] * (0.96 + seed.next() * 0.04)
            tilt = seed.next() * 2 * .pi
            wake = (depth > 0 && index.isMultiple(of: 2)) || index.isMultiple(of: 13)
            inward = 0.29 + 0.13 * (0.5 + 0.5 * cos(tilt))
            let offset = angle + turn - Self.spiral(join, radius)
            laneOffset = offset - offset.remainder(dividingBy: 2 * .pi) + 0.66 * sin(tilt)
        }

        private static func spiral(_ t: Double, _ r: Double) -> Double { 4.5 * (t - 2.3) - 2.6 * log(0.073 + r) }

        func point(_ t: Double, _ size: CGSize, _ center: CGPoint) -> CGPoint {
            let duration = join - start
            let r, a, bow: Double
            if t <= join {
                let u = (t - start) / duration
                let arc = sin(.pi * u)
                let slope = inward * radius * duration / ((entry - radius) * (end - join))
                r = entry + (radius - entry) * u * (entrySlope + u * (3 - 2 * entrySlope - slope + u * (slope + entrySlope - 2)))
                a = angle + turn * u * (0.47 + 0.53 * u) + bend * arc * arc
                bow = arc * arc
            } else {
                // Both derivatives at the join come from the incoming curve.
                let durationInSpiral = end - join
                let u = min(1, (t - join) / durationInSpiral)
                r = max(0, radius * (1 - u * (inward + (1 - inward) * u * u)))
                let loose = angle + turn + 1.53 * turn / duration * (t - join) + (3.4 + tilt * 0.23) * u * u
                let lane = Self.spiral(t, r) + laneOffset
                a = loose + (lane - loose) * 0.74 * ease(0, 0.78, u)
                bow = 0
            }
            return CGPoint(x: center.x + size.width * (0.63 * r * cos(a) + 0.092 * bow * cos(tilt)),
                           y: center.y + size.height * (0.91 * r * sin(a) + 0.132 * bow * sin(tilt * 1.5)))
        }

        func pose(_ t: Double, _ size: CGSize, _ center: CGPoint) -> (point: CGPoint, bank: Double, turn: Double, scale: Double, light: Double) {
            let p = point(t, size, center)
            let before = point(t - 0.018, size, center), after = point(t + 0.018, size, center)
            let dx = after.x - before.x, dy = after.y - before.y
            let bend = dx * (after.y + before.y - 2 * p.y) - dy * (after.x + before.x - 2 * p.x)
            let bank = (span > 230 ? 0.38 : 0.20) * dy / max(0.01, hypot(dx, dy)) + 0.13 * tanh(bend * 0.20)
            let collapse = ease(join + 0.57 * (end - join), end, t)
            let scale = (0.91 + 0.12 * ease(start, join, t)) * (1 - 0.976 * collapse)
            let turn = 0.89 + 0.11 * cos(tilt + 2.2 * (t - start) + 1.2 * collapse)
            let visibility = ease(start, start + 0.18, t) * (1 - ease(end - 0.105, end, t))
            return (p, bank, turn, scale, light * visibility)
        }
    }

    private struct Seed {
        private var value: UInt64 = 0x7DF2_81AB_C53E_903D

        mutating func next() -> Double {
            value ^= value >> 12
            value ^= value << 25
            value ^= value >> 27
            return Double((value &* 0x2545_F491_4F6C_DD1D) >> 11) / 9_007_199_254_740_992
        }
    }

    private final class Storage {
        private var context: CGContext?
        private var output: [UInt32] = []
        private var icon: CGImage?
        private var iconTile: CGImage?

        func surface(_ width: Int, _ height: Int) -> CGContext? {
            if let context, context.width == width && context.height == height { return context }
            context = DitheredSky.context(width, height)
            context?.scaleBy(x: 1 / cell, y: 1 / cell)
            output = context == nil ? [] : Array(repeating: 0, count: width * height)
            return context
        }

        func smallIcon(_ image: CGImage) -> CGImage {
            if icon === image, let iconTile { return iconTile }
            let side = Int(ceil(iconSize / cell))
            guard let ctx = DitheredSky.context(side, side) else { return image }
            ctx.interpolationQuality = .high
            ctx.image(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            icon = image
            iconTile = ctx.makeImage()
            return iconTile ?? image
        }

        func quantize(_ width: Int, _ height: Int, ink: Int = 255, over: Bool = false) {
            guard let context, let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return }
            let stride = context.bytesPerRow
            output.withUnsafeMutableBufferPointer { output in
                thresholds.withUnsafeBufferPointer { thresholds in
                    for y in 0..<height {
                        let input = pixels + y * stride
                        let row = output.baseAddress! + y * width
                        let bayer = thresholds.baseAddress! + (y & 7) * 8
                        for x in 0..<width {
                            let p = x * 4
                            let r = input[p], g = input[p + 1], b = input[p + 2]
                            let level = max(r, g, b)
                            if level > bayer[x & 7] {
                                let red = UInt32(Int(r) * ink / Int(level))
                                let green = UInt32(Int(g) * ink / Int(level))
                                let blue = UInt32(Int(b) * ink / Int(level))
                                row[x] = (red | green << 8 | blue << 16 | UInt32(ink) << 24).littleEndian
                            } else if !over {
                                row[x] = 0
                            }
                        }
                    }
                }
            }
        }

        func image(_ width: Int, _ height: Int) -> CGImage? {
            // A frame must own its pixels after the next tick reuses the buffer.
            let data = output.withUnsafeBytes { bytes in
                CFDataCreate(nil, bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count)
            }
            guard let data, let provider = CGDataProvider(data: data) else { return nil }
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                           space: space, bitmapInfo: CGBitmapInfo(rawValue: rgba), provider: provider,
                           decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
    }

    private static func context(_ width: Int, _ height: Int) -> CGContext? {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: space, bitmapInfo: rgba)
        ctx?.translateBy(x: 0, y: CGFloat(height))
        ctx?.scaleBy(x: 1, y: -1)
        ctx?.interpolationQuality = .low
        return ctx
    }

    private static func color(_ rgb: Int, _ alpha: Double = 1, shade: Double = 1) -> CGColor {
        CGColor(srgbRed: Double(rgb >> 16 & 255) / 255 * shade, green: Double(rgb >> 8 & 255) / 255 * shade,
                blue: Double(rgb & 255) / 255 * shade, alpha: alpha)
    }

    private static func gradient(_ stops: [(Int, Double)], at locations: [CGFloat]? = nil) -> CGGradient {
        CGGradient(colorsSpace: space, colors: stops.map { color($0.0, $0.1) } as CFArray, locations: locations)!
    }

    private static func radialTile(_ gradient: CGGradient) -> CGImage {
        let ctx = context(192, 192)!
        let center = CGPoint(x: 96, y: 96)
        ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: 96, options: [])
        return ctx.makeImage()!
    }

    private static func sprite(_ kind: Int, ink: Int, distant: Bool = false) -> CGImage {
        let ctx = context(96, 96)!
        ctx.scaleBy(x: 2, y: 2)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        let edge = color(0x000102)
        let accent = color(ink)

        func face(_ shape: CGPath, _ light: Double, _ dark: Double, rim: Double = 2.4) {
            if rim > 0 {
                ctx.addPath(shape)
                ctx.setStrokeColor(edge)
                ctx.setLineWidth(rim)
                ctx.strokePath()
            }
            ctx.saved {
                ctx.addPath(shape)
                ctx.clip()
                let shades = [light, light, 0.72 * light + 0.28 * dark, dark].map { color(ink, shade: $0) }
                let paint = CGGradient(colorsSpace: space, colors: shades as CFArray, locations: [0, 0.31, 0.57, 1])!
                ctx.drawLinearGradient(paint, start: CGPoint(x: 11, y: 8), end: CGPoint(x: 43, y: 41),
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
        }

        func round(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ radius: Double) -> CGPath {
            CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: radius, cornerHeight: radius, transform: nil)
        }

        func line(_ points: CGPoint..., color: CGColor, width: Double) {
            ctx.addLines(between: points)
            ctx.setStrokeColor(color)
            ctx.setLineWidth(width)
            ctx.strokePath()
        }

        func fill(_ shape: CGPath, _ ink: CGColor) {
            ctx.addPath(shape)
            ctx.setFillColor(ink)
            ctx.fillPath()
        }

        switch kind {
        case 0, 3:
            let back = CGMutablePath()
            back.move(to: CGPoint(x: 4, y: 34))
            back.addLine(to: CGPoint(x: 4, y: 11))
            back.addQuadCurve(to: CGPoint(x: 8, y: 7), control: CGPoint(x: 4, y: 7))
            back.addLine(to: CGPoint(x: 19, y: 7))
            back.addLine(to: CGPoint(x: 24, y: 12))
            back.addLine(to: CGPoint(x: 39, y: 12))
            back.addQuadCurve(to: CGPoint(x: 42, y: 16), control: CGPoint(x: 42, y: 12))
            back.addLine(to: CGPoint(x: 42, y: 35))
            back.closeSubpath()
            face(back, distant ? 0.75 : 0.40, 0.19)
            if kind == 3 {
                let sheet = round(24, 11, 13, 15, 1.4)
                fill(sheet, edge)
                fill(round(25, 10, 11, 15, 1.2), color(ink, shade: 0.82))
            }
            line(CGPoint(x: 6, y: 12), CGPoint(x: 7, y: 9), CGPoint(x: 18, y: 9), color: color(ink, shade: 0.68), width: 1.35)

            let front = CGMutablePath()
            front.move(to: CGPoint(x: 4, y: 20))
            front.addQuadCurve(to: CGPoint(x: 8, y: 16), control: CGPoint(x: 4, y: 16))
            front.addLine(to: CGPoint(x: 42, y: 16))
            front.addQuadCurve(to: CGPoint(x: 45, y: 20), control: CGPoint(x: 46, y: 16))
            front.addLine(to: CGPoint(x: 42, y: 36))
            front.addQuadCurve(to: CGPoint(x: 37, y: 41), control: CGPoint(x: 41, y: 41))
            front.addLine(to: CGPoint(x: 9, y: 41))
            front.addQuadCurve(to: CGPoint(x: 5, y: 37), control: CGPoint(x: 5, y: 41))
            front.closeSubpath()
            face(front, 1, distant ? 0.60 : 0.23)
            line(CGPoint(x: 7, y: 23), CGPoint(x: 7, y: 20), CGPoint(x: 9, y: 18), CGPoint(x: 42, y: 18), color: accent, width: 1.8)

        case 1:
            let paper = CGMutablePath()
            paper.addLines(between: [CGPoint(x: 9, y: 4), CGPoint(x: 29, y: 4), CGPoint(x: 40, y: 15),
                                     CGPoint(x: 40, y: 44), CGPoint(x: 9, y: 44)])
            paper.closeSubpath()
            face(paper, 1, distant ? 0.62 : 0.31)
            let fold = CGMutablePath()
            fold.addLines(between: [CGPoint(x: 27, y: 5), CGPoint(x: 39, y: 17), CGPoint(x: 27, y: 17)])
            fold.closeSubpath()
            fill(fold, edge)
            let triangle = CGMutablePath()
            triangle.addLines(between: [CGPoint(x: 30, y: 5), CGPoint(x: 39, y: 14), CGPoint(x: 30, y: 14)])
            triangle.closeSubpath()
            fill(triangle, accent)
            line(CGPoint(x: 11, y: 20), CGPoint(x: 11, y: 6), CGPoint(x: 25, y: 6), color: accent, width: 1.7)
            let lengths = distant ? [17.0] : [19.0, 20, 15, 11]
            for (row, length) in lengths.enumerated() {
                let y = 21 + Double(row) * 5.9
                line(CGPoint(x: 15, y: y), CGPoint(x: 15 + length, y: y), color: edge, width: 3.1)
            }

        default:
            face(round(3, 8, 42, 33, 2.7), 1, distant ? 0.78 : 0.66)
            let window = round(7, 12, 34, 24, 1.1)
            ctx.saved {
                ctx.addPath(window)
                ctx.clip()
                fill(window, color(ink, shade: 0.11))
                if !distant {
                    ctx.setFillColor(accent)
                    ctx.fillEllipse(in: CGRect(x: 30, y: 15, width: 7, height: 7))
                }
                let hills = CGMutablePath()
                hills.move(to: CGPoint(x: 6, y: 33))
                hills.addQuadCurve(to: CGPoint(x: 17, y: 23), control: CGPoint(x: 13, y: 22))
                hills.addQuadCurve(to: CGPoint(x: 28, y: 31), control: CGPoint(x: 19, y: 23))
                hills.addQuadCurve(to: CGPoint(x: 42, y: 25), control: CGPoint(x: 37, y: 25))
                hills.addLine(to: CGPoint(x: 42, y: 38))
                hills.addLine(to: CGPoint(x: 6, y: 38))
                hills.closeSubpath()
                face(hills, 0.99, distant ? 0.65 : 0.46, rim: 0)
                if !distant {
                    ctx.setFillColor(color(ink, shade: 0.24))
                    ctx.move(to: CGPoint(x: 7, y: 41))
                    ctx.addQuadCurve(to: CGPoint(x: 42, y: 31), control: CGPoint(x: 24, y: 29))
                    ctx.addLine(to: CGPoint(x: 42, y: 41))
                    ctx.closePath()
                    ctx.fillPath()
                }
            }
            line(CGPoint(x: 5, y: 36), CGPoint(x: 5, y: 11), CGPoint(x: 7, y: 10), CGPoint(x: 42, y: 10),
                 color: accent, width: 1.65)
            line(CGPoint(x: 7, y: 38), CGPoint(x: 41, y: 38), color: color(ink, shade: 0.93), width: 1.8)
        }
        return ctx.makeImage()!
    }
}

private func ease(_ low: Double, _ high: Double, _ value: Double) -> Double {
    let u = min(1, max(0, (value - low) / (high - low)))
    return u * u * (3 - 2 * u)
}

private extension CGContext {
    func saved(_ draw: () -> Void) {
        saveGState()
        draw()
        restoreGState()
    }

    func image(_ image: CGImage, in rect: CGRect) {
        saved {
            translateBy(x: rect.minX, y: rect.maxY)
            scaleBy(x: 1, y: -1)
            draw(image, in: CGRect(origin: .zero, size: rect.size))
        }
    }
}
