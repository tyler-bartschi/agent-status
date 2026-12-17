import Foundation
import Testing
@testable import AgentStatusCore

/// Covers SessionStore's observable state machine, including aggregate priority,
/// exact-event deduplication, per-session callbacks, and revision-safe expiry.
@MainActor
@Suite("Session store")
struct SessionStoreTests {
    @Test func asyncQuestionStaysWaitingThroughToolsAndStopUntilUserResponds() {
        var transitions: [SessionStatus] = []
        let store = SessionStore(onTransition: { transitions.append($0.status) })
        let question = SessionEvent(sessionID: "question", host: .codexDesktop,
            activity: .waiting, transcriptPath: "/tmp/question.jsonl",
            sourceEvent: "PostToolUse", pendingUserInput: true)
        // Also verify the added wire field decodes without changing old events.
        let decoded = try? JSONDecoder().decode(SessionEvent.self, from: JSONEncoder().encode(question))
        #expect(decoded == question)
        store.process(question)
        store.process(SessionEvent(sessionID: "alias", host: .codexDesktop,
            activity: .working, transcriptPath: "/tmp/question.jsonl", sourceEvent: "PreToolUse"))
        store.process(SessionEvent(sessionID: "alias", host: .codexDesktop,
            activity: .finished, sourceEvent: "Stop"))
        #expect(store.sessions.count == 1)
        #expect(store.sessions.first?.status == .waiting)
        #expect(transitions == [.waiting])
        store.process(SessionEvent(sessionID: "alias", host: .codexDesktop,
            activity: .working, sourceEvent: "UserPromptSubmit"))
        #expect(store.sessions.first?.status == .working)
        store.process(SessionEvent(sessionID: "alias", host: .codexDesktop,
            activity: .finished, sourceEvent: "Stop"))
        #expect(store.sessions.first?.status == .finished)
        #expect(transitions == [.waiting, .finished])
    }

    @Test func asyncQuestionIsClearedByInterruptSessionEndAndForget() {
        for cleanup in ["Interrupt", "SessionEnd", "forget"] {
            let store = SessionStore()
            store.process(SessionEvent(sessionID: "question", host: .codexDesktop,
                activity: .waiting, sourceEvent: "PostToolUse", pendingUserInput: true))
            if cleanup == "forget" {
                store.forgetSession(id: "question")
            } else {
                store.process(SessionEvent(sessionID: "question", host: .codexDesktop,
                    activity: cleanup == "Interrupt" ? .ended : .idle, sourceEvent: cleanup))
                #expect(store.session(id: "question")?.status != .waiting)
            }
            store.process(SessionEvent(sessionID: "question", host: .codexDesktop,
                activity: .working, sourceEvent: "PreToolUse"))
            #expect(store.session(id: "question")?.status == .working)
        }
    }

    @Test func mergingQuestionAliasPreservesPendingInput() {
        let store = SessionStore()
        store.process(SessionEvent(sessionID: "canonical", host: .codexDesktop,
            activity: .working, transcriptPath: "/tmp/merge-question.jsonl"))
        store.process(SessionEvent(sessionID: "alias", host: .codexDesktop,
            activity: .waiting, turnID: "turn", sourceEvent: "PostToolUse",
            pendingUserInput: true))
        store.process(SessionEvent(sessionID: "canonical", host: .codexDesktop,
            activity: .finished, turnID: "turn", transcriptPath: "/tmp/merge-question.jsonl",
            sourceEvent: "Stop"))
        #expect(store.sessions.count == 1)
        #expect(store.session(id: "canonical")?.status == .waiting)
    }

    @Test func conversationIdentitySurvivesLaterEventsAndAliasCoalescing() {
        let store = SessionStore()
        let id = "01a26770-ea15-7931-9b21-360f75ec27ab"
        store.process(SessionEvent(sessionID: "alias", host: .codexDesktop, name: "Actual title",
            activity: .working, transcriptPath: "/tmp/chat.jsonl", conversationID: id))
        store.process(SessionEvent(sessionID: "other-alias", host: .codexDesktop,
            activity: .waiting, transcriptPath: "/tmp/chat.jsonl"))
        #expect(store.sessions.count == 1)
        #expect(store.sessions[0].name == "Actual title")
        #expect(store.sessions[0].codexConversationURL?.absoluteString == "codex://threads/\(id)")
    }

