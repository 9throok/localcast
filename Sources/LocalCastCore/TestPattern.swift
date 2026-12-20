import CoreGraphics
import CoreText
import CoreVideo
import Foundation

/// Colour bars, a box sweeping back and forth (to show smoothness), a border (to show
/// whether the TV crops the edges) and a running clock and frame counter. For the first
/// 100 ms of every second the box turns white, in step with `TestTone`'s beep, so you can
/// see whether sound and picture line up.
public final class TestPattern {
    public let width: Int
    public let height: Int
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let bars: [CGColor] = [
        (0.75, 0.75, 0.75), (0.75, 0.75, 0), (0, 0.75, 0.75), (0, 0.75, 0),
        (0.75, 0, 0.75), (0.75, 0, 0), (0, 0, 0.75),
    ].map { CGColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 1) }

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    /// Draws into a 32-bit BGRA pixel buffer.
    public func draw(into pixelBuffer: CVPixelBuffer, frame: Int, elapsed: Double, caption: String) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer),
              let context = CGContext(data: base, width: CVPixelBufferGetWidth(pixelBuffer),
                                      height: CVPixelBufferGetHeight(pixelBuffer), bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer), space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }

        let w = CGFloat(width)
        let h = CGFloat(height)
        let barHeight = h * 0.62
        let panelHeight = h - barHeight // Core Graphics puts y = 0 at the bottom

        let barWidth = w / CGFloat(bars.count)
        for (index, color) in bars.enumerated() {
            context.setFillColor(color)
            context.fill(CGRect(x: CGFloat(index) * barWidth, y: panelHeight, width: barWidth + 1, height: barHeight))
        }
        context.setFillColor(CGColor(gray: 0.08, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: w, height: panelHeight))

        // A box crossing the bars and back every 4 seconds.
        let box = barHeight * 0.32
        let phase = CGFloat(elapsed.truncatingRemainder(dividingBy: 4) / 4)
        let x = (w - box) * (phase < 0.5 ? phase * 2 : 2 - phase * 2)
        let boxRect = CGRect(x: x, y: panelHeight + (barHeight - box) / 2, width: box, height: box)
        let flash = elapsed.truncatingRemainder(dividingBy: 1) < TestTone.beepDuration
        context.setFillColor(CGColor(gray: flash ? 1 : 0, alpha: 1))
        context.fill(boxRect)
        context.setStrokeColor(CGColor(gray: 1, alpha: 1))
        context.setLineWidth(max(2, h / 200))
        context.stroke(boxRect.insetBy(dx: 1, dy: 1))

        // A 2-pixel border: if any side is missing on the TV, the TV is cropping the picture.
        context.setStrokeColor(CGColor(srgbRed: 1, green: 0.2, blue: 0.2, alpha: 1))
        context.setLineWidth(2)
        context.stroke(CGRect(x: 1, y: 1, width: w - 2, height: h - 2))

        let margin = panelHeight * 0.18
        drawText("LocalCast test pattern", font: "Helvetica-Bold", size: panelHeight * 0.24,
                 at: CGPoint(x: margin, y: panelHeight * 0.56), in: context)
        let minutes = Int(elapsed) / 60
        let seconds = elapsed - Double(minutes * 60)
        drawText(String(format: "%@   %02d:%04.1f   frame %d", caption as NSString, minutes, seconds, frame),
                 font: "Menlo-Bold", size: panelHeight * 0.15, at: CGPoint(x: margin, y: panelHeight * 0.2), in: context)
    }

    private func drawText(_ text: String, font name: String, size: CGFloat, at point: CGPoint, in context: CGContext) {
        let font = CTFontCreateWithName(name as CFString, size, nil)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ])
        context.textPosition = point
        CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
    }
}

/// A 1 kHz beep for the first 100 ms of every second, matching `TestPattern`'s flash.
public enum TestTone {
    public static let beepDuration = 0.1
    public static let frequency = 1_000.0

    /// Interleaved stereo samples `first..<first + count` (counted from the start of the cast).
    public static func samples(from first: UInt64, count: Int, sampleRate: Int = 48_000) -> [Float] {
        var out = [Float](repeating: 0, count: count * 2)
        let beepSamples = UInt64(beepDuration * Double(sampleRate))
        for i in 0..<count {
            let index = first + UInt64(i)
            guard index % UInt64(sampleRate) < beepSamples else { continue }
            let value = Float(0.3 * sin(2 * Double.pi * frequency * Double(index) / Double(sampleRate)))
            out[2 * i] = value
            out[2 * i + 1] = value
        }
        return out
    }
}
