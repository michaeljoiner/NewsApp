import XCTest
import CloudKit
#if os(iOS)
@testable import NewsApp_iOS
#else
@testable import NewsApp
#endif

@MainActor
final class CloudAlertCoordinationTests: XCTestCase {
    private func story(_ ref: String) -> CloudAlertStory {
        CloudAlertStory(ref: ref, aliases: [ref], title: "Story \(ref)",
                        articleID: UUID(), feedURL: "https://example.com/rss")
    }

    private func intent(_ refs: [String], id: UUID = UUID()) -> CloudAlertIntent {
        CloudAlertIntent(
            id: id,
            sourceInstallationID: "test-device",
            ownerID: UUID(),
            ownerName: "Topic",
            isFeed: false,
            stories: refs.map(story),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            expiresAt: Date(timeIntervalSince1970: 1_700_086_400)
        )
    }

    func testConcurrentOverlappingBatchesCreateDisjointEventsWhoseUnionIsAllStories() async throws {
        let database = FakeCloudAlertDatabase()
        let arbiter = CloudAlertArbiter(database: database)
        let first = intent(["A", "B"])
        let second = intent(["B", "C"])

        async let firstResolution = arbiter.resolve(first)
        async let secondResolution = arbiter.resolve(second)
        let pair = try await (firstResolution, secondResolution)
        let resolutions = [pair.0, pair.1]
        let snapshot = await database.snapshot()

        XCTAssertEqual(Set(snapshot.claims.keys), Set(["A", "B", "C"]))
        XCTAssertEqual(Set(snapshot.events.flatMap(\.refs)), Set(["A", "B", "C"]))
        XCTAssertEqual(snapshot.events.flatMap(\.refs).count, 3, "No ref may be placed in two grouped events")
        XCTAssertTrue(snapshot.events.allSatisfy { Set($0.refs).count == $0.refs.count })

        let combinedOwned = Set(resolutions.flatMap { $0.ownedStories.map(\.ref) })
        XCTAssertEqual(combinedOwned, Set(["A", "B", "C"]))
        XCTAssertEqual(resolutions.flatMap(\.foreignRefs).count, 1)
        XCTAssertEqual(Set(resolutions.flatMap(\.foreignRefs)), Set(["B"]))
    }

    func testConflictLeavesNoPartialClaimAndRetriesOnlyUnclaimedStories() async throws {
        let existingOperation = UUID()
        let database = FakeCloudAlertDatabase(claims: [
            "B": CloudAlertClaim(ref: "B", operationID: existingOperation,
                                 sourceInstallationID: "other-device", createdAt: Date())
        ])
        let arbiter = CloudAlertArbiter(database: database)

        let resolution = try await arbiter.resolve(intent(["A", "B"]))
        let snapshot = await database.snapshot()

        XCTAssertEqual(resolution.ownedStories.map(\.ref), ["A"])
        XCTAssertEqual(resolution.foreignRefs, Set(["B"]))
        XCTAssertEqual(Set(snapshot.claims.keys), Set(["A", "B"]))
        XCTAssertEqual(snapshot.events.map(\.refs), [["A"]], "The foreign ref must not be orphaned into a second event")
        XCTAssertEqual(snapshot.failedAtomicWrites, 0)
    }

    func testReplayOfSameOperationReturnsOriginalClaimsWithoutCreatingAnotherEvent() async throws {
        let database = FakeCloudAlertDatabase()
        let arbiter = CloudAlertArbiter(database: database)
        let operation = intent(["A", "B"])

        let first = try await arbiter.resolve(operation)
        let replay = try await arbiter.resolve(operation)
        let snapshot = await database.snapshot()

        XCTAssertEqual(first.ownedStories.map(\.ref), ["A", "B"])
        XCTAssertEqual(replay.ownedStories.map(\.ref), ["A", "B"])
        XCTAssertTrue(replay.foreignRefs.isEmpty)
        XCTAssertEqual(snapshot.events.count, 1)
        XCTAssertEqual(snapshot.successfulAtomicWrites, 1)
    }

