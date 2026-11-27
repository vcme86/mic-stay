#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation
import QuartzCore

// Generates Apple HIG compliant Graphite Matte macOS AppIcon assets (1024x1024 master with an
// 824x824 continuous-curvature squircle and 100px transparent margin) and compiles Resources/AppIcon.icns via actool.

enum IconGeneratorError: LocalizedError {
    case bitmapCreationFailed
    case pngEncodingFailed
    case toolFailed(tool: String, status: Int32, stderr: String)
    case icnsMissing

    var errorDescription: String? {
        switch self {
        case .bitmapCreationFailed:
            return "Failed to allocate bitmap context"
        case .pngEncodingFailed:
            return "Failed to encode PNG output"
        case let .toolFailed(tool, status, stderr):
            return "\(tool) exited with status \(status): \(stderr)"
        case .icnsMissing:
            return "actool did not produce AppIcon.icns"
        }
    }
}

private func renderIcon(pixelSize: Int, outputURL: URL) throws {
    let size = CGFloat(pixelSize)
    let scale = size / 1024.0
    let inset: CGFloat = 100
    let boxSize: CGFloat = 824
    let cornerRadius: CGFloat = 185.4

    let rootLayer = CALayer()
    rootLayer.frame = CGRect(x: 0, y: 0, width: size, height: size)
    rootLayer.isGeometryFlipped = true

    let cardContainer = CALayer()
    cardContainer.frame = CGRect(
        x: inset * scale,
        y: inset * scale,
        width: boxSize * scale,
        height: boxSize * scale
    )
    cardContainer.shadowColor = NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 1.0).cgColor
    cardContainer.shadowOpacity = 0.34
    cardContainer.shadowOffset = CGSize(width: 0, height: -12 * scale)
    cardContainer.shadowRadius = 22 * scale

    // Matte graphite dark gradient background.
    let bgLayer = CAGradientLayer()
    bgLayer.frame = cardContainer.bounds
    bgLayer.cornerRadius = cornerRadius * scale
    bgLayer.cornerCurve = .continuous
    bgLayer.masksToBounds = true
    bgLayer.colors = [
        NSColor(srgbRed: 0.173, green: 0.184, blue: 0.212, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.133, green: 0.145, blue: 0.169, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.094, green: 0.102, blue: 0.122, alpha: 1.0).cgColor
    ]
    bgLayer.locations = [0.0, 0.55, 1.0]
    bgLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
    bgLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
    cardContainer.addSublayer(bgLayer)

    // Subtle crisp inner edge rim so dark squircle separates cleanly in Dark Mode Docks.
    let rimLayer = CALayer()
    rimLayer.frame = bgLayer.bounds
    rimLayer.cornerRadius = cornerRadius * scale
    rimLayer.cornerCurve = .continuous
    rimLayer.borderWidth = max(1.0, 2.2 * scale)
    rimLayer.borderColor = NSColor(white: 1.0, alpha: 0.14).cgColor
    bgLayer.addSublayer(rimLayer)

    let artDelegate = ArtLayerDelegate(cardScale: scale)
    let artLayer = CALayer()
    artLayer.frame = bgLayer.bounds
    artLayer.contentsScale = 1.0
    artLayer.delegate = artDelegate
    artLayer.setNeedsDisplay()
    bgLayer.addSublayer(artLayer)

    rootLayer.addSublayer(cardContainer)

    guard let outRep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw IconGeneratorError.bitmapCreationFailed
    }
    outRep.size = NSSize(width: size, height: size)

    guard let outCtx = NSGraphicsContext(bitmapImageRep: outRep)?.cgContext else {
        throw IconGeneratorError.bitmapCreationFailed
    }
    outCtx.translateBy(x: 0, y: size)
    outCtx.scaleBy(x: 1, y: -1)
    rootLayer.render(in: outCtx)

    guard let pngData = outRep.representation(using: .png, properties: [:]) else {
        throw IconGeneratorError.pngEncodingFailed
    }
    try pngData.write(to: outputURL)
}

private final class ArtLayerDelegate: NSObject, CALayerDelegate {
    private let cardScale: CGFloat

    init(cardScale: CGFloat) {
        self.cardScale = cardScale
    }

