import Foundation

/// Decides when notification registrations have silently died. HomeKit can keep
/// reporting them as enabled after a home hub restarts, while nothing arrives.
/// The sign is a sensor whose change only a re-read found, with no notification
/// from it for a while. Battery sensors are never re-read, so one dead sensor
/// is reason to renew every registration, not just its own.
public struct NotificationWatch {
    /// Sensors that report every change at once. Slow readings such as
    /// temperature, and actuators (HomeKit doesn't echo our own writes), are
    /// often first seen by a re-read and prove nothing.
    public static let sensorTypes: Set<String> = ["motion", "occupancy", "contact"]
    /// A re-read can beat a healthy notification by a moment, so a sensor that
    /// notified within this time still counts as alive.
    static let quietLimit: Duration = .seconds(1_800)
    /// A device that never notifies must not cause constant renewals.
    static let renewEvery: Duration = .seconds(3_600)

    private var lastNotified: [UUID: ContinuousClock.Instant] = [:]
    private var lastRenewal: ContinuousClock.Instant?

    public init() {}

    public mutating func notified(_ id: UUID, at now: ContinuousClock.Instant) {
        lastNotified[id] = now
    }

    /// Records a change found by re-reading. True when registrations should be renewed now.
    public mutating func polledChange(_ id: UUID, at now: ContinuousClock.Instant) -> Bool {
        if let last = lastNotified[id], now - last < Self.quietLimit { return false }
        if let last = lastRenewal, now - last < Self.renewEvery { return false }
        lastRenewal = now
        return true
    }
}
