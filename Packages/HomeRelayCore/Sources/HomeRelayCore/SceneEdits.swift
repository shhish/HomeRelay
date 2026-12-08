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
        perform: (SceneEdit.Operation) async throws -> Void
    ) async throws(APIError) {
        var applied = prior
        for (index, edit) in edits.enumerated() {
            do {
                try await perform(edit.operation)
                applied.append(edit.description)
            } catch {
                throw failure(error, applied: applied, pending: edits[index...].map(\.description))
            }
        }
    }

    public static func failure(_ error: any Error, applied: [String], pending: [String]) -> APIError {
        let completed = applied.isEmpty ? "none" : applied.joined(separator: ", ")
        let ns = error as NSError
        // Lead with HomeKit's own error so a truncated log line still says why.
        return APIError(
            status: 502, code: "scene_edit_failed",
            message: "HomeKit \(ns.domain) \(ns.code): \(error.localizedDescription). Failed at: \(pending.first ?? "?"). Applied: \(completed). Not applied: \(pending.joined(separator: ", "))"
        )
    }
}
