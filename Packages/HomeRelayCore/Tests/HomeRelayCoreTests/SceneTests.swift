import Foundation
import Testing
@testable import HomeRelayCore

@Suite struct SceneRouteTests {
    private let path = "/api/v1/scenes"

    @Test func readsSummaryAndDetailedScenesWithAReadToken() async throws {
        let server = try await TestServer()
        let (summaryStatus, summaryData) = try await server.request("GET", path, token: TestServer.read)
        #expect(summaryStatus == 200)
        let summary = try JSONDecoder().decode([[String: JSONValue]].self, from: summaryData)
        #expect(summary.map { $0["id"] } == [.string("SC-1"), .string("SC-2")])
        #expect(summary.allSatisfy { $0["actions"] == nil })

        let (detailStatus, detailData) = try await server.request("GET", path + "?detail=true", token: TestServer.read)
        #expect(detailStatus == 200)
        let scenes = try JSONDecoder().decode([SceneDTO].self, from: detailData)
        #expect(scenes.first?.actions == [])
        let movie = try #require(scenes.last)
        let first = try #require(movie.actions?.first)
        #expect(first.type == .characteristicWrite)
        #expect(first.characteristic?.id == "C-ON")
        #expect(first.characteristic?.accessoryId == "LAMP-1")
        #expect(first.targetValue == .bool(false))
        #expect(movie.actions?.last == AutomationActionDTO(type: .unknown, class: "HMShortcutAction"))

        let (oneStatus, oneData) = try await server.request("GET", path + "/sc-2?home=home-1", token: TestServer.read)
        #expect(oneStatus == 200)
        #expect(try JSONDecoder().decode(SceneDTO.self, from: oneData) == movie)
        #expect(try await server.request("GET", path + "/SC-2?home=Workshop", token: TestServer.read).0 == 404)
    }

    @Test func createsAndReusesASceneByName() async throws {
        let server = try await TestServer()
        let target = path + "/Studio%20Evening?home=HOME-1"
        let before = try await server.request("PUT", target, body: #"{"actions":[]}"#)
        #expect(before.0 == 404)
        let body = #"{"actions":[{"accessoryId":"lamp-1","values":{"on":"on","brightness":150}}],"create":true}"#
        let (status, data) = try await server.request("PUT", target, body: body)
        #expect(status == 200)
        let created = try JSONDecoder().decode(SceneDTO.self, from: data)
        #expect(created.name == "Studio Evening")
        #expect(created.kind == "user")
        #expect(created.actions?.map(\.targetValue) == [.bool(true), .int(100)])
        let (repeatedStatus, repeatedData) = try await server.request("PUT", target, body: body)
        #expect(repeatedStatus == 200)
        #expect(try JSONDecoder().decode(SceneDTO.self, from: repeatedData) == created)
        #expect(await server.home.lamp.state["on"] == .bool(false))
    }

    @Test func validatesBeforeCreatingAndRefusesToCreateAMissingID() async throws {
        let server = try await TestServer()
        let body = #"{"actions":[{"accessoryId":"MISSING","values":{"on":true}}],"create":true}"#
        #expect(try await server.request("PUT", path + "/Studio%20Evening", body: body).0 == 404)
        let id = UUID().uuidString
        #expect(try await server.request("PUT", path + "/" + id, body: #"{"actions":[],"create":true}"#).0 == 404)
        let (_, data) = try await server.request("GET", path)
        #expect(try JSONDecoder().decode([SceneDTO].self, from: data).map(\.id) == ["SC-1", "SC-2"])
    }

    @Test func replacesCharacteristicActionsAndKeepsUnknownActions() async throws {
        let server = try await TestServer()
        let body = #"{"actions":[{"accessoryId":"LAMP-1","values":{"brightness":42.6}},{"accessoryId":"FAN-1","values":{"on":true}}]}"#
        let (status, data) = try await server.request("PUT", path + "/SC-2", body: body)
        #expect(status == 200)
        let updated = try JSONDecoder().decode(SceneDTO.self, from: data)
        #expect(updated.id == "SC-2")
        let actions = try #require(updated.actions)
        let writes = actions.filter { $0.type == .characteristicWrite }
        #expect(writes.map { $0.characteristic?.id } == ["C-BRI", "C-ACT"])
        #expect(writes.map(\.targetValue) == [.int(43), .int(1)])
        #expect(actions.contains(AutomationActionDTO(type: .unknown, class: "HMShortcutAction")))

        let (clearStatus, clearData) = try await server.request("PUT", path + "/SC-2", body: #"{"actions":[]}"#)
        #expect(clearStatus == 200)
        #expect(try JSONDecoder().decode(SceneDTO.self, from: clearData).actions == [
            AutomationActionDTO(type: .unknown, class: "HMShortcutAction"),
        ])
    }

