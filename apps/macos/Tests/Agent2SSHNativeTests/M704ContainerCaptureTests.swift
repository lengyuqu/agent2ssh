import Foundation
import Testing
@testable import Agent2SSHNative

@Suite struct M704ContainerCaptureTests {
    @Test func selectionSnapshotUsesDaemonWireKeys() throws {
        let target = ContainerDiscoveryTarget(
            id: "apple_exec:local:proof", platform: "apple", context: "local",
            containerId: "proof", containerName: "Proof", image: "probe", status: "running",
            execArgs: ["exec", "-it", "proof", "/bin/sh"], execBinary: "/usr/local/bin/container",
            namespace: nil, instanceId: "2026-12-01T00:00:00Z"
        )
        let selected = SingleTarget.container(ContainerCaptureTarget(target))
        let host = try #require(selected.hostField)
        #expect(selected.isLocal)
        #expect(host == "local:apple:proof")
        let request = ExecutionRequest(host: host, command: "printf marker", containerTarget: selected.containerTarget)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let root = try #require(JSONSerialization.jsonObject(with: encoder.encode(request)) as? [String: Any])
        let evidence = try #require(root["container_target"] as? [String: Any])
        #expect(evidence["target_id"] as? String == target.id)
        #expect(evidence["container_id"] as? String == target.containerId)
        #expect(evidence["instance_id"] as? String == target.instanceId)
        #expect(evidence["exec_args"] as? [String] == target.execArgs)
        #expect(evidence["name"] == nil)
    }

    @Test func environmentVariableKeysSurviveEditorSerialization() throws {
        let definition = LocalEnvironmentDefinition(id: "probe", env: ["M704_ENV_VALUE": "literal\nvalue"])
        let request = LocalEnvironmentEditorRequest(action: .save, expectedRevision: "revision",
                                                    originalId: "old", definition: definition)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let root = try #require(JSONSerialization.jsonObject(with: encoder.encode(request)) as? [String: Any])
        #expect(root["expected_revision"] as? String == "revision")
        #expect(root["original_id"] as? String == "old")
        let saved = try #require(root["definition"] as? [String: Any])
        #expect(saved["env"] as? [String: String] == definition.env)
    }
}
