import CoreGraphics
import CoreText
import FlowMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The contact sheet: one cell per case, grouped, bordered by status.
///
/// Cell: Flow's frame (left), the reference and the per-pixel ΔE heat map (right), then the title, the three badges
/// (support, parse, render), the pipeline, and what went wrong.
enum Sheet {
    static let renderBox = CGSize(width: 320, height: 180)
    static let sideWidth: CGFloat = 160
    static let border: CGFloat = 4
    static let padding: CGFloat = 8
    static let textHeight: CGFloat = 72
    static let gap: CGFloat = 14
    static let margin: CGFloat = 28
    static let cellSize = CGSize(
        width: 2 * (border + padding) + renderBox.width + 6 + sideWidth,
        height: 2 * (border + padding) + renderBox.height + 6 + textHeight
    )

    struct Header {
        var title: String
        var lines: [String]
    }

    static func color(_ status: Status) -> CGColor {
        switch status {
        case .pass: rgb(0x2E, 0xA0, 0x43)
        case .warn: rgb(0xD2, 0x99, 0x22)
        case .fail, .regression: rgb(0xF8, 0x51, 0x49)
        case .unsupported: rgb(0x6E, 0x76, 0x81)
        case .fixture: rgb(0xA3, 0x71, 0xF7)
        case .approximated: rgb(0x2B, 0xB3, 0xA8)
        }
    }

    static func color(_ level: Level) -> CGColor {
        switch level {
        case .pass: color(Status.pass)
        case .warn: color(Status.warn)
        case .fail: color(Status.fail)
        case .skip: color(Status.unsupported)
        }
    }

    static let blue = rgb(0x38, 0x8B, 0xFD)
    static let background = rgb(0x1C, 0x1D, 0x20)
    static let cellBackground = rgb(0x26, 0x28, 0x2C)
    static let text = rgb(0xE6, 0xE8, 0xEB)
    static let dimText = rgb(0x9A, 0xA1, 0xAA)

