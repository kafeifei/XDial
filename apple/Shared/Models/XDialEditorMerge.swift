import Foundation

/// What saving an edited line writes: the line and the secrets to hand to
/// `AppStore.upsertLine(_:credentials:)` (an empty value clears that secret) or, with `isNew`,
/// to `AppStore.createLine(_:credentials:)`.
public struct XDialLineEdit: Sendable, Hashable {
    public var line: XDialLine
    /// Secrets keyed by the `*_ref` they are stored under. For an update only what changes is in
    /// here; secrets the user did not retype are left out so their stored value stays.
    public var credentials: [String: String]
    /// The line is created (it was deleted while the editor was open, or saved as a copy).
    public var isNew: Bool

    public init(line: XDialLine, credentials: [String: String], isNew: Bool) {
        self.line = line
        self.credentials = credentials
        self.isNew = isNew
    }

    /// The secrets as they will be once this edit is saved: `stored` (the store's `credentials`)
    /// with `credentials` written over it, an empty value removing that secret.
    ///
    /// Check `line` with these, not the form's own line, before saving:
    /// `XDialEditorValidation.lineProblems(edit.line, credentials: edit.effectiveCredentials(over: store.credentials), in:)`.
    /// The line to save may keep a reference the form dropped (an untouched field whose secret the
    /// keychain lost), and only then do the rules ask to type it again.
    public func effectiveCredentials(over stored: [String: String]) -> [String: String] {
        var result = stored
        for (ref, value) in credentials {
            result[ref] = value.isEmpty ? nil : value
        }
        return result
    }
}

/// Saving an editor over the object as the library holds it NOW.
///
/// An editor opens a copy of an object (`original`) and the user changes some fields (`edited`).
/// Meanwhile the library may have changed the same object (`current`): a subscription refresh moved
/// the server, port or password, a node was picked on the home screen, a rule was switched off
/// from a list. Writing `edited` as it is would silently undo all of that. The three-way merge
/// writes exactly what the user changed onto `current`:
///
/// - a field the user changed (`edited` differs from `original`) takes the edited value; emptying
///   a field is a change, so the field ends up empty;
/// - a field the user left alone takes the value `current` has;
/// - objects are compared field by field, nested objects too (TLS, transport, the OpenConnect
///   options...); a list (group members, rule-set domains, scenario rules, WireGuard peers) is one
///   value: changed lists replace the current one entirely, untouched lists follow `current`;
/// - when the kind of the object changes (a line's protocol, a group's mode, a rule set's kind),
///   what `current` has that neither the opened nor the edited object had is NOT carried over:
///   it belongs to the old kind (an outbound field of the old protocol would be rejected by the
///   engine). Fields the user emptied while switching are emptied as well. The BOOKKEEPING fields,
///   which mean the same under every kind (`bookkeepingKeys`: e.g. a line switched off from the
///   list meanwhile, the source it belongs to), are merged as usual even then.
///
/// Secrets are not part of the objects (they are stored by reference); `lineUpdate` handles them:
/// only secrets the user retyped are written, under the reference the saved line uses.
///
/// Pure functions on the model; no store, no UI. Equivalent to the editors' former local
/// implementations (macOS `EditorMerge`, iOS `IOSEditorMerge`) plus the kind switch and secrets.
public enum XDialEditorMerge {
    // MARK: Objects

    /// `edited`, with every field the editor left as it was in `original` taken from `current`.
    /// Generic form for any `Codable` value; prefer the typed functions below, which also handle a
    /// change of kind. Returns `edited` unchanged when a value cannot be round-tripped through JSON.
    public static func merging<Value: Codable>(original: Value, edited: Value, current: Value) -> Value {
        merging(original: original, edited: edited, current: current, dropsCurrentOnlyFields: false)
    }

    /// A line. Switching the protocol drops what only `current` has (see the type comment), except
    /// the bookkeeping fields in `lineBookkeepingKeys`.
    public static func mergingLine(original: XDialLine, edited: XDialLine, current: XDialLine) -> XDialLine {
        merging(original: original, edited: edited, current: current,
                dropsCurrentOnlyFields: original.type != edited.type, bookkeepingKeys: lineBookkeepingKeys)
    }

    /// A line group. Switching between manual selection and auto test drops what only `current` has,
    /// except the fields in `groupBookkeepingKeys`.
    public static func mergingGroup(original: XDialLineGroup, edited: XDialLineGroup, current: XDialLineGroup) -> XDialLineGroup {
        merging(original: original, edited: edited, current: current,
                dropsCurrentOnlyFields: original.mode != edited.mode, bookkeepingKeys: groupBookkeepingKeys)
    }

    /// A rule set. Switching between inline and remote drops what only `current` has, except the
    /// fields in `ruleSetBookkeepingKeys`.
    public static func mergingRuleSet(original: XDialRuleSet, edited: XDialRuleSet, current: XDialRuleSet) -> XDialRuleSet {
        merging(original: original, edited: edited, current: current,
                dropsCurrentOnlyFields: original.kind != edited.kind, bookkeepingKeys: ruleSetBookkeepingKeys)
    }

