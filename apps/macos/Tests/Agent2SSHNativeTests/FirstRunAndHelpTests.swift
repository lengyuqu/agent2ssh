import AppKit
import Testing
@testable import Agent2SSHNative

@MainActor
@Suite("First run and help")
struct FirstRunAndHelpTests {
    @Test func wizardFlowSupportsSkipBackFinishAndNewOpening() {
        var flow = FirstRunFlow()
        #expect(flow.atStart)
        flow.back()
        #expect(flow.step == .welcome)
        flow.advance()
        #expect(flow.step == .service)
        flow.advance()
        #expect(flow.step == .importHosts)
        flow.back()
        #expect(flow.step == .service)
        flow.advance()
        flow.advance()
        #expect(flow.step == .keys)
        flow.advance()
        #expect(flow.step == .webConsole)
        #expect(flow.atEnd)
        flow.advance()
        #expect(flow.step == .webConsole)
        #expect(FirstRunFlow().step == .welcome)
    }

    @Test func paletteEntriesUseActualCapabilitiesAndKeepRemoteSettingsReachableOffline() throws {
        let workspace = Workspace()
        let capabilities: Set<String> = ["containers.discover", "sftp.terminal",
                                         "sftp.content", "sftp.content.bound_route"]
        func rows() -> [String: PaletteCommand] {
            Dictionary(uniqueKeysWithValues:
                PaletteModel.mcpCommands(query: ">", workspace: workspace).map { ($0.title, $0) })
        }

        workspace.seedForTest(hosts: [], online: false, hostsLoaded: false)
        let offline = rows()
        #expect(offline["ssh_daemon_version_check"]?.destination == .remoteVersionCheck(alias: nil))
        #expect(offline["ssh_daemon_version_check"]?.isEnabled == true)
        for tool in ["ssh_list_daemons", "ssh_daemon_diagnose", "ssh_daemons_view"] {
            #expect(offline[tool]?.destination == .remoteServices)
            #expect(offline[tool]?.isEnabled == true)
        }
        #expect(offline["containers_start_service"]?.availability.reason?.contains("离线") == true)

        let host = Agent2SSHNative.Host(name: "fixture", host: "127.0.0.1")
        workspace.seedForTest(hosts: [host], online: true, hostsLoaded: true, capabilities: ["sftp.terminal"])
        let old = rows()
        #expect(old["containers_start_service"]?.availability.reason?.contains("containers.discover") == true)
        #expect(old["ssh_sftp_write"]?.availability.reason?.contains("sftp.content") == true)

        workspace.seedForTest(hosts: [], online: true, hostsLoaded: true, capabilities: capabilities)
        let current = rows()
        #expect(current["containers_start_service"]?.destination == .activity(.containers))
        #expect(current["containers_start_service"]?.isEnabled == true)
        #expect(current["ssh_sftp_write"]?.isEnabled == false)
        #expect(current["ssh_sftp_write"]?.availability.reason?.contains("已配置主机") == true)

        // The binary file window is host-bound, independent of an open PTY.
        workspace.seedForTest(hosts: [host], online: true, hostsLoaded: true, capabilities: capabilities)
        workspace.selected = host.name
        let ready = rows()
        #expect(ready["ssh_sftp_write"]?.destination == .binaryFile(.write, host: host.name))
        #expect(ready["ssh_sftp_write"]?.isEnabled == true)
        #expect(ready["ssh_sftp_write"]?.detail.contains("Base64") == true)
        #expect(ready["ssh_sftp_upload"]?.destination == .openFiles)
        #expect(ready["ssh_sftp_upload"]?.availability.reason?.contains("终端窗格") == true)
        #expect(workspace.terminal == nil)
        #expect(workspace.containers.pendingStart == nil)
        #expect(workspace.remoteEditors.activeDraft == nil)
    }

    @Test func cliExamplesCopyExactlyOneCommandAndDocumentPathsExist() throws {
        let examples = HelpCatalog.examples
        #expect(examples.count == 5)
        #expect(Set(examples.map(\.id)).count == examples.count)
        #expect(examples.map(\.command) == [
            "agent2ssh daemon status --json",
            "agent2ssh host list --json",
            "agent2ssh exec example-host 'uptime'",
            "agent2ssh --daemon example-remote host list --json",
            "agent2ssh doctor --daemon example-remote --json",
        ])
        let pasteboard = NSPasteboard.withUniqueName()
        for example in examples {
            #expect(example.copy(to: pasteboard))
            #expect(pasteboard.pasteboardItems?.count == 1)
            #expect(pasteboard.string(forType: .string) == example.command)
        }
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        #expect(HelpCatalog.topics.count == 4)
        for doc in HelpCatalog.topics.flatMap(\.documents) {
            #expect(FileManager.default.fileExists(atPath: root.appending(path: doc.path).path))
        }
    }
}
