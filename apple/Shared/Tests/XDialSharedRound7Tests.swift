import Foundation
import NetworkExtension
import XCTest

/// Seventh round: "前置代理" everywhere (a deleted one is fixed where the editor can take it away), and automatic
/// reconnection judging system errors by domain and code, not by their localized text.
final class XDialSharedRound7Tests: XCTestCase {
    private typealias Coordinator = NetworkRecoveryCoordinator

    // MARK: Item 1 — 前置代理

    func testADeletedFrontProxyIsSaidInOneWordAndFixedOnTheMacOnly() {
        for type in [XDialConstants.lineTypeTrojan, XDialConstants.lineTypeVLESS, XDialConstants.lineTypeHysteria2,
                     XDialConstants.lineTypeSOCKS, XDialConstants.lineTypeSSH] {
            var line = XDialLine(id: "a", name: "A", type: type, server: "a.example.com", serverPort: 443,
                                 credentialRef: "cred:a")
            line.extra = ["detour": .string("gone")]
            var library = XDialLibrary.defaultLibrary()
            library.lines = [line]
            let problems = XDialEditorValidation.problems(for: line, credentials: ["cred:a": "pw"], in: library, isNew: false)
            let detour = problems.filter { $0.field == .detour }
            XCTAssertEqual(detour.map(\.message), ["前置代理已被删除，请重新选择或去掉前置代理"], type)
            guard let problem = detour.first else { continue }
            // Round 8: the iPhone can take the front proxy away; the TV cannot.
            XCTAssertEqual(XDialEditorInputs.place(for: problem, lineType: type, on: .iPhone), .thisDevice, "iPhone 能去掉前置代理")
            XCTAssertEqual(XDialEditorInputs.place(for: problem, lineType: type, on: .tv), .notOnThisDevice, type)
            XCTAssertEqual(XDialEditorInputs.place(for: problem, lineType: type, on: .mac), .thisDevice)
        }
        XCTAssertEqual(XDialLine.extraKeyDisplayName("detour"), "前置代理")
    }

    // MARK: Item 2 — system errors by domain and code