    /// A source (name, URL, automatic update...). Its refresh bookkeeping, which no editor shows,
    /// always follows `current`, also when the kind changes (`sourceBookkeepingKeys`).
    public static func mergingSource(original: XDialSource, edited: XDialSource, current: XDialSource) -> XDialSource {
        merging(original: original, edited: edited, current: current,
                dropsCurrentOnlyFields: original.kind != edited.kind, bookkeepingKeys: sourceBookkeepingKeys)
    }

    // MARK: Kind fields and bookkeeping fields

    // When the kind changes, every top-level field is one of two sorts:
    // - a KIND field belongs to the protocol / mode / kind (a line's `method`, `uuid`, `tls`,
    //   `transport`, `wireguard`, `extra`…; a group's `selected`, `test_url`, `interval`,
    //   `tolerance_ms`; a rule set's `url`, `format`, `download_detour`, `domains`…; a source's
    //   `url`, `auto_update_interval_minutes`). What only `current` has of these is dropped;
    // - a BOOKKEEPING field means the same under every kind and is merged as usual: what the user
    //   left alone follows `current` (switched off from the list, moved to another source, renamed
    //   meanwhile…). Listed here by their JSON keys. A field not listed is a kind field.

    /// Line: identity, name, the source it belongs to, switched on or off.
    static let lineBookkeepingKeys: Set<String> = ["id", "name", "source_id", "enabled"]
    /// Group: identity, name, its members (the same list for both modes), the source it follows.
    static let groupBookkeepingKeys: Set<String> = ["id", "name", "members", "follow_source_id"]
    /// Rule set: identity, name, the source it belongs to.
    static let ruleSetBookkeepingKeys: Set<String> = ["id", "name", "source_id"]
    /// Source: identity, name, and the refresh bookkeeping no editor shows.
    static let sourceBookkeepingKeys: Set<String> = ["id", "name", "updated_at", "import_warnings"]

    /// A scenario. Its rules are one list: an editor that changed any rule replaces them all, one
    /// that did not keeps the rules as they are now (switched on or off from a list meanwhile).
    public static func mergingScenario(original: XDialScenario, edited: XDialScenario, current: XDialScenario) -> XDialScenario {
        merging(original: original, edited: edited, current: current, dropsCurrentOnlyFields: false)
    }

    // MARK: Lines with their secrets

