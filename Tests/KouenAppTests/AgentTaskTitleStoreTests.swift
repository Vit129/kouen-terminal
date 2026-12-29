import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

private final class FakeLoader: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedIDs: [String] = []
    private var mainThreadCalls = 0
    private var results: [String: String] = [:]
    var gate: DispatchSemaphore?

    var calls: [String] { lock.withLock { recordedIDs } }
    var calledOnMain: Bool { lock.withLock { mainThreadCalls > 0 } }

    func set(_ title: String, for sessionID: String) {
        lock.withLock { results[sessionID] = title }
    }

    func load(_ sessionID: String) -> String? {
        lock.withLock {
            recordedIDs.append(sessionID)
            if Thread.isMainThread { mainThreadCalls += 1 }
        }
        gate?.wait()
        return lock.withLock { results[sessionID] }
    }
}

private final class Flag: @unchecked Sendable {
    var fired = false
}

@MainActor
final class AgentTaskTitleStoreTests: XCTestCase {
    private var time = Date(timeIntervalSince1970: 1000)
    private let loader = FakeLoader()

    private func makeStore() -> AgentTaskTitleStore {
        AgentTaskTitleStore(now: { [unowned self] in time }, loader: { [loader] _, sessionID, _ in loader.load(sessionID) })
    }

    private func tab(_ sessionID: String, live: [AgentKind] = [.claudeCode]) -> KouenIPC.Tab {
        makeAgentTab(records: [(.claudeCode, sessionID)], live: live)
    }

    // Behaviour 4
    func testNilResultKeepsTodaysLabel() async {
        let store = makeStore()
        let tab = tab("s1")
        store.refresh(tabs: [tab])
        await store.waitForLoads()
        XCTAssertNil(store.title(for: tab))
        XCTAssertEqual(
            tabSessionName(tab, manuallyRenamedTabIDs: [], titles: store),
            SessionName(title: "aodd-aisdlc", subtitle: "⎇ main"))
    }

    func testNoLoadWithoutALiveAgent() async {
        let store = makeStore()
        store.refresh(tabs: [tab("s1", live: [])])
        await store.waitForLoads()
        XCTAssertEqual(loader.calls, [])
    }

    // Behaviour 5
    func testFoundTitleIsKeptAndLoadedOffTheMainThread() async {
        loader.set("Fix login", for: "s1")
        let store = makeStore()
        let tab = tab("s1")
        store.refresh(tabs: [tab])
        await store.waitForLoads()
        time += 60
        store.refresh(tabs: [tab])
        await store.waitForLoads()
        XCTAssertEqual(store.title(for: tab), "Fix login")
        XCTAssertEqual(loader.calls, ["s1"])
        XCTAssertFalse(loader.calledOnMain)
    }

    func testArrivingTitleNotifiesObservers() async {
        loader.set("Fix login", for: "s1")
        let store = makeStore()
        let tab = tab("s1")
        let flag = Flag()
        store.refresh(tabs: [tab])
        withObservationTracking { _ = store.title(for: tab) } onChange: { flag.fired = true }
        await store.waitForLoads()
        XCTAssertTrue(flag.fired)
    }

    func testNilResultIsRetriedAtMostEveryFiveSeconds() async {
        let store = makeStore()
        let tab = tab("s1")
        for step in [0.0, 4.9, 0.1] {
            time += step
            store.refresh(tabs: [tab])
            await store.waitForLoads()
        }
        XCTAssertEqual(loader.calls, ["s1", "s1"])
    }

    func testOneLoadPerKeyInFlight() async {
        loader.gate = DispatchSemaphore(value: 0)
        let store = makeStore()
        let tab = tab("s1")
        store.refresh(tabs: [tab, tab])
        time += 60
        store.refresh(tabs: [tab])
        loader.gate?.signal()
        await store.waitForLoads()
        XCTAssertEqual(loader.calls, ["s1"])
    }

    func testNewSessionIDGivesANewNameAndTheOldEntryIsDropped() async {
        loader.set("First", for: "s1")
        loader.set("Second", for: "s2")
        let store = makeStore()
        let first = tab("s1")
        let second = tab("s2")
        store.refresh(tabs: [first])
        await store.waitForLoads()
        store.refresh(tabs: [second])
        await store.waitForLoads()
        XCTAssertEqual(store.title(for: second), "Second")
        XCTAssertNil(store.title(for: first))
    }

    func testLoadFinishingAfterItsSessionLeftIsNotCached() async {
        loader.set("Gone", for: "s1")
        loader.gate = DispatchSemaphore(value: 0)
        let store = makeStore()
        let tab = tab("s1")
        store.refresh(tabs: [tab])
        store.refresh(tabs: [])
        loader.gate?.signal()
        await store.waitForLoads()
        XCTAssertNil(store.title(for: tab))
    }
}
