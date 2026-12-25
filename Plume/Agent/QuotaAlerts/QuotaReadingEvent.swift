import Foundation

/// What a quota store tells `QuotaWatchCoordinator`, never for a reading
/// restored at launch.
enum QuotaReadingEvent: Equatable {
    /// Readings arrived, or a driver injected them. The store dates each one
    /// it took with this date.
    case recorded(at: Date)
    /// The real readings are back in place of injected ones.
    case injectionEnded
}
