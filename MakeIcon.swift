import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Everything is drawn in a 1024 x 1024 design space with a bottom-left origin,
// then scaled to whatever pixel size is being written.
let canvas: CGFloat = 1024

// Big Sur / Tahoe icon grid: an 824 x 824 body with a 90pt top margin and a
// 110pt bottom margin. The extra space at the bottom is where the shadow goes.
let body = CGRect(x: 100, y: 110, width: 824, height: 824)
let bodyCenter = CGPoint(x: body.midX, y: body.midY)

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: srgb, components: [r, g, b, a])!
}

func white(_ a: CGFloat) -> CGColor { rgba(1, 1, 1, a) }
func black(_ a: CGFloat) -> CGColor { rgba(0, 0, 0, a) }

/// A superellipse. macOS and iOS corners are continuous curves, not the circular
/// arcs that CGPath(roundedRect:) produces, so a plain rounded rect looks wrong
/// next to system icons. n = 5 is a close match to Apple's shape.
func squircle(in rect: CGRect, n: CGFloat = 5, steps: Int = 1440) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2, b = rect.height / 2
    let exponent = 2 / n
    for step in 0...steps {
        let t = CGFloat(step) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = rect.midX + copysign(pow(abs(c), exponent), c) * a
        let y = rect.midY + copysign(pow(abs(s), exponent), s) * b
        if step == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
    }
    path.closeSubpath()
    return path
}

func linearGradient(_ stops: [(CGColor, CGFloat)]) -> CGGradient {
    CGGradient(
        colorsSpace: srgb,
        colors: stops.map { $0.0 } as CFArray,
        locations: stops.map { $0.1 }
    )!
}

func draw(into context: CGContext, pixels: CGFloat) {
    let scale = pixels / canvas
    context.scaleBy(x: scale, y: scale)
    context.setAllowsAntialiasing(true)
    context.interpolationQuality = .high

    let shape = squircle(in: body)

    // 1. The body, with the shadow it casts onto the Dock or Finder background.
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: black(0.30))
    context.addPath(shape)
    context.setFillColor(rgba(0.96, 0.27, 0.25))
    context.fillPath()
    context.restoreGState()

    // Everything from here on stays inside the body outline.
    context.saveGState()
    context.addPath(shape)
    context.clip()

    // 2. The base colour, warm amber at the top falling to deep crimson.
    context.drawLinearGradient(
        linearGradient([
            (rgba(1.00, 0.66, 0.26), 0.0),
            (rgba(0.97, 0.32, 0.24), 0.52),
            (rgba(0.69, 0.06, 0.32), 1.0),
        ]),
        start: CGPoint(x: body.midX, y: body.maxY),
        end: CGPoint(x: body.midX, y: body.minY),
        options: []
    )

    // 3. Liquid Glass sheen: one soft light source above and to the left, a
    //    bright band along the top edge, and a shaded foot at the bottom.
    let sheen = CGGradient(
        colorsSpace: srgb,
        colors: [white(0.34), white(0.10), white(0.0)] as CFArray,
        locations: [0.0, 0.45, 1.0]
    )!
    context.drawRadialGradient(
        sheen,
        startCenter: CGPoint(x: body.minX + 240, y: body.maxY - 130), startRadius: 0,
        endCenter: CGPoint(x: body.minX + 240, y: body.maxY - 130), endRadius: 660,
        options: [.drawsAfterEndLocation]
    )
    context.drawLinearGradient(
        linearGradient([(white(0.34), 0.0), (white(0.0), 1.0)]),
        start: CGPoint(x: body.midX, y: body.maxY),
        end: CGPoint(x: body.midX, y: body.maxY - 300),
        options: []
    )
    context.drawLinearGradient(
        linearGradient([(black(0.20), 0.0), (black(0.0), 1.0)]),
        start: CGPoint(x: body.midX, y: body.minY),
        end: CGPoint(x: body.midX, y: body.minY + 280),
        options: []
    )

    // 4. The lit glass edge.
    context.addPath(squircle(in: body.insetBy(dx: 3, dy: 3)))
    context.setStrokeColor(white(0.22))
    context.setLineWidth(6)
    context.strokePath()

    // A brighter arc along the top edge, where the light lands.
    context.saveGState()
    context.clip(to: CGRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2))
    context.addPath(squircle(in: body.insetBy(dx: 3, dy: 3)))
    context.setStrokeColor(white(0.40))
    context.setLineWidth(7)
    context.strokePath()
    context.restoreGState()
    context.restoreGState()

    // 5. The record mark, floating just above the glass.
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -8), blur: 22, color: black(0.28))
    context.setFillColor(white(1.0))

    if pixels >= 64 {
        // Ring plus dot. Below 64 px the ring is under two pixels wide and turns
        // to mush, so the small sizes get the dot on its own instead.
        let ringRadius: CGFloat = 266
        let ringWidth: CGFloat = 50
        context.setStrokeColor(white(0.95))
        context.setLineWidth(ringWidth)
        context.addEllipse(in: CGRect(
            x: bodyCenter.x - ringRadius, y: bodyCenter.y - ringRadius,
            width: ringRadius * 2, height: ringRadius * 2
        ))
        context.strokePath()

        let dot: CGFloat = 150
        context.addEllipse(in: CGRect(
            x: bodyCenter.x - dot, y: bodyCenter.y - dot,
            width: dot * 2, height: dot * 2
        ))
        context.fillPath()
    } else {
        let dot: CGFloat = 205
        context.addEllipse(in: CGRect(
            x: bodyCenter.x - dot, y: bodyCenter.y - dot,
            width: dot * 2, height: dot * 2
        ))
        context.fillPath()
    }
    context.restoreGState()
}

func writeIcon(pixels: Int, to url: URL) {
    guard let context = CGContext(
        data: nil, width: pixels, height: pixels,
        bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { fatalError("could not make a \(pixels) px context") }

    draw(into: context, pixels: CGFloat(pixels))

    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil
          )
    else { fatalError("could not encode \(url.lastPathComponent)") }

    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("could not write \(url.path)") }
    print("wrote \(url.lastPathComponent) (\(pixels) px)")
}

// MARK: - Entry point

let outputDirectory = URL(fileURLWithPath: CommandLine.arguments[1])

// name -> pixel size, matching the ten entries in the asset catalog.
let files: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

for (name, pixels) in files {
    writeIcon(pixels: pixels, to: outputDirectory.appendingPathComponent("\(name).png"))
}