    @Test func replacesSceneAfterInPlaceConflictAndReturnsNewID() async throws {
        let server = try await TestServer()
        let original = try await createSceneForReplacement(server)
        await server.home.simulateSceneConflict(.inPlace)

        let (status, data) = try await server.request("PUT", path + "/" + original.id, body: replacementBody)
        #expect(status == 200)
        let replacement = try JSONDecoder().decode(SceneDTO.self, from: data)
        #expect(replacement.id != original.id)
        #expect(replacement.name == original.name)
        #expect(replacement.actions?.map { $0.characteristic?.id } == ["C-ON", "C-BRI", "C-ACT"])
        #expect(replacement.actions?.map(\.targetValue) == [.bool(true), .int(43), .int(1)])
        #expect(try await server.request("GET", path + "/" + original.id).0 == 404)
        let (getStatus, getData) = try await server.request("GET", path + "/" + replacement.id)
        #expect(getStatus == 200)
        #expect(try JSONDecoder().decode(SceneDTO.self, from: getData) == replacement)
        #expect(try await server.home.scenes(home: nil, detail: false).map(\.id) == ["SC-1", "SC-2", replacement.id])
    }

    @Test(arguments: [FakeHome.SceneConflict.populate, .rename, .removeOriginal])
    func failedReplacementCleansUpAndKeepsOriginal(_ conflict: FakeHome.SceneConflict) async throws {
        let server = try await TestServer()
        let original = try await createSceneForReplacement(server)
        await server.home.simulateSceneConflict(conflict)

        let (status, data) = try await server.request("PUT", path + "/" + original.id, body: replacementBody)
        #expect(status == 502)
        #expect(try code(data) == "scene_edit_failed")
        let envelope = try JSONDecoder().decode([String: [String: String]].self, from: data)
        let message = try #require(envelope["error"]?["message"])
        #expect(message.contains("Scene replacement failed"))
        #expect(message.contains("HMErrorDomain 1"))
        switch conflict {
        case .populate: #expect(message.contains("Fake HomeKit rejected the fan action"))
        case .rename: #expect(message.contains("Fake HomeKit rejected renaming the replacement"))
        case .removeOriginal: #expect(message.contains("Fake HomeKit rejected removing the original"))
        case .inPlace: Issue.record("Expected a replacement failure")
        }
        #expect(try await server.home.scene(id: original.id, home: nil) == original)
        #expect(try await server.home.scenes(home: nil, detail: false).map(\.id) == ["SC-1", "SC-2", original.id])
    }

    @Test func conflictPreservesScenesWithUnsupportedActions() async throws {
        let server = try await TestServer()
        let original = try await server.home.scene(id: "SC-2", home: nil)
        await server.home.simulateSceneConflict(.inPlace)
        let body = #"{"actions":[{"accessoryId":"FAN-1","values":{"on":true}}]}"#

        let (status, data) = try await server.request("PUT", path + "/SC-2", body: body)
        #expect(status == 502)
        #expect(try code(data) == "scene_edit_failed")
        #expect(try await server.home.scene(id: "SC-2", home: nil) == original)
        #expect(try await server.home.scenes(home: nil, detail: false).map(\.id) == ["SC-1", "SC-2"])
    }

    private var replacementBody: String {
        #"{"actions":[{"accessoryId":"LAMP-1","values":{"on":true,"brightness":43}},{"accessoryId":"FAN-1","values":{"on":true}}]}"#
    }

    private func createSceneForReplacement(_ server: TestServer) async throws -> SceneDTO {
        let body = #"{"actions":[{"accessoryId":"LAMP-1","values":{"on":true}}],"create":true}"#
        let (status, data) = try await server.request("PUT", path + "/Studio%20Evening", body: body)
        try #require(status == 200)
        return try JSONDecoder().decode(SceneDTO.self, from: data)
    }