    func testReplayRetainsOwnedSubsetWhenOriginalIntentAlsoHasForeignClaims() async throws {
        let operationID = UUID()
        let database = FakeCloudAlertDatabase(claims: [
            "A": CloudAlertClaim(ref: "A", operationID: UUID(),
                                 sourceInstallationID: "other-device", createdAt: Date())
        ])
        let arbiter = CloudAlertArbiter(database: database)
        let original = intent(["A", "B"], id: operationID)

        // A first attempt may find A claimed by another writer and atomically
        // create B. A later restart must remember that B is still ours.
        _ = try await arbiter.resolve(original)
        let replay = try await arbiter.resolve(original)

        let snapshot = await database.snapshot()
        XCTAssertEqual(replay.ownedStories.map(\.ref), ["B"])
        XCTAssertEqual(replay.foreignRefs, Set(["A"]))
        XCTAssertEqual(snapshot.events.map(\.refs), [["B"]])
        XCTAssertEqual(snapshot.createCalls, 1)
    }

    func testAmbiguousWriteThatCommittedIsRecoveredByRefetchingOperationClaims() async throws {
        let database = FakeCloudAlertDatabase(createBehavior: .commitThenThrowOnce)
        let arbiter = CloudAlertArbiter(database: database)
        let operation = intent(["A", "B"])

        let resolution = try await arbiter.resolve(operation)
        let snapshot = await database.snapshot()

        XCTAssertEqual(resolution.ownedStories.map(\.ref), ["A", "B"])
        XCTAssertEqual(snapshot.events.count, 1)
        XCTAssertEqual(snapshot.successfulAtomicWrites, 1)
        XCTAssertEqual(snapshot.createCalls, 1, "A successful but unacknowledged transaction must not be written twice")
        XCTAssertGreaterThanOrEqual(snapshot.fetchCalls, 2)
    }

