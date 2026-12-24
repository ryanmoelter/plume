import CoreGraphics

nonisolated enum DeviceRotation: Sendable, Equatable, CaseIterable {
    case portrait
    case landscape
    case reversePortrait
    case reverseLandscape

    var isQuarterTurn: Bool { self == .landscape || self == .reverseLandscape }

    /// `size` with its sides swapped for a quarter turn.
    func oriented(_ size: CGSize) -> CGSize {
        isQuarterTurn ? CGSize(width: size.height, height: size.width) : size
    }

    /// How far, in degrees, the device's own top turns clockwise on screen.
    var clockwiseDegrees: Int {
        switch self {
        case .portrait: 0
        case .landscape: 270
        case .reversePortrait: 180
        case .reverseLandscape: 90
        }
    }

    var clockwiseAngle: CGFloat { CGFloat(clockwiseDegrees) * .pi / 180 }

    /// What `plume devices rotate` prints.
    var orientationName: String {
        switch self {
        case .portrait: "portrait"
        case .landscape: "landscape"
        case .reversePortrait: "reverse-portrait"
        case .reverseLandscape: "reverse-landscape"
        }
    }

    /// The name for what the screen shows. A naturally wide device is `landscape` at `.portrait`, and
    /// Android calls its clockwise quarter turn `portrait`.
    func orientationName(naturalSize: CGSize?) -> String {
        guard let naturalSize, naturalSize.width > naturalSize.height else { return orientationName }
        return rotated(clockwise: false).orientationName
    }
}

nonisolated enum DeviceCoordinateMapper {
    static func fittedRect(imageSize: CGSize, in viewSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, viewSize.width > 0, viewSize.height > 0 else {
            return .zero
        }
        let scale = min(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: (viewSize.width - size.width) / 2,
            y: (viewSize.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }

    /// Touches are always in natural-orientation device pixels, while the frame arrives already rotated.
    static func devicePoint(
        for point: CGPoint,
        viewSize: CGSize,
        imageSize: CGSize,
        deviceSize: CGSize,
        rotation: DeviceRotation,
        clampOutside: Bool
    ) -> CGPoint? {
        let rect = fittedRect(imageSize: imageSize, in: viewSize)
        guard rect.width > 0, rect.height > 0, deviceSize.width > 0, deviceSize.height > 0 else { return nil }
        if !clampOutside {
            let inside = point.x >= rect.minX && point.x <= rect.maxX && point.y >= rect.minY && point.y <= rect.maxY
            if !inside { return nil }
        }

        let u = min(max((point.x - rect.minX) / rect.width, 0), 1)
        let v = min(max((point.y - rect.minY) / rect.height, 0), 1)

        let natural = naturalPoint(for: CGPoint(x: u, y: v), rotation: rotation)
        return CGPoint(
            x: min(max((natural.x * deviceSize.width).rounded(), 0), deviceSize.width - 1),
            y: min(max((natural.y * deviceSize.height).rounded(), 0), deviceSize.height - 1)
        )
    }

    /// Where a 0–1 point on a screen turned by `rotation` falls in natural orientation, also 0–1.
    static func naturalPoint(for point: CGPoint, rotation: DeviceRotation) -> CGPoint {
        switch rotation {
        case .portrait: point
        case .landscape: CGPoint(x: 1 - point.y, y: point.x)
        case .reverseLandscape: CGPoint(x: point.y, y: 1 - point.x)
        case .reversePortrait: CGPoint(x: 1 - point.x, y: 1 - point.y)
        }
    }
}