    func draw(_ layer: CALayer, in ctx: CGContext) {
        ctx.saveGState()
        ctx.scaleBy(x: cardScale, y: cardScale)

        let cx: CGFloat = 412
        let capsuleCenterY: CGFloat = 342

        func drawWaveArc(radius: CGFloat, angleDeg: CGFloat, lineWidth: CGFloat, alpha: CGFloat) {
            let rad = angleDeg * .pi / 180.0
            ctx.setStrokeColor(NSColor(white: 1.0, alpha: alpha).cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)

            ctx.beginPath()
            ctx.addArc(
                center: CGPoint(x: cx, y: capsuleCenterY),
                radius: radius,
                startAngle: -rad,
                endAngle: rad,
                clockwise: false
            )
            ctx.strokePath()

            ctx.beginPath()
            ctx.addArc(
                center: CGPoint(x: cx, y: capsuleCenterY),
                radius: radius,
                startAngle: .pi - rad,
                endAngle: .pi + rad,
                clockwise: false
            )
            ctx.strokePath()
        }

        drawWaveArc(radius: 190, angleDeg: 32, lineWidth: 26, alpha: 0.50)
        drawWaveArc(radius: 256, angleDeg: 28, lineWidth: 26, alpha: 0.24)

        // Group the microphone strokes in a transparency layer so junctions cast no internal seams.
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: 8),
            blur: 18,
            color: NSColor(white: 0.0, alpha: 0.36).cgColor
        )
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)

        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(34)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        let cradleCenterY: CGFloat = 386
        let cradleRadius: CGFloat = 114
        ctx.beginPath()
        ctx.addArc(
            center: CGPoint(x: cx, y: cradleCenterY),
            radius: cradleRadius,
            startAngle: 0,
            endAngle: .pi,
            clockwise: false
        )
        ctx.strokePath()

        let stemTopY = cradleCenterY + cradleRadius
        let stemBottomY: CGFloat = 594
        ctx.beginPath()
        ctx.move(to: CGPoint(x: cx, y: stemTopY))
        ctx.addLine(to: CGPoint(x: cx, y: stemBottomY))
        ctx.strokePath()

        ctx.beginPath()
        ctx.move(to: CGPoint(x: cx - 82, y: stemBottomY))
        ctx.addLine(to: CGPoint(x: cx + 82, y: stemBottomY))
        ctx.strokePath()

        let capW: CGFloat = 128
        let capH: CGFloat = 224
        let capRect = CGRect(x: cx - capW / 2, y: 230, width: capW, height: capH)
        let capPath = CGPath(roundedRect: capRect, cornerWidth: capW / 2, cornerHeight: capW / 2, transform: nil)
        ctx.addPath(capPath)
        ctx.fillPath()

        ctx.saveGState()
        ctx.addPath(capPath)
        ctx.clip()
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let gradColors = [
            NSColor(white: 1.0, alpha: 1.0).cgColor,
            NSColor(srgbRed: 0.918, green: 0.929, blue: 0.949, alpha: 1.0).cgColor
        ] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: cx, y: capRect.minY),
                end: CGPoint(x: cx, y: capRect.maxY),
                options: []
            )
        }
        ctx.restoreGState()

        ctx.endTransparencyLayer()
        ctx.restoreGState()
        ctx.restoreGState()
    }
}

private func runActool(arguments: [String]) throws {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    proc.arguments = ["actool"] + arguments
    let stderrPipe = Pipe()
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = stderrPipe
    try proc.run()
    proc.waitUntilExit()
    if proc.terminationStatus != 0 {
        let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let stderr = String(data: data, encoding: .utf8) ?? ""
        throw IconGeneratorError.toolFailed(tool: "xcrun actool", status: proc.terminationStatus, stderr: stderr)
    }
}

let scriptURL = URL(fileURLWithPath: #filePath)
let rootURL = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let resourcesURL = rootURL.appendingPathComponent("Resources", isDirectory: true)
try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)

let tempWorkDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("micstay-icon-\(UUID().uuidString)", isDirectory: true)
let xcassetsURL = tempWorkDir.appendingPathComponent("Assets.xcassets", isDirectory: true)
let appIconSetURL = xcassetsURL.appendingPathComponent("AppIcon.appiconset", isDirectory: true)
try FileManager.default.createDirectory(at: appIconSetURL, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tempWorkDir) }

let slots: [(name: String, point: Int, scale: Int)] = [
    ("icon_16x16.png", 16, 1),
    ("icon_16x16@2x.png", 16, 2),
    ("icon_32x32.png", 32, 1),
    ("icon_32x32@2x.png", 32, 2),
    ("icon_128x128.png", 128, 1),
    ("icon_128x128@2x.png", 128, 2),
    ("icon_256x256.png", 256, 1),
    ("icon_256x256@2x.png", 256, 2),
    ("icon_512x512.png", 512, 1),
    ("icon_512x512@2x.png", 512, 2)
]

for slot in slots {
    let px = slot.point * slot.scale
    try renderIcon(
        pixelSize: px,
        outputURL: appIconSetURL.appendingPathComponent(slot.name)
    )
}

let contents: [String: Any] = [
    "images": slots.map { slot in
        [
            "filename": slot.name,
            "idiom": "mac",
            "scale": "\(slot.scale)x",
            "size": "\(slot.point)x\(slot.point)"
        ]
    },
    "info": ["author": "xcode", "version": 1]
]
let contentsJSON = try JSONSerialization.data(withJSONObject: contents)
try contentsJSON.write(
    to: appIconSetURL.appendingPathComponent("Contents.json"),
    options: .atomic
)

let compiledOutURL = tempWorkDir.appendingPathComponent("compiled", isDirectory: true)
let partialPlistURL = tempWorkDir.appendingPathComponent("partial.plist")
try FileManager.default.createDirectory(at: compiledOutURL, withIntermediateDirectories: true)

try runActool(arguments: [
    "--compile", compiledOutURL.path,
    "--platform", "macosx",
    "--minimum-deployment-target", "13.0",
    "--app-icon", "AppIcon",
    "--output-partial-info-plist", partialPlistURL.path,
    xcassetsURL.path
])

let compiledICNS = compiledOutURL.appendingPathComponent("AppIcon.icns")
guard FileManager.default.fileExists(atPath: compiledICNS.path) else {
    throw IconGeneratorError.icnsMissing
}

let icnsOutputURL = resourcesURL.appendingPathComponent("AppIcon.icns")
if FileManager.default.fileExists(atPath: icnsOutputURL.path) {
    try FileManager.default.removeItem(at: icnsOutputURL)
}
try FileManager.default.copyItem(at: compiledICNS, to: icnsOutputURL)
print("Generated AppIcon.icns at \(icnsOutputURL.path)")
