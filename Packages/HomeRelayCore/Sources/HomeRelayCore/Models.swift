import Foundation

// Wire models for the HomeRelay API. Field names are the public contract;
// see docs/API.md before renaming anything.

public struct HomeSummary: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var rooms: Int
    public var accessories: Int
    public var scenes: Int

    public init(id: String, name: String, rooms: Int, accessories: Int, scenes: Int) {
        self.id = id
        self.name = name
        self.rooms = rooms
        self.accessories = accessories
        self.scenes = scenes
    }
}

public struct RoomDTO: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var home: String
    public var accessoryIds: [String]

    public init(id: String, name: String, home: String, accessoryIds: [String]) {
        self.id = id
        self.name = name
        self.home = home
        self.accessoryIds = accessoryIds
    }
}

public struct CharacteristicDTO: Codable, Sendable, Equatable {
    public var id: String
    /// Stable camelCase name, e.g. `on`, `brightness`, `currentTemperature`.
    public var type: String
    /// Apple's human-readable label, e.g. "Power State".
    public var label: String
    public var value: JSONValue?
    public var format: String?
    public var unit: String?
    public var min: Double?
    public var max: Double?
    public var step: Double?
    public var validValues: [Int]?
    public var readable: Bool
    public var writable: Bool
    public var notifies: Bool

    public init(
        id: String, type: String, label: String, value: JSONValue?, format: String?, unit: String?,
        min: Double?, max: Double?, step: Double?, validValues: [Int]?,
        readable: Bool, writable: Bool, notifies: Bool
    ) {
        self.id = id
        self.type = type
        self.label = label
        self.value = value
        self.format = format
        self.unit = unit
        self.min = min
        self.max = max
        self.step = step
        self.validValues = validValues
        self.readable = readable
        self.writable = writable
        self.notifies = notifies
    }

    public var spec: ValueSpec {
        ValueSpec(format: format, min: min, max: max, step: step, validValues: validValues)
    }
}

public struct ServiceDTO: Codable, Sendable, Equatable {
    public var id: String
    /// Stable camelCase name, e.g. `lightbulb`, `fan`, `accessoryInformation`.
    public var type: String
    public var name: String
    public var primary: Bool
    public var characteristics: [CharacteristicDTO]

    public init(id: String, type: String, name: String, primary: Bool, characteristics: [CharacteristicDTO]) {
        self.id = id
        self.type = type
        self.name = name
        self.primary = primary
        self.characteristics = characteristics
    }

    public var isInformation: Bool { type == "accessoryInformation" }
}

public struct AccessoryDTO: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var home: String
    public var room: String?
    public var category: String
    public var reachable: Bool
    public var bridged: Bool
    public var manufacturer: String?
    public var model: String?
    /// Flattened `type -> value` view of the non-information services, primary
    /// service first. This is what most clients want to show.
    public var state: [String: JSONValue]
    public var services: [ServiceDTO]

    public init(
        id: String, name: String, home: String, room: String?, category: String,
        reachable: Bool, bridged: Bool, manufacturer: String?, model: String?, services: [ServiceDTO]
    ) {
        self.id = id
        self.name = name
        self.home = home
        self.room = room
        self.category = category
        self.reachable = reachable
        self.bridged = bridged
        self.manufacturer = manufacturer
        self.model = model
        self.services = services
        self.state = AccessoryDTO.summarize(services)
    }

    /// Characteristics that clients can control by friendly name, primary
    /// service first and information service excluded.
    public var controllable: [CharacteristicDTO] {
        orderedServices.filter { !$0.isInformation }.flatMap(\.characteristics)
    }

    private var orderedServices: [ServiceDTO] {
        services.filter(\.primary) + services.filter { !$0.primary }
    }

    /// Device-information and bookkeeping values that clutter `state`.
    static let stateSkips: Set<String> = [
        "name", "identify", "configuredName", "buttonEvent", "manufacturer", "model", "serialNumber",
        "firmwareRevision", "hardwareRevision", "softwareRevision", "labelIndex", "labelNamespace",
    ]

    /// Vendor-defined (non-Apple) types are named `custom.<uuid prefix>`.
    public static func isCustom(_ type: String) -> Bool { type.hasPrefix("custom.") }

    /// The same accessory without per-service detail, for small responses.
    public var compact: AccessoryDTO {
        var copy = self
        copy.services = []
        return copy
    }

    static func summarize(_ services: [ServiceDTO]) -> [String: JSONValue] {
        var state: [String: JSONValue] = [:]
        let ordered = services.filter(\.primary) + services.filter { !$0.primary }
        for service in ordered where !service.isInformation {
            for c in service.characteristics where state[c.type] == nil && !stateSkips.contains(c.type) && !isCustom(c.type) {
                if let v = c.value { state[c.type] = v }
            }
        }
        return state
    }
}

