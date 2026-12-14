import AgentStatusCore
import Foundation
import Testing
@testable import AgentStatusIntegration

@MainActor
@Suite("Codex conversation navigation")
struct CodexSessionOpenerTests {
    private let threadID = "01a26770-ea15-7931-9b21-360f75ec27ab"

    @Test func opensSpecificConversationUsingProviderIdentity() {
        var destinations: [URL?] = []
        var succeeded = false
        let opener = CodexSessionOpener { url, complete in
            destinations.append(url)
            complete(true)
        }
        let session = AgentSession(sessionID: "coalesced-hook-alias", host: .codexDesktop,
            status: .working, conversationID: threadID)
        opener.openSession(session) { succeeded = $0 }
        #expect(destinations == [URL(string: "codex://threads/\(threadID)")])
        #expect(succeeded)
    }

    @Test func missingOrInvalidConversationIdentityOpensOnlyTheApp() {
        for id in ["unknown", "../settings", "new?prompt=send", ""] {
            var destinations: [URL?] = []
            let opener = CodexSessionOpener { url, complete in
                destinations.append(url)
                complete(true)
            }
            opener.openSession(AgentSession(sessionID: id, host: .codexDesktop, status: .working)) { _ in }
            #expect(destinations.count == 1)
            #expect(destinations[0] == nil)
        }
    }

    @Test func rejectedDeepLinkFallsBackToAppActivation() {
        var destinations: [URL?] = []
        var succeeded = false
        let opener = CodexSessionOpener { url, complete in
            destinations.append(url)
            complete(url == nil)
        }
        opener.openSession(AgentSession(sessionID: threadID, host: .codexDesktop, status: .waiting)) {
            succeeded = $0
        }
        #expect(destinations.count == 2)
        #expect(destinations.first! != nil)
        #expect(destinations.last! == nil)
        #expect(succeeded)
    }

    @Test func missingApplicationReportsFailureAndOtherProvidersAreUntouched() {
        var attempts = 0
        let opener = CodexSessionOpener { _, complete in
            attempts += 1
            complete(false)
        }
        opener.openSession(AgentSession(sessionID: "unknown", host: .codexDesktop, status: .working)) {
            #expect(!$0)
        }
        #expect(attempts == 1)
        for host in [HostApplication.codexCLI, .claudeCLI, .claudeDesktop] {
            opener.openSession(AgentSession(sessionID: threadID, host: host, status: .working)) {
                #expect(!$0)
            }
        }
        #expect(attempts == 1)
    }
}
