import Foundation

/// An editor whose line was changed elsewhere while it was open ("已在别处更新 / 载入最新值"), and
/// its save. Pure functions on the model (no store, no UI), shared by the macOS and iOS line editors
/// (tvOS uses what it has: stored secrets, the protocol check).
///
/// The editor keeps, next to its fields:
/// - `baseLine`: the line the form was filled from (as opened, or as last loaded);
/// - `openedSecrets = XDialEditorReload.storedSecrets(of: baseLine, in: store.credentials)`;
/// - `loadedPeerSignatures = XDialEditorReload.otherPeerSignatures(of: baseLine, credentials: store.credentials)`,
///   taken at the same moment (it records whether the keychain HAD each pre-shared key then).
///
/// "已在别处更新" shows while the library's line differs from `baseLine` in a field the form shows, OR
/// `otherPeerSignatures(of: current, credentials: store.credentials) != loadedPeerSignatures` (a peer
/// after the first changed, or its pre-shared key appeared in or went from the keychain).
///
/// "载入最新值" (with `latest` the library's line and `latestSecrets = storedSecrets(of: latest, …)`):
/// 1. `credentialOutcomeOfReload(base:baseSecrets:latest:latestSecrets:credentialsWereEdited:)`
///    BEFORE the fields change. With `credentialsFollowLibrary` every credential field takes the
///    latest value (typed ones included) and the protocol / login change is not handled as a switch
///    by the user (no "已清空刚才填写的…" of the editor's own); show `notice` when it is set;
/// 2. the untouched fields take the latest values (the editor's own code);
/// 3. `removedPeers = remappedPeerIndices(removedPeers, from: baseLine, to: latest)` and
///    `typedPeerKeys = remappedPeerInputs(typedPeerKeys, from: baseLine, to: latest)`;
/// 4. `clearedRefs = clearedReferencesAfterReload(cleared: clearedRefs, line: latest, secrets: latestSecrets)`;
/// 5. `baseLine = latest`, `openedSecrets = latestSecrets`, `loadedPeerSignatures = …(latest)`.
///
/// Saving: first `typeChangedElsewhere(original: baseLine, openedSecrets: openedSecrets, current: current,
/// currentSecrets: storedSecrets(of: current, …), edited: …, editedUsesSSHPrivateKey: …)`; a problem
/// it returns blocks the save (the library changed the protocol or SSH login, the user did not:
/// "载入最新值" first). Then `XDialEditorMerge.lineUpdate(original: baseLine, openedSecrets:
/// XDialEditorReload.storedSecretsForMerge(opened: openedSecrets, currentLine: current,
/// credentials: store.credentials), edited: …, current: current, clearedReferences:
/// XDialEditorReload.clearedReferencesForMerge(cleared: clearedRefs, currentLine: current,
/// credentials: store.credentials))`.
public enum XDialEditorReload {
    // MARK: Stored secrets

    /// The secrets the keychain holds for `line`'s references, keyed by reference. Empty values are
    /// left out: a field for them shows empty, and `XDialEditorMerge.lineUpdate` treats a reference
    /// without a value here as "no longer in the keychain".
    public static func storedSecrets(of line: XDialLine?, in credentials: [String: String]) -> [String: String] {
        var stored: [String: String] = [:]
        for ref in line?.credentialRefs ?? [] {
            if let value = credentials[ref], !value.isEmpty {
                stored[ref] = value
            }
        }
        return stored
    }

    /// The `openedSecrets` to hand to `XDialEditorMerge.lineUpdate` when saving: `opened` (what the
    /// secret fields were filled from) WITHOUT the references `currentLine` still uses whose value
    /// the keychain no longer has (`keychainHas` false).
    ///
    /// Such a secret went from the keychain while the editor was open; its field still shows the
    /// old value. Compared with `opened` that value counts as untouched, so nothing would be written
    /// and the rules would ask for it again, also after retyping the very same value. Left out, the
    /// value in the field counts as typed into an empty field and is written back: what the form
    /// shows is what is saved. A line deleted meanwhile (`currentLine == nil`) keeps `opened` as it
    /// is (creating it again takes its secrets from there).
    public static func storedSecretsForMerge(
        opened: [String: String],
        currentLine: XDialLine?,
        keychainHas: (String) -> Bool
    ) -> [String: String] {
        guard let currentLine else {
            return opened
        }
        let used = currentLine.credentialRefs
        return opened.filter { ref, _ in !used.contains(ref) || keychainHas(ref) }
    }