    func testOfflineWriteHasNoWinnerAndDoesNotCreateALocalFallbackEvent() async {
        let database = FakeCloudAlertDatabase(createBehavior: .alwaysUnavailable)
        let arbiter = CloudAlertArbiter(database: database, maximumAttempts: 2)

        do {
            _ = try await arbiter.resolve(intent(["A"]))
            XCTFail("An unavailable atomic store must surface its failure")
        } catch let error as FakeCloudAlertDatabase.Error {
            XCTAssertEqual(error, .unavailable)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let snapshot = await database.snapshot()
        XCTAssertTrue(snapshot.claims.isEmpty)
        XCTAssertTrue(snapshot.events.isEmpty)
        XCTAssertEqual(snapshot.createCalls, 2)
    }

    func testMoreThanFortyStoriesFailsBeforeAnyDatabaseOperation() async {
        let database = FakeCloudAlertDatabase()
        let arbiter = CloudAlertArbiter(database: database)
        let operation = intent((0...CloudAlertArbiter.maximumStories).map { "story-\($0)" })

        do {
            _ = try await arbiter.resolve(operation)
            XCTFail("Oversized event must be rejected")
        } catch let error as CloudAlertTransportError {
            XCTAssertEqual(error, .tooManyStories(CloudAlertArbiter.maximumStories + 1))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let snapshot = await database.snapshot()
        XCTAssertEqual(snapshot.fetchCalls, 0)
        XCTAssertEqual(snapshot.createCalls, 0)
    }

    func testOutboxPersistsEnvelopeAcrossInstancesAndRemovesOnlyCompletedOperation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = intent(["A"])
        let second = intent(["B"])
        let writer = CloudAlertOutbox(directory: directory)
        try await writer.save(CloudAlertEnvelope(intent: first))
        try await writer.save(CloudAlertEnvelope(intent: second, phase: .presenting, localStories: second.stories))

        let recovered = try await CloudAlertOutbox(directory: directory).load()
        XCTAssertEqual(Set(recovered.map(\.intent.id)), Set([first.id, second.id]))
        let recoveredSecond = try XCTUnwrap(recovered.first { $0.intent.id == second.id })
        XCTAssertEqual(recoveredSecond.phase, .presenting)
        XCTAssertEqual(recoveredSecond.localStories, second.stories)

        try await writer.remove(first.id)
        let remaining = try await CloudAlertOutbox(directory: directory).load()
        XCTAssertEqual(remaining.map(\.intent.id), [second.id])
    }

    func testRecoveredPresentingEnvelopeRecordsAndRemovesWithoutReplayingAmbiguousNotification() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let operation = intent(["A"])
        let envelope = CloudAlertEnvelope(intent: operation, phase: .presenting, localStories: operation.stories)
        let outbox = CloudAlertOutbox(directory: directory)
        try await outbox.save(envelope)
        let transport = FixedTransport(resolution: CloudAlertResolution(ownedStories: operation.stories, foreignRefs: []))
        let spy = CoordinatorSpy()
        let coordinator = CloudAlertCoordinator(
            outbox: outbox,
            transport: transport,
            notify: { _, _ in spy.notifyCalls += 1 },
            record: { owner, refs in spy.records.append((owner, Set(refs))) }
        )

        coordinator.resume()
        await coordinator.drain()

        XCTAssertEqual(spy.notifyCalls, 0)
        let transportCalls = await transport.callCount()
        XCTAssertEqual(transportCalls, 0)
        XCTAssertEqual(spy.records.count, 1)
        XCTAssertEqual(spy.records[0].0, operation.ownerID)
        XCTAssertEqual(spy.records[0].1, Set(["A"]))
        let remaining = try await outbox.load()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAmbiguousNotifyErrorRemainsPresentingAndIsNotReplayedAfterRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let operation = intent(["A"])
        let outbox = CloudAlertOutbox(directory: directory)
        let transport = FixedTransport(resolution: CloudAlertResolution(ownedStories: operation.stories, foreignRefs: []))
        let firstSpy = CoordinatorSpy()
        let firstCoordinator = CloudAlertCoordinator(
            outbox: outbox,
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_700_000_100) },
            notify: { _, _ in
                firstSpy.notifyCalls += 1
                throw CloudAlertDeliveryError.ambiguous
            },
            record: { owner, refs in firstSpy.records.append((owner, Set(refs))) }
        )

        firstCoordinator.enqueue(operation)
        await firstCoordinator.drain()
        let persisted = try await outbox.load()
        XCTAssertEqual(persisted.count, 1)
        XCTAssertEqual(persisted[0].phase, .presenting)
        XCTAssertEqual(persisted[0].localStories, operation.stories)

        let secondSpy = CoordinatorSpy()
        let restarted = CloudAlertCoordinator(
            outbox: outbox,
            transport: transport,
            notify: { _, _ in secondSpy.notifyCalls += 1 },
            record: { owner, refs in secondSpy.records.append((owner, Set(refs))) }
        )
        restarted.resume()
        await restarted.drain()

        XCTAssertEqual(firstSpy.notifyCalls, 1)
        XCTAssertEqual(secondSpy.notifyCalls, 0)
        XCTAssertEqual(secondSpy.records.count, 1)
        XCTAssertEqual(secondSpy.records[0].0, operation.ownerID)
        XCTAssertEqual(secondSpy.records[0].1, Set(["A"]))
        let remaining = try await outbox.load()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testNotAttemptedDeliveryRemainsQueuedAndRetriesOnNextCoordinatorResume() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let operation = intent(["A"])
        let outbox = CloudAlertOutbox(directory: directory)
        let transport = FixedTransport(resolution: CloudAlertResolution(ownedStories: operation.stories, foreignRefs: []))
        let delivery = NotifyPlan(outcomes: [.notAttempted, nil])
        let spy = CoordinatorSpy()
        let coordinator = CloudAlertCoordinator(
            outbox: outbox,
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_700_000_100) },
            notify: { _, _ in try delivery.perform() },
            record: { owner, refs in spy.records.append((owner, Set(refs))) },
            onError: { _ in spy.errors += 1 }
        )

        coordinator.enqueue(operation)
        await coordinator.drain()
        let queued = try await outbox.load()
        XCTAssertEqual(queued.count, 1)
        XCTAssertEqual(queued[0].phase, .queued)
        XCTAssertTrue(queued[0].localStories.isEmpty)

        coordinator.resume()
        await coordinator.drain()
        let transportCalls = await transport.callCount()
        XCTAssertEqual(transportCalls, 2)
        XCTAssertEqual(delivery.calls, 2)
        XCTAssertEqual(spy.errors, 1)
        XCTAssertEqual(spy.records.filter { !$0.1.isEmpty }.count, 1)
        XCTAssertEqual(spy.records.last?.1, Set(["A"]))
        let finished = try await outbox.load()
        XCTAssertTrue(finished.isEmpty)
    }

    func testExpiredIntentIsDiscardedBeforeCloudResolutionOrLocalDelivery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let operation = intent(["A"])
        let outbox = CloudAlertOutbox(directory: directory)
        let transport = FixedTransport(resolution: CloudAlertResolution(ownedStories: operation.stories, foreignRefs: []))
        let spy = CoordinatorSpy()
        let coordinator = CloudAlertCoordinator(
            outbox: outbox,
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_700_086_401) },
            notify: { _, _ in spy.notifyCalls += 1 },
            record: { owner, refs in spy.records.append((owner, Set(refs))) }
        )

        coordinator.enqueue(operation)
        await coordinator.drain()

        let transportCalls = await transport.callCount()
        XCTAssertEqual(transportCalls, 0)
        XCTAssertEqual(spy.notifyCalls, 0)
        XCTAssertTrue(spy.records.isEmpty)
        let finished = try await outbox.load()
        XCTAssertTrue(finished.isEmpty)
    }

    func testOutboxLoadFailureReportsErrorAndNeverFallsBackToCloudOrLocalDelivery() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("not a directory".utf8).write(to: file)
        let operation = intent(["A"])
        let outbox = CloudAlertOutbox(directory: file)
        let transport = FixedTransport(resolution: CloudAlertResolution(ownedStories: operation.stories, foreignRefs: []))
        let spy = CoordinatorSpy()
        let coordinator = CloudAlertCoordinator(
            outbox: outbox,
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_700_000_100) },
            notify: { _, _ in spy.notifyCalls += 1 },
            record: { owner, refs in spy.records.append((owner, Set(refs))) },
            onError: { _ in spy.errors += 1 }
        )

        coordinator.enqueue(operation)
        await coordinator.drain()

        let transportCalls = await transport.callCount()
        XCTAssertEqual(transportCalls, 0)
        XCTAssertEqual(spy.notifyCalls, 0)
        XCTAssertTrue(spy.records.isEmpty)
        XCTAssertEqual(spy.errors, 1)
    }

    func testCancellationAfterClaimReadDoesNotSubmitAtomicCreate() async throws {
        let database = FetchGateCloudAlertDatabase()
        let arbiter = CloudAlertArbiter(database: database)
        let operation = intent(["A"])
        let task = Task { try await arbiter.resolve(operation) }

        await database.waitForFetch()
        task.cancel()
        await database.releaseFetch()

        do {
            _ = try await task.value
            XCTFail("Cancellation after fetch must stop before the write boundary")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let createCalls = await database.createCalls()
        XCTAssertEqual(createCalls, 0)
    }

    func testIdleCallbackRunsOnlyAfterAllPendingWorkCompletes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let operation = intent(["A"])
        let spy = CoordinatorSpy()
        let coordinator = CloudAlertCoordinator(
            outbox: CloudAlertOutbox(directory: directory),
            transport: FixedTransport(resolution: CloudAlertResolution(ownedStories: operation.stories, foreignRefs: [])),
            now: { Date(timeIntervalSince1970: 1_700_000_100) },
            notify: { _, _ in spy.notifyCalls += 1 },
            record: { _, _ in },
            onIdle: { spy.idleCalls += 1 }
        )

        coordinator.enqueue(operation)
        await coordinator.drain()

        XCTAssertEqual(spy.notifyCalls, 1)
        XCTAssertEqual(spy.idleCalls, 1)
    }

    func testPendingTransportFailureDoesNotReportIdle() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let operation = intent(["A"])
        let spy = CoordinatorSpy()
        let coordinator = CloudAlertCoordinator(
            outbox: CloudAlertOutbox(directory: directory),
            transport: FailingTransport(),
            now: { Date(timeIntervalSince1970: 1_700_000_100) },
            notify: { _, _ in spy.notifyCalls += 1 },
            record: { _, _ in },
            onError: { _ in spy.errors += 1 },
            onIdle: { spy.idleCalls += 1 }
        )

        coordinator.enqueue(operation)
        await coordinator.drain()

        XCTAssertEqual(spy.notifyCalls, 0)
        XCTAssertEqual(spy.errors, 1)
        XCTAssertEqual(spy.idleCalls, 0)
    }

    func testAlertSubscriptionValidatorAcceptsOnlyTheVisibleV2SubscriptionContract() {
        let zone = CKRecordZone.ID(zoneName: "NewsAppSync")
        let valid = validSubscription(zoneID: zone)
        XCTAssertEqual(Set(valid.notificationInfo?.desiredKeys ?? []),
                       ["ownerID", "articleRefs", "sourceInstallationID"])
        XCTAssertEqual(valid.notificationInfo?.desiredKeys?.count, 3,
                       "CloudKit rejects subscriptions with more than three desired keys")
        XCTAssertTrue(CloudSyncManager.isValidAlertSubscription(valid, zoneID: zone))

        let wrongZone = CKRecordZone.ID(zoneName: "OtherZone")
        XCTAssertFalse(CloudSyncManager.isValidAlertSubscription(validSubscription(zoneID: wrongZone), zoneID: zone))

        let wrongType = validSubscription(zoneID: zone, recordType: "TopicAlert")
        XCTAssertFalse(CloudSyncManager.isValidAlertSubscription(wrongType, zoneID: zone))

        let nonVisible = validSubscription(zoneID: zone, visible: false)
        XCTAssertFalse(CloudSyncManager.isValidAlertSubscription(nonVisible, zoneID: zone))

        let obsoletePayload = validSubscription(zoneID: zone)
        obsoletePayload.notificationInfo?.desiredKeys = ["topicID", "ownerID", "feedURL", "ownerKind", "articleRefs", "sourceInstallationID"]
        XCTAssertFalse(CloudSyncManager.isValidAlertSubscription(obsoletePayload, zoneID: zone))
    }

    func testCurrentSubscriptionIsReusedButMissingMalformedOrLegacyAlertsNeedRepair() {
        let zone = CKRecordZone.ID(zoneName: "NewsAppSync")
        let valid = validSubscription(zoneID: zone)
        let sync = CKDatabaseSubscription(subscriptionID: "CKSyncEngineDatabaseSubscription-Private")
        XCTAssertTrue(CloudSyncManager.areAlertSubscriptionsCurrent([valid, sync], zoneID: zone))
        XCTAssertFalse(CloudSyncManager.areAlertSubscriptionsCurrent([sync], zoneID: zone))
        XCTAssertFalse(CloudSyncManager.areAlertSubscriptionsCurrent(
            [validSubscription(zoneID: zone, visible: false)], zoneID: zone))
        let legacy = CKQuerySubscription(recordType: "TopicAlert", predicate: NSPredicate(value: true),
            subscriptionID: "legacy-alert", options: [.firesOnRecordCreation])
        XCTAssertFalse(CloudSyncManager.areAlertSubscriptionsCurrent([valid, legacy, sync], zoneID: zone))
    }

    func testQueuedRestartAfterServerCommitReusesOperationAndDeliversOnlyOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let operation = intent(["A", "B"])
        let database = FakeCloudAlertDatabase()
        let arbiter = CloudAlertArbiter(database: database)
        // The server committed, but the app exited before it journaled a local
        // presentation attempt. The durable envelope still says queued.
        _ = try await arbiter.resolve(operation)
        try await CloudAlertOutbox(directory: directory).save(CloudAlertEnvelope(intent: operation))
        let spy = CoordinatorSpy()
        let recovered = CloudAlertCoordinator(
            outbox: CloudAlertOutbox(directory: directory), transport: arbiter,
            now: { operation.createdAt.addingTimeInterval(60) },
            notify: { replay, stories in
                XCTAssertEqual(replay.id, operation.id)
                XCTAssertEqual(stories.map(\.ref), ["A", "B"])
                spy.notifyCalls += 1
            }, record: { _, _ in })
        recovered.resume()
        await recovered.drain()
        recovered.resume()
        await recovered.drain()
        let snapshot = await database.snapshot()
        let remaining = try await CloudAlertOutbox(directory: directory).load()
        XCTAssertEqual(spy.notifyCalls, 1)
        XCTAssertEqual(snapshot.events.count, 1)
        XCTAssertEqual(snapshot.successfulAtomicWrites, 1)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testDebugCloudAlertLaunchReadsProcessStyleArgumentsWithoutUserDefaults() {
        XCTAssertEqual(CloudSyncManager.debugCloudAlertLaunch(arguments: [
            "NewsApp-iOS", "-emitCloudAlertRefs", "test-A,test-B",
            "-emitCloudAlertTitle", "Acceptance",
            "-emitCloudAlertFeedName", "Exact Feed"
        ]), .init(refs: "test-A,test-B", title: "Acceptance", feedName: "Exact Feed"))
        XCTAssertNil(CloudSyncManager.debugCloudAlertLaunch(arguments: ["NewsApp-iOS", "-emitCloudAlertRefs"]))
        XCTAssertNil(CloudSyncManager.debugCloudAlertLaunch(arguments: ["NewsApp-iOS"]))
    }

    func testDetachedCloudManagerDoesNotQueueOrStartAlertCoordination() {
        let settings = SettingsStore()
        let previous = settings.cloudSyncEnabled
        settings.cloudSyncEnabled = true
        defer { settings.cloudSyncEnabled = previous }
        let manager = CloudSyncManager()
        manager.settings = settings
        let candidate = story("A")

        XCTAssertFalse(manager.canStartCloudAlerts)
        manager.enqueueCloudAlert(ownerID: UUID(), name: "Topic", isFeed: false, stories: [candidate])
        manager.startCloudAlertCoordination()

        XCTAssertTrue(manager.deferredCloudAlerts.isEmpty)
        XCTAssertNil(manager.cloudAlertSetupTask)
        XCTAssertNil(manager.cloudAlertCoordinator)
    }

    private func validSubscription(zoneID: CKRecordZone.ID,
                                   recordType: String = CKCloudAlertDatabase.eventRecordType,
                                   visible: Bool = true) -> CKQuerySubscription {
        let subscription = CKQuerySubscription(
            recordType: recordType,
            predicate: NSPredicate(value: true),
            subscriptionID: CloudSyncManager.alertSubscriptionID,
            options: [.firesOnRecordCreation]
        )
        subscription.zoneID = zoneID
        let info = CKSubscription.NotificationInfo()
        if visible {
            info.titleLocalizationKey = "TOPIC_ALERT_TITLE"
            info.titleLocalizationArgs = ["topicName"]
            info.alertLocalizationKey = "TOPIC_ALERT_BODY"
            info.alertLocalizationArgs = ["headline"]
            info.soundName = "default"
        }
        info.shouldSendContentAvailable = true
        info.desiredKeys = Array(CloudSyncManager.alertNotificationDesiredKeys).sorted()
        subscription.notificationInfo = info
        return subscription
    }
}

