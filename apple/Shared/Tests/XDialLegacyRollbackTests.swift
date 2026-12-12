#if os(macOS)
import Foundation
import NetworkExtension
import XCTest

@MainActor
final class XDialLegacyRollbackTests: XCTestCase {
    private typealias Backend = NetworkExtensionTunnelBackend

    private func profile(
        _ manager: NETunnelProviderManager = NETunnelProviderManager(),
        bundle: String = BuildIdentity.tunnelBundleID,
        options: [String: Any] = [TunnelProviderOptionKey.scenarioID: "daily"]
    ) -> NETunnelProviderManager {
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = bundle
        proto.providerConfiguration = options
        manager.protocolConfiguration = proto
        return manager
    }

    func testRollbackWithoutBootstrapDisconnectsFirstAndRemovesOnlyOwnPacketTunnels() async throws {
        let domain = "xdial-rollback-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let recovery = NetworkRecoveryCoordinator(userDefaults: defaults)
        recovery.recordUserConnectIntent()
        let backend = Backend()
        let store = AppStore(tunnelController: TunnelController(backend: backend), recoveryCoordinator: recovery)
        let first = profile()
        let second = profile()
        second.isOnDemandEnabled = true
        let otherBuild = BuildIdentity.isDevelopmentIdentity ? "com.kafeifei.xdial.app" : "com.kafeifei.xdial.debug"
        let untouched = [
            profile(bundle: otherBuild + ".transparent-proxy"), profile(bundle: "com.example.other.vpn"),
            profile(options: ["schema_version": 1]), profile(NEAppProxyProviderManager())
        ]
        var profiles = untouched + [first, second]
        var events: [String] = []
        var connected = true
        backend.rollbackPreferences.load = {
            XCTAssertTrue(recovery.explicitDisconnect)
            events.append("load")
            return profiles
        }
        backend.rollbackPreferences.saveAndReload = {
            XCTAssertTrue($0 === second)
            XCTAssertFalse($0.isOnDemandEnabled)
            events.append("disable")
        }
        backend.rollbackPreferences.status = { $0 === second && connected ? .connected : .disconnected }
        backend.rollbackPreferences.stop = {
            XCTAssertTrue($0 === second)
            events.append("stop")
            connected = false
        }
        backend.rollbackPreferences.remove = { profile in
            XCTAssertFalse(connected)
            events.append("remove")
            profiles.removeAll { $0 === profile }
        }
        try await store.prepareForLegacyRollback()
        XCTAssertFalse(store.isBootstrapped)
        XCTAssertEqual(events, ["load", "disable", "stop", "remove", "remove", "load"])
        XCTAssertEqual(profiles.map(ObjectIdentifier.init), untouched.map(ObjectIdentifier.init))

        // Another attempt, even with a stale cache, checks the list again and does nothing else.
        backend.cacheManagerForTesting(first)
        try await backend.removeConfigurationsForLegacyRollback()
        XCTAssertEqual(events.suffix(2), ["load", "load"])
        XCTAssertFalse(backend.hasConfiguredProfile)
    }