    /// `storedSecretsForMerge(opened:currentLine:keychainHas:)` with the store's credentials.
    public static func storedSecretsForMerge(
        opened: [String: String],
        currentLine: XDialLine?,
        credentials: [String: String]
    ) -> [String: String] {
        storedSecretsForMerge(opened: opened, currentLine: currentLine) { ref in
            !(credentials[ref] ?? "").isEmpty
        }
    }

    // MARK: Type changed elsewhere, not loaded

    /// The problem that blocks a save when the library's object changed TYPE since the form was
    /// filled (`original`: the opened or last loaded object) while the user kept the type the form
    /// had: Trojan → SOCKS, an SSH login password → private key, a rule set inline → remote, a
    /// group manual → auto test. Merging the user's edits onto it would make an object whose type
    /// and contents disagree (a SOCKS line with a Trojan password, a remote rule set with domains
    /// that never apply), so the save is not merged: the user loads the latest values first
    /// ("载入最新值"), after which `original` is the library's object and this is `nil`. `nil` as
    /// well when the user changed the type too (their explicit choice wins, as the merge does it),
    /// and when the object is gone (`current == nil`, a save as new).
    ///
    /// Usage, in every editor's save check, before `XDialEditorMerge.lineUpdate` / `mergingRuleSet` /
    /// `mergingGroup`: when it returns a problem, show it with the other problems (its field is the
    /// type field: `.type` / `.kind` / `.mode`) and do not save.
    ///
    /// For a line: `openedSecrets` / `currentSecrets` are the `storedSecrets` of `original` /
    /// `current` (they tell an SSH key from a password); `editedUsesSSHPrivateKey` is the form's SSH
    /// login choice (`nil`: the form has none, taken as unchanged). The SSH login is compared only
    /// when BOTH secrets can be read (`sshUsesPrivateKeyIfKnown`): a key that went from the keychain
    /// is a lost secret (the form's "凭据丢失" handling), not a login changed to a password.
    ///
    /// The words follow the editors' pickers: a line's "协议" (and "认证方式"), a rule set's "类型",
    /// a group's "模式".
    public static func typeChangedElsewhere(
        original: XDialLine,
        openedSecrets: [String: String],
        current: XDialLine?,
        currentSecrets: [String: String],
        edited: XDialLine,
        editedUsesSSHPrivateKey: Bool? = nil
    ) -> XDialEditorProblem? {
        guard let current, edited.type == original.type else {
            return nil
        }
        if current.type != original.type {
            return XDialEditorProblem(.type, "这条线路的协议已在别处改为「\(XDialConstants.lineTypeDisplayName(current.type))」，请先点上方「载入最新值」再修改")
        }
        guard original.type == XDialConstants.lineTypeSSH,
              let openedKey = sshUsesPrivateKeyIfKnown(original, secrets: openedSecrets),
              let currentKey = sshUsesPrivateKeyIfKnown(current, secrets: currentSecrets) else {
            return nil
        }
        guard openedKey != currentKey, (editedUsesSSHPrivateKey ?? openedKey) == openedKey else {
            return nil
        }
        return XDialEditorProblem(.type, "这条线路的认证方式已在别处改为「\(currentKey ? "私钥登录" : "密码登录")」，请先点上方「载入最新值」再修改")
    }

    /// The same for a rule set (inline ↔ remote).
    public static func typeChangedElsewhere(original: XDialRuleSet, current: XDialRuleSet?, edited: XDialRuleSet) -> XDialEditorProblem? {
        guard let current, edited.kind == original.kind, current.kind != original.kind else {
            return nil
        }
        return XDialEditorProblem(.kind, "这个规则集的类型已在别处改为「\(XDialConstants.ruleSetKindDisplayName(current.kind))」，请先点上方「载入最新值」再修改")
    }

    /// The same for a line group (manual selection ↔ auto test).
    public static func typeChangedElsewhere(original: XDialLineGroup, current: XDialLineGroup?, edited: XDialLineGroup) -> XDialEditorProblem? {
        guard let current, edited.mode == original.mode, current.mode != original.mode else {
            return nil
        }
        return XDialEditorProblem(.mode, "这个线路组的模式已在别处改为「\(XDialConstants.groupModeDisplayName(current.mode))」，请先点上方「载入最新值」再修改")
    }

