import Foundation
import NIOCore

/// Correlates observed characteristic changes with recent requests and automation triggers.
/// The HomeKit adapter confines this state to its actor.
public struct ChangeAttribution {
    private struct Request {
        var id: UUID
        var characteristic: String
        var value: JSONValue
        var by: String?
        var cause: String?
        var at: ContinuousClock.Instant
    }

    private struct Firing {
        var automation: String
        var at: ContinuousClock.Instant
    }

    private struct Match {
        var automation: String
        var value: JSONValue?
    }

    private static let capacity = 512
    private static let requestWindow: Duration = .seconds(10)
    private static let firingWindow: Duration = .seconds(5)
    private var requests = CircularBuffer<Request>(initialCapacity: capacity)
    private var firings = CircularBuffer<Firing>(initialCapacity: capacity)
    private var automations: [String: AutomationDTO] = [:]
    private var triggers: [String: [Match]] = [:]
    private var actions: [String: [Match]] = [:]

    public init() {}

    public mutating func replaceAutomations(_ definitions: [AutomationDTO]) {
        var enabled: [String: AutomationDTO] = [:]
        for var definition in definitions where definition.enabled {
            definition.lastFired = nil
            enabled[definition.id] = definition
        }
        guard enabled != automations else { return }
        // Retain matches for unchanged definitions when a different trigger is edited.
        firings = CircularBuffer(firings.filter { enabled[$0.automation] == automations[$0.automation] })
        automations = enabled
        triggers.removeAll(keepingCapacity: true)
        actions.removeAll(keepingCapacity: true)
        for definition in enabled.values.sorted(by: { $0.id < $1.id }) {
            for trigger in definition.events ?? [] where trigger.type == .characteristic {
                guard let characteristic = trigger.characteristic else { continue }
                triggers[characteristic.id, default: []].append(Match(automation: definition.id, value: trigger.triggerValue))
            }
            for set in definition.actionSets {
                for action in set.actions where action.type == .characteristicWrite {
                    guard let characteristic = action.characteristic, let value = action.targetValue else { continue }
                    actions[characteristic.id, default: []].append(Match(automation: definition.id, value: value))
                }
            }
        }
    }

    /// Register before calling HomeKit so reports delivered before completion can match.
    public mutating func recordRequest(
        _ id: UUID, characteristic: String, value: JSONValue, by: String?, cause: String?, at now: ContinuousClock.Instant
    ) {
        expire(at: now)
        if requests.count == Self.capacity { requests.removeFirst() }
        requests.append(Request(id: id, characteristic: characteristic, value: value, by: by, cause: cause, at: now))
    }

    public mutating func discardRequest(_ id: UUID) {
        requests = CircularBuffer(requests.filter { $0.id != id })
    }

    public mutating func attribute(_ event: inout HomeEvent, isActuator: Bool, at now: ContinuousClock.Instant) {
        guard event.type == "characteristic", event.origin == "notification" || event.origin == "poll",
              let characteristic = event.characteristicId else { return }
        expire(at: now)
        if isActuator { event.via = .outside }
        guard let value = event.value, value != .null else { return }
        if isActuator {
            if let request = requests.reversed().first(where: {
                $0.characteristic == characteristic && Self.equal($0.value, value)
            }) {
                event.via = .homerelay
                event.by = request.by
                event.cause = request.cause
            } else if let definition = matchingAutomation(characteristic: characteristic, value: value) {
                event.via = .automation
                event.attributedAutomation = AutomationReference(id: definition.id, name: definition.name)
            }
        }
        // A change cannot count as the trigger for its own attribution.
        for trigger in triggers[characteristic] ?? [] where trigger.value.map({ Self.equal($0, value) }) ?? true {
            if firings.count == Self.capacity { firings.removeFirst() }
            firings.append(Firing(automation: trigger.automation, at: now))
        }
    }

    private func matchingAutomation(characteristic: String, value: JSONValue) -> AutomationDTO? {
        guard let candidates = actions[characteristic] else { return nil }
        let matching = Set(candidates.filter { Self.equal($0.value, value) }.map(\.automation))
        guard !matching.isEmpty,
              let firing = firings.reversed().first(where: { matching.contains($0.automation) }) else { return nil }
        return automations[firing.automation]
    }

    private mutating func expire(at now: ContinuousClock.Instant) {
        while let first = requests.first, now - first.at > Self.requestWindow { requests.removeFirst() }
        while let first = firings.first, now - first.at > Self.firingWindow { firings.removeFirst() }
    }

    private static func equal(_ left: JSONValue?, _ right: JSONValue) -> Bool {
        switch (left, right) {
        case (.int(let left)?, .double(let right)): Int(exactly: right) == left
        case (.double(let left)?, .int(let right)): Int(exactly: left) == right
        default: left == right
        }
    }
}