    static func rgb(_ red: Int, _ green: Int, _ blue: Int, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: alpha)
    }

    // MARK: Layout

    static func draw(_ evaluations: [Evaluation], header: Header, columns: Int) -> CGImage? {
        let groups = Group.allCases.compactMap { group -> (Group, [Evaluation])? in
            let members = evaluations.filter { $0.group == group }
            return members.isEmpty ? nil : (group, members)
        }
        let width = 2 * margin + CGFloat(columns) * cellSize.width + CGFloat(columns - 1) * gap
        let headerHeight: CGFloat = 40 + CGFloat(header.lines.count) * 18 + 64
        var height = margin + headerHeight
        for (_, members) in groups {
            let rows = (members.count + columns - 1) / columns
            height += 40 + CGFloat(rows) * (cellSize.height + gap)
        }
        height += margin
        guard let canvas = Canvas(width: Int(width), height: Int(height)) else { return nil }
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height), background)

        var y = margin
        canvas.text(header.title, at: CGPoint(x: margin, y: y), font: font(26, bold: true), color: text)
        y += 40
        for line in header.lines {
            canvas.text(line, at: CGPoint(x: margin, y: y), font: font(13), color: dimText)
            y += 18
        }
        y += 10
        drawLegend(canvas, evaluations: evaluations, at: CGPoint(x: margin, y: y), width: width - 2 * margin)
        y += 54

        for (group, members) in groups {
            canvas.text(group.rawValue, at: CGPoint(x: margin, y: y + 8), font: font(18, bold: true), color: text)
            y += 40
            for (index, evaluation) in members.enumerated() {
                let origin = CGPoint(
                    x: margin + CGFloat(index % columns) * (cellSize.width + gap),
                    y: y + CGFloat(index / columns) * (cellSize.height + gap)
                )
                drawCell(canvas, evaluation, at: origin)
            }
            y += CGFloat((members.count + columns - 1) / columns) * (cellSize.height + gap)
        }
        return canvas.image()
    }

    private static func drawLegend(_ canvas: Canvas, evaluations: [Evaluation], at origin: CGPoint, width _: CGFloat) {
        let entries: [(Status, String)] = [
            (.pass, "通過"), (.warn, "渲染有偏差"), (.fail, "解析或渲染錯誤"), (.regression, "文件說支援卻無法播放"),
            (.unsupported, "不支援（符合文件）"), (.fixture, "測試影片本身不符，未評判"), (.approximated, "依文件近似色彩"),
        ]
        var x = origin.x
        for (status, label) in entries {
            let count = evaluations.filter { $0.status == status }.count
            let chip = CGRect(x: x, y: origin.y, width: 14, height: 14)
            canvas.fill(chip, color(status))
            let title = "\(status.rawValue) \(count)  \(label)"
            x += 20 + canvas.text(title, at: CGPoint(x: x + 20, y: origin.y - 1), font: font(13, bold: true), color: text) + 22
        }
        let undocumented = evaluations.filter(\.undocumented).count
        canvas.fill(CGRect(x: x, y: origin.y, width: 14, height: 14), blue)
        canvas.text("undocumented \(undocumented)  文件說不支援但可播放", at: CGPoint(x: x + 20, y: origin.y - 1), font: font(13, bold: true), color: text)
        let badges = "徽章：SUPPORT 能否開啟並解碼 · PARSE 解析出的格式與色彩（含預設值補齊後）是否等於編碼時的設定 · "
            + "RENDER 色塊與參考的 CIEDE2000（≤ \(Int(Thresholds.pass)) 通過、≤ \(Int(Thresholds.warn)) 偏差）與幀號。"
            + "右側上為參考、下為逐像素 ΔE（黑 0 → 黃 ≥ 10）"
        canvas.text(badges, at: CGPoint(x: origin.x, y: origin.y + 26), font: font(13), color: dimText)
    }

    private static func drawCell(_ canvas: Canvas, _ evaluation: Evaluation, at origin: CGPoint) {
        let frame = CGRect(origin: origin, size: cellSize)
        canvas.fill(frame, cellBackground)
        let statusColor = color(evaluation.status)
        canvas.stroke(frame.insetBy(dx: border / 2, dy: border / 2), statusColor, width: border, dashed: evaluation.status == .unsupported)

        let inner = CGPoint(x: origin.x + border + padding, y: origin.y + border + padding)
        let render = CGRect(origin: inner, size: renderBox)
        let referenceRect = CGRect(x: render.maxX + 6, y: inner.y, width: sideWidth, height: renderBox.height / 2 - 2)
        let heatRect = CGRect(x: render.maxX + 6, y: inner.y + renderBox.height / 2 + 2, width: sideWidth, height: renderBox.height / 2 - 2)

        let reference = makeImage(evaluation.reference)
        if let flow = evaluation.flow.flatMap(makeImage) {
            canvas.draw(flow, in: render)
        } else {
            if let reference { canvas.draw(reference, in: render, alpha: 0.18) }
            canvas.hatch(render, color: rgb(0xFF, 0xFF, 0xFF, 0.08))
            let label = evaluation.status == .fixture ? "FIXTURE" : evaluation.supported ? "NO FRAME" : "UNSUPPORTED"
            let labelFont = font(22, bold: true)
            let labelWidth = canvas.measure(label, font: labelFont)
            canvas.text(label, at: CGPoint(x: render.midX - labelWidth / 2, y: render.midY - 14), font: labelFont, color: statusColor)
        }
        if let reference { canvas.draw(reference, in: referenceRect) }
        canvas.caption("reference", in: referenceRect)
        if let heat = evaluation.heat, let image = heatImage(heat, size: evaluation.reference.size) {
            canvas.draw(image, in: heatRect)
            canvas.caption("ΔE", in: heatRect)
        } else {
            canvas.fill(heatRect, rgb(0, 0, 0, 0.3))
        }

        var y = render.maxY + 8
        let x = inner.x
        let textWidth = cellSize.width - 2 * (border + padding)
        canvas.text(evaluation.title, at: CGPoint(x: x, y: y), font: font(14, bold: true), color: text, maxWidth: textWidth - 110)
        let id = evaluation.id
        let idWidth = canvas.measure(id, font: mono(11))
        canvas.text(id, at: CGPoint(x: x + textWidth - idWidth, y: y + 2), font: mono(11), color: dimText)
        y += 20

        drawBadges(canvas, evaluation, at: CGPoint(x: x, y: y))
        y += 22

        let info = evaluation.pipeline ?? evaluation.color
        canvas.text(info, at: CGPoint(x: x, y: y), font: mono(10.5), color: dimText, maxWidth: textWidth)
        y += 15
        let detail = evaluation.problems.joined(separator: "; ")
        let detailColor = evaluation.status == .unsupported ? dimText : statusColor
        canvas.text(
            detail.isEmpty ? evaluation.color : detail,
            at: CGPoint(x: x, y: y),
            font: mono(10.5),
            color: detail.isEmpty ? dimText : detailColor,
            maxWidth: textWidth
        )
    }

    /// Support, parse, and render, left to right.
    private static func drawBadges(_ canvas: Canvas, _ evaluation: Evaluation, at origin: CGPoint) {
        var badgeX = origin.x
        let support: (String, CGColor) = if !evaluation.fixtureProblems.isEmpty, !evaluation.supported {
            ("SUPPORT ?", color(Status.fixture))
        } else if evaluation.supported {
            (evaluation.undocumented ? "SUPPORT ✓ undocumented" : "SUPPORT ✓", evaluation.undocumented ? blue : color(Status.pass))
        } else {
            (
                evaluation.expectation == .hardware ? "SUPPORT ✗ hardware" : "SUPPORT ✗",
                evaluation.status == .regression ? color(Status.regression) : color(Level.skip)
            )
        }
        badgeX += canvas.badge(support.0, at: CGPoint(x: badgeX, y: origin.y), color: support.1) + 6
        badgeX += canvas.badge("PARSE \(symbol(evaluation.parse.level))", at: CGPoint(x: badgeX, y: origin.y), color: color(evaluation.parse.level)) + 6
        var renderLabel = "RENDER \(symbol(evaluation.render.level))"
        if let metrics = evaluation.metrics { renderLabel += String(format: " ΔE %.1f · %.0f dB · #%d", metrics.maxDeltaE, metrics.psnr, metrics.frame) }
        _ = canvas.badge(renderLabel, at: CGPoint(x: badgeX, y: origin.y), color: color(evaluation.render.level))
    }

    private static func symbol(_ level: Level) -> String {
        switch level {
        case .pass: "✓"
        case .warn: "!"
        case .fail: "✗"
        case .skip: "–"
        }
    }

    static func font(_ size: CGFloat, bold: Bool = false) -> CTFont {
        let base = CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system, size, nil)
        return base ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
    }

    static func mono(_ size: CGFloat) -> CTFont {
        CTFontCreateWithName("Menlo" as CFString, size, nil)
    }

    // MARK: Images

    static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

    /// Display P3, SDR white at 1, brighter clipped.
    static func makeImage(_ light: LightImage) -> CGImage? {
        var bytes = [UInt8](repeating: 255, count: light.pixels.count * 4)
        for (index, xyz) in light.pixels.enumerated() {
            let signal = ColorMath.displayP3(xyz)
            bytes[index * 4] = UInt8((signal.x * 255).rounded())
            bytes[index * 4 + 1] = UInt8((signal.y * 255).rounded())
            bytes[index * 4 + 2] = UInt8((signal.z * 255).rounded())
        }
        return image(bytes, size: light.size)
    }

    /// Per-pixel ΔE: black at 0, purple, orange, yellow at 10 and above.
    static func heatImage(_ heat: [Double], size: PixelSize) -> CGImage? {
        let stops: [SIMD3<Double>] = [[0, 0, 0], [0.34, 0.06, 0.42], [0.85, 0.27, 0.27], [0.99, 0.65, 0.04], [0.99, 1, 0.64]]
        var bytes = [UInt8](repeating: 255, count: heat.count * 4)
        for (index, value) in heat.enumerated() {
            let position = min(max(value / 10, 0), 1) * Double(stops.count - 1)
            let lower = min(Int(position), stops.count - 2)
            let color = stops[lower] + (stops[lower + 1] - stops[lower]) * (position - Double(lower))
            bytes[index * 4] = UInt8((color.x * 255).rounded())
            bytes[index * 4 + 1] = UInt8((color.y * 255).rounded())
            bytes[index * 4 + 2] = UInt8((color.z * 255).rounded())
        }
        return image(bytes, size: size)
    }

    private static func image(_ bytes: [UInt8], size: PixelSize) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: size.width, height: size.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size.width * 4,
            space: displayP3, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw FormatMatrixError("cannot write \(url.path(percentEncoded: false))")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw FormatMatrixError("cannot write \(url.path(percentEncoded: false))") }
    }
}

