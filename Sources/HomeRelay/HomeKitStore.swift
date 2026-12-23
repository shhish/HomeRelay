import CoreLocation
import Foundation
import HomeKit
import HomeRelayCore
import Synchronization

/// Apple Home through HMHomeManager. Everything touching HomeKit runs on the
/// main actor; HomeKit delivers its delegate callbacks there too.
@MainActor
final class HomeKitStore: NSObject, HomeBackend {
    private let manager: HMHomeManager
    private let events: EventHub
    private let pollInterval: Duration?
    private let sampleInterval: Duration
    private var homesLoaded = false
    /// Last enabled state reported for each trigger. HomeKit also notifies for other trigger edits.
    private var automationEnabled: [UUID: Bool] = [:]
    /// HomeKit mutations suspend the main actor between edits.
    private var sceneWrites: Set<UUID> = []
    private var attribution = ChangeAttribution()
    /// Characteristics with a notification request in flight.
    private var enabling: Set<UUID> = []
    private var attachTask: Task<Void, Never>?
    /// Notification registrations refused at the last attempt, to log changes only.
    private var lastRefused = 0
    /// Last value seen per characteristic, so polling only reports real changes.
    private var lastValues: [UUID: JSONValue] = [:]
    /// Last value a device reported (notification or re-read), and when it was
    /// recorded; HomeKit sometimes delivers the same notification twice.
    private var lastObserved: [UUID: (value: JSONValue, at: ContinuousClock.Instant)] = [:]
    /// When each characteristic last went into the event log, for samples.
    private var lastRecorded: [UUID: ContinuousClock.Instant] = [:]
    /// A repeated identical notification within this window is a duplicate.
    /// HomeKit's double deliveries arrive together; a wider window could hide a
    /// real repeat when the change in between was never notified.
    private static let duplicateWindow: Duration = .seconds(10)
    /// Characteristics whose notification registration failed, and when to try again.
    private var notifyBackoff: [UUID: ContinuousClock.Instant] = [:]
    private static let notifyRetryAfter: Duration = .seconds(1_800)
    /// Notices when HomeKit still says notifications are on but none arrive.
    private var watch = NotificationWatch()
    private var renewing = false
    private var pollTask: Task<Void, Never>?
    private var pollCount = 0
    /// Values whose last read failed or timed out, and when to try again. Keeps
    /// one unresponsive device from making every refresh wait for the timeout.
    private var readBackoff: [UUID: ContinuousClock.Instant] = [:]
    private static let readRetryAfter: Duration = .seconds(300)
    /// Every Nth poll re-reads values that claim to notify, for devices that
    /// say they send notifications but don't.
    private static let fullSweepEvery = 20

    private static let readTimeout: Duration = .seconds(6)
    private static let writeTimeout: Duration = .seconds(10)

    init(events: EventHub, pollInterval: Duration?, sampleInterval: Duration) {
        self.events = events
        self.pollInterval = pollInterval
        self.sampleInterval = sampleInterval
        self.manager = HMHomeManager()
        super.init()
        manager.delegate = self
        Log.info("HomeKit authorization status: \(manager.authorizationStatus.rawValue)")
    }

    // MARK: - HomeBackend

    func status() async -> BackendStatus {
        let auth = manager.authorizationStatus
        if !auth.contains(.determined) {
            return BackendStatus(state: "starting", detail: "Waiting for Home access to be allowed on the Mac")
        }
        if !auth.contains(.authorized) {
            return BackendStatus(state: "notAuthorized", detail: "Home access is off for HomeRelay in System Settings > Privacy & Security > Home")
        }
        if !homesLoaded { return BackendStatus(state: "starting") }
        if manager.homes.isEmpty { return BackendStatus(state: "noHomes") }
        // Say whether this Mac may change each home's setup (scenes, automations) and how
        // its home hub is doing: HomeKit refuses configuration writes otherwise.
        let homes = manager.homes.map { home -> String in
            let admin = home.homeAccessControl(for: home.currentUser).isAdministrator
            let hub: String = switch home.homeHubState {
            case .connected: "connected"
            case .disconnected: "disconnected"
            case .notAvailable: "none"
            @unknown default: "unknown"
            }
            return "\(home.name): admin \(admin), hub \(hub)"
        }
        return BackendStatus(state: "ready", detail: homes.joined(separator: "; "))
    }

    func homes() async throws -> [HomeSummary] {
        try await ready()
        return manager.homes.map {
            HomeSummary(
                id: $0.uniqueIdentifier.uuidString, name: $0.name, rooms: $0.rooms.count,
                accessories: $0.accessories.count, scenes: Self.userScenes($0).count
            )
        }
    }

    func snapshot(home: String?, refresh: Bool) async throws -> [HomeDTO] {
        let homes = try await selectHomes(home)
        if refresh { await read(homes.flatMap(\.accessories)) }
        return homes.map { h in
            HomeDTO(
                id: h.uniqueIdentifier.uuidString, name: h.name,
                rooms: roomDTOs(h), accessories: h.accessories.map { dto($0, in: h) }, scenes: sceneDTOs(h)
            )
        }
    }

    func rooms(home: String?) async throws -> [RoomDTO] {
        try await selectHomes(home).flatMap(roomDTOs)
    }

    func accessories(home: String?, room: String?, category: String?, refresh: Bool) async throws -> [AccessoryDTO] {
        var pairs: [(HMAccessory, HMHome)] = []
        for h in try await selectHomes(home) {
            for a in h.accessories {
                if let room, (a.room?.name ?? "").caseInsensitiveCompare(room) != .orderedSame { continue }
                // Filter on the category clients see, which is inferred from services.
                if let category, Self.inferredCategory(a) != category { continue }
                pairs.append((a, h))
            }
        }
        if refresh { await read(pairs.map(\.0)) }
        return pairs.map { dto($0.0, in: $0.1) }
    }

    func accessory(_ ref: String, home: String?, refresh: Bool) async throws -> AccessoryDTO {
        let (a, h) = try await resolveAccessory(ref, home: home)
        if refresh { await read([a]) }
        return dto(a, in: h)
    }

    func setAccessory(_ ref: String, home: String?, values: [String: JSONValue]) async throws -> AccessoryDTO {
        let (a, h) = try await resolveAccessory(ref, home: home)
        for write in try WritePlanner.plan(values, for: dto(a, in: h)) {
            try await perform(write)
        }
        return dto(a, in: h)
    }

    func toggleAccessory(_ ref: String, home: String?) async throws -> AccessoryDTO {
        let (a, h) = try await resolveAccessory(ref, home: home)
        await read([a])
        try await perform(try WritePlanner.toggle(dto(a, in: h)))
        return dto(a, in: h)
    }

    func writeCharacteristic(id: String, value: JSONValue) async throws -> CharacteristicDTO {
        try await ready()
        guard let uuid = UUID(uuidString: id), let found = findCharacteristic(uuid) else {
            throw APIError.notFound("No characteristic with id \(id)")
        }
        let current = characteristicDTO(found.characteristic)
        guard current.writable else { throw APIError.unprocessable("'\(current.label)' is read-only") }
        try await perform(PlannedWrite(characteristicId: id, type: current.type, value: try ValueCoercion.coerce(value, to: current.spec)))
        return characteristicDTO(found.characteristic)
    }