public enum CategoryInference {
    /// Apple reports most bridged accessories (Hue, Homebridge) as `other`, so
    /// fall back to what the accessory's services say it is, primary first.
    public static func infer(reported: String, serviceTypes: [String]) -> String {
        guard reported == "other" else { return reported }
        for type in serviceTypes {
            if let category = byService[type] { return category }
        }
        return reported
    }

    private static let byService: [String: String] = [
        "lightbulb": "lightbulb", "switch": "switch", "outlet": "outlet", "fan": "fan",
        "thermostat": "thermostat", "heaterCooler": "thermostat", "lock": "doorLock",
        "garageDoor": "garageDoor", "windowCovering": "windowCovering", "window": "window", "door": "door",
        "airPurifier": "airPurifier", "humidifier": "humidifier", "television": "television", "speaker": "speaker",
        "button": "button", "doorbell": "doorbell", "securitySystem": "securitySystem", "valve": "valve",
        "motionSensor": "sensor", "occupancySensor": "sensor", "contactSensor": "sensor",
        "temperatureSensor": "sensor", "humiditySensor": "sensor", "lightSensor": "sensor",
        "airQualitySensor": "sensor", "smokeSensor": "sensor", "leakSensor": "sensor",
    ]
}

public struct SceneDTO: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var home: String
    /// Apple's built-in scene kind (`wakeUp`, `sleep`, `homeArrival`, `homeDeparture`) or `user`.
    public var kind: String
    /// Omitted from summary responses.
    public var actions: [AutomationActionDTO]?

    public init(id: String, name: String, home: String, kind: String, actions: [AutomationActionDTO]? = nil) {
        self.id = id
        self.name = name
        self.home = home
        self.kind = kind
        self.actions = actions
    }
}

public struct AutomationDTO: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case event, timer, other }

    public var id: String
    public var name: String
    public var home: String
    public var enabled: Bool
    public var lastFired: String?
    public var kind: Kind
    public var actionSets: [AutomationActionSetDTO]
    public var events: [AutomationEventDTO]?
    public var endEvents: [AutomationEventDTO]?
    public var recurrences: [DateComponents]?
    public var executeOnce: Bool?
    /// A structured predicate tree, or HomeKit's predicateFormat string.
    public var predicate: JSONValue?
    public var fireDate: String?
    public var timeZone: String?
    public var recurrence: DateComponents?

    public init(
        id: String, name: String, home: String, enabled: Bool, lastFired: String? = nil, kind: Kind,
        actionSets: [AutomationActionSetDTO], events: [AutomationEventDTO]? = nil,
        endEvents: [AutomationEventDTO]? = nil, recurrences: [DateComponents]? = nil, executeOnce: Bool? = nil,
        predicate: JSONValue? = nil, fireDate: String? = nil, timeZone: String? = nil, recurrence: DateComponents? = nil
    ) {
        self.id = id
        self.name = name
        self.home = home
        self.enabled = enabled
        self.lastFired = lastFired
        self.kind = kind
        self.actionSets = actionSets
        self.events = events
        self.endEvents = endEvents
        self.recurrences = recurrences
        self.executeOnce = executeOnce
        self.predicate = predicate
        self.fireDate = fireDate
        self.timeZone = timeZone
        self.recurrence = recurrence
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(name, forKey: .name)
        try fields.encode(home, forKey: .home)
        try fields.encode(enabled, forKey: .enabled)
        try fields.encode(lastFired, forKey: .lastFired)
        try fields.encode(kind, forKey: .kind)
        try fields.encode(actionSets, forKey: .actionSets)
        try fields.encodeIfPresent(events, forKey: .events)
        try fields.encodeIfPresent(endEvents, forKey: .endEvents)
        try fields.encodeIfPresent(recurrences, forKey: .recurrences)
        try fields.encodeIfPresent(executeOnce, forKey: .executeOnce)
        try fields.encodeIfPresent(predicate, forKey: .predicate)
        try fields.encodeIfPresent(fireDate, forKey: .fireDate)
        try fields.encodeIfPresent(timeZone, forKey: .timeZone)
        try fields.encodeIfPresent(recurrence, forKey: .recurrence)
    }
}

