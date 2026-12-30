import CoreGraphics
import Foundation

struct DitheredSky {
    static let cell: CGFloat = 3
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
    private let horizon = gradient([(0x2F9BBD, 0), (0x2F9BBD, 0.24), (0x2F9BBD, 0.07), (0x2F9BBD, 0)])
    private let reveal = gradient([(0xFFFFFF, 1), (0xFFFFFF, 0)])
    private let trailInk = [color(0x2F9BBD), color(0xBFE6F0), color(0xFF6A3D)]

    init() {
        var seed = Seed()
        flock = (0..<84).map { Flight($0, seed: &seed) }
        sprites = [0x2F9BBD, 0xBFE6F0, 0xFF6A3D].map { ink in
            (0..<3).map { Self.sprite($0, ink: ink) }
        }
    }

    func frame(at time: Double, size: CGSize, icon: CGImage) -> CGImage? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let width = Int(ceil(size.width / Self.cell)), height = Int(ceil(size.height / Self.cell))
        guard let ctx = storage.surface(width, height) else { return nil }
        let sky = CGSize(width: size.width / Self.cell, height: size.height / Self.cell)
        let center = CGPoint(x: sky.width / 2, y: sky.height * Self.iconHeight)
        let t = time.isFinite ? max(0, time) : 0

        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        if t < 2.55 { drawHorizon(ctx, t, sky) }
        if t >= 3.55 { drawDrift(ctx, t, sky) }
        if t > 3.20 && t < Self.settled {
            drawLanding(ctx, t, center, icon: storage.smallIcon(icon))
        }
        if t < 3.61 {
            drawFlock(ctx, t, sky, center)
        }
        return storage.dither(width, height)
    }

    private func drawHorizon(_ ctx: CGContext, _ t: Double, _ size: CGSize) {
        let opacity = ease(0.03, 0.55, t) * (1 - ease(1.25, 2.55, t))
        let y = size.height * (1.04 - 0.27 * ease(0.04, 0.88, t))
        let w = size.width
        ctx.saved {
            ctx.setAlpha(opacity)
            let band = CGMutablePath()
            band.move(to: CGPoint(x: -10, y: y + 34))
            band.addCurve(to: CGPoint(x: w + 10, y: y + 34), control1: CGPoint(x: w * 0.38, y: y - 57),
                          control2: CGPoint(x: w * 0.58, y: y - 39))
            band.addCurve(to: CGPoint(x: -10, y: y + 60), control1: CGPoint(x: w * 0.61, y: y - 8),
                          control2: CGPoint(x: w * 0.40, y: y - 25))
            band.closeSubpath()
            ctx.addPath(band)
            ctx.clip()
            ctx.drawLinearGradient(horizon, start: CGPoint(x: 0, y: y - 35), end: CGPoint(x: 0, y: y + 44), options: [])
        }
    }

    private func drawFlock(_ ctx: CGContext, _ t: Double, _ size: CGSize, _ center: CGPoint) {
        for flight in flock where t >= flight.start && t < flight.end {
            let pose = flight.pose(t, size, center)
            let span = flight.span * pose.scale
            guard pose.point.x > -span, pose.point.x < size.width + span,
                  pose.point.y > -span, pose.point.y < size.height + span else { continue }
            if t > flight.join {
                let tail = ease(0, 0.18, t - flight.join) * pose.light
                ctx.setFillColor(trailInk[flight.ink])
                for step in (1...6).reversed() {
                    let p = flight.point(t - Double(step) * 0.022, size, center)
                    let radius = (0.43 + span * 0.025) * (1 - Double(step) * 0.083)
                    ctx.setAlpha(tail * (0.94 - Double(step) * 0.114))
                    ctx.fillEllipse(in: CGRect(x: p.x - radius, y: p.y - radius, width: 2 * radius, height: 2 * radius))
                }
            }
            draw(ctx, sprites[flight.ink][flight.kind], pose.point, span: span,
                 bank: pose.bank, turn: pose.turn, light: pose.light)
        }
        ctx.setAlpha(1)
    }

    private func drawLanding(_ ctx: CGContext, _ t: Double, _ center: CGPoint, icon: CGImage) {
        let pulse = min(1, max(0, (t - 3.38) / 0.97))
        let strength = ease(0, 0.11, pulse) * (1 - ease(0.18, 1, pulse))
        if strength > 0 {
            var seed = Seed()
            let radius = 4 + 143 * (1 - pow(1 - pulse, 1.78))
            for i in 0..<188 {
                let angle = (Double(i) + seed.next() * 0.66) * .pi / 94
                let r = radius + (seed.next() - 0.5) * (2 + 7 * pulse)
                let light = seed.next()
                let dot = (0.65 + 1.35 * light) * (1 - 0.37 * pulse)
                let ink = i % 13 == 0 ? 2 : 1
                ctx.setFillColor(trailInk[ink])
                ctx.setAlpha(strength * (0.16 + 0.65 * light) * (0.76 + 0.24 * cos(angle - 1.8)))
                let x = center.x + r * cos(angle) - dot / 2
                let y = center.y + r * sin(angle) * 0.70 - dot / 2
                ctx.fillEllipse(in: CGRect(x: x, y: y, width: dot, height: dot))
            }
        }

        let arrival = ease(3.20, 3.58, t) * (1 - ease(3.58, 3.86, t))
        if arrival > 0 {
            ctx.setFillColor(trailInk[1])
            for i in 0..<37 {
                let angle = Double(i) * 2.39996323
                let r = sqrt(Double(i)) * (0.54 + 0.55 * arrival)
                ctx.setAlpha(arrival * (0.65 - Double(i) * 0.013))
                ctx.fillEllipse(in: CGRect(x: center.x + cos(angle) * r - 0.6,
                                           y: center.y + sin(angle) * r - 0.6, width: 1.2, height: 1.2))
            }
        }
        ctx.setAlpha(1)

        guard t > 3.42 else { return }
        let span = Self.iconSize / Self.cell
        let box = CGRect(x: center.x - span / 2, y: center.y - span / 2, width: span, height: span)
        let radius = 7 + 48 * ease(3.42, 4.01, t)
        ctx.saved {
            ctx.clip(to: box)
            ctx.setAlpha(ease(3.42, 3.68, t) * (1 - ease(4.22, Self.settled, t)))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.image(icon, in: box)
            ctx.setBlendMode(.destinationIn)
            ctx.drawRadialGradient(reveal, startCenter: center, startRadius: max(0, radius - 14),
                                   endCenter: center, endRadius: radius, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            ctx.endTransparencyLayer()
        }
    }

    private func drawDrift(_ ctx: CGContext, _ t: Double, _ size: CGSize) {
        let light = ease(3.55, Self.settled, t)
        for i in 0..<15 {
            let flight = flock[i]
            let lane = Double(i) / 14
            let angle = t * (0.09 + flight.turn * 0.03) + flight.angle
            let x = size.width * (0.04 + 0.92 * lane + 0.057 * cos(angle))
            let y = size.height * (0.13 + 0.38 * abs(sin(flight.angle)) + 0.079 * sin(angle))
            let fleck = i % 4 == 0 ? 0.12 : 0
            draw(ctx, sprites[0][flight.kind], CGPoint(x: x, y: y), span: 5 + flight.span * 0.52,
                 bank: 0.27 * cos(angle), turn: 0.79 + 0.19 * cos(angle * 0.8),
                 light: light * (0.16 + fleck + 0.11 * sin(flight.angle)) * (1 - 0.92 * ease(0.39, 0.57, y / size.height)))
        }
    }

    private func draw(_ ctx: CGContext, _ image: CGImage, _ point: CGPoint, span: Double, bank: Double, turn: Double, light: Double) {
        ctx.saved {
            ctx.translateBy(x: point.x, y: point.y)
            ctx.rotate(by: bank)
            ctx.setAlpha(light)
            let width = span * turn
            ctx.image(image, in: CGRect(x: -width / 2, y: -span / 2, width: width, height: span))
        }
    }

    private struct Flight {
        let kind, ink: Int
        let start, join, end, angle, turn, bend, entry, radius, span, light, tilt, inward, laneOffset: Double

        init(_ index: Int, seed: inout Seed) {
            let depth = index < 32 ? 0 : (index < 64 ? 1 : 2)
            kind = (index + Int(seed.next() * 3)) % 3
            ink = index % 8 == 3 ? 2 : (depth == 0 ? 0 : 1)
            start = 0.26 + seed.next() * (depth == 2 ? 1.24 : 1.08)
            join = 2.21 + seed.next() * 0.48
            end = 3.16 + seed.next() * 0.43
            angle = Double(index) * 2.39996323 + (seed.next() - 0.5) * 0.45
            turn = 0.70 + seed.next() * 1.35
            bend = (seed.next() - 0.5) * 0.83
            let x = cos(angle), y = sin(angle)
            entry = 1.14 * min(0.5 / (0.63 * abs(x)), (y < 0 ? 0.38 : 0.62) / (0.91 * abs(y)))
            radius = entry * (0.17 + seed.next() * 0.54)
            span = [6.8, 15.0, 28.0][depth] + seed.next() * [4, 11, 13][depth]
            light = [0.35, 0.66, 0.94][depth] * (0.8 + seed.next() * 0.2)
            tilt = seed.next() * 2 * .pi
            inward = 0.32 + 0.16 * (0.5 + 0.5 * cos(tilt))
            let offset = angle + turn - Self.spiral(join, radius)
            laneOffset = offset - offset.remainder(dividingBy: 2 * .pi) + 0.43 * sin(tilt)
        }

        private static func spiral(_ t: Double, _ r: Double) -> Double { 4.5 * (t - 2.3) - 2.6 * log(0.073 + r) }

        func point(_ t: Double, _ size: CGSize, _ center: CGPoint) -> CGPoint {
            let duration = join - start
            let r, a: Double
            if t <= join {
                let u = (t - start) / duration
                let arc = sin(.pi * u)
                let slope = inward * radius * duration / ((entry - radius) * (end - join))
                r = entry + (radius - entry) * u * (0.28 + u * (2.44 - slope + u * (slope - 1.72)))
                a = angle + turn * u * (0.47 + 0.53 * u) + bend * arc * arc
            } else {
                // Both derivatives at the join come from the incoming curve.
                let durationInSpiral = end - join
                let u = min(1, (t - join) / durationInSpiral)
                r = max(0, radius * (1 - u * (inward + (1 - inward) * u * u)))
                let loose = angle + turn + 1.53 * turn / duration * (t - join) + (3.4 + tilt * 0.23) * u * u
                let lane = Self.spiral(t, r) + laneOffset
                a = loose + (lane - loose) * 0.86 * ease(0, 0.78, u)
            }
            return CGPoint(x: center.x + size.width * 0.63 * r * cos(a),
                           y: center.y + size.height * 0.91 * r * sin(a))
        }

        func pose(_ t: Double, _ size: CGSize, _ center: CGPoint) -> (point: CGPoint, bank: Double, turn: Double, scale: Double, light: Double) {
            let p = point(t, size, center)
            let before = point(t - 0.018, size, center), after = point(t + 0.018, size, center)
            let dx = after.x - before.x, dy = after.y - before.y
            let bend = dx * (after.y + before.y - 2 * p.y) - dy * (after.x + before.x - 2 * p.x)
            let bank = 0.38 * dy / max(0.01, hypot(dx, dy)) + 0.19 * tanh(bend * 5)
            let collapse = ease(join, end, t)
            let scale = (0.74 + 0.29 * ease(start, join, t)) * (1 - 0.95 * collapse)
            let turn = 0.73 + 0.27 * cos(tilt + 2.5 * (t - start) + 1.7 * collapse)
            return (p, bank, turn, scale, light * (1 - ease(end - 0.11, end, t)))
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
        private var output: [UInt8] = []
        private var icon: CGImage?
        private var iconTile: CGImage?

        func surface(_ width: Int, _ height: Int) -> CGContext? {
            if let context, context.width == width && context.height == height { return context }
            context = DitheredSky.context(width, height)
            output = context == nil ? [] : Array(repeating: 0, count: width * height * 4)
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

        func dither(_ width: Int, _ height: Int) -> CGImage? {
            guard let pixels = context?.data?.assumingMemoryBound(to: UInt8.self), let context else { return nil }
            let stride = context.bytesPerRow
            let data = output.withUnsafeMutableBufferPointer { output in
                thresholds.withUnsafeBufferPointer { thresholds in
                    for y in 0..<height {
                        let input = pixels + y * stride
                        let row = output.baseAddress! + y * width * 4
                        let bayer = thresholds.baseAddress! + (y & 7) * 8
                        for x in 0..<width {
                            let p = x * 4
                            let r = input[p], g = input[p + 1], b = input[p + 2]
                            let level = max(r, g, b)
                            if level > bayer[x & 7] {
                                row[p] = UInt8(Int(r) * 255 / Int(level))
                                row[p + 1] = UInt8(Int(g) * 255 / Int(level))
                                row[p + 2] = UInt8(Int(b) * 255 / Int(level))
                                row[p + 3] = 255
                            } else {
                                row[p] = 0
                                row[p + 1] = 0
                                row[p + 2] = 0
                                row[p + 3] = 0
                            }
                        }
                    }
                }
                // A frame must own its pixels after the next tick reuses the buffer.
                return CFDataCreate(nil, output.baseAddress, output.count)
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

    private static func gradient(_ stops: [(Int, Double)]) -> CGGradient {
        CGGradient(colorsSpace: space, colors: stops.map { color($0.0, $0.1) } as CFArray, locations: nil)!
    }

    private static func sprite(_ kind: Int, ink: Int) -> CGImage {
        let ctx = context(96, 96)!
        ctx.scaleBy(x: 2, y: 2)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        let edge = color(0x000102)
        let accent = color(ink)

        func face(_ shape: CGPath, _ light: Double, _ dark: Double, edgeWidth: Double = 2.3) {
            if edgeWidth > 0 {
                ctx.addPath(shape)
                ctx.setStrokeColor(edge)
                ctx.setLineWidth(edgeWidth)
                ctx.strokePath()
            }
            ctx.saved {
                ctx.addPath(shape)
                ctx.clip()
                let paint = CGGradient(colorsSpace: space,
                                       colors: [color(ink, shade: light), color(ink, shade: dark)] as CFArray, locations: nil)!
                ctx.drawLinearGradient(paint, start: CGPoint(x: 9, y: 7), end: CGPoint(x: 30, y: 40),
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

        switch kind {
        case 0:
            let back = CGMutablePath()
            back.move(to: CGPoint(x: 5, y: 35))
            back.addLine(to: CGPoint(x: 4, y: 12))
            back.addQuadCurve(to: CGPoint(x: 8, y: 8), control: CGPoint(x: 4, y: 8))
            back.addLine(to: CGPoint(x: 19, y: 8))
            back.addLine(to: CGPoint(x: 23, y: 12))
            back.addLine(to: CGPoint(x: 39, y: 12))
            back.addQuadCurve(to: CGPoint(x: 42, y: 16), control: CGPoint(x: 42, y: 12))
            back.addLine(to: CGPoint(x: 42, y: 35))
            back.closeSubpath()
            face(back, 0.84, 0.22)
            line(CGPoint(x: 7, y: 12), CGPoint(x: 8, y: 10), CGPoint(x: 18, y: 10), color: accent, width: 1.1)

            let front = CGMutablePath()
            front.move(to: CGPoint(x: 5, y: 18))
            front.addQuadCurve(to: CGPoint(x: 8, y: 15), control: CGPoint(x: 5, y: 15))
            front.addLine(to: CGPoint(x: 43, y: 15))
            front.addQuadCurve(to: CGPoint(x: 45, y: 18), control: CGPoint(x: 46, y: 15))
            front.addLine(to: CGPoint(x: 41, y: 36))
            front.addQuadCurve(to: CGPoint(x: 37, y: 40), control: CGPoint(x: 40, y: 40))
            front.addLine(to: CGPoint(x: 9, y: 40))
            front.addQuadCurve(to: CGPoint(x: 6, y: 37), control: CGPoint(x: 6, y: 40))
            front.closeSubpath()
            face(front, 1, 0.36)
            line(CGPoint(x: 8, y: 17), CGPoint(x: 42, y: 17), color: accent, width: 1.5)

        case 1:
            let paper = CGMutablePath()
            paper.addLines(between: [CGPoint(x: 10, y: 4), CGPoint(x: 30, y: 4), CGPoint(x: 39, y: 13),
                                     CGPoint(x: 39, y: 44), CGPoint(x: 10, y: 44)])
            paper.closeSubpath()
            face(paper, 1, 0.46)
            line(CGPoint(x: 30, y: 6), CGPoint(x: 30, y: 14), CGPoint(x: 37, y: 14), color: color(ink, shade: 0.30), width: 1.6)
            line(CGPoint(x: 31, y: 6), CGPoint(x: 37, y: 12), CGPoint(x: 31, y: 12), color: accent, width: 1.2)
            line(CGPoint(x: 12, y: 6), CGPoint(x: 28, y: 6), color: accent, width: 1.3)
            for (row, length) in [10.0, 20, 17, 20, 12].enumerated() {
                let y = 16 + Double(row) * 5.2
                line(CGPoint(x: 14, y: y), CGPoint(x: 14 + length, y: y), color: color(ink, shade: 0.11), width: 1.7)
            }

        default:
            face(round(3, 8, 42, 32, 2.7), 1, 0.49)
            ctx.saved {
                let window = round(6, 11, 36, 24, 1.2)
                ctx.addPath(window)
                ctx.clip()
                face(window, 0.61, 0.13, edgeWidth: 0)
                ctx.setFillColor(accent)
                ctx.fillEllipse(in: CGRect(x: 30, y: 14, width: 6, height: 6))
                let hills = CGMutablePath()
                hills.move(to: CGPoint(x: 6, y: 30))
                hills.addQuadCurve(to: CGPoint(x: 24, y: 27), control: CGPoint(x: 15, y: 14))
                hills.addQuadCurve(to: CGPoint(x: 42, y: 25), control: CGPoint(x: 31, y: 34))
                hills.addLine(to: CGPoint(x: 42, y: 36))
                hills.addLine(to: CGPoint(x: 6, y: 36))
                hills.closeSubpath()
                face(hills, 0.93, 0.38, edgeWidth: 1.7)
                ctx.setFillColor(color(ink, shade: 0.24))
                ctx.move(to: CGPoint(x: 6, y: 33))
                ctx.addQuadCurve(to: CGPoint(x: 42, y: 31), control: CGPoint(x: 23, y: 27))
                ctx.addLine(to: CGPoint(x: 42, y: 36))
                ctx.addLine(to: CGPoint(x: 6, y: 36))
                ctx.closePath()
                ctx.fillPath()
            }
            line(CGPoint(x: 6, y: 9.5), CGPoint(x: 42, y: 9.5), color: accent, width: 1.2)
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