    func scenes(home: String?, detail: Bool) async throws -> [SceneDTO] {
        try await selectHomes(home).flatMap { sceneDTOs($0, detail: detail) }
    }

    func scene(id: String, home: String?) async throws -> SceneDTO {
        let homes = try await selectHomes(home)
        let (h, set) = try sceneByID(id, in: homes, includeProtected: false)
        return sceneDTO(set, in: h, detail: true)
    }

    func putScene(_ ref: String, home: String?, actions: [SceneAccessoryActions], create: Bool) async throws -> SceneDTO {
        let homes = try await selectHomes(home)
        let name = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw APIError.badRequest("A scene name or id is required") }
        let h: HMHome
        let existing: HMActionSet?
        do {
            (h, existing) = try resolveScene(name, in: homes, includeProtected: true)
        } catch let error as APIError where error.status == 404 && create && UUID(uuidString: name) == nil {
            guard homes.count == 1, let targetHome = homes.first else {
                throw APIError.badRequest("Choose a home with ?home= to create a scene")
            }
            h = targetHome
            existing = nil
        }
        if let existing { try requireUserScene(existing) }
        try beginSceneWrite(in: h)
        defer { sceneWrites.remove(h.uniqueIdentifier) }

        let writes = try SceneEdits.writes(actions) { id in
            guard let uuid = UUID(uuidString: id),
                  let accessory = h.accessories.first(where: { $0.uniqueIdentifier == uuid }) else { return nil }
            return dto(accessory, in: h)
        }
        let old = existing.map(orderedActions) ?? []
        let edits = SceneEdits.plan(writes, current: old.map(automationActionDTO)) { index, write in
            let action = old[index] as? HMCharacteristicWriteAction<NSCopying>
            return (action?.targetValue as? NSObject) == Self.sceneTarget(write.value)
        }
        var changed = false
        defer {
            if changed {
                refreshAttribution()
                publishHomes(h)
            }
        }
        var set: HMActionSet
        var prior: [String] = []
        if let existing {
            set = existing
        } else {
            do {
                set = try await h.addActionSet(named: name)
            } catch {
                throw SceneEdits.failure(error, applied: [], pending: ["create scene '\(name)'"] + edits.map(\.description))
            }
            changed = true
            prior.append("create scene '\(name)' (\(set.uniqueIdentifier.uuidString))")
        }
        let actionDetail: (SceneEdit.Operation) -> String? = { operation in
            switch operation {
            case .add(let write):
                guard let id = UUID(uuidString: write.characteristicId),
                      let found = self.findCharacteristic(id, in: h) else { return nil }
                return Self.sceneActionDetail(found.characteristic, accessory: found.accessory)
            case .update(let index, _), .remove(let index):
                guard let action = old[index] as? HMCharacteristicWriteAction<NSCopying> else { return nil }
                return Self.sceneActionDetail(action.characteristic)
            }
        }
        let originalName = set.name
        try await SceneEdits.apply(edits, after: prior, detail: actionDetail, recover: { error in
            guard let existing, Self.isSceneActionConflict(error) else { return false }
            let replacementEdits = SceneEdits.plan(writes, current: []) { _, _ in false }
            set = try await SceneEdits.replace(
                existing, named: originalName,
                validateOriginal: { try self.requireReplaceableScene(existing, in: h) },
                create: { name in
                    let replacement = try await h.addActionSet(named: name)
                    changed = true
                    return replacement
                },
                populate: { replacement in
                    try await SceneEdits.apply(replacementEdits, detail: actionDetail) { operation in
                        if case .add(let write) = operation {
                            try await self.addSceneAction(write, to: replacement, in: h)
                        }
                    }
                },
                rename: { try await $0.updateName($1) },
                remove: { try await h.removeActionSet($0) }
            )
            return true
        }) { operation in
            switch operation {
            case .add(let write):
                try await addSceneAction(write, to: set, in: h, reconcileConflict: existing != nil)
            case .update(let index, let write):
                guard let action = old[index] as? HMCharacteristicWriteAction<NSCopying> else {
                    throw APIError.deviceFailed("Existing action is no longer a characteristic write")
                }
                try await action.updateTargetValue(Self.sceneTarget(write.value))
            case .remove(let index):
                try await set.removeAction(old[index])
            }
            changed = true
        }
        changed = true // A successful PUT also invalidates clients' scene snapshots.
        return sceneDTO(set, in: h, detail: true)
    }

    func deleteScene(id: String, home: String?) async throws {
        let homes = try await selectHomes(home)
        let (h, set) = try sceneByID(id, in: homes, includeProtected: true)
        try requireUserScene(set)
        try beginSceneWrite(in: h)
        defer { sceneWrites.remove(h.uniqueIdentifier) }
        do {
            try await h.removeActionSet(set)
        } catch {
            throw SceneEdits.failure(error, applied: [], pending: ["delete scene '\(set.name)' (\(id))"])
        }
        refreshAttribution()
        publishHomes(h)
    }

    func runScene(_ ref: String, home: String?) async throws -> SceneDTO {
        let homes = try await selectHomes(home)
        let (h, scene) = try resolveScene(ref, in: homes, includeProtected: false)
        let targets = scene.actions.compactMap { action -> (HMCharacteristic, JSONValue?)? in
            guard let write = action as? HMCharacteristicWriteAction<NSCopying> else { return nil }
            return (write.characteristic, Self.json(write.targetValue, format: write.characteristic.metadata?.format))
        }
        let request = UUID()
        let now = ContinuousClock.now
        for (characteristic, value) in targets {
            rememberTarget(characteristic, value: value, request: request, at: now)
        }
        do {
            try await Self.withTimeout(Self.writeTimeout, "Running '\(scene.name)'") {
                try await h.executeActionSet(scene)
            }
        } catch {
            attribution.discardRequest(request)
            throw error
        }
        // HomeKit does not notify the app that ran a scene, so report the
        // targets the scene set.
        for (characteristic, value) in targets {
            publishChange(characteristic, value: value, origin: "scene", scene: scene.name)
        }
        Log.info("Ran scene \(scene.name)")
        return sceneDTO(scene, in: h, detail: false)
    }

    func automations(home: String?, enabled: Bool?) async throws -> [AutomationDTO] {
        try await selectHomes(home).flatMap { home in
            home.triggers.filter { enabled == nil || $0.isEnabled == enabled }.map { automationDTO($0, in: home) }
        }
    }

    func automation(id: String, home: String?) async throws -> AutomationDTO {
        let (trigger, targetHome) = try await resolveAutomation(id: id, home: home)
        return automationDTO(trigger, in: targetHome)
    }

    func setAutomationEnabled(id: String, home: String?, enabled: Bool) async throws -> AutomationDTO {
        let (trigger, targetHome) = try await resolveAutomation(id: id, home: home)
        let uuid = trigger.uniqueIdentifier
        if automationEnabled[uuid] == nil { automationEnabled[uuid] = trigger.isEnabled }
        try await Self.withTimeout(Self.writeTimeout, "Updating '\(trigger.name)'") { @MainActor in
            try await trigger.enable(enabled)
            self.refreshAttribution()
            self.publishAutomationChange(trigger, in: targetHome, origin: "write")
        }
        return automationDTO(trigger, in: targetHome)
    }

    /// HomeKit metadata for history: how to summarise each characteristic.
    func seriesMeta(_ ids: [String]) -> [String: SeriesMeta] {
        var out: [String: SeriesMeta] = [:]
        for id in ids {
            guard let uuid = UUID(uuidString: id), let found = findCharacteristic(uuid) else { continue }
            let c = found.characteristic
            let m = c.metadata
            out[id] = SeriesMeta(
                type: HomeKitNames.characteristic(c), format: m?.format, unit: m?.units,
                validValues: m?.validValues?.map(\.intValue), min: m?.minimumValue?.doubleValue, max: m?.maximumValue?.doubleValue
            )
        }
        return out
    }

    // MARK: - Selection

    private func resolveScene(_ ref: String, in homes: [HMHome], includeProtected: Bool) throws -> (HMHome, HMActionSet) {
        let pairs = homes.flatMap { h in
            Self.sceneCandidates(in: h, includeProtected: includeProtected).map { (h, $0) }
        }
        let named = try RefResolver.resolve(
            ref, in: pairs.map { Named(id: $0.1.uniqueIdentifier.uuidString, name: $0.1.name, room: $0.0.name) },
            kind: "scene"
        )
        return pairs.first { $0.1.uniqueIdentifier.uuidString == named.id }!
    }

    private func sceneByID(_ id: String, in homes: [HMHome], includeProtected: Bool) throws -> (HMHome, HMActionSet) {
        if let uuid = UUID(uuidString: id) {
            for h in homes {
                if let set = Self.sceneCandidates(in: h, includeProtected: includeProtected)
                    .first(where: { $0.uniqueIdentifier == uuid }) {
                    return (h, set)
                }
            }
        }
        throw APIError.notFound("No scene with id \(id)")
    }

    private static func sceneCandidates(in home: HMHome, includeProtected: Bool) -> [HMActionSet] {
        guard includeProtected else { return userScenes(home) }
        // Trigger-owned sets may only be exposed through their trigger.
        let builtIns = [HMActionSetTypeWakeUp, HMActionSetTypeSleep, HMActionSetTypeHomeArrival, HMActionSetTypeHomeDeparture]
            .compactMap { home.builtinActionSet(ofType: $0) }
        var seen: Set<UUID> = []
        return (home.actionSets + builtIns + home.triggers.flatMap(\.actionSets))
            .filter { seen.insert($0.uniqueIdentifier).inserted }
    }

    private func requireUserScene(_ scene: HMActionSet) throws {
        guard scene.actionSetType == HMActionSetTypeUserDefined else { throw APIError.sceneProtected(scene.name) }
    }

    private func requireReplaceableScene(_ scene: HMActionSet, in home: HMHome) throws {
        try requireUserScene(scene)
        let id = scene.uniqueIdentifier
        guard home.actionSets.contains(where: { $0.uniqueIdentifier == id }) else {
            throw APIError.notFound("The original scene is no longer in the home")
        }
        guard !home.triggers.contains(where: { $0.actionSets.contains(where: { $0.uniqueIdentifier == id }) }) else {
            throw APIError.deviceFailed("An automation references the original scene")
        }
        guard scene.actions.allSatisfy({ $0 is HMCharacteristicWriteAction<NSCopying> }) else {
            throw APIError.deviceFailed("The original scene contains actions HomeRelay cannot copy")
        }
    }

    private func beginSceneWrite(in home: HMHome) throws {
        guard sceneWrites.insert(home.uniqueIdentifier).inserted else {
            throw APIError(status: 409, code: "scene_busy", message: "A scene edit is already in progress in '\(home.name)'")
        }
    }

    private func resolveAutomation(id: String, home: String?) async throws -> (HMTrigger, HMHome) {
        let homes = try await selectHomes(home)
        if let uuid = UUID(uuidString: id) {
            for targetHome in homes {
                if let trigger = targetHome.triggers.first(where: { $0.uniqueIdentifier == uuid }) {
                    return (trigger, targetHome)
                }
            }
        }
        throw APIError.notFound("No automation with id \(id)")
    }

    private func ready() async throws {
        let s = await status()
        if !s.isReady { throw APIError.unavailable(s.detail ?? "HomeKit is \(s.state)") }
    }

    private func selectHomes(_ ref: String?) async throws -> [HMHome] {
        try await ready()
        guard let ref else { return manager.homes }
        let named = try RefResolver.resolve(ref, in: manager.homes.map { Named(id: $0.uniqueIdentifier.uuidString, name: $0.name) }, kind: "home")
        return manager.homes.filter { $0.uniqueIdentifier.uuidString == named.id }
    }

    private func resolveAccessory(_ ref: String, home: String?) async throws -> (HMAccessory, HMHome) {
        let pairs = try await selectHomes(home).flatMap { h in h.accessories.map { ($0, h) } }
        let named = try RefResolver.resolve(ref, in: pairs.map { Named(id: $0.0.uniqueIdentifier.uuidString, name: $0.0.name, room: $0.0.room?.name) }, kind: "accessory")
        return pairs.first { $0.0.uniqueIdentifier.uuidString == named.id }!
    }

    private func findCharacteristic(_ id: UUID, in home: HMHome? = nil) -> (characteristic: HMCharacteristic, accessory: HMAccessory)? {
        for h in home.map({ [$0] }) ?? manager.homes {
            for a in h.accessories {
                for s in a.services {
                    if let c = s.characteristics.first(where: { $0.uniqueIdentifier == id }) { return (c, a) }
                }
            }
        }
        return nil
    }

    // MARK: - Reads and writes

    private static func sceneTarget(_ value: PrimitiveValue) -> NSObject & NSCopying {
        switch value {
        case .bool(let value): NSNumber(value: value)
        case .int(let value): NSNumber(value: value)
        case .double(let value): NSNumber(value: value)
        case .string(let value): value as NSString
        }
    }

    private func addSceneAction(
        _ write: PlannedWrite, to set: HMActionSet, in home: HMHome, reconcileConflict: Bool = false
    ) async throws {
        guard let id = UUID(uuidString: write.characteristicId), let found = findCharacteristic(id, in: home) else {
            throw APIError.notFound("Characteristic \(write.characteristicId) is no longer available")
        }
        let value = Self.sceneTarget(write.value)
        let action = HMCharacteristicWriteAction<NSCopying>(characteristic: found.characteristic, targetValue: value)
        do {
            try await set.addAction(action)
        } catch where reconcileConflict && Self.isSceneActionConflict(error) {
            // The set may have gained a write since the edit was planned.
            guard let current = set.actions.lazy.compactMap({ $0 as? HMCharacteristicWriteAction<NSCopying> })
                .first(where: { $0.characteristic.uniqueIdentifier == id }) else { throw error }
            if (current.targetValue as? NSObject) != value {
                try await current.updateTargetValue(value)
            }
        }
    }

    private static func isSceneActionConflict(_ error: any Error) -> Bool {
        let ns = error as NSError
        return ns.domain == HMErrorDomain && ns.code == HMError.Code.alreadyExists.rawValue
    }

    private static func sceneActionDetail(_ characteristic: HMCharacteristic, accessory: HMAccessory? = nil) -> String {
        let service = characteristic.service
        let name = (accessory ?? service?.accessory).map { String($0.name.prefix(80)).debugDescription } ?? "unknown"
        return "characteristicType=\(characteristic.characteristicType), serviceType=\(service?.serviceType ?? "unknown"), accessory=\(name)"
    }

    /// Refreshes readable values on reachable accessories. Values HomeKit keeps
    /// current through change notifications are trusted unless `force` is set:
    /// reading them anyway is slow (battery sensors take seconds to wake) and
    /// drains those sensors. Slow devices are skipped after a timeout rather
    /// than failing the request.
    ///
    /// Battery accessories are only read for values never seen before: their
    /// slow-changing values (battery level, status) usually lack notifications,
    /// and each read wakes the sensor. Vendor values are never read; many (Eve
    /// history logs, for one) don't answer plain reads at all.
    private func read(_ accessories: [HMAccessory], force: Bool = false) async {
        let now = ContinuousClock.now
        readBackoff = readBackoff.filter { $0.value > now }
        let targets = accessories
            .filter(\.isReachable)
            .flatMap { a in
                let battery = Self.hasBattery(a)
                return a.services
                    .filter { $0.serviceType != HMServiceTypeAccessoryInformation }
                    .flatMap(\.characteristics)
                    .filter { Self.isEventWorthy($0) && $0.properties.contains(HMCharacteristicPropertyReadable) }
                    .filter { readBackoff[$0.uniqueIdentifier] == nil }
                    .filter { c in
                        if c.value == nil { return true }
                        if battery { return false }
                        return force || !c.isNotificationEnabled
                    }
            }
        let failed = await withTaskGroup(of: UUID?.self) { group in
            for c in targets {
                group.addTask {
                    do {
                        try await Self.withTimeout(Self.readTimeout, "Reading \(c.localizedDescription)") {
                            try await c.readValue()
                        }
                        return nil
                    } catch {
                        return c.uniqueIdentifier
                    }
                }
            }
            var failed: [UUID] = []
            for await id in group { if let id { failed.append(id) } }
            return failed
        }
        let retryAt = ContinuousClock.now + Self.readRetryAfter
        for id in failed { readBackoff[id] = retryAt }
    }

    private func perform(_ write: PlannedWrite) async throws {
        guard let uuid = UUID(uuidString: write.characteristicId), let found = findCharacteristic(uuid) else {
            throw APIError.notFound("No characteristic with id \(write.characteristicId)")
        }
        let c = found.characteristic
        let value: any Sendable = switch write.value {
        case .bool(let v): NSNumber(value: v)
        case .int(let v): NSNumber(value: v)
        case .double(let v): NSNumber(value: v)
        case .string(let v): v
        }
        let request = UUID()
        rememberTarget(c, value: Self.json(value, format: c.metadata?.format), request: request, at: .now)
        do {
            try await Self.withTimeout(Self.writeTimeout, "Setting \(write.type) on \(found.accessory.name)") {
                try await c.writeValue(value)
            }
        } catch let error as APIError {
            attribution.discardRequest(request)
            throw error
        } catch {
            attribution.discardRequest(request)
            throw APIError.deviceFailed("\(found.accessory.name) did not accept \(write.type): \(error.localizedDescription)")
        }
        Log.info("Set \(found.accessory.name).\(write.type)")
        // HomeKit does not echo our own writes back through the delegate.
        publishChange(c, value: write.value.json, origin: "write")
    }

    /// Runs `operation` but stops waiting after `limit`. HomeKit calls are not
    /// cancellable, so a timed-out call is left to finish in the background.
    nonisolated private static func withTimeout(
        _ limit: Duration, _ what: String, _ operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        let settled = SettleOnce()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            @Sendable func settle(_ result: Result<Void, any Error>) {
                if settled.claim() { continuation.resume(with: result) }
            }
            Task {
                do { try await operation(); settle(.success(())) } catch { settle(.failure(error)) }
            }
            Task {
                try? await Task.sleep(for: limit)
                settle(.failure(APIError.timedOut("\(what) took longer than \(limit)")))
            }
        }
    }

    // MARK: - Events

    private func rememberTarget(_ c: HMCharacteristic, value: JSONValue?, request: UUID, at now: ContinuousClock.Instant) {
        guard let value else { return }
        attribution.recordRequest(request, characteristic: c.uniqueIdentifier.uuidString, value: value,
                                  by: RequestContext.caller, cause: RequestContext.cause, at: now)
    }

    private func refreshAttribution() {
        attribution.replaceAutomations(manager.homes.flatMap { home in
            home.triggers.filter(\.isEnabled).map { automationDTO($0, in: home) }
        })
    }

    /// Logs and streams a characteristic value. `origin` says where it came
    /// from (see `HomeEvent.origin`); writes and scenes are labelled with the
    /// token and cause of the request that made them.
    private func publishChange(_ c: HMCharacteristic, value: JSONValue?, origin: String, scene: String? = nil) {
        guard let service = c.service, let accessory = service.accessory else { return }
        let type = HomeKitNames.characteristic(c)
        // Vendor values are mostly counters and diagnostics; streaming them is noise.
        guard !AccessoryDTO.isCustom(type) else { return }
        let now = ContinuousClock.now
        let observed = origin == "notification" || origin == "poll"
        if origin == "notification", let value, type != "buttonEvent",
           let last = lastObserved[c.uniqueIdentifier], last.value == value, now - last.at < Self.duplicateWindow {
            return
        }
        if observed, let value {
            lastValues[c.uniqueIdentifier] = value
            lastObserved[c.uniqueIdentifier] = (value, now)
        }
        lastRecorded[c.uniqueIdentifier] = now
        if origin == "notification" {
            watch.notified(c.uniqueIdentifier, at: now)
        } else if origin == "poll", NotificationWatch.sensorTypes.contains(type), c.isNotificationEnabled,
                  watch.polledChange(c.uniqueIdentifier, at: now) {
            Log.info("\(accessory.name) \(type) changed without a notification; renewing all registrations")
            Task { await self.renewNotifications() }
        }
        let fromRequest = origin == "write" || origin == "scene"
        var event = HomeEvent(
            type: "characteristic",
            home: home(of: accessory)?.name,
            accessoryId: accessory.uniqueIdentifier.uuidString,
            accessory: accessory.name,
            room: accessory.room?.name,
            serviceId: service.uniqueIdentifier.uuidString,
            characteristicId: c.uniqueIdentifier.uuidString,
            characteristic: type,
            value: value,
            origin: origin,
            by: fromRequest ? RequestContext.caller : nil,
            scene: scene,
            cause: fromRequest ? RequestContext.cause : nil
        )
        let isActuator = service.serviceType != HMServiceTypeAccessoryInformation
            && c.properties.contains(HMCharacteristicPropertyWritable)
            && type != "name" && type != "configuredName" && type != "identify"
        attribution.attribute(&event, isActuator: isActuator, at: now)
        events.publish(event)
    }

    /// Logs (without streaming) an unchanged value when nothing about it has
    /// been recorded for `sampleInterval`, so history can tell a steady value
    /// from missing data.
    private func sampleIfDue(_ c: HMCharacteristic, value: JSONValue, in accessory: HMAccessory) {
        let now = ContinuousClock.now
        if let last = lastRecorded[c.uniqueIdentifier], now - last < sampleInterval { return }
        let type = HomeKitNames.characteristic(c)
        guard type != "buttonEvent", !History.unrecordedTypes.contains(type), let service = c.service else { return }
        lastRecorded[c.uniqueIdentifier] = now
        events.record(HomeEvent(
            type: "characteristic",
            home: home(of: accessory)?.name,
            accessoryId: accessory.uniqueIdentifier.uuidString,
            accessory: accessory.name,
            room: accessory.room?.name,
            serviceId: service.uniqueIdentifier.uuidString,
            characteristicId: c.uniqueIdentifier.uuidString,
            characteristic: type,
            value: value,
            origin: "sample"
        ))
    }

    private func publishHomes(_ home: HMHome? = nil, _ accessory: HMAccessory? = nil) {
        events.publish(HomeEvent(type: "homes", home: home?.name, accessoryId: accessory?.uniqueIdentifier.uuidString, accessory: accessory?.name))
    }

    private func publishAutomationChange(_ trigger: HMTrigger, in home: HMHome, origin: String) {
        let id = trigger.uniqueIdentifier
        let enabled = trigger.isEnabled
        guard let previous = automationEnabled.updateValue(enabled, forKey: id), previous != enabled else { return }
        let fromRequest = origin == "write"
        events.publish(HomeEvent(
            type: "automation", home: home.name, origin: origin,
            by: fromRequest ? RequestContext.caller : nil, cause: fromRequest ? RequestContext.cause : nil,
            automationId: id.uuidString, automation: trigger.name, enabled: enabled
        ))
    }

    private func home(of accessory: HMAccessory) -> HMHome? {
        manager.homes.first { $0.accessories.contains { $0.uniqueIdentifier == accessory.uniqueIdentifier } }
    }

    /// Coalesces bursts of HomeKit graph changes into one `attach`.
    private func scheduleAttach() {
        attachTask?.cancel()
        attachTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.attach()
        }
    }

    /// Hooks delegates and change notifications on every accessory. Safe to
    /// repeat: HomeKit can replace accessory objects or drop notification
    /// registrations (after a hub restart, say), so this re-enables whatever
    /// isn't enabled, in small batches so a large home doesn't flood HomeKit.
    private func attach() async {
        let now = ContinuousClock.now
        notifyBackoff = notifyBackoff.filter { $0.value > now }
        var wanted: [(HMCharacteristic, HMAccessory)] = []
        for h in manager.homes {
            h.delegate = self
            for a in h.accessories {
                a.delegate = self
                guard a.isReachable else { continue }
                for s in a.services where s.serviceType != HMServiceTypeAccessoryInformation {
                    for c in s.characteristics where Self.isEventWorthy(c)
                        && c.properties.contains(HMCharacteristicPropertySupportsEventNotification)
                        && !c.isNotificationEnabled && !enabling.contains(c.uniqueIdentifier)
                        && notifyBackoff[c.uniqueIdentifier] == nil {
                        wanted.append((c, a))
                    }
                }
            }
        }
        guard !wanted.isEmpty else { return }
        for (c, _) in wanted { enabling.insert(c.uniqueIdentifier) }
        var failed = 0
        for batch in stride(from: 0, to: wanted.count, by: 16).map({ Array(wanted[$0..<min($0 + 16, wanted.count)]) }) {
            let refused = await withTaskGroup(of: UUID?.self) { group in
                for (c, _) in batch {
                    group.addTask {
                        do {
                            try await Self.withTimeout(Self.readTimeout, "Enabling notifications") {
                                try await c.enableNotification(true)
                            }
                            return nil
                        } catch {
                            return c.uniqueIdentifier
                        }
                    }
                }
                var refused: [UUID] = []
                for await id in group { if let id { refused.append(id) } }
                return refused
            }
            failed += refused.count
            let retryAt = ContinuousClock.now + Self.notifyRetryAfter
            for id in refused { notifyBackoff[id] = retryAt }
            try? await Task.sleep(for: .milliseconds(100))
        }
        for (c, _) in wanted { enabling.remove(c.uniqueIdentifier) }
        // Some devices refuse every time; say so when the picture changes, not every sweep.
        if wanted.count > failed || failed != lastRefused {
            Log.info("Enabled change notifications on \(wanted.count - failed) characteristics"
                + (failed > 0 ? "; \(failed) refused or timed out, retried in 30 minutes" : ""))
        }
        lastRefused = failed
    }

    /// Turns every enabled registration off and on again. After a home hub
    /// restarts or another takes over, HomeKit can keep reporting registrations
    /// as enabled while nothing is delivered, and `attach` trusts that flag.
    private func renewNotifications() async {
        guard !renewing else { return }
        renewing = true
        defer { renewing = false }
        let stale = manager.homes.flatMap(\.accessories).filter(\.isReachable).flatMap(\.services)
            .flatMap(\.characteristics).filter { $0.isNotificationEnabled && !enabling.contains($0.uniqueIdentifier) }
        for batch in stride(from: 0, to: stale.count, by: 16).map({ Array(stale[$0..<min($0 + 16, stale.count)]) }) {
            await withTaskGroup(of: Void.self) { group in
                for c in batch {
                    group.addTask {
                        try? await Self.withTimeout(Self.readTimeout, "Disabling notifications") {
                            try await c.enableNotification(false)
                        }
                    }
                }
            }
            // Back on before the next batch, so each sensor is only silent for a moment.
            await attach()
        }
        Log.info("Renewed change notifications on \(stale.count) characteristics")
    }

    /// Fallback for devices that do not send notifications: re-read on a slow
    /// interval and report anything that changed.
    private func startPolling() {
        guard let interval = pollInterval, pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self else { return }
                self.pollCount += 1
                await self.pollOnce(fullSweep: self.pollCount % Self.fullSweepEvery == 0)
            }
        }
    }

    /// A full sweep re-reads mains-powered accessories completely and repairs
    /// notification registrations; battery accessories are left to their
    /// notifications.
    private func pollOnce(fullSweep: Bool) async {
        let accessories = manager.homes.flatMap(\.accessories)
        if fullSweep {
            await read(accessories.filter { !Self.hasBattery($0) }, force: true)
        } else {
            await read(accessories)
        }
        diff(accessories)
        if fullSweep { await attach() }
    }

    /// Publishes values that changed since last seen and samples the rest.
    private func diff(_ accessories: [HMAccessory]) {
        for a in accessories where a.isReachable {
            for s in a.services where s.serviceType != HMServiceTypeAccessoryInformation {
                for c in s.characteristics where Self.isEventWorthy(c) && c.properties.contains(HMCharacteristicPropertyReadable) {
                    guard let value = Self.json(c.value, format: c.metadata?.format) else { continue }
                    if let previous = lastValues[c.uniqueIdentifier], previous != value {
                        publishChange(c, value: value, origin: "poll")
                    } else {
                        // First sight (the session's starting state) or unchanged.
                        lastValues[c.uniqueIdentifier] = value
                        sampleIfDue(c, value: value, in: a)
                    }
                }
            }
        }
    }

    /// An accessory that comes back may have changed while away, and may have
    /// lost its notification registrations.
    private func refreshReturning(_ a: HMAccessory) async {
        let ids = Set(a.services.flatMap(\.characteristics).map(\.uniqueIdentifier))
        readBackoff = readBackoff.filter { !ids.contains($0.key) }
        notifyBackoff = notifyBackoff.filter { !ids.contains($0.key) }
        await read([a], force: !Self.hasBattery(a))
        diff([a])
        await attach()
    }

    // MARK: - DTOs

    private static func inferredCategory(_ a: HMAccessory) -> String {
        let ordered = a.services.filter(\.isPrimaryService) + a.services.filter { !$0.isPrimaryService }
        return CategoryInference.infer(reported: HomeKitNames.category(a.category), serviceTypes: ordered.map(HomeKitNames.service))
    }

    private func dto(_ a: HMAccessory, in h: HMHome) -> AccessoryDTO {
        let services = a.services.map { s in
            ServiceDTO(
                id: s.uniqueIdentifier.uuidString,
                type: HomeKitNames.service(s),
                name: s.name,
                primary: s.isPrimaryService,
                characteristics: s.characteristics.filter(Self.isVisible).map(characteristicDTO)
            )
        }
        let serviceTypes = (services.filter(\.primary) + services.filter { !$0.primary }).map(\.type)
        return AccessoryDTO(
            id: a.uniqueIdentifier.uuidString,
            name: a.name,
            home: h.name,
            room: a.room?.name,
            category: CategoryInference.infer(reported: HomeKitNames.category(a.category), serviceTypes: serviceTypes),
            reachable: a.isReachable,
            bridged: a.isBridged,
            manufacturer: a.manufacturer,
            model: a.model,
            services: services
        )
    }

    private func characteristicDTO(_ c: HMCharacteristic) -> CharacteristicDTO {
        let m = c.metadata
        return CharacteristicDTO(
            id: c.uniqueIdentifier.uuidString,
            type: HomeKitNames.characteristic(c),
            label: c.localizedDescription,
            value: Self.json(c.value, format: m?.format),
            format: m?.format,
            unit: m?.units,
            min: m?.minimumValue?.doubleValue,
            max: m?.maximumValue?.doubleValue,
            step: m?.stepValue?.doubleValue,
            validValues: m?.validValues?.map(\.intValue),
            readable: c.properties.contains(HMCharacteristicPropertyReadable),
            writable: c.properties.contains(HMCharacteristicPropertyWritable),
            notifies: c.properties.contains(HMCharacteristicPropertySupportsEventNotification)
        )
    }

    private func roomDTOs(_ h: HMHome) -> [RoomDTO] {
        let entire = h.roomForEntireHome()
        return ([entire] + h.rooms).compactMap { r in
            let ids = r.accessories.map(\.uniqueIdentifier.uuidString)
            if r == entire && ids.isEmpty { return nil }
            return RoomDTO(id: r.uniqueIdentifier.uuidString, name: r.name, home: h.name, accessoryIds: ids)
        }
    }

    private func sceneDTOs(_ h: HMHome, detail: Bool = false) -> [SceneDTO] {
        Self.userScenes(h).map { sceneDTO($0, in: h, detail: detail) }
    }

    private func sceneDTO(_ set: HMActionSet, in home: HMHome, detail: Bool) -> SceneDTO {
        SceneDTO(
            id: set.uniqueIdentifier.uuidString, name: set.name, home: home.name, kind: HomeKitNames.sceneKind(set.actionSetType),
            actions: detail ? orderedActions(set).map(automationActionDTO) : nil
        )
    }

    private func orderedActions(_ set: HMActionSet) -> [HMAction] {
        set.actions.sorted { $0.uniqueIdentifier.uuidString < $1.uniqueIdentifier.uuidString }
    }

    private func automationDTO(_ trigger: HMTrigger, in home: HMHome) -> AutomationDTO {
        var dto = AutomationDTO(
            id: trigger.uniqueIdentifier.uuidString, name: trigger.name, home: home.name, enabled: trigger.isEnabled,
            lastFired: trigger.lastFireDate.map(Self.automationDate), kind: .other,
            actionSets: trigger.actionSets.map { set in
                AutomationActionSetDTO(
                    id: set.uniqueIdentifier.uuidString, name: set.name, type: HomeKitNames.sceneKind(set.actionSetType),
                    actions: orderedActions(set).map(automationActionDTO)
                )
            }
        )
        switch trigger {
        case let event as HMEventTrigger:
            dto.kind = .event
            dto.events = event.events.map(automationEventDTO)
            if !event.endEvents.isEmpty { dto.endEvents = event.endEvents.map(automationEventDTO) }
            dto.recurrences = event.recurrences ?? []
            dto.executeOnce = event.executeOnce
            dto.predicate = event.predicate.map { structuredPredicate($0) ?? .string($0.predicateFormat) }
        case let timer as HMTimerTrigger:
            dto.kind = .timer
            dto.fireDate = Self.automationDate(timer.fireDate)
            dto.timeZone = timer.timeZone?.identifier
            dto.recurrence = timer.recurrence
        default:
            break
        }
        return dto
    }

    private static func automationDate(_ date: Date) -> String {
        date.ISO8601Format(.init(includingFractionalSeconds: true))
    }

    private func automationEventDTO(_ event: HMEvent) -> AutomationEventDTO {
        switch event {
        case let event as HMCharacteristicEvent<NSCopying>:
            return AutomationEventDTO(
                type: .characteristic, characteristic: automationCharacteristicDTO(event.characteristic),
                triggerValue: Self.json(event.triggerValue, format: event.characteristic.metadata?.format)
            )
        case let event as HMCharacteristicThresholdRangeEvent:
            return AutomationEventDTO(
                type: .thresholdRange, characteristic: automationCharacteristicDTO(event.characteristic),
                min: event.thresholdRange.minValue?.doubleValue, max: event.thresholdRange.maxValue?.doubleValue
            )
        case let event as HMSignificantTimeEvent:
            return AutomationEventDTO(type: .significantTime, significantEvent: Self.significantEventName(event.significantEvent), offset: event.offset)
        case let event as HMCalendarEvent:
            return AutomationEventDTO(type: .calendar, dateComponents: event.fireDateComponents)
        case let event as HMLocationEvent:
            return AutomationEventDTO(type: .location, region: event.region.map { region in
                let circle = region as? CLCircularRegion
                return AutomationEventDTO.Region(
                    identifier: region.identifier, notifyOnEntry: region.notifyOnEntry, notifyOnExit: region.notifyOnExit,
                    latitude: circle?.center.latitude, longitude: circle?.center.longitude, radius: circle?.radius
                )
            })
        case let event as HMPresenceEvent:
            return Self.presenceEventDTO(event)
        case let event as HMDurationEvent:
            return AutomationEventDTO(type: .duration, duration: event.duration)
        default:
            return AutomationEventDTO(type: .unknown, description: event.description, class: NSStringFromClass(type(of: event)))
        }
    }

    private static func significantEventName(_ value: HMSignificantEvent) -> String {
        switch value {
        case .sunrise: "sunrise"
        case .sunset: "sunset"
        default: value.rawValue
        }
    }

    private static func presenceEventDTO(_ event: HMPresenceEvent) -> AutomationEventDTO {
        let presenceType = switch event.presenceEventType {
        case .everyEntry: "everyEntry"
        case .everyExit: "everyExit"
        case .firstEntry: "firstEntry"
        case .lastExit: "lastExit"
        default: String(event.presenceEventType.rawValue)
        }
        let userType = switch event.presenceUserType {
        case .currentUser: "currentUser"
        case .homeUsers: "homeUsers"
        case .customUsers: "customUsers"
        default: String(event.presenceUserType.rawValue)
        }
        return AutomationEventDTO(type: .presence, userType: userType, presenceType: presenceType)
    }

    private func automationActionDTO(_ action: HMAction) -> AutomationActionDTO {
        guard let write = action as? HMCharacteristicWriteAction<NSCopying> else {
            return AutomationActionDTO(type: .unknown, class: NSStringFromClass(type(of: action)))
        }
        return AutomationActionDTO(
            type: .characteristicWrite, characteristic: automationCharacteristicDTO(write.characteristic),
            targetValue: Self.json(write.targetValue, format: write.characteristic.metadata?.format)
        )
    }

    private func automationCharacteristicDTO(_ characteristic: HMCharacteristic) -> AutomationCharacteristicDTO {
        let service = characteristic.service
        let accessory = service?.accessory
        return AutomationCharacteristicDTO(
            id: characteristic.uniqueIdentifier.uuidString, type: HomeKitNames.characteristic(characteristic),
            label: characteristic.localizedDescription, serviceId: service?.uniqueIdentifier.uuidString,
            accessoryId: accessory?.uniqueIdentifier.uuidString, accessory: accessory?.name, room: accessory?.room?.name
        )
    }

    private func structuredPredicate(_ predicate: NSPredicate) -> JSONValue? {
        if let compound = predicate as? NSCompoundPredicate {
            let type: String
            switch compound.compoundPredicateType {
            case .and: type = "and"
            case .or: type = "or"
            case .not: type = "not"
            @unknown default: return nil
            }
            let parts = compound.subpredicates.compactMap { $0 as? NSPredicate }
            guard parts.count == compound.subpredicates.count else { return nil }
            if compound.compoundPredicateType == .and, let characteristic = characteristicPredicate(parts) {
                return characteristic
            }
            let children = parts.compactMap(structuredPredicate)
            guard children.count == parts.count else { return nil }
            return .object(["type": .string(type), "predicates": .array(children)])
        }
        guard let comparison = predicate as? NSComparisonPredicate, let comparisonOperator = Self.comparisonOperator(comparison),
              let left = predicateExpression(comparison.leftExpression), let right = predicateExpression(comparison.rightExpression) else {
            return nil
        }
        return .object(["type": .string("comparison"), "operator": .string(comparisonOperator), "left": left, "right": right])
    }

    /// HomeKit builds a characteristic condition as `characteristic == object AND characteristicValue <op> value`.
    private func characteristicPredicate(_ parts: [NSPredicate]) -> JSONValue? {
        guard parts.count == 2, let first = parts[0] as? NSComparisonPredicate, let second = parts[1] as? NSComparisonPredicate,
              let firstKey = Self.predicateKeyPath(first.leftExpression), let secondKey = Self.predicateKeyPath(second.leftExpression) else {
            return nil
        }
        let (address, comparison) = firstKey == HMCharacteristicKeyPath ? (first, second) : (second, first)
        let valueKey = firstKey == HMCharacteristicKeyPath ? secondKey : firstKey
        let addressKey = firstKey == HMCharacteristicKeyPath ? firstKey : secondKey
        guard addressKey == HMCharacteristicKeyPath, valueKey == HMCharacteristicValueKeyPath,
              Self.comparisonOperator(address) == "==", let comparisonOperator = Self.comparisonOperator(comparison),
              address.rightExpression.expressionType == .constantValue,
              let characteristic = address.rightExpression.constantValue as? HMCharacteristic,
              comparison.rightExpression.expressionType == .constantValue,
              let reference = Self.encodedJSON(automationCharacteristicDTO(characteristic)),
              let value = Self.predicateConstant(comparison.rightExpression.constantValue, format: characteristic.metadata?.format) else {
            return nil
        }
        return .object([
            "type": .string("characteristic"), "characteristic": reference,
            "operator": .string(comparisonOperator), "value": value,
        ])
    }

    private static func comparisonOperator(_ comparison: NSComparisonPredicate) -> String? {
        guard comparison.comparisonPredicateModifier == .direct, comparison.options.isEmpty else { return nil }
        return switch comparison.predicateOperatorType {
        case .lessThan: "<"
        case .lessThanOrEqualTo: "<="
        case .greaterThan: ">"
        case .greaterThanOrEqualTo: ">="
        case .equalTo: "=="
        case .notEqualTo: "!="
        default: nil
        }
    }

    private static func predicateKeyPath(_ expression: NSExpression) -> String? {
        expression.expressionType == .keyPath ? expression.keyPath : nil
    }

    private func predicateExpression(_ expression: NSExpression) -> JSONValue? {
        switch expression.expressionType {
        case .keyPath:
            return .object(["type": .string("keyPath"), "keyPath": .string(expression.keyPath)])
        case .function:
            let args = expression.arguments ?? []
            if expression.function == "now", args.isEmpty { return .object(["type": .string("now")]) }
            // HomeKit expresses an offset from sunrise or sunset by shifting now() in the comparison.
            guard expression.function == "add:to:", args.count == 2, args[0].expressionType == .function,
                  args[0].function == "now", args[0].arguments?.isEmpty == true, args[1].expressionType == .constantValue,
                  let offset = args[1].constantValue as? DateComponents, let fields = Self.encodedJSON(offset) else { return nil }
            return .object(["type": .string("now"), "offset": fields])
        case .constantValue:
            switch expression.constantValue {
            case let components as DateComponents:
                return Self.encodedJSON(components).map { .object(["type": .string("dateComponents"), "value": $0]) }
            case let date as Date:
                return .object(["type": .string("date"), "value": .string(Self.automationDate(date))])
            case let characteristic as HMCharacteristic:
                return Self.encodedJSON(automationCharacteristicDTO(characteristic)).map {
                    .object(["type": .string("characteristic"), "value": $0])
                }
            case let presence as HMPresenceEvent:
                return Self.encodedJSON(Self.presenceEventDTO(presence))
            default:
                return Self.predicateConstant(expression.constantValue).map { .object(["type": .string("constant"), "value": $0]) }
            }
        default:
            return nil
        }
    }

    private static func predicateConstant(_ value: Any?, format: String? = nil) -> JSONValue? {
        switch value {
        case nil, is NSNull: return .null
        case is String, is NSNumber, is Data: return json(value, format: format)
        default: return nil
        }
    }

    private static func encodedJSON<T: Encodable>(_ value: T) -> JSONValue? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// Scenes as the Home app shows them; automation-owned action sets are hidden.
    private static func userScenes(_ h: HMHome) -> [HMActionSet] {
        h.actionSets.filter { $0.actionSetType != HMActionSetTypeTriggerOwned }
    }

    private static func isVisible(_ c: HMCharacteristic) -> Bool {
        !c.properties.contains(HMCharacteristicPropertyHidden)
    }

    private static func hasBattery(_ a: HMAccessory) -> Bool {
        a.services.contains { $0.serviceType == HMServiceTypeBattery }
    }

    private static func isEventWorthy(_ c: HMCharacteristic) -> Bool {
        isVisible(c) && !AccessoryDTO.isCustom(HomeKitNames.characteristic(c))
    }

    static func json(_ value: Any?, format: String?) -> JSONValue? {
        guard let value else { return nil }
        switch value {
        case let n as NSNumber:
            switch format {
            case HMCharacteristicMetadataFormatBool: return .bool(n.boolValue)
            // Devices send float32, so 22.7 arrives as 22.700000762939453.
            case HMCharacteristicMetadataFormatFloat: return .double((n.doubleValue * 10_000).rounded() / 10_000)
            case HMCharacteristicMetadataFormatInt, HMCharacteristicMetadataFormatUInt8, HMCharacteristicMetadataFormatUInt16,
                 HMCharacteristicMetadataFormatUInt32, HMCharacteristicMetadataFormatUInt64:
                return .int(n.intValue)
            default:
                if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
                return CFNumberIsFloatType(n) ? .double(n.doubleValue) : .int(n.intValue)
            }
        case let s as String:
            return .string(s)
        case let d as Data:
            return .string(d.base64EncodedString())
        case let list as [Any]:
            return .array(list.compactMap { json($0, format: nil) })
        default:
            return .string(String(describing: value))
        }
    }
}