/// A Display P3 bitmap with top-left coordinates.
final class Canvas {
    private let context: CGContext
    private let height: CGFloat

    init?(width: Int, height: Int) {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: Sheet.displayP3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        self.context = context
        self.height = CGFloat(height)
        context.interpolationQuality = .high
    }

    private func flip(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
    }

    func image() -> CGImage? { context.makeImage() }

    func fill(_ rect: CGRect, _ color: CGColor) {
        context.setFillColor(color)
        context.fill(flip(rect))
    }

    func stroke(_ rect: CGRect, _ color: CGColor, width: CGFloat, dashed: Bool = false) {
        context.saveGState()
        context.setStrokeColor(color)
        context.setLineWidth(width)
        if dashed { context.setLineDash(phase: 0, lengths: [10, 6]) }
        context.stroke(flip(rect))
        context.restoreGState()
    }

    func draw(_ image: CGImage, in rect: CGRect, alpha: CGFloat = 1) {
        context.saveGState()
        context.setAlpha(alpha)
        context.draw(image, in: flip(rect))
        context.restoreGState()
    }

    func hatch(_ rect: CGRect, color: CGColor) {
        context.saveGState()
        context.clip(to: flip(rect))
        context.setStrokeColor(color)
        context.setLineWidth(6)
        let flipped = flip(rect)
        var x = flipped.minX - flipped.height
        while x < flipped.maxX {
            context.move(to: CGPoint(x: x, y: flipped.minY))
            context.addLine(to: CGPoint(x: x + flipped.height, y: flipped.maxY))
            x += 18
        }
        context.strokePath()
        context.restoreGState()
    }