    // MARK: Type changed elsewhere, loaded (rule sets, groups)

    /// What "载入最新值" does to the fields that belong to a rule set's type or a group's mode. The
    /// same rule as a line's protocol (`credentialOutcomeOfReload`): a type the load brings into the
    /// form is the library's, not a switch by the user, so nothing typed for the old type is carried
    /// over.
    public struct ReloadKindOutcome: Sendable, Hashable {
        /// The load changes the type / mode in the form (the library's change; the user had not
        /// switched it here).
        public var kindChanged: Bool
        /// Every type field (a rule set's inline conditions and remote download settings; a group's
        /// selected member, test URL, interval, tolerance) takes the library's value, also one the
        /// user changed. Otherwise the usual rule holds: changed fields stay, untouched ones follow
        /// the library.
        public var contentsFollowLibrary: Bool
        /// To show in the form when set: the user had changed some of those fields, and it was not
        /// carried over. Cleared when the user switches the type / mode themselves.
        public var notice: String?

        public init(kindChanged: Bool, notice: String?) {
            self.kindChanged = kindChanged
            self.contentsFollowLibrary = kindChanged
            self.notice = notice
        }
    }

    /// Call when "载入最新值" is pressed in the rule set editor, before the fields change.
    ///
    /// - Parameters:
    ///   - base: the rule set the form was filled from (as opened, or as last loaded).
    ///   - latest: the library's rule set now.
    ///   - formKind: the type the form shows now; one other than `base`'s is the user's own switch,
    ///     which stays (with what they typed for it): nothing special then.
    ///   - contentsWereEdited: the user changed some content field (inline conditions, remote URL,
    ///     format, download exit, update interval) from what the form was filled with.
    ///
    /// With `contentsFollowLibrary` every content field takes the latest value; `notice` ("类型已在别处
    /// 改为「远程」，你之前填的内容没有带过去") is set when something typed went.
    public static func ruleSetOutcomeOfReload(
        base: XDialRuleSet?,
        latest: XDialRuleSet,
        formKind: String,
        contentsWereEdited: Bool
    ) -> ReloadKindOutcome {
        guard let base, latest.kind != base.kind, formKind == base.kind else {
            return ReloadKindOutcome(kindChanged: false, notice: nil)
        }
        let notice = contentsWereEdited
            ? "类型已在别处改为「\(XDialConstants.ruleSetKindDisplayName(latest.kind))」，你之前填的内容没有带过去"
            : nil
        return ReloadKindOutcome(kindChanged: true, notice: notice)
    }

    /// The same for the group editor: `formMode` the mode the form shows now; `settingsWereEdited`
    /// the user changed a field of the mode (manual selection: the selected member; auto test: test
    /// URL, interval, tolerance). Members belong to both modes and follow the usual rule.
    /// `notice`: "模式已在别处改为「自动测速」，你之前填的设置没有带过去".
    public static func groupOutcomeOfReload(
        base: XDialLineGroup?,
        latest: XDialLineGroup,
        formMode: String,
        settingsWereEdited: Bool
    ) -> ReloadKindOutcome {
        guard let base, latest.mode != base.mode, formMode == base.mode else {
            return ReloadKindOutcome(kindChanged: false, notice: nil)
        }
        let notice = settingsWereEdited
            ? "模式已在别处改为「\(XDialConstants.groupModeDisplayName(latest.mode))」，你之前填的设置没有带过去"
            : nil
        return ReloadKindOutcome(kindChanged: true, notice: notice)
    }

    // MARK: "不再使用" after a reload

    /// What stays of the "不再使用" list (`cleared`, references whose lost secret the user gave up)
    /// once the form was loaded with `line` and its stored `secrets` (`storedSecrets(of:in:)`): only
    /// the references `line` still uses AND whose secret is still not in the keychain. A secret that
    /// came back meanwhile shows in its field again; keeping its reference in the list would delete
    /// it on save although the form shows it.
    public static func clearedReferencesAfterReload(
        cleared: Set<String>,
        line: XDialLine,
        secrets: [String: String]
    ) -> Set<String> {
        let used = line.credentialRefs
        return cleared.filter { used.contains($0) && (secrets[$0] ?? "").isEmpty }
    }