@MainActor
private final class CoordinatorSpy {
    var notifyCalls = 0
    var records: [(UUID, Set<String>)] = []
    var errors = 0
    var idleCalls = 0
}

@MainActor
private final class NotifyPlan {
    private var outcomes: [CloudAlertDeliveryError?]
    private(set) var calls = 0

    init(outcomes: [CloudAlertDeliveryError?]) { self.outcomes = outcomes }

    func perform() throws {
        calls += 1
        if !outcomes.isEmpty, let error = outcomes.removeFirst() { throw error }
    }
}

private actor FixedTransport: CloudAlertTransport {
    private let resolution: CloudAlertResolution
    private var calls = 0

    init(resolution: CloudAlertResolution) { self.resolution = resolution }

    func resolve(_ intent: CloudAlertIntent) async throws -> CloudAlertResolution {
        calls += 1
        return resolution
    }

    func callCount() -> Int { calls }
}

private actor FailingTransport: CloudAlertTransport {
    func resolve(_ intent: CloudAlertIntent) async throws -> CloudAlertResolution {
        throw Failure.unavailable
    }

    enum Failure: Error { case unavailable }
}

private actor FetchGateCloudAlertDatabase: CloudAlertDatabase {
    private var fetchStarted = false
    private var fetchWaiters: [CheckedContinuation<Void, Never>] = []
    private var fetchRelease: CheckedContinuation<Void, Never>?
    private var writes = 0

    func fetchClaims(refs: [String]) async throws -> [String: CloudAlertClaim] {
        fetchStarted = true
        let waiters = fetchWaiters
        fetchWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { fetchRelease = $0 }
        return [:]
    }

    func createAtomically(intent: CloudAlertIntent, stories: [CloudAlertStory]) async throws {
        writes += 1
    }

    func waitForFetch() async {
        if fetchStarted { return }
        await withCheckedContinuation { fetchWaiters.append($0) }
    }

    func releaseFetch() {
        fetchRelease?.resume()
        fetchRelease = nil
    }

    func createCalls() -> Int { writes }
}

