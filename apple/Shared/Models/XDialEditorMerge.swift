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
///   engine). Fields the user emptied while switching are emptied as well.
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

    /// A line. Switching the protocol drops what only `current` has (see the type comment).
    public static func mergingLine(original: XDialLine, edited: XDialLine, current: XDialLine) -> XDialLine {
        merging(original: original, edited: edited, current: current, dropsCurrentOnlyFields: original.type != edited.type)
    }

    /// A line group. Switching between manual selection and auto test drops what only `current` has.
    public static func mergingGroup(original: XDialLineGroup, edited: XDialLineGroup, current: XDialLineGroup) -> XDialLineGroup {
        merging(original: original, edited: edited, current: current, dropsCurrentOnlyFields: original.mode != edited.mode)
    }

    /// A rule set. Switching between inline and remote drops what only `current` has.
    public static func mergingRuleSet(original: XDialRuleSet, edited: XDialRuleSet, current: XDialRuleSet) -> XDialRuleSet {
        merging(original: original, edited: edited, current: current, dropsCurrentOnlyFields: original.kind != edited.kind)
    }

    /// A source (name, URL, automatic update...). Its refresh bookkeeping, which no editor shows,
    /// always follows `current`.
    public static func mergingSource(original: XDialSource, edited: XDialSource, current: XDialSource) -> XDialSource {
        merging(original: original, edited: edited, current: current, dropsCurrentOnlyFields: original.kind != edited.kind)
    }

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
    ///   - clearedReferences: references of `original` whose field the user explicitly cleared. Only
    ///     needed for a field that showed EMPTY because its secret is no longer in the keychain
    ///     (see "untouched" below): emptying a field that showed a value is recognised by itself.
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
        edited: XDialLine,
        editedSecrets: [String: String],
        current: XDialLine?,
        clearedReferences: Set<String> = []
    ) -> XDialLineEdit {
        guard let current else {
            // Deleted while open: created again, with every secret the form or the opened line had.
            var edited = edited
            for slot in SecretSlot.slots(for: [original, edited]) where slot.reference(in: edited) == nil {
                if let kept = untouchedMissingReference(slot, original: original, openedSecrets: openedSecrets,
                                                        edited: edited, editedSecrets: editedSecrets,
                                                        clearedReferences: clearedReferences) {
                    slot.setReference(kept, in: &edited)
                }
            }
            var created: [String: String] = [:]
            for ref in edited.credentialRefs {
                if let value = editedSecrets[ref], !value.isEmpty {
                    created[ref] = value
                } else if let value = openedSecrets[ref], !value.isEmpty {
                    created[ref] = value
                }
            }
            return XDialLineEdit(line: edited, credentials: created, isNew: true)
        }

        var merged = mergingLine(original: original, edited: edited, current: current)
        var changes: [String: String] = [:]
        for slot in SecretSlot.slots(for: [original, edited, current, merged]) {
            let originalRef = slot.reference(in: original)
            if let originalRef, clearedReferences.contains(originalRef) {
                // Explicitly cleared: no reference; the stale pass below clears the secret.
                slot.setReference(nil, in: &merged)
                continue
            }
            if untouchedMissingReference(slot, original: original, openedSecrets: openedSecrets,
                                         edited: edited, editedSecrets: editedSecrets,
                                         clearedReferences: clearedReferences) != nil {
                // Showed empty (no value in the keychain) and still empty: untouched. The line keeps
                // whatever reference the library has for it now.
                slot.setReference(slot.reference(in: current), in: &merged)
                continue
            }
            // Emptied (or never set): the merge already took the reference away where the user
            // emptied the field; the stale pass below clears its secret.
            guard let editedRef = slot.reference(in: edited) else {
                continue
            }
            // A secret the form does not carry (or a field without a value) was not retyped.
            guard let editedValue = editedSecrets[editedRef], !editedValue.isEmpty else {
                continue
            }
            // Not retyped: the stored secret (possibly refreshed meanwhile) stays.
            if editedRef == slot.reference(in: original), editedValue == (openedSecrets[editedRef] ?? "") {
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
    public static func lineCopy(
        _ edited: XDialLine,
        editedSecrets: [String: String],
        fallbackSecrets: [String: String] = [:],
        newID: String
    ) -> XDialLineEdit {
        var copy = edited
        copy.id = newID
        copy.sourceID = nil
        var credentials: [String: String] = [:]
        for slot in SecretSlot.slots(for: [edited]) {
            guard let oldRef = slot.reference(in: edited) else {
                continue
            }
            let newRef = "line:\(newID):\(slot.referenceSuffix)"
            slot.setReference(newRef, in: &copy)
            let value = editedSecrets[oldRef] ?? fallbackSecrets[oldRef] ?? ""
            if !value.isEmpty {
                credentials[newRef] = value
            }
        }
        return XDialLineEdit(line: copy, credentials: credentials, isNew: true)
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
        dropsCurrentOnlyFields: Bool
    ) -> Value {
        guard let originalTree = jsonTree(of: original),
              let editedTree = jsonTree(of: edited),
              let currentTree = jsonTree(of: current),
              let mergedTree = merge(
                  original: originalTree,
                  edited: editedTree,
                  current: currentTree,
                  dropsCurrentOnlyFields: dropsCurrentOnlyFields
              ),
              JSONSerialization.isValidJSONObject(mergedTree),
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
