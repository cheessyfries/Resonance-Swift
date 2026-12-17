import Foundation

/// Convenience overload so karaoke word timing can fall back to a duration when endTime is missing.
func max(_ lhs: Double?, _ rhs: Double) -> Double {
    Swift.max(lhs ?? rhs, rhs)
}