/// An address for the exact characteristic, even on accessories with several services of the same type.
public struct AutomationCharacteristicDTO: Codable, Sendable, Equatable {
    public var id: String
    public var type: String
    public var label: String
    public var serviceId: String?
    public var accessoryId: String?
    public var accessory: String?
    public var room: String?

    public init(id: String, type: String, label: String, serviceId: String?, accessoryId: String?, accessory: String?, room: String?) {
        self.id = id
        self.type = type
        self.label = label
        self.serviceId = serviceId
        self.accessoryId = accessoryId
        self.accessory = accessory
        self.room = room
    }
}

public struct AutomationEventDTO: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case characteristic, thresholdRange, significantTime, calendar, location, presence, duration, unknown
    }

    public struct Region: Codable, Sendable, Equatable {
        public var identifier: String
        public var notifyOnEntry: Bool
        public var notifyOnExit: Bool
        public var latitude: Double?
        public var longitude: Double?
        public var radius: Double?

        public init(identifier: String, notifyOnEntry: Bool, notifyOnExit: Bool, latitude: Double?, longitude: Double?, radius: Double?) {
            self.identifier = identifier
            self.notifyOnEntry = notifyOnEntry
            self.notifyOnExit = notifyOnExit
            self.latitude = latitude
            self.longitude = longitude
            self.radius = radius
        }
    }

    public var type: Kind
    public var characteristic: AutomationCharacteristicDTO?
    public var triggerValue: JSONValue?
    public var min: Double?
    public var max: Double?
    public var significantEvent: String?
    public var offset: DateComponents?
    public var dateComponents: DateComponents?
    public var region: Region?
    public var userType: String?
    public var presenceType: String?
    public var duration: Double?
    public var description: String?
    public var `class`: String?

    public init(
        type: Kind, characteristic: AutomationCharacteristicDTO? = nil, triggerValue: JSONValue? = nil,
        min: Double? = nil, max: Double? = nil, significantEvent: String? = nil, offset: DateComponents? = nil,
        dateComponents: DateComponents? = nil, region: Region? = nil, userType: String? = nil, presenceType: String? = nil,
        duration: Double? = nil, description: String? = nil, class: String? = nil
    ) {
        self.type = type
        self.characteristic = characteristic
        self.triggerValue = triggerValue
        self.min = min
        self.max = max
        self.significantEvent = significantEvent
        self.offset = offset
        self.dateComponents = dateComponents
        self.region = region
        self.userType = userType
        self.presenceType = presenceType
        self.duration = duration
        self.description = description
        self.class = `class`
    }
}

public struct AutomationActionSetDTO: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var type: String
    public var actions: [AutomationActionDTO]

    public init(id: String, name: String, type: String, actions: [AutomationActionDTO]) {
        self.id = id
        self.name = name
        self.type = type
        self.actions = actions
    }
}

public struct AutomationActionDTO: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case characteristicWrite, unknown }

    public var type: Kind
    public var characteristic: AutomationCharacteristicDTO?
    public var targetValue: JSONValue?
    public var `class`: String?

    public init(type: Kind, characteristic: AutomationCharacteristicDTO? = nil, targetValue: JSONValue? = nil, class: String? = nil) {
        self.type = type
        self.characteristic = characteristic
        self.targetValue = targetValue
        self.class = `class`
    }
}

public struct HomeDTO: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var rooms: [RoomDTO]
    public var accessories: [AccessoryDTO]
    public var scenes: [SceneDTO]

    public init(id: String, name: String, rooms: [RoomDTO], accessories: [AccessoryDTO], scenes: [SceneDTO]) {
        self.id = id
        self.name = name
        self.rooms = rooms
        self.accessories = accessories
        self.scenes = scenes
    }
}