    /// Saving an edited line over the library's line.
    ///
    /// - Parameters:
    ///   - original: the line as the editor opened it.
    ///   - openedSecrets: the stored secrets of `original`'s references when the editor opened,
    ///     keyed by reference (what the secret fields showed).
    ///   - edited: the line built from the form. A secret field the user emptied has no reference
    ///     (`nil`); a filled one has a reference (the opened one, or a new one for a new field).
    ///   - editedSecrets: what the secret fields hold now, keyed by `edited`'s references. Secrets
    ///     the form does not show may be missing.
    ///   - current: the line as the library holds it now; `nil` when it was deleted meanwhile, which
    ///     makes the save a creation (`isNew`) of `edited` with all of its secrets.
    ///   - clearedReferences: references of `original` whose field the user explicitly cleared
    ///     ("不再使用"). Only needed for a field that showed EMPTY because its secret is no longer in
    ///     the keychain (see "untouched" below): emptying a field that showed a value is recognised
    ///     by itself. Matched BY REFERENCE NAME, wherever the reference sits (a WireGuard peer that
    ///     moved up because the one before it was deleted keeps its own reference). A field for
    ///     which the user typed a new value is never cleared: the new value wins (e.g. "不再使用",
    ///     then a protocol switch and a password typed for the new protocol).
    ///
    /// WireGuard peers are matched by who they are, not only by position: by public key (unique),
    /// else public key + server + port (see `peerCounterparts`). Deleting a peer does not hand its
    /// pre-shared key reference to the peer that moves into its place; editing a peer's server,
    /// port or public key keeps it the same peer (a lost key stays asked for). Without peers added
    /// or deleted, a peer nothing else identifies is the one at the same position; with peers added
    /// or deleted, only peers without a public key are paired by position, with each other.
    ///
    /// TUIC: a line with its UUID on the line and its password in the keychain whose password the
    /// keychain lost, saved from a form whose password field is still empty, stays a UUID + lost
    /// password line, also when the form put the UUID into the password's place ("UUID only"): the
    /// UUID goes back onto the line, the reference is kept, nothing is written, and the rules ask
    /// for the password again. "UUID only" needs the password field cleared explicitly
    /// (`clearedReferences`). See `tuicCredentialLayout` for building the form's line.
    ///
    /// VMess / VLESS: a plain UUID on the line that the form moved, unchanged, into a secret stays on
    /// the line (and follows the library, so a UUID a refresh changed meanwhile is kept).
    ///
    /// A secret field counts as TOUCHED only when its value differs from what it showed when the
    /// editor opened (the stored secret, or empty when the keychain no longer has it), or when its
    /// reference is in `clearedReferences`. Per secret (main password / UUID secret, Hysteria2
    /// obfuscation password, OpenConnect TOTP secret and cookie, Tailscale auth key, WireGuard
    /// private key, each peer's pre-shared key):
    /// - untouched: nothing is written and nothing deleted; the saved line keeps the reference the
    ///   library uses now, so a password a refresh changed meanwhile stays. This holds EVEN WHEN THE
    ///   KEYCHAIN HAS NO VALUE for it (after a credential reset, a lost keychain item): the field
    ///   showed empty, is still empty, and the reference is kept although an editor building the
    ///   line from its fields drops it. The line stays "missing its secret"
    ///   (`AppStore.linesMissingCredentials`), and `XDialEditorValidation` asks to type it again
    ///   ("请重新填写…：之前保存的值已经不在钥匙串里") instead of the line silently losing it;
    /// - retyped (a new value): written under the reference the saved line uses (the edited one
    ///   when `current` has none for that field);
    /// - emptied (a field that showed a value is now empty, or an explicit clear): the saved line
    ///   has no reference for it and the secret is cleared (the store keeps a secret another line
    ///   still shares).
    /// References `current` has and the saved line no longer has are cleared as well.
    public static func lineUpdate(
        original: XDialLine,
        openedSecrets: [String: String],
        edited formLine: XDialLine,
        editedSecrets formSecrets: [String: String],
        current: XDialLine?,
        clearedReferences: Set<String> = []
    ) -> XDialLineEdit {
        // A TUIC form that took the UUID for the lost password: back to UUID + lost password.
        let (tuicLine, tuicSecrets) = keepingTUICLostPassword(
            original: original,
            openedSecrets: openedSecrets,
            edited: formLine,
            editedSecrets: formSecrets,
            clearedReferences: clearedReferences
        )
        // A VMess / VLESS form that moved an unchanged plain UUID into a secret: back onto the line.
        let (edited, editedSecrets) = keepingPlainUUID(original: original, edited: tuicLine, editedSecrets: tuicSecrets)

        guard let current else {
            // Deleted while open: created again, with every secret the form or the opened line had.
            var created = edited
            let opened = alignedPeers(of: original, to: created)
            for slot in SecretSlot.slots(for: [opened, created]) {
                if let ref = slot.reference(in: created) {
                    if clearedReferences.contains(ref), (editedSecrets[ref] ?? "").isEmpty {
                        slot.setReference(nil, in: &created)
                    }
                } else if let kept = untouchedMissingReference(slot, original: opened, openedSecrets: openedSecrets,
                                                               edited: created, editedSecrets: editedSecrets,
                                                               clearedReferences: clearedReferences) {
                    slot.setReference(kept, in: &created)
                }
            }
            var secrets: [String: String] = [:]
            for ref in created.credentialRefs {
                if let value = editedSecrets[ref], !value.isEmpty {
                    secrets[ref] = value
                } else if let value = openedSecrets[ref], !value.isEmpty {
                    secrets[ref] = value
                }
            }
            return XDialLineEdit(line: created, credentials: secrets, isNew: true)
        }

        var merged = mergingLine(original: original, edited: edited, current: current)
        // The three versions with their WireGuard peers lined up with the saved line's peers, so a
        // pre-shared key slot means the same peer in all of them (see `alignedPeers`). Only read.
        let opened = alignedPeers(of: original, to: merged)
        let form = alignedPeers(of: edited, to: merged)
        let now = alignedPeers(of: current, to: merged)
        var changes: [String: String] = [:]
        for slot in SecretSlot.slots(for: [opened, form, now, merged]) {
            let originalRef = slot.reference(in: opened)
            let editedRef = slot.reference(in: form)
            let editedValue = editedRef.flatMap { editedSecrets[$0] } ?? ""
            // A value differing from what the field showed (a secret the form does not carry, or an
            // empty field, was not retyped; the stored secret, possibly refreshed meanwhile, stays).
            let isRetyped = !editedValue.isEmpty
                && !(editedRef == originalRef && editedValue == (originalRef.flatMap { openedSecrets[$0] } ?? ""))

            // Explicitly cleared, found by its name wherever it sits; a new value wins over it.
            let isCleared = [originalRef, slot.reference(in: now), slot.reference(in: merged)]
                .contains { $0.map(clearedReferences.contains) ?? false }
            if isCleared, !isRetyped {
                // No reference; the stale pass below clears the secret.
                slot.setReference(nil, in: &merged)
                continue
            }
            if !isCleared,
               untouchedMissingReference(slot, original: opened, openedSecrets: openedSecrets,
                                         edited: form, editedSecrets: editedSecrets,
                                         clearedReferences: clearedReferences) != nil {
                // Showed empty (no value in the keychain) and still empty: untouched. The line keeps
                // whatever reference the library has for it now.
                slot.setReference(slot.reference(in: now), in: &merged)
                continue
            }
            // Emptied (or never set): the merge already took the reference away where the user
            // emptied the field; the stale pass below clears its secret.
            guard isRetyped, let editedRef else {
                continue
            }
            let target: String
            if let mergedRef = slot.reference(in: merged) {
                target = mergedRef
            } else {
                slot.setReference(editedRef, in: &merged)
                target = editedRef
            }
            changes[target] = editedValue
        }
        for stale in current.credentialRefs.subtracting(merged.credentialRefs) where changes[stale] == nil {
            changes[stale] = ""
        }
        return XDialLineEdit(line: merged, credentials: changes, isNew: false)
    }

