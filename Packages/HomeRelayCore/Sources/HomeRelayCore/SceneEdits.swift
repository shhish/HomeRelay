import Foundation

public struct SceneAccessoryActions: Sendable {
    public let accessoryId: String
    public let values: [String: JSONValue]

    public init(accessoryId: String, values: [String: JSONValue]) {
        self.accessoryId = accessoryId
        self.values = values
    }
}

public struct SceneEdit: Sendable {
    public enum Operation: Sendable {
        case add(PlannedWrite)
        case update(Int, PlannedWrite)
        case remove(Int)
    }

    public let operation: Operation
    public let description: String
}

public enum SceneEdits {
    /// Resolve and validate every target before changing the action set.
    public static func writes(
        _ actions: [SceneAccessoryActions], accessory: (String) -> AccessoryDTO?
    ) throws(APIError) -> [PlannedWrite] {
        var ids: Set<String> = []
        var writes: [PlannedWrite] = []
        for action in actions {
            guard let target = accessory(action.accessoryId) else {
                throw .notFound("No accessory with id \(action.accessoryId) in the scene's home")
            }
            for write in try WritePlanner.plan(action.values, for: target) {
                guard ids.insert(write.characteristicId).inserted else {
                    throw .unprocessable("Multiple actions target \(target.name).\(write.type) (\(write.characteristicId))")
                }
                writes.append(write)
            }
        }
        return writes
    }

    /// Indices in the plan refer to the original action list.
    public static func plan(
        _ writes: [PlannedWrite], current: [AutomationActionDTO],
        isCurrentValue: (Int, PlannedWrite) -> Bool
    ) -> [SceneEdit] {
        var existing: [String: Int] = [:]
        for (index, action) in current.enumerated() where action.type == .characteristicWrite {
            if let id = action.characteristic?.id, existing[id] == nil { existing[id] = index }
        }
        var kept: Set<Int> = []
        var edits: [SceneEdit] = []
        for write in writes {
            let label = "\(write.type) (\(write.characteristicId))"
            if let index = existing[write.characteristicId] {
                kept.insert(index)
                if !isCurrentValue(index, write) {
                    edits.append(SceneEdit(operation: .update(index, write), description: "update \(label)"))
                }
            } else {
                edits.append(SceneEdit(operation: .add(write), description: "add \(label)"))
            }
        }
        for (index, action) in current.enumerated() where action.type == .characteristicWrite && !kept.contains(index) {
            if let target = action.characteristic {
                edits.append(SceneEdit(operation: .remove(index), description: "remove \(target.type) (\(target.id))"))
            }
        }
        return edits
    }

    public static func apply(
        _ edits: [SceneEdit], after prior: [String] = [], isolation: isolated (any Actor)? = #isolation,
        detail: (SceneEdit.Operation) -> String? = { _ in nil },
        recover: (any Error) async throws -> Bool = { _ in false },
        perform: (SceneEdit.Operation) async throws -> Void
    ) async throws(APIError) {
        var applied = prior
        for (index, edit) in edits.enumerated() {
            do {
                try await perform(edit.operation)
                applied.append(edit.description)
            } catch {
                let original = failure(error, applied: applied, pending: edits[index...].map(\.description),
                                       detail: detail(edit.operation))
                do {
                    if try await recover(error) { return }
                } catch {
                    throw APIError(status: 502, code: "scene_edit_failed",
                                   message: "Scene replacement failed. \(describe(error)). In-place edit failed. \(original.message)")
                }
                throw original
            }
        }
    }

    public static func replace<Scene: Sendable>(
        _ original: Scene, named name: String, isolation: isolated (any Actor)? = #isolation,
        validateOriginal: () throws -> Void,
        create: (String) async throws -> Scene,
        populate: (Scene) async throws -> Void,
        rename: (Scene, String) async throws -> Void,
        remove: (Scene) async throws -> Void
    ) async throws(APIError) -> Scene {
        let stagingName = "HomeRelay \(UUID().uuidString.prefix(12))"
        let backupName = "HomeRelay \(UUID().uuidString.prefix(12))"
        var step = "validate the original scene"
        var staging: Scene?
        var originalRenamed = false
        var stagingRenamed = false
        do {
            try validateOriginal()
            step = "create a temporary scene"
            let replacement = try await create(stagingName)
            staging = replacement
            step = "populate the temporary scene"
            try await populate(replacement)

            // HomeKit requires unique names. Keep the original intact until
            // the replacement is named, so a rename failure can be rolled back.
            step = "prepare to rename the original scene"
            try validateOriginal()
            step = "rename the original scene temporarily"
            try await rename(original, backupName)
            originalRenamed = true
            step = "rename the replacement to the original name"
            try await rename(replacement, name)
            stagingRenamed = true
            step = "remove the original scene"
            try validateOriginal()
            try await remove(original)
            return replacement
        } catch {
            var message = "Could not \(step). \(describe(error))"
            if let staging {
                do {
                    try await retryCleanup { try await remove(staging) }
                    stagingRenamed = false
                } catch {
                    let remainingName = stagingRenamed ? name : stagingName
                    message += ". Could not remove replacement '\(remainingName)'. \(describe(error))"
                }
            }
            if originalRenamed {
                if stagingRenamed {
                    message += ". Original scene remains under '\(backupName)'"
                } else {
                    do {
                        try await retryCleanup { try await rename(original, name) }
                    } catch {
                        message += ". Could not restore original name from '\(backupName)'. \(describe(error))"
                    }
                }
            }
            throw APIError(status: 502, code: "scene_edit_failed", message: message)
        }
    }

    private static func retryCleanup(
        isolation: isolated (any Actor)? = #isolation, _ operation: () async throws -> Void
    ) async throws {
        do { try await operation() } catch { try await operation() }
    }

    public static func failure(_ error: any Error, applied: [String], pending: [String], detail: String? = nil) -> APIError {
        let completed = applied.isEmpty ? "none" : applied.joined(separator: ", ")
        let failed = (pending.first ?? "?") + (detail.map { " [\($0)]" } ?? "")
        // Lead with HomeKit's own error so a truncated log line still says why.
        return APIError(
            status: 502, code: "scene_edit_failed",
            message: "\(describe(error)). Failed at: \(failed). Applied: \(completed). Not applied: \(pending.joined(separator: ", "))"
        )
    }

    private static func describe(_ error: any Error) -> String {
        if let api = error as? APIError { return api.message }
        let ns = error as NSError
        return "HomeKit \(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }
}
