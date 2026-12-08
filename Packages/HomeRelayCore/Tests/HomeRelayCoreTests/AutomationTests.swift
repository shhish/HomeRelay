import Foundation
import Testing
@testable import HomeRelayCore

@Suite(.serialized) struct AutomationRouteTests {
    private let path = "/api/v1/automations"

    @Test func readsAutomationsWithAReadToken() async throws {
        let server = try await TestServer()
        let (status, data) = try await server.request("GET", path, token: TestServer.read)
        #expect(status == 200)
        let automations = try JSONDecoder().decode([AutomationDTO].self, from: data)
        #expect(automations.map(\.id) == ["AUTO-1", "AUTO-2", "AUTO-3"])
        let motion = try #require(automations.first?.events?.first)
        #expect(motion.characteristic?.type == "motion")
        #expect(motion.characteristic?.accessoryId == "SENSOR-1")
        #expect(motion.triggerValue == .bool(true))
        #expect(automations.last?.events == [])
        #expect(try await server.request("GET", path, token: nil).0 == 401)
    }

    @Test func filtersByHomeAndEnabledState() async throws {
        let server = try await TestServer()
        let (activeStatus, active) = try await server.request("GET", path + "?enabled=true", token: TestServer.read)
        #expect(activeStatus == 200)
        #expect(try JSONDecoder().decode([AutomationDTO].self, from: active).map(\.id) == ["AUTO-1"])

        let (disabledStatus, disabled) = try await server.request("GET", path + "?home=home-1&enabled=false", token: TestServer.read)
        #expect(disabledStatus == 200)
        #expect(try JSONDecoder().decode([AutomationDTO].self, from: disabled).map(\.id) == ["AUTO-2"])

        let (homeStatus, home) = try await server.request("GET", path + "?home=workshop", token: TestServer.read)
        #expect(homeStatus == 200)
        #expect(try JSONDecoder().decode([AutomationDTO].self, from: home).map(\.id) == ["AUTO-3"])
        #expect(try await server.request("GET", path + "?enabled=yes").0 == 400)
    }

    @Test func readsOneAutomationByIDWithAReadToken() async throws {
        let server = try await TestServer()
        let target = path + "/auto-2"
        let (status, data) = try await server.request("GET", target + "?home=home-1", token: TestServer.read)
        #expect(status == 200)
        let automation = try JSONDecoder().decode(AutomationDTO.self, from: data)
        #expect(automation.id == "AUTO-2")
        #expect(automation.kind == .timer)
        #expect(!automation.enabled)
        #expect(try await server.request("GET", target, token: nil).0 == 401)
        #expect(try await server.request("GET", target + "?home=Workshop", token: TestServer.read).0 == 404)
        #expect(try await server.request("GET", path + "/missing", token: TestServer.read).0 == 404)
    }