    /// The `clearedReferences` to hand to `XDialEditorMerge.lineUpdate` when saving: as
    /// `clearedReferencesAfterReload`, against the library's line NOW. "不再使用" gives up a LOST
    /// secret; one that came back to the keychain meanwhile (a refresh wrote it again) is no longer
    /// lost, its "不再使用" row is gone from the form, and it is kept. A line deleted meanwhile
    /// (`currentLine == nil`) keeps `cleared` as it is (its copy must not carry what was given up).
    public static func clearedReferencesForMerge(
        cleared: Set<String>,
        currentLine: XDialLine?,
        credentials: [String: String]
    ) -> Set<String> {
        guard let currentLine, !cleared.isEmpty else {
            return cleared
        }
        return clearedReferencesAfterReload(cleared: cleared, line: currentLine,
                                            secrets: storedSecrets(of: currentLine, in: credentials))
    }

    // MARK: Peers after the first

    /// What an editor shows of a WireGuard peer it lists by row (every peer after the first): enough
    /// to tell that the peer changed elsewhere.
    public struct PeerSignature: Sendable, Hashable {
        public var server: String
        public var serverPort: UInt16
        public var publicKey: String
        public var preSharedKeyRef: String?
        /// The keychain had a value for `preSharedKeyRef` when the signature was taken.
        public var hasPreSharedKey: Bool

        public init(server: String, serverPort: UInt16, publicKey: String, preSharedKeyRef: String?, hasPreSharedKey: Bool) {
            self.server = server
            self.serverPort = serverPort
            self.publicKey = publicKey
            self.preSharedKeyRef = preSharedKeyRef
            self.hasPreSharedKey = hasPreSharedKey
        }
    }

    /// The signatures of the peers after the first (`firstListedPeer`, 1 by default: the first peer
    /// is in the form's own fields) of `line`, in order. Empty for a line without WireGuard peers.
    /// Take the editor's copy when it fills or loads the form, then compare with the library's line:
    /// keychain presence is part of it, so a pre-shared key that went from (or came back to) the
    /// keychain shows as an update too.
    public static func otherPeerSignatures(
        of line: XDialLine?,
        credentials: [String: String],
        firstListedPeer: Int = 1
    ) -> [PeerSignature] {
        let peers = line?.wireguard?.peers ?? []
        guard peers.count > firstListedPeer else {
            return []
        }
        return peers[max(firstListedPeer, 0)...].map { peer in
            let ref = peer.preSharedKeyRef?.trimmingCharacters(in: .whitespacesAndNewlines)
            let usedRef = (ref?.isEmpty ?? true) ? nil : ref
            return PeerSignature(
                server: peer.server.trimmingCharacters(in: .whitespacesAndNewlines),
                serverPort: peer.serverPort,
                publicKey: peer.publicKey.trimmingCharacters(in: .whitespacesAndNewlines),
                preSharedKeyRef: usedRef,
                hasPreSharedKey: usedRef.map { !(credentials[$0] ?? "").isEmpty } ?? false
            )
        }
    }

    /// Where the peer at `index` of `previous` (the line the form was filled from) is in `latest`,
    /// found as saving finds it (`XDialEditorMerge.peerCounterparts`): by public key, by public key +
    /// endpoint, then in place when still related. `nil`: no longer there.
    public static func movedPeerIndex(_ index: Int, from previous: XDialLine?, to latest: XDialLine?) -> Int? {
        peerIndexMap(from: previous, to: latest)[index]
    }

    /// The editor's per-peer marks (peers the user removed, by index into the peers) after a load:
    /// each follows its peer to where it is in `latest`; marks of peers no longer there go. May
    /// contain 0 when the first peer went and a listed one moved up (an editor listing peers from
    /// the second on drops what it cannot show, as it would for a peer that is gone).
    public static func remappedPeerIndices(_ indices: Set<Int>, from previous: XDialLine?, to latest: XDialLine?) -> Set<Int> {
        let map = peerIndexMap(from: previous, to: latest)
        return Set(indices.compactMap { map[$0] })
    }

    /// The editor's per-peer inputs (a pre-shared key typed for a peer, by index into the peers)
    /// after a load, as `remappedPeerIndices`.
    public static func remappedPeerInputs<Value>(_ inputs: [Int: Value], from previous: XDialLine?, to latest: XDialLine?) -> [Int: Value] {
        let map = peerIndexMap(from: previous, to: latest)
        var result: [Int: Value] = [:]
        for (index, value) in inputs {
            if let moved = map[index], result[moved] == nil {
                result[moved] = value
            }
        }
        return result
    }