    private func error(_ domain: String, _ code: Int, _ text: String) -> NSError {
        NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: text])
    }

    func testAuthenticationFailedInChineseIsTerminal() {
        let failed = error(NEVPNConnectionErrorDomain, NEVPNConnectionError.authenticationFailed.rawValue, "用户认证失败。")
        XCTAssertEqual(failed.code, 8)
        XCTAssertEqual(Coordinator.isTerminalSystemError(failed), true)
        XCTAssertEqual(Coordinator.classifyFailure("用户认证失败。", systemError: failed), .terminal("用户认证失败。"))
        // By its words alone (the old way) the Chinese text would have been retried.
        XCTAssertEqual(Coordinator.classifyFailure("用户认证失败。"), .transient("用户认证失败。"))
    }

    func testSystemErrorCodes() {
        let terminal: [(String, Int)] = [
            (NEVPNConnectionErrorDomain, NEVPNConnectionError.configurationFailed.rawValue),
            (NEVPNConnectionErrorDomain, NEVPNConnectionError.clientCertificateExpired.rawValue),
            (NEVPNConnectionErrorDomain, NEVPNConnectionError.configurationNotFound.rawValue),
            (NEVPNConnectionErrorDomain, NEVPNConnectionError.pluginDisabled.rawValue),
            (NEVPNConnectionErrorDomain, NEVPNConnectionError.serverCertificateInvalid.rawValue),
            (NEVPNErrorDomain, NEVPNError.Code.configurationInvalid.rawValue),
            (NEVPNErrorDomain, NEVPNError.Code.configurationDisabled.rawValue),
            (NETunnelProviderErrorDomain, NETunnelProviderError.Code.networkSettingsInvalid.rawValue),
            ("NEConfigurationErrorDomain", 10)
        ]
        for (domain, code) in terminal {
            XCTAssertEqual(Coordinator.isTerminalSystemError(error(domain, code, "随便什么")), true, "\(domain) \(code)")
        }
        let transient: [(String, Int)] = [
            (NEVPNConnectionErrorDomain, NEVPNConnectionError.overslept.rawValue),
            (NEVPNConnectionErrorDomain, NEVPNConnectionError.noNetworkAvailable.rawValue),
            (NEVPNConnectionErrorDomain, NEVPNConnectionError.serverAddressResolutionFailed.rawValue),
            (NEVPNConnectionErrorDomain, NEVPNConnectionError.serverDisconnected.rawValue),
            (NEVPNConnectionErrorDomain, NEVPNConnectionError.pluginFailed.rawValue),
            (NEVPNConnectionErrorDomain, 999),
            (NEVPNErrorDomain, NEVPNError.Code.connectionFailed.rawValue),
            (NEVPNErrorDomain, NEVPNError.Code.configurationReadWriteFailed.rawValue),
            (NETunnelProviderErrorDomain, NETunnelProviderError.Code.networkSettingsCanceled.rawValue),
            ("NEConfigurationErrorDomain", 1),
            (NSURLErrorDomain, NSURLErrorNotConnectedToInternet),
            (NSPOSIXErrorDomain, Int(ECONNRESET))
        ]
        for (domain, code) in transient {
            XCTAssertEqual(Coordinator.isTerminalSystemError(error(domain, code, "随便什么")), false, "\(domain) \(code)")
        }
        // A system error's Chinese text that happens to hold one of the core's words decides nothing.
        let resolution = error(NEVPNConnectionErrorDomain, NEVPNConnectionError.serverAddressResolutionFailed.rawValue,
                               "VPN 服务器地址不存在")
        XCTAssertEqual(Coordinator.classifyFailure("VPN 服务器地址不存在", systemError: resolution), .transient("VPN 服务器地址不存在"))
        XCTAssertEqual(Coordinator.classifyFailure("", systemError: resolution), .transient("VPN 服务器地址不存在"))

        // The tunnel extension's own errors carry the core's text: judged by its words, as before.
        let own = error("com.kafeifei.xdial.tunnel", 12, "生成的 sing-box 配置校验未通过: x")
        XCTAssertNil(Coordinator.isTerminalSystemError(own))
        XCTAssertEqual(Coordinator.classifyFailure(own.localizedDescription, systemError: own), .terminal(own.localizedDescription))
        let ownTransient = error("com.kafeifei.xdial.tunnel", 13, "connection reset by peer")
        XCTAssertEqual(Coordinator.classifyFailure(ownTransient.localizedDescription, systemError: ownTransient),
                       .transient("connection reset by peer"))
        // An interactive challenge still wins.
        XCTAssertEqual(Coordinator.classifyFailure("x", systemError: resolution, hasInteractiveAuthChallenge: true), .terminal("x"))
    }

    @MainActor
    func testATerminalSystemErrorParksTheCoordinator() {
        let suite = "xdial-round7-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let coordinator = NetworkRecoveryCoordinator(
            userDefaults: UserDefaults(suiteName: suite)!,
            retryDelays: [0.01],
            pathDebounceInterval: 0,
            wakeSettleDelay: 0
        )
        coordinator.recordUserConnectIntent() // a drop after a disconnect by the user is not retried at all
        let failed = error(NEVPNConnectionErrorDomain, NEVPNConnectionError.authenticationFailed.rawValue, "用户认证失败。")
        coordinator.handleUnexpectedTunnelDrop(lastError: "用户认证失败。", systemError: failed)
        XCTAssertTrue(coordinator.isParked)
        XCTAssertEqual(coordinator.parkedTerminalReason, "用户认证失败。")
        XCTAssertEqual(coordinator.attemptCount, 0, "不再自动重试")
    }

    func testTheSystemErrorBehindAFailure() {
        let failed = error(NEVPNConnectionErrorDomain, NEVPNConnectionError.authenticationFailed.rawValue, "用户认证失败。")
        // A session that went down: the phase's text is the error's.
        XCTAssertTrue(AppStore.systemError(behind: nil, message: "用户认证失败。", lastDisconnectError: failed) as NSError? === failed)
        // A start that failed with it.
        XCTAssertTrue(AppStore.systemError(behind: TunnelControllerError.startFailed("用户认证失败。"),
                                           message: "启动隧道失败：用户认证失败。", lastDisconnectError: failed) as NSError? === failed)
        // Another failure: not this error.
        XCTAssertNil(AppStore.systemError(behind: nil, message: "别的错误", lastDisconnectError: failed))
        XCTAssertNil(AppStore.systemError(behind: CoreBridgeError.coreFailure("校验"), message: "校验", lastDisconnectError: nil))
        // A system error thrown as it is: saving the VPN configuration before the start failed with
        // an error `mappingPreferencesSaveError` passes through unchanged. (A refused session start
        // is thrown as `startFailed` and kept as `lastDisconnectError`: see round 8.)
        let thrown = error(NEVPNErrorDomain, NEVPNError.Code.configurationInvalid.rawValue, "VPN 配置无效")
        XCTAssertTrue(TunnelControllerError.mappingPreferencesSaveError(thrown, creatingConfiguration: false) as NSError === thrown)
        XCTAssertTrue(AppStore.systemError(behind: thrown, message: "VPN 配置无效", lastDisconnectError: nil) as NSError? === thrown)
    }

    func testPermissionDeniedSavingTheConfigurationIsJudgedByCode() {
        let denied = error("NEConfigurationErrorDomain", 10, "权限被拒绝")
        guard case TunnelControllerError.vpnPermissionDenied? =
                TunnelControllerError.mappingPreferencesSaveError(denied, creatingConfiguration: false) as? TunnelControllerError else {
            return XCTFail("NEConfigurationErrorDomain 10 是拒绝")
        }
        let other = error("NEConfigurationErrorDomain", 1, "权限被拒绝")
        XCTAssertFalse(TunnelControllerError.mappingPreferencesSaveError(other, creatingConfiguration: false) is TunnelControllerError)
    }

    // MARK: Item 3 — the type changed elsewhere, not loaded

    func testARuleSetTurnedRemoteElsewhereBlocksAnInlineSave() {
        let opened = XDialRuleSet(id: "rs", name: "规则", kind: XDialConstants.ruleSetInline, domains: ["a.com"])
        var edited = opened
        edited.domains = ["a.com", "b.com"]
        var current = opened
        current.kind = XDialConstants.ruleSetRemote
        current.domains = nil
        current.url = "https://example.com/rs.srs"

        // What the merge alone would make: a remote rule set carrying the user's domains.
        let merged = XDialEditorMerge.mergingRuleSet(original: opened, edited: edited, current: current)
        XCTAssertEqual(merged.kind, XDialConstants.ruleSetRemote)
        XCTAssertEqual(merged.domains, ["a.com", "b.com"])

        let problem = XDialEditorReload.typeChangedElsewhere(original: opened, current: current, edited: edited)
        XCTAssertEqual(problem?.field, .kind)
        XCTAssertEqual(problem?.message, "这个规则集的类型已在别处改为「远程」，请先点上方「载入最新值」再修改")

        // Loaded first: the form's base is the library's rule set, nothing blocks.
        XCTAssertNil(XDialEditorReload.typeChangedElsewhere(original: current, current: current, edited: current))
        // The user switched the kind too: their choice wins, merged as before.
        var switched = edited
        switched.kind = XDialConstants.ruleSetRemote
        XCTAssertNil(XDialEditorReload.typeChangedElsewhere(original: opened, current: current, edited: switched))
        // Unchanged kind elsewhere, or deleted meanwhile (saved as new): nothing blocks.
        XCTAssertNil(XDialEditorReload.typeChangedElsewhere(original: opened, current: opened, edited: edited))
        XCTAssertNil(XDialEditorReload.typeChangedElsewhere(original: opened, current: nil, edited: edited))
    }

    func testALineTurnedSOCKSElsewhereBlocksATrojanSave() {
        let opened = XDialLine(id: "t", name: "T", type: XDialConstants.lineTypeTrojan,
                               server: "t.example.com", serverPort: 443, credentialRef: "cred:t")
        var edited = opened
        edited.server = "t2.example.com"
        var current = opened
        current.type = XDialConstants.lineTypeSOCKS
        current.server = "s.example.com"
        current.serverPort = 1080
        let secrets = ["cred:t": "pw"]

        // What the merge alone would make: a SOCKS line with the user's Trojan server.
        let merged = XDialEditorMerge.lineUpdate(original: opened, openedSecrets: secrets, edited: edited,
                                                 editedSecrets: ["cred:t": "new-pw"], current: current).line
        XCTAssertEqual(merged.type, XDialConstants.lineTypeSOCKS)
        XCTAssertEqual(merged.server, "t2.example.com")

        let problem = XDialEditorReload.typeChangedElsewhere(original: opened, openedSecrets: secrets, current: current,
                                                             currentSecrets: secrets, edited: edited)
        XCTAssertEqual(problem?.field, .type)
        XCTAssertEqual(problem?.message,
                       "这条线路的协议已在别处改为「\(XDialConstants.lineTypeDisplayName(XDialConstants.lineTypeSOCKS))」，请先点上方「载入最新值」再修改")

        XCTAssertNil(XDialEditorReload.typeChangedElsewhere(original: current, openedSecrets: secrets, current: current,
                                                            currentSecrets: secrets, edited: current))
        var switched = edited
        switched.type = XDialConstants.lineTypeShadowsocks
        XCTAssertNil(XDialEditorReload.typeChangedElsewhere(original: opened, openedSecrets: secrets, current: current,
                                                            currentSecrets: secrets, edited: switched))
        XCTAssertNil(XDialEditorReload.typeChangedElsewhere(original: opened, openedSecrets: secrets, current: nil,
                                                            currentSecrets: [:], edited: edited))
    }

    func testAnSSHLoginTurnedPrivateKeyElsewhereBlocksAPasswordSave() {
        let key = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA\n-----END OPENSSH PRIVATE KEY-----\n"
        let opened = XDialLine(id: "s", name: "S", type: XDialConstants.lineTypeSSH,
                               server: "s.example.com", serverPort: 22, credentialRef: "cred:s")
        var edited = opened
        edited.server = "s2.example.com"
        let problem = XDialEditorReload.typeChangedElsewhere(original: opened, openedSecrets: ["cred:s": "pw"], current: opened,
                                                             currentSecrets: ["cred:s": key], edited: edited,
                                                             editedUsesSSHPrivateKey: false)
        XCTAssertEqual(problem?.field, .type)
        XCTAssertEqual(problem?.message, "这条线路的认证方式已在别处改为「私钥登录」，请先点上方「载入最新值」再修改")
        // Without a login choice in the form: taken as unchanged.
        XCTAssertNotNil(XDialEditorReload.typeChangedElsewhere(original: opened, openedSecrets: ["cred:s": "pw"], current: opened,
                                                               currentSecrets: ["cred:s": key], edited: edited))
        // The user chose a private key too: their choice.
        XCTAssertNil(XDialEditorReload.typeChangedElsewhere(original: opened, openedSecrets: ["cred:s": "pw"], current: opened,
                                                            currentSecrets: ["cred:s": key], edited: edited,
                                                            editedUsesSSHPrivateKey: true))
        // The same login: nothing blocks.
        XCTAssertNil(XDialEditorReload.typeChangedElsewhere(original: opened, openedSecrets: ["cred:s": "pw"], current: opened,
                                                            currentSecrets: ["cred:s": "pw2"], edited: edited,
                                                            editedUsesSSHPrivateKey: false))
    }

    func testAGroupTurnedAutoTestElsewhereBlocksAManualSave() {
        let opened = XDialLineGroup(id: "g", name: "G", mode: XDialConstants.groupModeSelector, members: ["a", "b"], selected: "a")
        var edited = opened
        edited.selected = "b"
        var current = opened
        current.mode = XDialConstants.groupModeURLTest
        current.selected = nil
        let problem = XDialEditorReload.typeChangedElsewhere(original: opened, current: current, edited: edited)
        XCTAssertEqual(problem?.field, .mode)
        XCTAssertEqual(problem?.message, "这个线路组的模式已在别处改为「自动测速」，请先点上方「载入最新值」再修改")
        XCTAssertNil(XDialEditorReload.typeChangedElsewhere(original: current, current: current, edited: current))
    }
}
