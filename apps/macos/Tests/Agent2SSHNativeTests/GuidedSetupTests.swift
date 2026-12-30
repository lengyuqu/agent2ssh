import Foundation
import Testing
@testable import Agent2SSHNative

struct GuidedSetupTests {
    @Test func promptOptInAndReceiptDecoding() throws {
        let json = """
        {"prompts":{"mcp":"server","skill":"files","both":"together","report":"report"},
         "reports":[{"receipt":"6b134430-1839-4bfd-9174-c8338407efb7","id":"new-app",
                     "kind":"skill","status":"configured","updated":"2026-12-30T10:00:00.123Z"}],
         "report_error":null}
        """
        let data = try Daemon.decode(GuidedSetup.self, from: Data(json.utf8))
        #expect(data.prompts.compose(data.prompts.mcp, withReport: false) == "server")
        #expect(data.prompts.compose(data.prompts.skill, withReport: false) == "files")
        #expect(data.prompts.compose(data.prompts.both, withReport: true) == "together\n\nreport")
        #expect(data.reports.first?.id == "new-app")
        #expect(data.reports.first?.status == "configured")
        #expect(data.reportError == nil)
    }
}