    static func peerIndexMap(from previous: XDialLine?, to latest: XDialLine?) -> [Int: Int] {
        let previousPeers = previous?.wireguard?.peers ?? []
        let latestPeers = latest?.wireguard?.peers ?? []
        var map: [Int: Int] = [:]
        for (index, match) in XDialEditorMerge.peerCounterparts(of: previousPeers, in: latestPeers).enumerated() {
            if let match {
                map[index] = match
            }
        }
        return map
    }

    // MARK: Protocol and SSH login changed by a reload

    /// What a line's main secret field stands for (field labels, the macOS editor's protocol switch
    /// notices). A reload never uses it to carry a secret over: credentials do not move from one
    /// protocol to another, whatever they mean (`credentialOutcomeOfReload`).
    public enum SecretMeaning: String, Sendable, Hashable {
        case proxyPassword
        case accountPassword
        case sshPrivateKey
        case openConnectPassword
        case tailscaleAuthKey
        /// The protocol has no main secret field (VMess / VLESS take a UUID, WireGuard its keys).
        case none

        /// For people, e.g. in "已清空刚才填写的代理密码".
        public var label: String? {
            switch self {
            case .proxyPassword: return "代理密码"
            case .accountPassword: return "账号密码"
            case .sshPrivateKey: return "SSH 私钥"
            case .openConnectPassword: return "OpenConnect 登录密码"
            case .tailscaleAuthKey: return "Tailscale Auth Key"
            case .none: return nil
            }
        }
    }

    /// The meaning of the main secret under `type` (SSH: password or private key login).
    public static func secretMeaning(ofType type: String, sshUsesPrivateKey: Bool = false) -> SecretMeaning {
        switch type {
        case XDialConstants.lineTypeShadowsocks,
             XDialConstants.lineTypeTrojan,
             XDialConstants.lineTypeHysteria2,
             XDialConstants.lineTypeTUIC,
             XDialConstants.lineTypeAnyTLS:
            return .proxyPassword
        case XDialConstants.lineTypeSSH:
            return sshUsesPrivateKey ? .sshPrivateKey : .accountPassword
        case XDialConstants.lineTypeSOCKS,
             XDialConstants.lineTypeHTTP:
            return .accountPassword
        case XDialConstants.lineTypeOpenConnect:
            return .openConnectPassword
        case XDialConstants.lineTypeTailscale:
            return .tailscaleAuthKey
        default:
            return .none
        }
    }

    /// The meaning of `line`'s main secret, the SSH login read from its stored secret (`secrets`,
    /// keyed by reference).
    public static func secretMeaning(of line: XDialLine, secrets: [String: String]) -> SecretMeaning {
        secretMeaning(ofType: line.type, sshUsesPrivateKey: usesSSHPrivateKey(line, secrets: secrets))
    }

    /// Whether a password typed for `type` means the same under `otherType` (Trojan and Shadowsocks:
    /// both a proxy password; Trojan and SOCKS: no, an account password).
    public static func secretsMeanTheSame(_ type: String, _ otherType: String) -> Bool {
        let meaning = secretMeaning(ofType: type)
        return meaning != .none && meaning == secretMeaning(ofType: otherType)
    }

    /// How an SSH line logs in, as far as its stored main secret tells: `true` a private key, `false`
    /// a password (or no secret at all); `nil` when it cannot be told: the line has a reference but
    /// `secrets` has no value for it (the keychain lost it). Not SSH: `false`.
    ///
    /// Compare logins with this, not `usesSSHPrivateKey`: a key that went from the keychain is a lost
    /// secret, not a login changed to a password. After "载入最新值", a form shows the library's login
    /// when this is not `nil`, and keeps its own choice otherwise.
    public static func sshUsesPrivateKeyIfKnown(_ line: XDialLine, secrets: [String: String]) -> Bool? {
        guard line.type == XDialConstants.lineTypeSSH,
              let ref = line.credentialRef?.trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty else {
            return false
        }
        let value = secrets[ref] ?? ""
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return XDialEditorValidation.looksLikeSSHPrivateKey(value)
    }