    @Test(arguments: [
        #"{"actions":[{"accessoryId":"LAMP-1","values":{"on":true}},{"accessoryId":"FAN-1","values":{"active":"wrong"}}]}"#,
        #"{"actions":[{"accessoryId":"LAMP-1","values":{"brightness":[]}}]}"#,
        #"{"actions":[{"accessoryId":"LAMP-1","values":{"unknown":true}}]}"#,
        #"{"actions":[{"accessoryId":"FAN-1","values":{"active":1,"on":true}}]}"#,
        #"{"actions":[{"accessoryId":"LAMP-1","values":{"on":true}},{"accessoryId":"lamp-1","values":{"on":false}}]}"#,
    ])
    func validatesAllValuesBeforeEditing(_ body: String) async throws {
        let server = try await TestServer()
        let target = path + "/SC-2"
        let (_, before) = try await server.request("GET", target)
        let (status, error) = try await server.request("PUT", target, body: body)
        #expect(status == 422)
        #expect(try code(error) == "invalid_value")
        let (_, after) = try await server.request("GET", target)
        #expect(after == before)
    }

    @Test(arguments: ["SC-1", "SET-1"])
    func protectsBuiltInAndTriggerOwnedSets(_ id: String) async throws {
        let server = try await TestServer()
        let target = path + "/" + id
        let (put, putError) = try await server.request("PUT", target, body: #"{"actions":[],"create":true}"#)
        #expect(put == 403)
        #expect(try code(putError) == "scene_protected")
        let (delete, deleteError) = try await server.request("DELETE", target)
        #expect(delete == 403)
        #expect(try code(deleteError) == "scene_protected")
    }

    @Test func refusesReadTokensForBothWrites() async throws {
        let server = try await TestServer()
        let target = path + "/SC-2"
        let (put, putError) = try await server.request("PUT", target, token: TestServer.read, body: #"{"actions":[]}"#)
        #expect(put == 403)
        #expect(try code(putError) == "forbidden")
        let (delete, deleteError) = try await server.request("DELETE", target, token: TestServer.read)
        #expect(delete == 403)
        #expect(try code(deleteError) == "forbidden")
    }

    @Test(.timeLimit(.minutes(1))) func writesPublishHomesAndDeleteByID() async throws {
        let server = try await TestServer()
        var changes = server.events.subscribe().makeAsyncIterator()
        #expect(try await server.request("PUT", path + "/Movie", body: #"{"actions":[]}"#).0 == 200)
        #expect(await changes.next()?.event.type == "homes")
        #expect(try await server.request("DELETE", path + "/Movie").0 == 404)
        let (status, data) = try await server.request("DELETE", path + "/sc-2")
        #expect(status == 204)
        #expect(data.isEmpty)
        let deletion = await changes.next()?.event
        #expect(deletion?.type == "homes")
        #expect(deletion?.home == "Home")
        #expect(try await server.request("GET", path + "/SC-2").0 == 404)
    }

    private func code(_ data: Data) throws -> String? {
        let envelope = try JSONDecoder().decode([String: [String: String]].self, from: data)
        return envelope["error"]?["code"]
    }
}

@Test func failedSceneEditReportsProgressAndSkipsRemovals() async {
    let current = ["on", "brightness"].map { id in
        AutomationActionDTO(type: .characteristicWrite, characteristic: AutomationCharacteristicDTO(
            id: id, type: id, label: id, serviceId: nil, accessoryId: nil, accessory: nil, room: nil
        ))
    }
    let writes = [
        PlannedWrite(characteristicId: "active", type: "active", value: .int(1)),
        PlannedWrite(characteristicId: "on", type: "on", value: .bool(true)),
    ]
    let edits = SceneEdits.plan(writes, current: current) { _, _ in false }
    var applied: [String] = []
    do {
        try await SceneEdits.apply(edits, detail: { _ in "accessory=\"Desk Lamp\"" }) { operation in
            switch operation {
            case .add(let write): applied.append(write.characteristicId)
            case .update: throw APIError.deviceFailed("update rejected")
            case .remove: Issue.record("Removal ran after a failed update")
            }
        }
        Issue.record("The failed update should fail the edit")
    } catch {
        #expect(error.status == 502)
        #expect(error.code == "scene_edit_failed")
        #expect(error.message.contains("Failed at: update on (on) [accessory=\"Desk Lamp\"]"))
        #expect(error.message.contains("Applied: add active (active)."))
        #expect(error.message.contains("Not applied: update on (on), remove brightness (brightness)"))
    }
    #expect(applied == ["active"])
}