    // MARK: TUIC

    /// What a TUIC form's UUID and password fields become, for an editor building the line.
    public struct TUICCredentialLayout: Sendable, Hashable {
        /// Goes to `line.uuid` (`nil`: no UUID on the line).
        public var uuid: String?
        /// What to store under the line's main reference (`credential_ref`): the password, or the
        /// UUID itself for a UUID-only line. `nil`: write nothing.
        public var mainSecret: String?
        /// The line keeps `original.credentialRef` although nothing is written: its password is no
        /// longer in the keychain and has to be typed again (the rules say so).
        public var keepsLostPassword: Bool

        public init(uuid: String?, mainSecret: String?, keepsLostPassword: Bool) {
            self.uuid = uuid
            self.mainSecret = mainSecret
            self.keepsLostPassword = keepsLostPassword
        }
    }

    /// The reference of the password of a TUIC line laid out as UUID on the line + password in the
    /// keychain, when the keychain no longer has that password (`openedSecrets` has no value for it).
    /// `nil` otherwise. An editor uses it to label the main secret field "密码" instead of "UUID".
    public static func tuicLostPasswordReference(original: XDialLine?, openedSecrets: [String: String]) -> String? {
        guard let original, original.type == XDialConstants.lineTypeTUIC,
              !(original.uuid ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let ref = SecretSlot(kind: .main).reference(in: original),
              (openedSecrets[ref] ?? "").isEmpty else {
            return nil
        }
        return ref
    }

    /// How a TUIC form's two fields map onto the line (the compiler reads a UUID on the line plus an
    /// optional password, or, without a UUID on the line, the main secret as the UUID):
    /// - UUID empty: nothing (the rules ask for a UUID);
    /// - password typed: UUID on the line, password as the main secret;
    /// - password empty and the opened line's password lost (`tuicLostPasswordReference`) and not
    ///   cleared explicitly: UUID on the line, nothing written, the reference kept
    ///   (`keepsLostPassword`): the line keeps its layout and the password is asked for again;
    /// - password empty otherwise: a UUID-only line (the UUID as the main secret).
    ///
    /// Usage: `line.uuid = layout.uuid`; when `layout.mainSecret` is set, store it under the line's
    /// main reference in the edited secrets; when `keepsLostPassword`, keep `original.credentialRef`
    /// on the line (or drop it: `lineUpdate` keeps an untouched lost reference by itself).
    public static func tuicCredentialLayout(
        uuid: String,
        password: String,
        original: XDialLine?,
        openedSecrets: [String: String],
        clearedReferences: Set<String> = []
    ) -> TUICCredentialLayout {
        let cleanUUID = uuid.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPassword = password.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanUUID.isEmpty {
            return TUICCredentialLayout(uuid: nil, mainSecret: nil, keepsLostPassword: false)
        }
        if !cleanPassword.isEmpty {
            return TUICCredentialLayout(uuid: cleanUUID, mainSecret: cleanPassword, keepsLostPassword: false)
        }
        if let lost = tuicLostPasswordReference(original: original, openedSecrets: openedSecrets),
           !clearedReferences.contains(lost) {
            return TUICCredentialLayout(uuid: cleanUUID, mainSecret: nil, keepsLostPassword: true)
        }
        return TUICCredentialLayout(uuid: nil, mainSecret: cleanUUID, keepsLostPassword: false)
    }

    /// `lineUpdate`'s own guard for editors that do not use `tuicCredentialLayout`: a TUIC line with a
    /// UUID on it and a lost password, saved from a form that put the UUID into the main secret
    /// ("UUID only", because the password field was empty), gets the UUID back onto the line and
    /// keeps the password's reference with nothing written.
    static func keepingTUICLostPassword(
        original: XDialLine,
        openedSecrets: [String: String],
        edited: XDialLine,
        editedSecrets: [String: String],
        clearedReferences: Set<String>
    ) -> (XDialLine, [String: String]) {
        let main = SecretSlot(kind: .main)
        guard edited.type == XDialConstants.lineTypeTUIC,
              let lost = tuicLostPasswordReference(original: original, openedSecrets: openedSecrets),
              !clearedReferences.contains(lost),
              (edited.uuid ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let editedRef = main.reference(in: edited),
              let movedUUID = editedSecrets[editedRef]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !movedUUID.isEmpty else {
            return (edited, editedSecrets)
        }
        var line = edited
        line.uuid = movedUUID
        line.credentialRef = lost
        var secrets = editedSecrets
        secrets[editedRef] = nil
        return (line, secrets)
    }

    /// VMess / VLESS: a line with its UUID in plain text on the line (imports often have that), saved
    /// from a form that always stores the UUID as a secret, would move the UUID into the keychain
    /// although the user did not change it, and a UUID a refresh changed meanwhile would be
    /// overwritten by the old one. When the form's secret is exactly the opened plain UUID, the
    /// line keeps its layout: the UUID stays on the line (and follows the library), nothing is
    /// written. A changed UUID is a change and goes where the form puts it.
    static func keepingPlainUUID(
        original: XDialLine,
        edited: XDialLine,
        editedSecrets: [String: String]
    ) -> (XDialLine, [String: String]) {
        let main = SecretSlot(kind: .main)
        let uuidTypes: Set<String> = [XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS]
        let plainUUID = (original.uuid ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard uuidTypes.contains(original.type), edited.type == original.type,
              !plainUUID.isEmpty, main.reference(in: original) == nil,
              (edited.uuid ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let editedRef = main.reference(in: edited),
              let value = editedSecrets[editedRef]?.trimmingCharacters(in: .whitespacesAndNewlines),
              value.caseInsensitiveCompare(plainUUID) == .orderedSame else {
            return (edited, editedSecrets)
        }
        var line = edited
        line.uuid = original.uuid
        line.credentialRef = original.credentialRef
        var secrets = editedSecrets
        secrets[editedRef] = nil
        return (line, secrets)
    }

    // MARK: WireGuard peers

    /// `line` with its WireGuard peers lined up with the peers of `target`: peer `i` of the result is
    /// the counterpart of `target`'s peer `i` (a copy of that peer without a pre-shared key when
    /// `line` has none). Used only to read the pre-shared key references slot by slot.
    static func alignedPeers(of line: XDialLine, to target: XDialLine) -> XDialLine {
        guard let targetPeers = target.wireguard?.peers, var options = line.wireguard else {
            return line
        }
        let counterparts = peerCounterparts(of: targetPeers, in: options.peers)
        let ownPeers = options.peers
        options.peers = targetPeers.indices.map { index in
            if let match = counterparts[index] {
                return ownPeers[match]
            }
            var placeholder = targetPeers[index]
            placeholder.preSharedKeyRef = nil
            return placeholder
        }
        var aligned = line
        aligned.wireguard = options
        return aligned
    }

    /// For each of `targets`, the index of the same peer in `peers`, or `nil`. In this order, each
    /// step only among the peers the steps before left unpaired:
    /// 1. the public key, when it is unique on both sides (editing a peer's server or port, or
    ///    moving it, keeps it the same peer);
    /// 2. public key + server + port, when that is unique on both sides (several peers sharing one
    ///    public key);
    /// 3. with as many peers on both sides (none added or deleted, so a position still means the
    ///    same peer): the peer at the same position, e.g. one whose public key was edited as well;
    ///    with peers added or deleted: the same position only between peers without a public key
    ///    (never a peer of its own that went elsewhere or was deleted).
    static func peerCounterparts(of targets: [XDialWireGuardPeer], in peers: [XDialWireGuardPeer]) -> [Int?] {
        struct Endpoint: Hashable {
            let publicKey: String
            let server: String
            let port: UInt16
        }
        func publicKey(_ peer: XDialWireGuardPeer) -> String? {
            let key = peer.publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
            return key.isEmpty ? nil : key
        }
        func endpoint(_ peer: XDialWireGuardPeer) -> Endpoint? {
            publicKey(peer).map {
                Endpoint(publicKey: $0, server: peer.server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), port: peer.serverPort)
            }
        }
        var result = [Int?](repeating: nil, count: targets.count)
        var claimed = Set<Int>()
        // Pairs the unpaired peers whose identity is unique among the unpaired ones on both sides.
        func pair<Identity: Hashable>(by identity: (XDialWireGuardPeer) -> Identity?) {
            var targetCounts: [Identity: Int] = [:]
            var peerCounts: [Identity: Int] = [:]
            var peerIndex: [Identity: Int] = [:]
            for (index, target) in targets.enumerated() where result[index] == nil {
                if let id = identity(target) {
                    targetCounts[id, default: 0] += 1
                }
            }
            for (index, peer) in peers.enumerated() where !claimed.contains(index) {
                if let id = identity(peer) {
                    peerCounts[id, default: 0] += 1
                    peerIndex[id] = index
                }
            }
            for (index, target) in targets.enumerated() where result[index] == nil {
                guard let id = identity(target), targetCounts[id] == 1, peerCounts[id] == 1, let match = peerIndex[id] else {
                    continue
                }
                result[index] = match
                claimed.insert(match)
            }
        }
        pair(by: publicKey)
        pair(by: endpoint)
        let sameCount = targets.count == peers.count
        for index in targets.indices where result[index] == nil && index < peers.count && !claimed.contains(index) {
            if sameCount || (publicKey(targets[index]) == nil && publicKey(peers[index]) == nil) {
                result[index] = index
                claimed.insert(index)
            }
        }
        return result
    }

    /// Saving an edited line as a NEW line ("save as" / duplicate): the copy gets `newID`, leaves the
    /// source it came from (a refresh of that source would otherwise treat it as its own), and its
    /// own references (`line:<newID>:secret`, `…:obfs`, `…:totp`, `…:cookie`, `…:ts-auth`,
    /// `…:wg-priv`, `…:wg-psk`, `…:wg-psk-2`…) with the values copied, so the two lines never share
    /// a secret: changing or clearing one never touches the other.
    ///
    /// - Parameters:
    ///   - edited: the line built from the form.
    ///   - editedSecrets: what the secret fields hold, keyed by `edited`'s references.
    ///   - fallbackSecrets: where to read secrets the form does not carry (usually the stored ones).
    ///   - newID: the ID of the copy (checked by the caller, e.g. with
    ///     `XDialEditorValidation.problems(for:credentials:in:isNew: true)`).
    ///   - library: the library the copy goes into. A reference some line of it already holds is
    ///     never handed to the copy (an old or hand-edited library may hold `line:<newID>:secret`
    ///     for another line; creating the copy would overwrite that line's secret): the name gets
    ///     a counter (`line:<newID>:secret:2`). Pass it whenever there is one.
    ///   - original: the line as the editor opened it, when the copy is saved from an editor of an
    ///     existing line (e.g. it was deleted while open). With it, a secret that was already lost
    ///     when the editor opened (a reference without a value in `fallbackSecrets`) and that the
    ///     form left alone stays a lost secret on the copy, as `lineUpdate` keeps it: the copy gets
    ///     a reference of its own for it (named as above) WITHOUT a value, so the rules ask for it
    ///     again, instead of silently losing the field. The forms drop such a reference from
    ///     `edited`, which is why `original` is needed to find it. `fallbackSecrets` is then read as
    ///     the secrets as opened. Also applies `lineUpdate`'s TUIC guard (UUID on the line + lost
    ///     password).
    ///   - clearedReferences: references of `original` the user gave up ("不再使用"): not carried
    ///     over, unless a new value was typed for that field. Matched by name.
    public static func lineCopy(
        _ edited: XDialLine,
        editedSecrets: [String: String],
        fallbackSecrets: [String: String] = [:],
        newID: String,
        in library: XDialLibrary,
        original: XDialLine? = nil,
        clearedReferences: Set<String> = []
    ) -> XDialLineEdit {
        let taken = library.lines.reduce(into: Set<String>()) { $0.formUnion($1.credentialRefs) }
        return lineCopy(edited, editedSecrets: editedSecrets, fallbackSecrets: fallbackSecrets, newID: newID,
                        avoiding: taken, original: original, clearedReferences: clearedReferences)
    }

    /// Same as `lineCopy(_:editedSecrets:fallbackSecrets:newID:in:original:clearedReferences:)`
    /// without a library: the reference names are only kept apart from `takenReferences`.
    public static func lineCopy(
        _ formLine: XDialLine,
        editedSecrets formSecrets: [String: String],
        fallbackSecrets: [String: String] = [:],
        newID: String,
        avoiding takenReferences: Set<String> = [],
        original: XDialLine? = nil,
        clearedReferences: Set<String> = []
    ) -> XDialLineEdit {
        var edited = formLine
        var editedSecrets = formSecrets
        var opened: XDialLine?
        if let original {
            (edited, editedSecrets) = keepingTUICLostPassword(
                original: original,
                openedSecrets: fallbackSecrets,
                edited: formLine,
                editedSecrets: formSecrets,
                clearedReferences: clearedReferences
            )
            opened = alignedPeers(of: original, to: edited)
        }
        var copy = edited
        copy.id = newID
        copy.sourceID = nil
        var used = takenReferences
        var credentials: [String: String] = [:]
        for slot in SecretSlot.slots(for: [edited] + (opened.map { [$0] } ?? [])) {
            let oldRef: String
            if let ref = slot.reference(in: edited) {
                if clearedReferences.contains(ref), (editedSecrets[ref] ?? "").isEmpty {
                    // Given up and not typed again: the copy does without it.
                    slot.setReference(nil, in: &copy)
                    continue
                }
                oldRef = ref
            } else if let opened,
                      let lost = untouchedMissingReference(slot, original: opened, openedSecrets: fallbackSecrets,
                                                           edited: edited, editedSecrets: editedSecrets,
                                                           clearedReferences: clearedReferences) {
                // Lost when opened and left alone: still missing on the copy (no value below).
                oldRef = lost
            } else {
                continue
            }
            let base = "line:\(newID):\(slot.referenceSuffix)"
            var newRef = base
            var counter = 2
            while used.contains(newRef) {
                newRef = "\(base):\(counter)"
                counter += 1
            }
            used.insert(newRef)
            slot.setReference(newRef, in: &copy)
            let value = editedSecrets[oldRef] ?? fallbackSecrets[oldRef] ?? ""
            if !value.isEmpty {
                credentials[newRef] = value
            }
        }
        return XDialLineEdit(line: copy, credentials: credentials, isNew: true)
    }

    /// `AppStore.createLine(_:credentials:)`'s own guard: a NEW line writing a secret under a
    /// reference other lines already hold (`takenReferences`; an old or hand-edited library may hold
    /// `line:<id>:secret` for another line) would overwrite their secret. Such a reference is
    /// renamed with a counter (`line:<id>:secret:2`) on the new line and its value moved along. A
    /// reference the new line only points at, without writing a value, is sharing on purpose and
    /// stays.
    static func separatingWrittenSecrets(
        of line: XDialLine,
        credentials: [String: String],
        from takenReferences: Set<String>
    ) -> (line: XDialLine, credentials: [String: String]) {
        var separated = line
        var secrets = credentials
        var used = takenReferences.union(line.credentialRefs)
        var renamed: [String: String] = [:]
        for slot in SecretSlot.slots(for: [line]) {
            guard let ref = slot.reference(in: line), takenReferences.contains(ref) else {
                continue
            }
            if let newRef = renamed[ref] {
                slot.setReference(newRef, in: &separated)
                continue
            }
            guard let value = credentials[ref], !value.isEmpty else {
                continue
            }
            var counter = 2
            var newRef = "\(ref):\(counter)"
            while used.contains(newRef) {
                counter += 1
                newRef = "\(ref):\(counter)"
            }
            used.insert(newRef)
            renamed[ref] = newRef
            slot.setReference(newRef, in: &separated)
            secrets[ref] = nil
            secrets[newRef] = value
        }
        return (separated, secrets)
    }

    /// The reference of `original` to keep for `slot` when its field was not touched although the
    /// editor dropped the reference: the field showed empty because the keychain has no value for
    /// it, and it is still empty. `nil` otherwise (no reference, a value was shown, a value was
    /// typed, the field was cleared explicitly, or the editor kept the reference anyway).
    static func untouchedMissingReference(
        _ slot: SecretSlot,
        original: XDialLine,
        openedSecrets: [String: String],
        edited: XDialLine,
        editedSecrets: [String: String],
        clearedReferences: Set<String>
    ) -> String? {
        guard let originalRef = slot.reference(in: original),
              !clearedReferences.contains(originalRef),
              (openedSecrets[originalRef] ?? "").isEmpty,
              // A field the saved line does not use any more (the protocol changed, obfuscation was
              // switched off) is not kept: it would only be a dangling "missing" secret.
              slot.isUsed(by: edited) else {
            return nil
        }
        let editedRef = slot.reference(in: edited)
        let editedValue = editedRef.flatMap { editedSecrets[$0] } ?? ""
        guard editedValue.isEmpty, editedRef == nil else {
            return nil
        }
        return originalRef
    }

    // MARK: Secret slots

    /// One secret field of a line.
    struct SecretSlot {
        enum Kind: Hashable {
            case main, obfs, openConnectTOTP, openConnectCookie, tailscaleAuthKey, wireGuardPrivateKey
            case wireGuardPreSharedKey(peer: Int)
        }

        let kind: Kind

        /// The fixed slots and one pre-shared key slot per peer any of `lines` has.
        static func slots(for lines: [XDialLine]) -> [SecretSlot] {
            let peerCount = lines.map { $0.wireguard?.peers.count ?? 0 }.max() ?? 0
            let fixed: [Kind] = [.main, .obfs, .openConnectTOTP, .openConnectCookie, .tailscaleAuthKey, .wireGuardPrivateKey]
            return (fixed + (0..<peerCount).map { Kind.wireGuardPreSharedKey(peer: $0) }).map(SecretSlot.init)
        }

        /// Whether a line like `line` reads this secret at all (as the compiler does).
        func isUsed(by line: XDialLine) -> Bool {
            let type = line.type
            switch kind {
            case .main:
                return type != XDialConstants.lineTypeTailscale && type != XDialConstants.lineTypeWireGuard
            case .obfs:
                return type == XDialConstants.lineTypeHysteria2
                    && !(line.obfsType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .openConnectTOTP, .openConnectCookie:
                return type == XDialConstants.lineTypeOpenConnect
            case .tailscaleAuthKey:
                return type == XDialConstants.lineTypeTailscale
            case .wireGuardPrivateKey:
                return type == XDialConstants.lineTypeWireGuard
            case .wireGuardPreSharedKey(let peer):
                return type == XDialConstants.lineTypeWireGuard && peer < (line.wireguard?.peers.count ?? 0)
            }
        }

        /// The naming the editors and `AppStore.upsertLine(_:secret:…)` use for new references.
        var referenceSuffix: String {
            switch kind {
            case .main: return "secret"
            case .obfs: return "obfs"
            case .openConnectTOTP: return "totp"
            case .openConnectCookie: return "cookie"
            case .tailscaleAuthKey: return "ts-auth"
            case .wireGuardPrivateKey: return "wg-priv"
            case .wireGuardPreSharedKey(let peer): return peer == 0 ? "wg-psk" : "wg-psk-\(peer + 1)"
            }
        }

        func reference(in line: XDialLine) -> String? {
            let raw: String?
            switch kind {
            case .main: raw = line.credentialRef
            case .obfs: raw = line.obfsPasswordRef
            case .openConnectTOTP: raw = line.openconnect?.totpCredentialRef
            case .openConnectCookie: raw = line.openconnect?.cookieRef
            case .tailscaleAuthKey: raw = line.tailscale?.authKeyRef
            case .wireGuardPrivateKey: raw = line.wireguard?.privateKeyRef
            case .wireGuardPreSharedKey(let peer):
                let peers = line.wireguard?.peers ?? []
                raw = peer < peers.count ? peers[peer].preSharedKeyRef : nil
            }
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }

        /// Points this field of `line` at `ref` (`nil` empties it). A field whose container is
        /// missing (no OpenConnect options, no such peer) is created where that makes sense, left
        /// alone otherwise; emptying never creates a container.
        func setReference(_ ref: String?, in line: inout XDialLine) {
            guard let ref else {
                clearReference(in: &line)
                return
            }
            switch kind {
            case .main:
                line.credentialRef = ref
            case .obfs:
                line.obfsPasswordRef = ref
            case .openConnectTOTP:
                var options = line.openconnect ?? XDialOpenConnectOptions()
                options.totpCredentialRef = ref
                line.openconnect = options
            case .openConnectCookie:
                var options = line.openconnect ?? XDialOpenConnectOptions()
                options.cookieRef = ref
                line.openconnect = options
            case .tailscaleAuthKey:
                var options = line.tailscale ?? XDialTailscaleOptions()
                options.authKeyRef = ref
                line.tailscale = options
            case .wireGuardPrivateKey:
                guard var options = line.wireguard else { return }
                options.privateKeyRef = ref
                line.wireguard = options
            case .wireGuardPreSharedKey(let peer):
                guard var options = line.wireguard, peer < options.peers.count else { return }
                options.peers[peer].preSharedKeyRef = ref
                line.wireguard = options
            }
        }

        /// Empties this field of `line` only.
        func clearReference(in line: inout XDialLine) {
            guard reference(in: line) != nil else {
                return
            }
            switch kind {
            case .main:
                line.credentialRef = nil
            case .obfs:
                line.obfsPasswordRef = nil
            case .openConnectTOTP:
                line.openconnect?.totpCredentialRef = nil
            case .openConnectCookie:
                line.openconnect?.cookieRef = nil
            case .tailscaleAuthKey:
                line.tailscale?.authKeyRef = nil
            case .wireGuardPrivateKey:
                line.wireguard?.privateKeyRef = ""
            case .wireGuardPreSharedKey(let peer):
                guard let count = line.wireguard?.peers.count, peer < count else { return }
                line.wireguard?.peers[peer].preSharedKeyRef = nil
            }
        }
    }

    // MARK: JSON three-way merge (internal)

    static func merging<Value: Codable>(
        original: Value,
        edited: Value,
        current: Value,
        dropsCurrentOnlyFields: Bool,
        bookkeepingKeys: Set<String> = []
    ) -> Value {
        guard let originalTree = jsonTree(of: original),
              let editedTree = jsonTree(of: edited),
              let currentTree = jsonTree(of: current),
              var mergedTree = merge(
                  original: originalTree,
                  edited: editedTree,
                  current: currentTree,
                  dropsCurrentOnlyFields: dropsCurrentOnlyFields
              ) else {
            return edited
        }
        if dropsCurrentOnlyFields,
           var mergedFields = mergedTree as? [String: Any],
           let originalFields = originalTree as? [String: Any],
           let editedFields = editedTree as? [String: Any],
           let currentFields = currentTree as? [String: Any] {
            // Bookkeeping fields are merged as if the kind had not changed (nil removes the key).
            for key in bookkeepingKeys {
                mergedFields[key] = merge(
                    original: originalFields[key],
                    edited: editedFields[key],
                    current: currentFields[key],
                    dropsCurrentOnlyFields: false
                )
            }
            mergedTree = mergedFields
        }
        guard JSONSerialization.isValidJSONObject(mergedTree),
              let mergedData = try? JSONSerialization.data(withJSONObject: mergedTree),
              let merged = try? JSONDecoder().decode(Value.self, from: mergedData) else {
            return edited
        }
        return merged
    }

    private static func jsonTree<Value: Encodable>(of value: Value) -> Any? {
        guard let data = try? JSONEncoder().encode(value) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private static func merge(original: Any?, edited: Any?, current: Any?, dropsCurrentOnlyFields: Bool) -> Any? {
        if isEqual(edited, original) {
            guard dropsCurrentOnlyFields else {
                return current
            }
            // After a change of kind: a field neither side had stays absent, and inside an untouched
            // object only the fields the edited object has are taken from `current`.
            guard let editedFields = edited as? [String: Any] else {
                return edited == nil ? nil : current
            }
            guard let currentFields = current as? [String: Any] else {
                return current
            }
            var merged: [String: Any] = [:]
            for (key, value) in editedFields {
                if let next = merge(
                    original: value,
                    edited: value,
                    current: currentFields[key],
                    dropsCurrentOnlyFields: true
                ) {
                    merged[key] = next
                }
            }
            return merged
        }
        if let originalFields = original as? [String: Any],
           let editedFields = edited as? [String: Any],
           let currentFields = current as? [String: Any] {
            var merged: [String: Any] = [:]
            for key in Set(originalFields.keys).union(editedFields.keys).union(currentFields.keys) {
                if let value = merge(
                    original: originalFields[key],
                    edited: editedFields[key],
                    current: currentFields[key],
                    dropsCurrentOnlyFields: dropsCurrentOnlyFields
                ) {
                    merged[key] = value
                }
            }
            return merged
        }
        return edited
    }

    private static func isEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            return (lhs as AnyObject).isEqual(rhs)
        default:
            return false
        }
    }
}