public enum ChangeVia: String, Codable, Sendable {
    case homerelay, automation, outside
}

public struct AutomationReference: Codable, Sendable, Equatable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A change pushed to `/api/v1/events` subscribers.
public struct HomeEvent: Codable, Sendable, Equatable {
    private enum AutomationValue: Codable, Sendable, Equatable {
        case name(String)
        case attribution(AutomationReference)

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let name = try? value.decode(String.self) {
                self = .name(name)
            } else {
                self = .attribution(try value.decode(AutomationReference.self))
            }
        }

        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .name(let name): try value.encode(name)
            case .attribution(let reference): try value.encode(reference)
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, home, accessoryId, accessory, room, serviceId, characteristicId, characteristic, value, reachable
        case automationId, enabled, ts, seq, origin, via, by, scene, cause
        case automationValue = "automation"
    }

    /// `characteristic`, `reachability`, `automation` or `homes`. (`gap` frames use a separate shape.)
    public var type: String
    public var home: String?
    public var accessoryId: String?
    public var accessory: String?
    public var room: String?
    public var serviceId: String?
    public var characteristicId: String?
    public var characteristic: String?
    public var value: JSONValue?
    public var reachable: Bool?
    public var automationId: String?
    private var automationValue: AutomationValue?
    /// Name on an automation enabled-state event. This keeps the existing wire shape.
    public var automation: String? {
        get { if case .name(let name) = automationValue { name } else { nil } }
        set { automationValue = newValue.map(AutomationValue.name) }
    }
    /// Automation reference on an attributed characteristic observation.
    public var attributedAutomation: AutomationReference? {
        get { if case .attribution(let reference) = automationValue { reference } else { nil } }
        set { automationValue = newValue.map(AutomationValue.attribution) }
    }
    public var enabled: Bool?
    public var ts: String
    /// Position in the event log, increasing across restarts. Absent when the log is off.
    public var seq: Int64?
    /// Where a `characteristic` value came from: `notification` (the device
    /// reported it), `poll` (a re-read found a change), `write` or `scene`
    /// (HomeRelay set it; the value is what was requested), or `sample` (a
    /// periodic record of an unchanged value, kept in the log but not streamed).
    public var origin: String?
    public var via: ChangeVia?
    /// Token name behind a `write`, `scene` or matching observation.
    public var by: String?
    /// Scene name, for `origin: scene`.
    public var scene: String?
    /// The caller's `X-HomeRelay-Cause` header, echoed on the events its request caused.
    public var cause: String?

    public init(
        type: String, home: String? = nil, accessoryId: String? = nil, accessory: String? = nil,
        room: String? = nil, serviceId: String? = nil, characteristicId: String? = nil,
        characteristic: String? = nil, value: JSONValue? = nil, reachable: Bool? = nil, ts: String = HomeEvent.now(),
        origin: String? = nil, by: String? = nil, scene: String? = nil, cause: String? = nil,
        automationId: String? = nil, automation: String? = nil, enabled: Bool? = nil,
        via: ChangeVia? = nil, attributedAutomation: AutomationReference? = nil
    ) {
        self.type = type
        self.home = home
        self.accessoryId = accessoryId
        self.accessory = accessory
        self.room = room
        self.serviceId = serviceId
        self.characteristicId = characteristicId
        self.characteristic = characteristic
        self.value = value
        self.reachable = reachable
        self.automationId = automationId
        self.automationValue = attributedAutomation.map(AutomationValue.attribution) ?? automation.map(AutomationValue.name)
        self.enabled = enabled
        self.ts = ts
        self.origin = origin
        self.via = via
        self.by = by
        self.scene = scene
        self.cause = cause
    }

    public static func now() -> String {
        Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted))
    }
}

public struct BackendStatus: Codable, Sendable, Equatable {
    /// `starting`, `ready`, `notAuthorized`, `noHomes`.
    public var state: String
    public var detail: String?

    public init(state: String, detail: String? = nil) {
        self.state = state
        self.detail = detail
    }

    public var isReady: Bool { state == "ready" }
}
