import CoreGraphics

nonisolated enum SimulatorTouchPoint {
    /// Converts a natural-orientation device pixel, as `DeviceCoordinateMapper.devicePoint` maps a
    /// view point, to the 0–1 point `SimulatorHIDClient.touch` takes. Nil for an empty device size.
    static func normalized(_ devicePoint: CGPoint, deviceSize: CGSize) -> CGPoint? {
        guard deviceSize.width > 0, deviceSize.height > 0 else { return nil }
        return CGPoint(
            x: min(max(devicePoint.x / deviceSize.width, 0), 1),
            y: min(max(devicePoint.y / deviceSize.height, 0), 1))
    }
}
