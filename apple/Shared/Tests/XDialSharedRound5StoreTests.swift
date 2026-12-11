import Foundation
import XCTest

/// Fifth round, store side (iOS simulator audit of the main paths): subscription downloads that
/// leave nothing on disk and always reach the server, the running scenario by name after it was
/// deleted, the default scenario named after a lines-only first import, and completion notices that
/// tell the result only.
final class XDialSharedRound5StoreTests: XCTestCase {
    private var tempDirectory: URL!
    private var defaultsSuiteNames: [String] = []

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdial-round5-store-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        Round5SubscriptionServer.reset()
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        for suiteName in defaultsSuiteNames {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        defaultsSuiteNames.removeAll()
        super.tearDown()
    }

    private func defaults() -> UserDefaults {
        let suiteName = "xdial-round5-store-\(UUID().uuidString)"
        defaultsSuiteNames.append(suiteName)
        return UserDefaults(suiteName: suiteName)!
    }

    /// A store on the real core bridge and a simulated tunnel, downloading through `configuration`.
    @MainActor
    private func makeStore(_ name: String, configuration: URLSessionConfiguration) -> (AppStore, LibraryStore) {
        let secretStore = InMemorySecretStore()
        let libraryStore = LibraryStore(
            fileURL: tempDirectory.appendingPathComponent("\(name)/library.enc"),
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil,
            mirrorsLibraryToKeychain: false
        )
        let store = AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: LibboxCoreBridge(),
            tunnelController: TunnelController(backend: SimulatedTunnelBackend()),
            recoveryCoordinator: NetworkRecoveryCoordinator(
                userDefaults: defaults(),
                retryDelays: [0.01],
                pathDebounceInterval: 0,
                wakeSettleDelay: 0
            ),
            urlSession: URLSession(configuration: configuration)
        )
        return (store, libraryStore)
    }

    private func serverConfiguration(cache: URLCache? = nil) -> URLSessionConfiguration {
        // A host or test handing in an ordinary session WITH a cache: the store must not use it.
        let configuration = URLSessionConfiguration.default
        configuration.protocolClasses = [Round5SubscriptionServer.self]
        configuration.urlCache = cache
        configuration.requestCachePolicy = .useProtocolCachePolicy
        return configuration
    }

    private let subscription = "trojan://pw-secret@hk1.example.com:443?sni=hk1.example.com#HK"

    // MARK: Item 1 — subscription downloads keep nothing and always reach the server

    func testDownloadSessionKeepsNothing() {
        let configuration = AppStore.privateDownloadConfiguration(basedOn: serverConfiguration(cache: URLCache.shared))
        XCTAssertNil(configuration.urlCache)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertEqual(configuration.httpCookieAcceptPolicy, .never)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertTrue(configuration.protocolClasses?.contains { $0 == Round5SubscriptionServer.self } == true,
                      "注入的协议（测试桩）要保留")
    }

    @MainActor
    func testImportAndEveryRefreshFetchFromTheServerAndCacheNothing() async throws {
        let cache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 0)
        let (store, _) = makeStore("no-cache", configuration: serverConfiguration(cache: cache))
        await store.bootstrap()
        Round5SubscriptionServer.serve(subscription)
        let url = try XCTUnwrap(URL(string: "https://sub.example.com/a?token=t"))

        let imported = try await store.importSubscription(fromURL: url.absoluteString, name: "机场")
        _ = try await store.refreshSubscription(sourceID: imported.source.id)
        _ = try await store.refreshSubscription(sourceID: imported.source.id)

        XCTAssertEqual(Round5SubscriptionServer.requests.count, 3, "每次手动刷新都要真的请求服务器")
        XCTAssertNil(cache.cachedResponse(for: URLRequest(url: url)), "订阅正文（含密码）不能进缓存")
        XCTAssertEqual(cache.currentMemoryUsage, 0)
        XCTAssertEqual(cache.currentDiskUsage, 0)
        XCTAssertTrue(Round5SubscriptionServer.requests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil },
                      "服务器下发的 Cookie 不能被带回去")
        XCTAssertEqual(store.lastNotice, "已刷新订阅「机场」")
    }

    func testLegacyCacheIsPurgedOnce() throws {
        let cache = URLCache(memoryCapacity: 1 << 20, diskCapacity: 0)
        let url = try XCTUnwrap(URL(string: "https://sub.example.com/old"))
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
        cache.storeCachedResponse(CachedURLResponse(response: response, data: Data("password: old".utf8)), for: URLRequest(url: url))
        XCTAssertNotNil(cache.cachedResponse(for: URLRequest(url: url)))

        let userDefaults = defaults()
        XCTAssertTrue(AppStore.purgeLegacyDownloadCacheIfNeeded(userDefaults: userDefaults, cache: cache))
        XCTAssertNil(cache.cachedResponse(for: URLRequest(url: url)))
        XCTAssertTrue(userDefaults.bool(forKey: AppStore.legacyDownloadCachePurgedKey))

        cache.storeCachedResponse(CachedURLResponse(response: response, data: Data("x".utf8)), for: URLRequest(url: url))
        XCTAssertFalse(AppStore.purgeLegacyDownloadCacheIfNeeded(userDefaults: userDefaults, cache: cache), "只清一次")
        XCTAssertNotNil(cache.cachedResponse(for: URLRequest(url: url)))
    }

    // MARK: Item 2 — the running scenario by name after it was deleted

    @MainActor
    func testRunningScenarioDeletedWhileConnectedIsShownByName() async throws {
        let (store, _) = makeStore("running-name", configuration: serverConfiguration())
        await store.bootstrap()
        try store.createScenario(XDialScenario(id: "work-7f3a", name: "工作", icon: "briefcase", rules: [],
                                               finalLineID: XDialConstants.lineDirect))
        XCTAssertNil(store.runningScenarioDisplayName, "未连接时为 nil")

        try await store.connect(scenarioID: "work-7f3a")
        XCTAssertTrue(store.connectionPhase.isConnected)
        XCTAssertEqual(store.runningScenarioDisplayName, "工作")

        try store.deleteScenario(id: "work-7f3a")
        XCTAssertEqual(store.appliedScenarioID, "work-7f3a", "隧道仍在运行被删的场景")
        XCTAssertEqual(store.runningScenarioDisplayName, "工作（已删除）")
        let pending = try XCTUnwrap(store.pendingScenarioSwitch)
        XCTAssertEqual(pending.running, "工作（已删除）")
        XCTAssertEqual(pending.target, store.activeScenario?.name)
        XCTAssertFalse(pending.running.contains("work-7f3a"))
        if let note = store.explainRuntimeDivergenceNote(forScenarioID: store.activeScenarioID) {
            XCTAssertFalse(note.contains("work-7f3a"), note)
        }

        XCTAssertEqual(store.scenarioDisplayName(forID: "never-existed"), AppStore.deletedScenarioName)
        await store.disconnect()
        XCTAssertNil(store.runningScenarioDisplayName)
    }

    // MARK: Item 3 — lines-only first import names the default scenario after the source

    @MainActor
    func testLinesOnlyFirstImportNamesTheDefaultScenarioAfterTheSource() async throws {
        let (store, libraryStore) = makeStore("lines-only-name", configuration: serverConfiguration())
        await store.bootstrap()
        XCTAssertTrue(store.hasOnlyPristineDefaultScenario)

        let result = try store.importSubscription(content: Data(subscription.utf8), sourceName: "机场",
                                                  linesOnly: true, activateAfterImport: true)
        let scenario = try XCTUnwrap(store.activeScenario)
        XCTAssertEqual(scenario.id, "default")
        XCTAssertEqual(scenario.name, "机场")
        XCTAssertNotEqual(scenario.finalLineID, XDialConstants.lineDirect)
        XCTAssertEqual(store.lastNotice, "已导入 1 条线路，已选用场景「机场」")
        // Renamed and re-pointed in the one save.
        let saved = try XCTUnwrap(libraryStore.load().scenarios.first { $0.id == "default" })
        XCTAssertEqual(saved.name, "机场")
        XCTAssertEqual(saved.finalLineID, scenario.finalLineID)

        // Deleting the source makes it the plain default scenario again.
        try store.deleteSource(id: result.source.id, forceCascade: true)
        XCTAssertEqual(store.activeScenario?.name, "默认直连")
        XCTAssertEqual(store.activeScenario?.finalLineID, XDialConstants.lineDirect)
    }

    @MainActor
    func testAScenarioTheUserRenamedKeepsItsNameWhenTheSourceGoes() async throws {
        let (store, _) = makeStore("lines-only-renamed", configuration: serverConfiguration())
        await store.bootstrap()
        let result = try store.importSubscription(content: Data(subscription.utf8), sourceName: "机场",
                                                  linesOnly: true, activateAfterImport: true)
        var scenario = try XCTUnwrap(store.activeScenario)
        scenario.name = "我的场景"
        try store.upsertScenario(scenario)
        try store.deleteSource(id: result.source.id, forceCascade: true)
        XCTAssertEqual(store.activeScenario?.name, "我的场景")
    }
}

/// Serves `body` for every request with headers that invite caching and set a cookie; records the
/// requests that reached it.
private final class Round5SubscriptionServer: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var body = Data()
    nonisolated(unsafe) private static var received: [URLRequest] = []

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        body = Data()
        received = []
    }

    static func serve(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        body = Data(text.utf8)
    }

    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.received.append(request)
        let data = Self.body
        Self.lock.unlock()
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                  "Content-Type": "text/plain",
                  "Cache-Control": "public, max-age=3600",
                  "Set-Cookie": "session=abc; Path=/"
              ]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