/// Lets exactly one of several racing callbacks win.
private final class SettleOnce: Sendable {
    private let done = Mutex(false)

    func claim() -> Bool {
        done.withLock { done in
            defer { done = true }
            return !done
        }
    }
}

// MARK: - HomeKit delegates

extension HomeKitStore: HMHomeManagerDelegate, HMHomeDelegate, HMAccessoryDelegate {
    nonisolated func homeManagerDidUpdateHomes(_ manager: HMHomeManager) {
        Task { @MainActor in
            let first = !self.homesLoaded
            self.homesLoaded = true
            var triggerIds: Set<UUID> = []
            for home in manager.homes {
                home.delegate = self
                for trigger in home.triggers {
                    triggerIds.insert(trigger.uniqueIdentifier)
                    self.publishAutomationChange(trigger, in: home, origin: "notification")
                }
            }
            self.automationEnabled = self.automationEnabled.filter { triggerIds.contains($0.key) }
            self.refreshAttribution()
            Log.info("HomeKit has \(manager.homes.count) home(s), \(manager.homes.reduce(0) { $0 + $1.accessories.count }) accessories")
            if let access = await self.status().detail { Log.info("HomeKit access: \(access)") }
            if first {
                Task { await self.attach() }
                await self.pollOnce(fullSweep: true)
                self.startPolling()
            } else {
                self.scheduleAttach()
            }
            self.publishHomes()
        }
    }

