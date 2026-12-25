import AppKit

enum ImageRotation {
    nonisolated static func normalized(_ degrees: Double?) -> Double {
        guard let degrees, degrees.isFinite else { return 0 }
        let angle = degrees.truncatingRemainder(dividingBy: 360)
        if angle > 180 { return angle - 360 }
        if angle <= -180 { return angle + 360 }
        return angle
    }

    static func bounds(of rect: NSRect, degrees: Double) -> NSRect {
        guard degrees != 0 else { return rect }
        return rect.applying(transform(around: rect, degrees: degrees))
    }

    static func contains(_ point: NSPoint, in rect: NSRect, degrees: Double) -> Bool {
        rect.contains(point.applying(transform(around: rect, degrees: -degrees)))
    }

    static func transform(around rect: NSRect, degrees: Double) -> CGAffineTransform {
        CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .rotated(by: degrees * .pi / 180)
            .translatedBy(x: -rect.midX, y: -rect.midY)
    }

    static func draw(_ image: NSImage, in rect: NSRect, degrees: Double) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.cgContext.concatenate(transform(around: rect, degrees: degrees))
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
    }

    static func fittedSize(
        _ size: CGSize, degrees: Double, paperSize: CGSize, captionHeight: (CGFloat) -> CGFloat
    ) -> CGSize {
        let rotated = bounds(of: CGRect(origin: .zero, size: size), degrees: degrees).size
        let fitted = FloatingImagePlacement.fittedSize(rotated, within: paperSize, captionHeight: captionHeight)
        let scale = rotated.width > 0 ? min(1, fitted.width / rotated.width) : 1
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    static func clampedOrigin(
        _ origin: CGPoint, size: CGSize, degrees: Double, paperSize: CGSize, captionHeight: CGFloat
    ) -> CGPoint {
        let bounds = bounds(of: CGRect(origin: origin, size: size), degrees: degrees)
        let clamped = FloatingImagePlacement.clampedOrigin(
            bounds.origin,
            imageSize: CGSize(width: bounds.width, height: bounds.height + captionHeight),
            paperSize: paperSize
        )
        return CGPoint(x: origin.x + clamped.x - bounds.minX, y: origin.y + clamped.y - bounds.minY)
    }
}