    @Test func mergingAlreadyVisibleAliasesRetainsTheResolvedConversation() {
        let store = SessionStore()
        let id = "01a26770-ea15-7931-9b21-360f75ec27ab"
        store.process(SessionEvent(sessionID: "canonical", host: .codexDesktop,
            activity: .working, transcriptPath: "/tmp/chat.jsonl"))
        store.process(SessionEvent(sessionID: "alias", host: .codexDesktop, name: "Known name",
            activity: .working, turnID: "turn", conversationID: id))
        #expect(store.sessions.count == 2)
        store.process(SessionEvent(sessionID: "canonical", host: .codexDesktop,
            activity: .working, turnID: "turn", transcriptPath: "/tmp/chat.jsonl"))
        #expect(store.sessions.count == 1)
        #expect(store.sessions[0].name == "Known name")
        #expect(store.sessions[0].conversationID == id)
    }

    @Test func emptyStoreHasNoSessionsOrDisplayState() {
        let store = SessionStore()

        #expect(store.sessions.isEmpty)
        #expect(store.displayState == nil)
    }

    @Test func workingEventCreatesSessionAndWorkingAggregate() {
        let store = SessionStore()

        let changed = store.process(
            event("one", host: .codexDesktop, name: "Implement feature", activity: .working)
        )

        #expect(changed)
        #expect(
            store.sessions == [
                AgentSession(
                    sessionID: "one",
                    host: .codexDesktop,
                    name: "Implement feature",
                    status: .working,
                    revision: 1
                )
            ]
        )
        #expect(store.displayState == AggregateDisplayState(status: .working, count: 1))
    }

    @Test func displayPriorityIsFinishedThenWaitingThenWorking() {
        let sleeper = ManualSleeper()
        let store = makeStore(sleeper: sleeper)

        store.process(event("working", activity: .working))
        store.process(event("waiting", activity: .waiting))
        #expect(store.displayState == AggregateDisplayState(status: .waiting, count: 1))

        store.process(event("finished", activity: .finished))
        #expect(store.displayState == AggregateDisplayState(status: .finished, count: 1))

        store.process(event("finished", activity: .idle))
        #expect(store.displayState == AggregateDisplayState(status: .waiting, count: 1))

        store.process(event("waiting", activity: .working))
        #expect(store.displayState == AggregateDisplayState(status: .working, count: 2))
    }

    @Test func displayedCountIncludesOnlySessionsAtPrioritizedStatus() {
        let sleeper = ManualSleeper()
        let store = makeStore(sleeper: sleeper)

        store.process(event("working-1", activity: .working))
        store.process(event("working-2", activity: .working))
        store.process(event("waiting-1", activity: .waiting))
        store.process(event("waiting-2", activity: .waiting))
        store.process(event("finished", activity: .finished))

        #expect(store.displayState == AggregateDisplayState(status: .finished, count: 1))

        store.process(event("finished", activity: .idle))
        #expect(store.displayState == AggregateDisplayState(status: .waiting, count: 2))
    }

    @Test func sessionsListRetainsEveryStatusAndSortsBySessionID() {
        let sleeper = ManualSleeper()
        let store = makeStore(sleeper: sleeper)

        store.process(event("z-working", activity: .working))
        store.process(event("a-finished", activity: .finished))
        store.process(event("m-waiting", activity: .waiting))

        #expect(store.sessions.map(\.sessionID) == ["a-finished", "m-waiting", "z-working"])
        #expect(store.sessions.map(\.status) == [.finished, .waiting, .working])
    }

    @Test func waitingAndFinishedCallbacksArePerSessionWhenAggregateDoesNotChange() {
        let sleeper = ManualSleeper()
        var transitions: [SessionTransition] = []
        let store = makeStore(sleeper: sleeper) { transitions.append($0) }

        store.process(event("waiting-1", host: .claudeCLI, name: "First", activity: .waiting))
        store.process(event("waiting-2", host: .codexCLI, name: "Second", activity: .waiting))
        store.process(event("finished-1", host: .claudeDesktop, activity: .finished))
        store.process(event("finished-2", host: .codexDesktop, activity: .ended))

        #expect(transitions.map(\.sessionID) == [
            "waiting-1", "waiting-2", "finished-1", "finished-2"
        ])
        #expect(transitions.map(\.status) == [.waiting, .waiting, .finished, .finished])
        #expect(
            transitions[0] == SessionTransition(
                sessionID: "waiting-1",
                host: .claudeCLI,
                name: "First",
                previousStatus: nil,
                status: .waiting
            )
        )
    }

    @Test func workingTransitionsNeverInvokeSoundCallback() {
        var transitions: [SessionTransition] = []
        let store = SessionStore { transitions.append($0) }

        store.process(event("one", activity: .working))
        store.process(event("one", host: .claudeCLI, activity: .working))
        store.process(event("one", activity: .idle))

        #expect(transitions.isEmpty)
    }

    @Test func exactDuplicateEventIsIgnored() {
        let store = SessionStore()
        var transitions: [SessionTransition] = []
        store.onTransition = { transitions.append($0) }
        let waiting = event("one", host: .codexCLI, name: "Approval", activity: .waiting)

        #expect(store.process(waiting))
        let firstSession = store.session(id: "one")
        #expect(!store.process(waiting))

        #expect(store.session(id: "one") == firstSession)
        #expect(transitions.count == 1)
    }

    @Test func sameStatusWithChangedMetadataUpdatesSessionWithoutCallback() {
        var transitions: [SessionTransition] = []
        let store = SessionStore { transitions.append($0) }
        store.process(event("one", host: .codexCLI, name: "Old", activity: .waiting))

        let changed = store.process(
            event("one", host: .claudeDesktop, name: "New", activity: .waiting)
        )

        #expect(changed)
        #expect(store.session(id: "one")?.host == .claudeDesktop)
        #expect(store.session(id: "one")?.name == "New")
        #expect(store.session(id: "one")?.status == .waiting)
        #expect(store.session(id: "one")?.revision == 2)
        #expect(transitions.count == 1)
    }

    @Test func waitingPersistsWithoutAnExpiryJob() async {
        let sleeper = ManualSleeper()
        let store = makeStore(sleeper: sleeper)

        store.process(event("one", activity: .waiting))
        await settleTasks()

        #expect(sleeper.pendingCount == 0)
        #expect(store.session(id: "one")?.status == .waiting)
    }

    @Test func finishedAndEndedExpireAfterConfiguredThreeSeconds() async {
        let sleeper = ManualSleeper()
        let store = makeStore(sleeper: sleeper)

        store.process(event("finished", activity: .finished))
        store.process(event("ended", activity: .ended))
        await sleeper.waitForPendingCount(2)

        #expect(sleeper.requestedDurations == [.seconds(3), .seconds(3)])
        #expect(store.sessions.count == 2)

        sleeper.resumeAll()
        await settleTasks()

        #expect(store.sessions.isEmpty)
        #expect(store.displayState == nil)
    }

    @Test func newEventPreventsStaleFinishedExpiryFromRemovingSession() async {
        let sleeper = ManualSleeper()
        let store = makeStore(sleeper: sleeper)

        store.process(event("one", activity: .finished))
        await sleeper.waitForPendingCount(1)
        store.process(event("one", name: "Continued", activity: .working))

        sleeper.resumeAll()
        await settleTasks()

        #expect(store.session(id: "one")?.status == .working)
        #expect(store.session(id: "one")?.name == "Continued")
        #expect(store.displayState == AggregateDisplayState(status: .working, count: 1))
    }

    @Test func newFinishedEventDefeatsOlderFinishedExpiry() async {
        let sleeper = ManualSleeper()
        let store = makeStore(sleeper: sleeper)

        store.process(event("one", name: "First", activity: .finished))
        await sleeper.waitForPendingCount(1)
        store.process(event("one", name: "Second", activity: .ended))
        await sleeper.waitForPendingCount(2)

        sleeper.resume(at: 0)
        await settleTasks()
        #expect(store.session(id: "one")?.name == "Second")

        sleeper.resume(at: 1)
        await settleTasks()
        #expect(store.session(id: "one") == nil)
    }

    @Test func sessionEndDoesNotCutShortAnActiveFinishedFlash() async {
        let sleeper = ManualSleeper()
        let store = makeStore(sleeper: sleeper)

        store.process(event("one", activity: .finished, sourceEvent: "Stop"))
        await sleeper.waitForPendingCount(1)

        #expect(!store.process(event("one", activity: .idle, sourceEvent: "SessionEnd")))
        #expect(store.session(id: "one")?.status == .finished)

        sleeper.resumeAll()
        await settleTasks()

        #expect(store.session(id: "one") == nil)
    }

    @Test func idleImmediatelyRemovesSessionWithoutCompletionCallback() {
        var transitions: [SessionTransition] = []
        let store = SessionStore { transitions.append($0) }
        store.process(event("one", activity: .working))

        let changed = store.process(event("one", activity: .idle))

        #expect(changed)
        #expect(store.sessions.isEmpty)
        #expect(store.displayState == nil)
        #expect(transitions.isEmpty)
    }

    @Test func idleForUnknownSessionReportsNoObservableChange() {
        let store = SessionStore()

        #expect(!store.process(event("missing", activity: .idle)))
        #expect(store.sessions.isEmpty)
        #expect(store.displayState == nil)
    }

    @Test func eventsWithDifferentSessionIDsButTheSameTurnAreCoalesced() {
        let sleeper = ManualSleeper()
        let store = makeStore(sleeper: sleeper)

        store.process(event("desktop-a", activity: .working, turnID: "turn-1"))
        store.process(event("desktop-b", activity: .working, turnID: "turn-1"))

        #expect(store.sessions.count == 1)
        #expect(store.displayState == AggregateDisplayState(status: .working, count: 1))

        store.process(event("desktop-b", activity: .finished, turnID: "turn-1"))

        #expect(store.sessions.count == 1)
        #expect(store.sessions.first?.status == .finished)
        #expect(store.displayState == AggregateDisplayState(status: .finished, count: 1))
    }

    @Test func sameTurnIsCoalescedWhenHostSurfaceDetectionChanges() {
        let store = SessionStore()

        store.process(event("desktop-id", host: .codexDesktop, activity: .working, turnID: "turn-1"))
        store.process(event("cli-id", host: .codexCLI, activity: .waiting, turnID: "turn-1"))

        #expect(store.sessions.count == 1)
        #expect(store.sessions.first?.status == .waiting)
        #expect(store.displayState == AggregateDisplayState(status: .waiting, count: 1))
    }

    @Test func transcriptIdentityCoalescesChangingProviderSessionIDs() {
        let store = SessionStore()

        store.process(
            event(
                "first-id",
                activity: .working,
                turnID: "turn-1",
                transcriptPath: "/tmp/conversation.jsonl"
            )
        )
        store.process(
            event(
                "second-id",
                activity: .finished,
                turnID: "turn-2",
                transcriptPath: "/tmp/conversation.jsonl"
            )
        )

        #expect(store.sessions.count == 1)
        #expect(store.sessions.first?.sessionID == "first-id")
        #expect(store.sessions.first?.status == .finished)
        #expect(store.displayState == AggregateDisplayState(status: .finished, count: 1))
    }

    @Test func transcriptIdentityDoesNotMergeDifferentProviders() {
        let store = SessionStore()

        store.process(
            event(
                "codex-id",
                host: .codexDesktop,
                activity: .working,
                transcriptPath: "/tmp/shared-name.jsonl"
            )
        )
        store.process(
            event(
                "claude-id",
                host: .claudeDesktop,
                activity: .working,
                transcriptPath: "/tmp/shared-name.jsonl"
            )
        )

        #expect(store.sessions.count == 2)
        #expect(store.displayState == AggregateDisplayState(status: .working, count: 2))
    }

    @Test func transcriptIdentityMergesRowsThatWereAlreadyTrackedSeparately() {
        let store = SessionStore()

        store.process(event("first-id", activity: .working, turnID: "turn-1"))
        store.process(event("second-id", activity: .waiting, turnID: "turn-2"))
        #expect(store.sessions.count == 2)

        store.process(
            event(
                "first-id",
                activity: .working,
                turnID: "turn-3",
                transcriptPath: "/tmp/conversation.jsonl"
            )
        )
        store.process(
            event(
                "second-id",
                activity: .working,
                turnID: "turn-4",
                transcriptPath: "/tmp/conversation.jsonl"
            )
        )

        #expect(store.sessions.count == 1)
        #expect(store.sessions.first?.sessionID == "first-id")
        #expect(store.displayState == AggregateDisplayState(status: .working, count: 1))
    }

    @Test func differentTurnsInTheSameHostRemainDistinctSessions() {
        let store = SessionStore()

        store.process(event("one", activity: .working, turnID: "turn-1"))
        store.process(event("two", activity: .working, turnID: "turn-2"))

        #expect(store.sessions.count == 2)
        #expect(store.displayState == AggregateDisplayState(status: .working, count: 2))
    }

    @Test func stableSessionRegistersEachNewTurnForAliasCoalescing() {
        let store = SessionStore()
        store.process(event("stable", activity: .working, turnID: "turn-1"))
        store.process(event("stable", activity: .working, turnID: "turn-2"))

        store.process(event("alternate", activity: .working, turnID: "turn-2"))

        #expect(store.sessions.count == 1)
        #expect(store.session(id: "stable")?.status == .working)
    }

    @Test func forgottenSessionCanReappearFromTheSameEvent() {
        var transitions: [SessionTransition] = []
        let store = SessionStore { transitions.append($0) }
        let waiting = event("one", activity: .waiting, turnID: "turn-1")
        store.process(waiting)

        #expect(store.forgetSession(id: "one"))
        #expect(store.sessions.isEmpty)

        #expect(store.process(waiting))
        #expect(store.session(id: "one")?.status == .waiting)
        #expect(transitions.count == 2)
    }

    @Test func staleCleanupUsesProcessLivenessForCLIAndAgeForDesktop() {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000))
        let store = SessionStore(now: { clock.value })

        store.process(event("desktop", activity: .working))
        store.process(event("waiting", activity: .waiting))
        store.process(event("dead-cli", host: .codexCLI, activity: .working, processID: 10))
        store.process(event("live-cli", host: .claudeCLI, activity: .working, processID: 20))
        clock.value = clock.value.addingTimeInterval(31 * 60)

        let removed = store.pruneStaleWorkingSessions(
            inactiveFor: 30 * 60,
            isProcessAlive: { $0 == 20 }
        )

        #expect(Set(removed) == Set(["desktop", "dead-cli"]))
        #expect(store.session(id: "waiting")?.status == .waiting)
        #expect(store.session(id: "live-cli")?.status == .working)
    }

    @Test func notificationWaitingIsCancelledWhenFinishedArrives() async {
        let sleeper = ManualSleeper()
        var transitions: [SessionTransition] = []
        let store = SessionStore { transitions.append($0) }
        let coordinator = SessionEventCoordinator(
            store: store,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )

        coordinator.receive(
            event(
                "claude",
                host: .claudeCLI,
                activity: .waiting,
                sourceEvent: "Notification"
            )
        )
        await sleeper.waitForPendingCount(1)
        coordinator.receive(
            event(
                "claude",
                host: .claudeCLI,
                activity: .finished,
                sourceEvent: "Stop"
            )
        )
        sleeper.resumeAll()
        await settleTasks()

        #expect(store.session(id: "claude")?.status == .finished)
        #expect(transitions.map(\.status) == [.finished])
    }

    @Test func notificationWaitingAppearsAfterDebounceWhenNoLaterEventArrives() async {
        let sleeper = ManualSleeper()
        let store = SessionStore()
        let coordinator = SessionEventCoordinator(
            store: store,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )

        coordinator.receive(
            event(
                "claude",
                host: .claudeCLI,
                activity: .waiting,
                sourceEvent: "Notification"
            )
        )
        await sleeper.waitForPendingCount(1)
        #expect(store.sessions.isEmpty)

        sleeper.resumeAll()
        await settleTasks()

        #expect(store.session(id: "claude")?.status == .waiting)
    }

    @Test func lateNotificationCannotReplaceFinishedState() async {
        let sleeper = ManualSleeper()
        let store = SessionStore()
        let coordinator = SessionEventCoordinator(
            store: store,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        coordinator.receive(
            event(
                "claude",
                host: .claudeCLI,
                activity: .finished,
                sourceEvent: "Stop"
            )
        )

        coordinator.receive(
            event(
                "claude",
                host: .claudeCLI,
                activity: .waiting,
                sourceEvent: "Notification"
            )
        )
        await settleTasks()

        #expect(sleeper.pendingCount == 0)
        #expect(store.session(id: "claude")?.status == .finished)
    }

    private func makeStore(
        sleeper: ManualSleeper,
        onTransition: SessionStore.TransitionHandler? = nil
    ) -> SessionStore {
        SessionStore(
            finishedDuration: .seconds(3),
            sleep: { duration in try await sleeper.sleep(for: duration) },
            onTransition: onTransition
        )
    }

    private func event(
        _ id: String,
        host: HostApplication = .codexDesktop,
        name: String? = nil,
        activity: SessionEvent.Activity,
        turnID: String? = nil,
        transcriptPath: String? = nil,
        processID: Int32? = nil,
        sourceEvent: String? = nil
    ) -> SessionEvent {
        SessionEvent(
            sessionID: id,
            host: host,
            name: name,
            activity: activity,
            turnID: turnID,
            transcriptPath: transcriptPath,
            processID: processID,
            sourceEvent: sourceEvent
        )
    }

    private func settleTasks() async {
        for _ in 0..<10 {
            await Task.yield()
        }
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: Date

    init(_ value: Date) {
        storedValue = value
    }

    var value: Date {
        get { lock.withLock { storedValue } }
        set { lock.withLock { storedValue = newValue } }
    }
}

private final class ManualSleeper: @unchecked Sendable {
    private struct Request {
        let duration: Duration
        let continuation: CheckedContinuation<Void, Error>
        var resumed = false
    }

    private let lock = NSLock()
    private var requests: [Request] = []

    var pendingCount: Int {
        lock.withLock { requests.filter { !$0.resumed }.count }
    }

    var requestedDurations: [Duration] {
        lock.withLock { requests.map(\.duration) }
    }

    func sleep(for duration: Duration) async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                requests.append(Request(duration: duration, continuation: continuation))
            }
        }
    }

    func waitForPendingCount(_ expectedCount: Int) async {
        for _ in 0..<1_000 {
            if lock.withLock({ requests.count >= expectedCount }) {
                return
            }
            await Task.yield()
        }
        Issue.record("Timed out waiting for \(expectedCount) sleep request(s)")
    }

    func resume(at index: Int) {
        let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
            guard requests.indices.contains(index), !requests[index].resumed else {
                return nil
            }
            requests[index].resumed = true
            return requests[index].continuation
        }
        continuation?.resume()
    }

    func resumeAll() {
        let continuations: [CheckedContinuation<Void, Error>] = lock.withLock {
            requests.indices.compactMap { index in
                guard !requests[index].resumed else { return nil }
                requests[index].resumed = true
                return requests[index].continuation
            }
        }
        continuations.forEach { $0.resume() }
    }
}