    @Test func onlyControlTokensCanDisableAndEnable() async throws {
        let server = try await TestServer()
        let target = path + "/auto-1"
        let (refused, error) = try await server.request("POST", target, token: TestServer.read, body: #"{"enabled":false}"#)
        #expect(refused == 403)
        #expect(try server.object(error)["error"] == .object([
            "code": .string("forbidden"), "message": .string("Token 'ro' is read-only"),
        ]))
        #expect(await server.home.lastWriteContext == nil)

        let (disabled, disabledBody) = try await server.request("POST", target, body: #"{"enabled":false}"#)
        #expect(disabled == 200)
        let response = try JSONDecoder().decode(AutomationDTO.self, from: disabledBody)
        #expect(response.id == "AUTO-1")
        #expect(!response.enabled)
        #expect(response.events?.first?.triggerValue == .bool(true))

        let (enabled, enabledBody) = try await server.request("POST", target, body: #"{"enabled":true}"#)
        #expect(enabled == 200)
        #expect(try JSONDecoder().decode(AutomationDTO.self, from: enabledBody).enabled)
        #expect(await server.home.lastWriteContext?.caller == "ctl")
    }

    @Test func unknownAutomationUsesTheNotFoundEnvelope() async throws {
        let server = try await TestServer()
        let (status, data) = try await server.request("POST", path + "/missing", body: #"{"enabled":true}"#)
        #expect(status == 404)
        #expect(try server.object(data)["error"] == .object([
            "code": .string("not_found"), "message": .string("No automation with id missing"),
        ]))
        #expect(try await server.request("POST", path + "/AUTO-1?home=Workshop", body: #"{"enabled":false}"#).0 == 404)
    }

    @Test(arguments: [#"{}"#, #"{"enabled":"false"}"#, #"{"enabled":1}"#, #"{"enabled":null}"#, #"{"enabled":false,"name":"Other"}"#])
    func rejectsInvalidOrExtraWriteFields(_ body: String) async throws {
        let server = try await TestServer()
        let (status, data) = try await server.request("POST", path + "/AUTO-1", body: body)
        #expect(status == 400)
        guard case .object(let error)? = try server.object(data)["error"] else {
            Issue.record("Expected a JSON error envelope")
            return
        }
        #expect(error["code"] == .string("bad_request"))
        #expect(await server.home.lastWriteContext == nil)
    }
}

@Suite struct AutomationDTOTests {
    @Test func encodesAnEventTriggerAndItsActions() throws {
        let reference = AutomationCharacteristicDTO(
            id: "C-TEMP", type: "currentTemperature", label: "Current Temperature", serviceId: "S-THERMO",
            accessoryId: "THERMO-1", accessory: "Studio Thermometer", room: "Studio"
        )
        let automation = AutomationDTO(
            id: "AUTO-1", name: "Warm studio", home: "Home", enabled: true, kind: .event,
            actionSets: [AutomationActionSetDTO(id: "SET-1", name: "Ventilate", type: "user", actions: [
                AutomationActionDTO(type: .characteristicWrite, characteristic: reference, targetValue: .double(21.5)),
                AutomationActionDTO(type: .unknown, class: "HMShortcutAction"),
            ])], events: [
                AutomationEventDTO(type: .thresholdRange, characteristic: reference, min: 27.5),
                AutomationEventDTO(type: .significantTime, significantEvent: "sunset", offset: DateComponents(minute: -15)),
                AutomationEventDTO(type: .calendar, dateComponents: DateComponents(hour: 17, minute: 30)),
                AutomationEventDTO(type: .location, region: .init(
                    identifier: "Demo Region", notifyOnEntry: true, notifyOnExit: false, latitude: nil, longitude: nil, radius: nil
                )),
                AutomationEventDTO(type: .presence, userType: "homeUsers", presenceType: "firstEntry"),
                AutomationEventDTO(type: .unknown, description: "New event type", class: "ExampleEvent"),
            ], endEvents: [AutomationEventDTO(type: .duration, duration: 120.5)],
            recurrences: [DateComponents(weekday: 2)], executeOnce: false,
            predicate: .object(["type": .string("and"), "predicates": .array([])])
        )

        let data = try JSONEncoder().encode(automation)
        #expect(try JSONDecoder().decode(AutomationDTO.self, from: data) == automation)
        let json = try JSONDecoder().decode([String: JSONValue].self, from: data)
        #expect(json["lastFired"] == .null)
        #expect(json["executeOnce"] == .bool(false))
        #expect(json["fireDate"] == nil)
        #expect(json["recurrences"] == .array([.object(["weekday": .int(2)])]))
        guard case .array(let sets)? = json["actionSets"], case .object(let set)? = sets.first,
              case .array(let actions)? = set["actions"] else {
            Issue.record("Expected an action set with actions")
            return
        }
        #expect(actions.last == .object(["type": .string("unknown"), "class": .string("HMShortcutAction")]))
        #expect(automation.events?.last?.class == "ExampleEvent")
        guard case .array(let events)? = json["events"] else {
            Issue.record("Expected an events array")
            return
        }
        #expect(events.last == .object([
            "type": .string("unknown"), "class": .string("ExampleEvent"), "description": .string("New event type"),
        ]))
    }

    @Test func encodesTimerDateComponentsAndPredicateFallback() throws {
        let timer = AutomationDTO(
            id: "AUTO-2", name: "Evening lamp", home: "Home", enabled: false, lastFired: "2026-12-06T23:00:00.000Z",
            kind: .timer, actionSets: [], fireDate: "2026-12-07T23:00:00.000Z", timeZone: "Etc/UTC", recurrence: DateComponents(day: 1)
        )
        let fallback = AutomationDTO(
            id: "AUTO-3", name: "Workshop lights", home: "Home", enabled: false, kind: .event, actionSets: [],
            events: [], recurrences: [], executeOnce: false, predicate: .string("temperature BETWEEN {18, 24}")
        )
        let data = try JSONEncoder().encode([timer, fallback])
        #expect(try JSONDecoder().decode([AutomationDTO].self, from: data) == [timer, fallback])
        let json = try JSONDecoder().decode([[String: JSONValue]].self, from: data)
        #expect(json[0]["timeZone"] == .string("Etc/UTC"))
        #expect(json[0]["recurrence"] == .object(["day": .int(1)]))
        #expect(json[0]["lastFired"] == .string("2026-12-06T23:00:00.000Z"))
        #expect(json[0]["events"] == nil)
        #expect(json[1]["predicate"] == .string("temperature BETWEEN {18, 24}"))
    }
}
