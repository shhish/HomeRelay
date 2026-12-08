import Foundation
import Testing
@testable import HomeRelayCore

@Suite struct ChangeAttributionTests {
    private let start = ContinuousClock.now

    @Test func homeRelayWinsAndCopiesRequestContext() {
        var matcher = ChangeAttribution()
        matcher.replaceAutomations([automation()])
        _ = observe(&matcher, type: "motion", value: .bool(true), actuator: false)
        matcher.recordRequest(UUID(), characteristic: "C-on", value: .bool(true), by: "controller", cause: "rule:hall", at: start)

        let confirmed = observe(&matcher, at: .seconds(2), origin: "poll")
        #expect(confirmed.via == .homerelay)
        #expect(confirmed.by == "controller")
        #expect(confirmed.cause == "rule:hall")
        #expect(confirmed.attributedAutomation == nil)
        #expect(observe(&matcher, at: .seconds(10)).via == .homerelay)
        #expect(observe(&matcher, at: .milliseconds(10_001)).via == .outside)
    }

    @Test func discardingOneRequestKeepsOtherRequestsForThatCharacteristic() {
        var matcher = ChangeAttribution()
        let failed = UUID()
        matcher.recordRequest(UUID(), characteristic: "C-on", value: .bool(true), by: "first", cause: nil, at: start)
        for characteristic in ["C-on", "C-brightness"] {
            matcher.recordRequest(failed, characteristic: characteristic, value: .bool(true), by: "failed", cause: nil, at: start)
        }
        matcher.discardRequest(failed)
        #expect(observe(&matcher).by == "first")
        #expect(observe(&matcher, type: "brightness").via == .outside)
    }

    @Test func actionNeedsAMatchingRecentTriggerAndTarget() {
        var matcher = ChangeAttribution()
        matcher.replaceAutomations([automation()])
        #expect(observe(&matcher).via == .outside)
        _ = observe(&matcher, type: "motion", value: .bool(false), actuator: false)
        #expect(observe(&matcher).via == .outside)
        let trigger = observe(&matcher, type: "motion", actuator: false)
        #expect(trigger.via == nil)
        #expect(observe(&matcher, value: .bool(false), at: .seconds(1)).via == .outside)
        #expect(observe(&matcher, type: "brightness", at: .seconds(1)).via == .outside)

        let action = observe(&matcher, at: .seconds(5))
        #expect(action.via == .automation)
        #expect(action.attributedAutomation == .init(id: "AUTO-1", name: "Hall motion lights"))
        #expect(action.by == nil)
        #expect(observe(&matcher, at: .milliseconds(5_001)).via == .outside)
    }

    @Test func disablingAnAutomationDiscardsPendingMatches() {
        var matcher = ChangeAttribution()
        matcher.replaceAutomations([automation()])
        _ = observe(&matcher, type: "motion", actuator: false)
        matcher.replaceAutomations([automation(enabled: false)])
        #expect(observe(&matcher, at: .seconds(1)).via == .outside)
        _ = observe(&matcher, type: "motion", actuator: false, at: .seconds(1))
        matcher.replaceAutomations([automation()])
        #expect(observe(&matcher, at: .seconds(2)).via == .outside)
    }

    @Test func samplesHaveNoAttributionAndDoNotTriggerAutomations() {
        var matcher = ChangeAttribution()
        matcher.replaceAutomations([automation()])
        #expect(observe(&matcher, type: "motion", actuator: false, origin: "sample").via == nil)
        #expect(observe(&matcher, origin: "sample").via == nil)
        #expect(observe(&matcher, type: "currentTemperature", value: .double(21), actuator: false).via == nil)
        #expect(observe(&matcher).via == .outside)
    }

    @Test func automationNameStringAndAttributionObjectBothRoundTrip() throws {
        let events = [
            HomeEvent(type: "automation", automationId: "AUTO-1", automation: "Hall motion lights", enabled: true),
            HomeEvent(type: "characteristic", origin: "poll", via: .automation,
                      attributedAutomation: .init(id: "AUTO-1", name: "Hall motion lights")),
        ]
        let data = try JSONEncoder().encode(events)
        #expect(try JSONDecoder().decode([HomeEvent].self, from: data) == events)
        let wire = try JSONDecoder().decode([[String: JSONValue]].self, from: data)
        #expect(wire[0]["automation"] == .string("Hall motion lights"))
        #expect(wire[1]["automation"] == .object(["id": .string("AUTO-1"), "name": .string("Hall motion lights")]))
    }

    private func observe(
        _ matcher: inout ChangeAttribution, type: String = "on", value: JSONValue = .bool(true), actuator: Bool = true,
        at elapsed: Duration = .zero, origin: String = "notification"
    ) -> HomeEvent {
        var event = HomeEvent(type: "characteristic", characteristicId: "C-\(type)", characteristic: type, value: value, origin: origin)
        matcher.attribute(&event, isActuator: actuator, at: start + elapsed)
        return event
    }

    private func automation(enabled: Bool = true) -> AutomationDTO {
        func characteristic(_ type: String) -> AutomationCharacteristicDTO {
            AutomationCharacteristicDTO(id: "C-\(type)", type: type, label: type, serviceId: nil, accessoryId: nil, accessory: nil, room: nil)
        }
        return AutomationDTO(id: "AUTO-1", name: "Hall motion lights", home: "Home", enabled: enabled, kind: .event,
                             actionSets: [.init(id: "SET-1", name: "Lights", type: "triggerOwned", actions: [
                                .init(type: .characteristicWrite, characteristic: characteristic("on"), targetValue: .bool(true)),
                             ])], events: [.init(type: .characteristic, characteristic: characteristic("motion"), triggerValue: .bool(true))])
    }
}