    nonisolated func homeManager(_ manager: HMHomeManager, didUpdate status: HMHomeManagerAuthorizationStatus) {
        Log.info("HomeKit authorization status changed: \(status.rawValue)")
    }

    nonisolated func home(_ home: HMHome, didAdd accessory: HMAccessory) {
        Task { @MainActor in
            self.scheduleAttach()
            self.publishHomes(home, accessory)
        }
    }

    nonisolated func home(_ home: HMHome, didRemove accessory: HMAccessory) {
        Task { @MainActor in self.publishHomes(home, accessory) }
    }

    nonisolated func home(_ home: HMHome, didUpdate room: HMRoom, for accessory: HMAccessory) {
        Task { @MainActor in self.publishHomes(home, accessory) }
    }

    nonisolated func home(_ home: HMHome, didAdd trigger: HMTrigger) {
        Task { @MainActor in
            self.automationEnabled[trigger.uniqueIdentifier] = trigger.isEnabled
            self.refreshAttribution()
        }
    }

    nonisolated func home(_ home: HMHome, didRemove trigger: HMTrigger) {
        Task { @MainActor in
            self.automationEnabled.removeValue(forKey: trigger.uniqueIdentifier)
            self.refreshAttribution()
        }
    }

    nonisolated func home(_ home: HMHome, didUpdate trigger: HMTrigger) {
        Task { @MainActor in
            self.refreshAttribution()
            self.publishAutomationChange(trigger, in: home, origin: "notification")
        }
    }

