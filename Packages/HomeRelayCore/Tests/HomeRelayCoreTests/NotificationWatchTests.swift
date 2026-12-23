import Foundation
import Testing
@testable import HomeRelayCore

@Suite struct NotificationWatchTests {
    private let start = ContinuousClock.now
    private let sensor = UUID()

    // #expect can't call a mutating method itself.
    private func expect(
        _ watch: inout NotificationWatch, _ id: UUID, at now: ContinuousClock.Instant, renews: Bool,
        location: SourceLocation = #_sourceLocation
    ) {
        let result = watch.polledChange(id, at: now)
        #expect(result == renews, sourceLocation: location)
    }

    @Test func renewsWhenAQuietSensorChanges() {
        var watch = NotificationWatch()
        watch.notified(sensor, at: start)
        expect(&watch, sensor, at: start + .seconds(1_800), renews: true)
    }

    @Test func ignoresARereadThatBeatALiveSensor() {
        var watch = NotificationWatch()
        watch.notified(sensor, at: start)
        expect(&watch, sensor, at: start + .seconds(60), renews: false)
    }

    @Test func aSensorThatNeverNotifiesRenewsAtMostHourly() {
        var watch = NotificationWatch()
        expect(&watch, sensor, at: start, renews: true)
        expect(&watch, UUID(), at: start + .seconds(3_599), renews: false)
        expect(&watch, sensor, at: start + .seconds(3_600), renews: true)
    }
}
