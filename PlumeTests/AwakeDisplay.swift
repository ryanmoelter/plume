import CoreGraphics
import Testing

/// Fails the test when the display is asleep, which stops ghostty from creating a surface.
func requireAwakeDisplay(sourceLocation: SourceLocation = #_sourceLocation) throws {
    try #require(
        CGDisplayIsAsleep(CGMainDisplayID()) == 0,
        "ghostty can't create a surface while the display is asleep",
        sourceLocation: sourceLocation
    )
}
