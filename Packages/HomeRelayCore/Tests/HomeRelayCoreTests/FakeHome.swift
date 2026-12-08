import Foundation
@testable import HomeRelayCore

/// In-memory home with a dimmable lamp, a fan that uses `active`, a lock and two scenes.
actor FakeHome: HomeBackend {
    enum SceneConflict: Sendable {
        case inPlace, populate, rename, removeOriginal
    }

    private var sceneConflict: SceneConflict?

    func simulateSceneConflict(_ conflict: SceneConflict) {
        sceneConflict = conflict
    }

    var lamp = FakeHome.makeLamp(on: false, brightness: 30)
    var fanActive = 0
    var lockTarget = 1
    var ranScenes: [String] = []
    private let events: EventHub
    private var sceneList = [
        SceneDTO(id: "SC-1", name: "Good Night", home: "Home", kind: "sleep", actions: []),
        SceneDTO(id: "SC-2", name: "Movie", home: "Home", kind: "user", actions: [
            AutomationActionDTO(type: .characteristicWrite, characteristic: AutomationCharacteristicDTO(
                id: "C-ON", type: "on", label: "Power State", serviceId: "S-LIGHT",
                accessoryId: "LAMP-1", accessory: "Desk Lamp", room: "Office"
            ), targetValue: .bool(false)),
            AutomationActionDTO(type: .characteristicWrite, characteristic: AutomationCharacteristicDTO(
                id: "C-BRI", type: "brightness", label: "Brightness", serviceId: "S-LIGHT",
                accessoryId: "LAMP-1", accessory: "Desk Lamp", room: "Office"
            ), targetValue: .int(30)),
            AutomationActionDTO(type: .unknown, class: "HMShortcutAction"),
        ]),
        SceneDTO(id: "SET-1", name: "Hall lights", home: "Home", kind: "triggerOwned", actions: []),
    ]
    private var automationList = [
        AutomationDTO(
            id: "AUTO-1", name: "Hall motion lights", home: "Home", enabled: true, kind: .event,
            actionSets: [AutomationActionSetDTO(id: "SET-1", name: "Hall lights", type: "triggerOwned", actions: [])],
            events: [AutomationEventDTO(
                type: .characteristic,
                characteristic: AutomationCharacteristicDTO(
                    id: "C-MOTION", type: "motion", label: "Motion Detected", serviceId: "S-MOTION",
                    accessoryId: "SENSOR-1", accessory: "Hall Motion Sensor", room: "Hall"
                ), triggerValue: .bool(true)
            )], recurrences: [], executeOnce: false
        ),
        AutomationDTO(
            id: "AUTO-2", name: "Evening lamp", home: "Home", enabled: false, kind: .timer, actionSets: [],
            fireDate: "2026-12-08T23:00:00.000Z", timeZone: "Etc/UTC", recurrence: DateComponents(day: 1)
        ),
        AutomationDTO(
            id: "AUTO-3", name: "Workshop lights", home: "Workshop", enabled: false, kind: .event,
            actionSets: [], events: [], recurrences: [], executeOnce: false
        ),
    ]
    /// Request context seen by the last write, as the real backend would label its events.
    var lastWriteContext: (caller: String?, cause: String?)?
    var ready = true

    init(events: EventHub = EventHub()) {
        self.events = events
    }

    static func makeLamp(on: Bool, brightness: Int) -> AccessoryDTO {
        AccessoryDTO(
            id: "LAMP-1", name: "Desk Lamp", home: "Home", room: "Office", category: "lightbulb",
            reachable: true, bridged: true, manufacturer: "Govee", model: "H6001",
            services: [
                ServiceDTO(id: "S-INFO", type: "accessoryInformation", name: "Desk Lamp", primary: false, characteristics: [
                    CharacteristicDTO(id: "C-NAME", type: "name", label: "Name", value: .string("Desk Lamp"), format: "string", unit: nil, min: nil, max: nil, step: nil, validValues: nil, readable: true, writable: false, notifies: false),
                ]),
                ServiceDTO(id: "S-LIGHT", type: "lightbulb", name: "Desk Lamp", primary: true, characteristics: [
                    CharacteristicDTO(id: "C-ON", type: "on", label: "Power State", value: .bool(on), format: "bool", unit: nil, min: nil, max: nil, step: nil, validValues: nil, readable: true, writable: true, notifies: true),
                    CharacteristicDTO(id: "C-BRI", type: "brightness", label: "Brightness", value: .int(brightness), format: "int", unit: "percentage", min: 0, max: 100, step: 1, validValues: nil, readable: true, writable: true, notifies: true),
                ]),
            ]
        )
    }

    var fan: AccessoryDTO {
        AccessoryDTO(
            id: "FAN-1", name: "Tower Fan", home: "Home", room: "Bedroom", category: "fan",
            reachable: true, bridged: true, manufacturer: nil, model: nil,
            services: [
                ServiceDTO(id: "S-FAN", type: "fan", name: "Tower Fan", primary: true, characteristics: [
                    CharacteristicDTO(id: "C-ACT", type: "active", label: "Active", value: .int(fanActive), format: "uint8", unit: nil, min: 0, max: 1, step: 1, validValues: [0, 1], readable: true, writable: true, notifies: true),
                ]),
            ]
        )
    }

    var lock: AccessoryDTO {
        AccessoryDTO(
            id: "LOCK-1", name: "Front Door", home: "Home", room: "Hall", category: "doorLock",
            reachable: true, bridged: false, manufacturer: nil, model: nil,
            services: [
                ServiceDTO(id: "S-LOCK", type: "lockMechanism", name: "Front Door", primary: true, characteristics: [
                    CharacteristicDTO(id: "C-LT", type: "lockTarget", label: "Lock Mechanism Target State", value: .int(lockTarget), format: "uint8", unit: nil, min: 0, max: 1, step: 1, validValues: [0, 1], readable: true, writable: true, notifies: true),
                ]),
            ]
        )
    }

    var all: [AccessoryDTO] { [lamp, fan, lock] }

    func setReady(_ value: Bool) { ready = value }

    func status() async -> BackendStatus { BackendStatus(state: ready ? "ready" : "starting") }

    func homes() async throws -> [HomeSummary] {
        [HomeSummary(id: "HOME-1", name: "Home", rooms: 3, accessories: 3, scenes: try await scenes(home: "Home", detail: false).count)]
    }

    func snapshot(home: String?, refresh: Bool) async throws -> [HomeDTO] {
        [HomeDTO(id: "HOME-1", name: "Home", rooms: try await rooms(home: home), accessories: all,
                 scenes: try await scenes(home: home, detail: false))]
    }

    func rooms(home: String?) async throws -> [RoomDTO] {
        [
            RoomDTO(id: "R-OFFICE", name: "Office", home: "Home", accessoryIds: ["LAMP-1"]),
            RoomDTO(id: "R-BED", name: "Bedroom", home: "Home", accessoryIds: ["FAN-1"]),
            RoomDTO(id: "R-HALL", name: "Hall", home: "Home", accessoryIds: ["LOCK-1"]),
        ]
    }

    func accessories(home: String?, room: String?, category: String?, refresh: Bool) async throws -> [AccessoryDTO] {
        all.filter { room == nil || $0.room?.lowercased() == room?.lowercased() }
            .filter { category == nil || $0.category == category }
    }

    func accessory(_ ref: String, home: String?, refresh: Bool) async throws -> AccessoryDTO {
        let named = try RefResolver.resolve(ref, in: all.map { Named(id: $0.id, name: $0.name, room: $0.room) }, kind: "accessory")
        return all.first { $0.id == named.id }!
    }

    func setAccessory(_ ref: String, home: String?, values: [String: JSONValue]) async throws -> AccessoryDTO {
        let target = try await accessory(ref, home: home, refresh: false)
        lastWriteContext = (RequestContext.caller, RequestContext.cause)
        for write in try WritePlanner.plan(values, for: target) { apply(write) }
        return try await accessory(target.id, home: home, refresh: false)
    }

    func toggleAccessory(_ ref: String, home: String?) async throws -> AccessoryDTO {
        let target = try await accessory(ref, home: home, refresh: false)
        apply(try WritePlanner.toggle(target))
        return try await accessory(target.id, home: home, refresh: false)
    }

    func writeCharacteristic(id: String, value: JSONValue) async throws -> CharacteristicDTO {
        guard let c = all.flatMap(\.controllable).first(where: { $0.id == id }) else { throw APIError.notFound("No characteristic \(id)") }
        apply(PlannedWrite(characteristicId: id, type: c.type, value: try ValueCoercion.coerce(value, to: c.spec)))
        return all.flatMap(\.controllable).first { $0.id == id }!
    }

    func scenes(home: String?, detail: Bool) async throws -> [SceneDTO] {
        let name = try automationHomeName(home)
        return sceneList.filter { $0.kind != "triggerOwned" && (name == nil || $0.home == name) }
            .map { scene in
                var response = scene
                if !detail { response.actions = nil }
                return response
            }
    }

    func scene(id: String, home: String?) async throws -> SceneDTO {
        let scenes = try await scenes(home: home, detail: true)
        guard let scene = scenes.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else {
            throw APIError.notFound("No scene with id \(id)")
        }
        return scene
    }

    func putScene(_ ref: String, home: String?, actions: [SceneAccessoryActions], create: Bool) async throws -> SceneDTO {
        let name = try automationHomeName(home)
        let candidates = sceneList.filter { name == nil || $0.home == name }
        let resolved: Named?
        do {
            resolved = try RefResolver.resolve(ref, in: candidates.map { Named(id: $0.id, name: $0.name, room: $0.home) }, kind: "scene")
        } catch let error where error.status == 404 && create && UUID(uuidString: ref) == nil {
            resolved = nil
        }
        let index = resolved.flatMap { named in sceneList.firstIndex { $0.id == named.id } }
        let scene = index.map { sceneList[$0] }
            ?? SceneDTO(id: UUID().uuidString, name: ref, home: name ?? "Home", kind: "user", actions: [])
        guard scene.kind == "user" else { throw APIError.sceneProtected(scene.name) }
        let accessories = all.filter { $0.home == scene.home }
        let writes = try SceneEdits.writes(actions) { id in
            accessories.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
        }
        let current = scene.actions ?? []
        let edits = SceneEdits.plan(writes, current: current) { index, write in
            current[index].targetValue == write.value.json
        }
        var updated = current.map(Optional.some)
        let conflict = index == nil ? nil : sceneConflict
        sceneConflict = nil
        var sceneID = scene.id
        try await SceneEdits.apply(edits, recover: { error in
            let ns = error as NSError
            guard let conflict, ns.domain == "HMErrorDomain", ns.code == 1 else { return false }
            sceneID = try await replaceScene(scene, writes: writes, conflict: conflict)
            return true
        }) { operation in
            switch operation {
            case .add(let write):
                if conflict != nil { throw NSError(domain: "HMErrorDomain", code: 1) }
                updated.append(try sceneAction(write))
            case .update(let index, let write): updated[index] = try sceneAction(write)
            case .remove(let index): updated[index] = nil
            }
            if let index = sceneList.firstIndex(where: { $0.id == scene.id }) {
                sceneList[index].actions = updated.compactMap { $0 }
            }
        }
        if index == nil {
            var created = scene
            created.actions = updated.compactMap { $0 }
            sceneList.append(created)
        }
        events.publish(HomeEvent(type: "homes", home: scene.home))
        return try await self.scene(id: sceneID, home: scene.home)
    }

    private func replaceScene(_ scene: SceneDTO, writes: [PlannedWrite], conflict: SceneConflict) async throws -> String {
        try await SceneEdits.replace(
            scene.id, named: scene.name,
            validateOriginal: {
                if scene.actions?.contains(where: { $0.type != .characteristicWrite }) == true {
                    throw APIError.deviceFailed("The original scene contains actions HomeRelay cannot copy")
                }
            },
            create: { name in
                let id = UUID().uuidString
                sceneList.append(SceneDTO(id: id, name: name, home: scene.home, kind: "user", actions: []))
                return id
            },
            populate: { id in
                let index = sceneList.firstIndex { $0.id == id }!
                for write in writes {
                    if conflict == .populate, write.characteristicId == "C-ACT" {
                        throw APIError.deviceFailed("Fake HomeKit rejected the fan action")
                    }
                    sceneList[index].actions?.append(try sceneAction(write))
                }
            },
            rename: { id, name in
                if conflict == .rename, id != scene.id, name == scene.name {
                    throw APIError.deviceFailed("Fake HomeKit rejected renaming the replacement")
                }
                guard !sceneList.contains(where: { $0.home == scene.home && $0.name == name }) else {
                    throw APIError.deviceFailed("Scene name already exists")
                }
                sceneList[sceneList.firstIndex { $0.id == id }!].name = name
            },
            remove: { id in
                if conflict == .removeOriginal, id == scene.id {
                    throw APIError.deviceFailed("Fake HomeKit rejected removing the original")
                }
                sceneList.removeAll { $0.id == id }
            }
        )
    }

    func deleteScene(id: String, home: String?) async throws {
        let name = try automationHomeName(home)
        guard let index = sceneList.firstIndex(where: {
            $0.id.caseInsensitiveCompare(id) == .orderedSame && (name == nil || $0.home == name)
        }) else { throw APIError.notFound("No scene with id \(id)") }
        let scene = sceneList[index]
        guard scene.kind == "user" else { throw APIError.sceneProtected(scene.name) }
        sceneList.remove(at: index)
        events.publish(HomeEvent(type: "homes", home: scene.home))
    }

    private func sceneAction(_ write: PlannedWrite) throws -> AutomationActionDTO {
        for accessory in all {
            for service in accessory.services {
                if let characteristic = service.characteristics.first(where: { $0.id == write.characteristicId }) {
                    return AutomationActionDTO(type: .characteristicWrite, characteristic: AutomationCharacteristicDTO(
                        id: characteristic.id, type: characteristic.type, label: characteristic.label, serviceId: service.id,
                        accessoryId: accessory.id, accessory: accessory.name, room: accessory.room
                    ), targetValue: write.value.json)
                }
            }
        }
        throw APIError.notFound("No characteristic \(write.characteristicId)")
    }

    func runScene(_ ref: String, home: String?) async throws -> SceneDTO {
        let list = try await scenes(home: home, detail: false)
        let named = try RefResolver.resolve(ref, in: list.map { Named(id: $0.id, name: $0.name) }, kind: "scene")
        ranScenes.append(named.id)
        return list.first { $0.id == named.id }!
    }

    func automations(home: String?, enabled: Bool?) async throws -> [AutomationDTO] {
        let name = try automationHomeName(home)
        return automationList.filter { (name == nil || $0.home == name) && (enabled == nil || $0.enabled == enabled) }
    }

    func automation(id: String, home: String?) async throws -> AutomationDTO {
        automationList[try automationIndex(id: id, home: home)]
    }

    func setAutomationEnabled(id: String, home: String?, enabled: Bool) async throws -> AutomationDTO {
        let index = try automationIndex(id: id, home: home)
        lastWriteContext = (RequestContext.caller, RequestContext.cause)
        automationList[index].enabled = enabled
        return automationList[index]
    }

    private func automationIndex(id: String, home: String?) throws -> Int {
        let name = try automationHomeName(home)
        guard let index = automationList.firstIndex(where: {
            $0.id.caseInsensitiveCompare(id) == .orderedSame && (name == nil || $0.home == name)
        }) else { throw APIError.notFound("No automation with id \(id)") }
        return index
    }

    private func automationHomeName(_ ref: String?) throws -> String? {
        guard let ref else { return nil }
        return try RefResolver.resolve(
            ref, in: [Named(id: "HOME-1", name: "Home"), Named(id: "HOME-2", name: "Workshop")], kind: "home"
        ).name
    }

    private func apply(_ write: PlannedWrite) {
        switch (write.characteristicId, write.value) {
        case ("C-ON", .bool(let on)):
            lamp = Self.makeLamp(on: on, brightness: lamp.state["brightness"].flatMap(\.doubleValue).map { Int($0) } ?? 0)
        case ("C-BRI", .int(let b)):
            lamp = Self.makeLamp(on: lamp.state["on"]?.boolValue ?? false, brightness: b)
        case ("C-ACT", .int(let v)):
            fanActive = v
        case ("C-LT", .int(let v)):
            lockTarget = v
        default:
            break
        }
    }
}