private actor FakeCloudAlertDatabase: CloudAlertDatabase {
    enum Error: Swift.Error, Equatable, Sendable {
        case conflictingClaim
        case unavailable
        case indeterminate
    }

    enum CreateBehavior: Sendable {
        case normal
        case commitThenThrowOnce
        case alwaysUnavailable
    }

    struct Event: Sendable {
        let operationID: UUID
        let refs: [String]
    }

    struct Snapshot: Sendable {
        let claims: [String: CloudAlertClaim]
        let events: [Event]
        let fetchCalls: Int
        let createCalls: Int
        let successfulAtomicWrites: Int
        let failedAtomicWrites: Int
    }

    private var claims: [String: CloudAlertClaim]
    private var events: [Event] = []
    private var behavior: CreateBehavior
    private var didThrowAfterCommit = false
    private var fetchCalls = 0
    private var createCalls = 0
    private var successfulAtomicWrites = 0
    private var failedAtomicWrites = 0

    init(claims: [String: CloudAlertClaim] = [:], createBehavior: CreateBehavior = .normal) {
        self.claims = claims
        self.behavior = createBehavior
    }

    func fetchClaims(refs: [String]) async throws -> [String: CloudAlertClaim] {
        fetchCalls += 1
        return Dictionary(uniqueKeysWithValues: refs.compactMap { ref in
            claims[ref].map { (ref, $0) }
        })
    }

    func createAtomically(intent: CloudAlertIntent, stories: [CloudAlertStory]) async throws {
        createCalls += 1
        guard !stories.contains(where: { claims[$0.ref] != nil }) else {
            failedAtomicWrites += 1
            throw Error.conflictingClaim
        }
        if case .alwaysUnavailable = behavior {
            failedAtomicWrites += 1
            throw Error.unavailable
        }

        for story in stories {
            claims[story.ref] = CloudAlertClaim(ref: story.ref, operationID: intent.id,
                                                sourceInstallationID: intent.sourceInstallationID,
                                                createdAt: intent.createdAt)
        }
        events.append(Event(operationID: intent.id, refs: stories.map(\.ref)))
        successfulAtomicWrites += 1

        if case .commitThenThrowOnce = behavior, !didThrowAfterCommit {
            didThrowAfterCommit = true
            throw Error.indeterminate
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(claims: claims, events: events, fetchCalls: fetchCalls, createCalls: createCalls,
                 successfulAtomicWrites: successfulAtomicWrites, failedAtomicWrites: failedAtomicWrites)
    }
}