    func testFailedLibraryAndSimulatedBackendStillDisconnectWithoutClaimingRollback() async throws {
        let domain = "xdial-rollback-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: directory)
        }
        let file = directory.appendingPathComponent("library.enc")
        let damaged = Data("unreadable".utf8)
        try damaged.write(to: file)
        let secrets = InMemorySecretStore(initialCredentials: ["line": "keep"])
        let library = LibraryStore(fileURL: file, legacyProfilesURL: nil, secretStore: secrets)
        let backend = SimulatedTunnelBackend()
        let recovery = NetworkRecoveryCoordinator(userDefaults: defaults)
        let store = AppStore(libraryStore: library, secretStore: secrets,
                             tunnelController: TunnelController(backend: backend), recoveryCoordinator: recovery)
        await store.bootstrap()
        XCTAssertNotNil(store.bootstrapFailure)
        recovery.recordUserConnectIntent()
        try await backend.startTunnel(singBoxJSON: "{}", scenarioID: "daily")
        do {
            try await store.prepareForLegacyRollback()
            XCTFail("A simulation cannot verify the system preferences")
        } catch Backend.RollbackError.unavailable {}
        XCTAssertTrue(recovery.explicitDisconnect)
        XCTAssertEqual(backend.phase, .disconnected)
        XCTAssertNotNil(store.bootstrapFailure)
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        XCTAssertEqual(try secrets.loadCredentials(), ["line": "keep"])
    }

    func testRollbackWaitsForActualStopAndFailsClosedOnTimeout() async throws {
        let backend = Backend()
        let mine = profile()
        backend.rollbackPreferences.timeout = .milliseconds(200)
        backend.rollbackPreferences.load = { [mine] }
        backend.rollbackPreferences.status = { _ in .disconnecting }
        backend.rollbackPreferences.stop = { _ in }
        backend.rollbackPreferences.remove = { _ in XCTFail("Cannot remove a live session") }
        XCTAssertEqual(backend.phase, .disconnected)
        do {
            try await backend.removeConfigurationsForLegacyRollback()
            XCTFail("An optimistic disconnected UI phase is insufficient")
        } catch Backend.RollbackError.timeout {}
    }

    func testRollbackDrainsInFlightSnapshotAndDoesNotWriteDeletedProfileBack() async throws {
        let backend = Backend()
        let mine = profile()
        backend.cacheManagerForTesting(mine)
        backend.configurationPresenceOverride = { true }
        var events: [String] = []
        backend.snapshotSaveOverride = { _, _ in
            events.append("saving")
            try? await Task.sleep(for: .milliseconds(100))
            events.append("saved")
        }
        backend.rollbackPreferences.load = {
            events.append("load")
            return events.contains("remove") ? [] : [mine]
        }
        backend.rollbackPreferences.status = { _ in .disconnected }
        backend.rollbackPreferences.remove = { _ in events.append("remove") }
        let save = Task { await backend.persistConfigurationSnapshot(singBoxJSON: "{}", scenarioID: "daily") }
        for _ in 0..<100 where events.isEmpty { await Task.yield() }
        try await backend.removeConfigurationsForLegacyRollback()
        await save.value
        await backend.persistConfigurationSnapshot(singBoxJSON: "{}", scenarioID: "next")
        XCTAssertEqual(events, ["saving", "saved", "load", "remove", "load"])
        XCTAssertFalse(backend.hasConfiguredProfile)
    }

    func testRollbackChecksOwnershipAndVerifiesRemoval() async throws {
        let backend = Backend()
        let mine = profile()
        let unknown = profile(options: [:])
        backend.rollbackPreferences.status = { _ in .disconnected }
        backend.rollbackPreferences.load = { [mine, unknown] }
        backend.rollbackPreferences.remove = { _ in XCTFail("Check identity before any removal") }
        do {
            try await backend.removeConfigurationsForLegacyRollback()
            XCTFail("Unidentified configuration")
        } catch Backend.RollbackError.unidentified {}
        backend.rollbackPreferences.load = { [mine] }
        backend.rollbackPreferences.remove = { _ in }
        do {
            try await backend.removeConfigurationsForLegacyRollback()
            XCTFail("Still in preferences")
        } catch Backend.RollbackError.stillPresent {}
    }

    func testRollbackPropagatesSystemFailuresAtEveryStage() async throws {
        enum Failure: Error, CaseIterable { case read, save, remove, verify }
        for failure in Failure.allCases {
            let backend = Backend()
            let mine = profile()
            mine.isOnDemandEnabled = true
            var removed = false
            backend.rollbackPreferences.load = {
                if !removed && failure == .read { throw Failure.read }
                if removed && failure == .verify { throw Failure.verify }
                return removed ? [] : [mine]
            }
            backend.rollbackPreferences.saveAndReload = { _ in
                if failure == .save { throw Failure.save }
            }
            backend.rollbackPreferences.status = { _ in .disconnected }
            backend.rollbackPreferences.remove = { _ in
                if failure == .remove { throw Failure.remove }
                removed = true
            }
            do {
                try await backend.removeConfigurationsForLegacyRollback()
                XCTFail("Did not propagate \(failure)")
            } catch let error as Failure {
                XCTAssertEqual(error, failure)
            }
        }
    }
}
#endif