    nonisolated func home(_ home: HMHome, didUpdateNameFor trigger: HMTrigger) {
        Task { @MainActor in self.refreshAttribution() }
    }

    nonisolated func home(_ home: HMHome, didUpdateActionsFor actionSet: HMActionSet) {
        Task { @MainActor in self.refreshAttribution() }
    }

    nonisolated func home(_ home: HMHome, didRemove actionSet: HMActionSet) {
        Task { @MainActor in self.refreshAttribution() }
    }

    nonisolated func home(_ home: HMHome, didUpdate homeHubState: HMHomeHubState) {
        Task { @MainActor in
            Log.info("\(home.name): home hub state is now \(homeHubState.rawValue)")
            if homeHubState == .connected { await self.renewNotifications() }
        }
    }

    nonisolated func accessoryDidUpdateName(_ accessory: HMAccessory) {
        Task { @MainActor in self.publishHomes(self.home(of: accessory), accessory) }
    }

    nonisolated func accessoryDidUpdateServices(_ accessory: HMAccessory) {
        Task { @MainActor in
            self.scheduleAttach()
            self.publishHomes(self.home(of: accessory), accessory)
        }
    }

    nonisolated func accessory(_ accessory: HMAccessory, service: HMService, didUpdateValueFor characteristic: HMCharacteristic) {
        Task { @MainActor in
            self.publishChange(characteristic, value: Self.json(characteristic.value, format: characteristic.metadata?.format), origin: "notification")
        }
    }

    nonisolated func accessoryDidUpdateReachability(_ accessory: HMAccessory) {
        Task { @MainActor in
            self.events.publish(HomeEvent(
                type: "reachability",
                home: self.home(of: accessory)?.name,
                accessoryId: accessory.uniqueIdentifier.uuidString,
                accessory: accessory.name,
                room: accessory.room?.name,
                reachable: accessory.isReachable
            ))
            if accessory.isReachable { await self.refreshReturning(accessory) }
        }
    }
}