    /// An SSH line that logs in with a private key (its stored main secret looks like one). A lost
    /// secret reads as a password here: see `sshUsesPrivateKeyIfKnown`.
    public static func usesSSHPrivateKey(_ line: XDialLine, secrets: [String: String]) -> Bool {
        guard line.type == XDialConstants.lineTypeSSH,
              let ref = line.credentialRef?.trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty else {
            return false
        }
        return XDialEditorValidation.looksLikeSSHPrivateKey(secrets[ref] ?? "")
    }

    /// What "载入最新值" does to the credential fields.
    public struct ReloadCredentialOutcome: Sendable, Hashable {
        /// The load changes the line's protocol (the library's change, not the user's switch).
        public var protocolChanged: Bool
        /// The load switches an SSH line between password and private key login (elsewhere, the
        /// stored secret became a key, or a password). Only when both stored secrets can be read: a
        /// secret the keychain lost changes no login (`sshUsesPrivateKeyIfKnown`), and no notice says
        /// "你之前填的私钥没有带过去" for it; the form keeps its login choice and shows the lost secret.
        public var sshLoginChanged: Bool
        /// Every credential field (password, UUID, keys, obfuscation password, SSH key…) takes the
        /// library's value, also one the user changed: what was typed for the old protocol or login
        /// is not carried over, not even left in the field. Otherwise the usual rule holds: changed
        /// fields stay, untouched ones follow the library.
        public var credentialsFollowLibrary: Bool
        /// To show in the form when set: the user had changed a credential field, and it was not
        /// carried over.
        public var notice: String?

        public var needsNotice: Bool { notice != nil }

        public init(protocolChanged: Bool, sshLoginChanged: Bool, notice: String?) {
            self.protocolChanged = protocolChanged
            self.sshLoginChanged = sshLoginChanged
            self.credentialsFollowLibrary = protocolChanged || sshLoginChanged
            self.notice = notice
        }
    }

    /// Call when "载入最新值" is pressed, before the fields change. The same rule on every platform:
    /// a protocol (or SSH login) the load changes is the library's, not a switch by the user, and
    /// credentials never move from one protocol to another. So when it changes, the credential
    /// fields all take the library's values; when the user had changed any of them, `notice` says
    /// that it was not carried over ("协议已在别处改为「SOCKS5」，你之前填的密码没有带过去"). With the
    /// protocol unchanged nothing special happens (`credentialsFollowLibrary` false, no notice).
    ///
    /// - Parameters:
    ///   - base: the line the form was filled from; `baseSecrets` its `storedSecrets`.
    ///   - latest: the library's line now; `latestSecrets` its `storedSecrets`.
    ///   - credentialsWereEdited: the user changed some credential field (it differs from what the
    ///     form was filled with; a private key pasted, a "不再使用" given, count too).
    public static func credentialOutcomeOfReload(
        base: XDialLine?,
        baseSecrets: [String: String],
        latest: XDialLine,
        latestSecrets: [String: String],
        credentialsWereEdited: Bool
    ) -> ReloadCredentialOutcome {
        guard let base else {
            return ReloadCredentialOutcome(protocolChanged: false, sshLoginChanged: false, notice: nil)
        }
        let protocolChanged = base.type != latest.type
        // Only when both secrets can be read: a key (or password) that went from the keychain is a
        // lost secret, handled as one by the form, not a login changed elsewhere.
        let latestKnownKey = sshUsesPrivateKeyIfKnown(latest, secrets: latestSecrets)
        let baseKnownKey = sshUsesPrivateKeyIfKnown(base, secrets: baseSecrets)
        let latestUsesKey = latestKnownKey ?? false
        let sshLoginChanged = !protocolChanged && latest.type == XDialConstants.lineTypeSSH
            && latestKnownKey != nil && baseKnownKey != nil && baseKnownKey != latestKnownKey
        guard credentialsWereEdited, protocolChanged || sshLoginChanged else {
            return ReloadCredentialOutcome(protocolChanged: protocolChanged, sshLoginChanged: sshLoginChanged, notice: nil)
        }
        let notice = protocolChanged
            ? "协议已在别处改为「\(XDialConstants.lineTypeDisplayName(latest.type))」，你之前填的密码没有带过去"
            : latestUsesKey
                ? "认证方式已在别处改为「私钥登录」，你之前填的密码没有带过去"
                : "认证方式已在别处改为「密码登录」，你之前填的私钥没有带过去"
        return ReloadCredentialOutcome(protocolChanged: protocolChanged, sshLoginChanged: sshLoginChanged, notice: notice)
    }
}