    private func line(_ string: String, font: CTFont, color: CGColor) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
    }

    func measure(_ string: String, font: CTFont) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(line(string, font: font, color: Sheet.text), nil, nil, nil))
    }

    /// Draws with the top of the line at `point`; returns the width drawn.
    @discardableResult
    func text(_ string: String, at point: CGPoint, font: CTFont, color: CGColor, maxWidth: CGFloat? = nil) -> CGFloat {
        var drawn = line(string, font: font, color: color)
        if let maxWidth, CTLineGetTypographicBounds(drawn, nil, nil, nil) > maxWidth {
            let ellipsis = line("…", font: font, color: color)
            drawn = CTLineCreateTruncatedLine(drawn, Double(maxWidth), .end, ellipsis) ?? drawn
        }
        context.saveGState()
        context.textPosition = CGPoint(x: point.x, y: height - point.y - CTFontGetAscent(font))
        CTLineDraw(drawn, context)
        context.restoreGState()
        return CGFloat(CTLineGetTypographicBounds(drawn, nil, nil, nil))
    }

    /// A filled rounded label; returns its width.
    func badge(_ string: String, at point: CGPoint, color: CGColor) -> CGFloat {
        let font = Sheet.font(11, bold: true)
        let width = measure(string, font: font) + 12
        let rect = flip(CGRect(x: point.x, y: point.y, width: width, height: 17))
        context.saveGState()
        context.setFillColor(color)
        context.addPath(CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil))
        context.fillPath()
        context.restoreGState()
        text(string, at: CGPoint(x: point.x + 6, y: point.y + 2), font: font, color: Sheet.rgb(0xFF, 0xFF, 0xFF))
        return width
    }

    func caption(_ string: String, in rect: CGRect) {
        let font = Sheet.font(10, bold: true)
        let width = measure(string, font: font) + 8
        fill(CGRect(x: rect.minX, y: rect.minY, width: width, height: 14), Sheet.rgb(0, 0, 0, 0.6))
        text(string, at: CGPoint(x: rect.minX + 4, y: rect.minY + 1), font: font, color: Sheet.text)
    }
}

struct FormatMatrixError: Error, CustomStringConvertible {
    var description: String

    init(_ description: String) {
        self.description = description
    }
}
