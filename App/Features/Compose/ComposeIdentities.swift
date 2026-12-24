import Foundation
import Storage

extension ComposeViewModel {
    func resolveDefaultIdentity(accountEmail: String?) -> IdentityRecord? {
        if let accountEmail, !accountEmail.isEmpty,
           let exact = identities.first(where: { !ComposeHelpers.isWildcard($0) && ComposeHelpers.matches($0, emailAddress: accountEmail) }) {
            return exact
        }
        return identities.first(where: { !ComposeHelpers.isWildcard($0) }) ?? identities.first
    }

    func defaultWildcardLocalPart(accountEmail: String?) -> String {
        if let accountEmail, !accountEmail.isEmpty {
            let local = ComposeHelpers.localPart(of: accountEmail)
            if ComposeHelpers.isValidWildcardLocalPart(local) {
                return local
            }
        }
        return "mail"
    }

    func insertInitialSignatureIfPresent() {
        let sigHTML = Self.signatureHTML(for: selectedIdentity)
        guard let sig = selectedIdentity?.textSignature.trimmingCharacters(in: .whitespacesAndNewlines),
              !sig.isEmpty || !sigHTML.isEmpty
        else {
            appliedSignature = nil
            appliedSignatureRange = nil
            if bodyHTMLInner.isEmpty {
                editorController.setHTML("", moveCursorToStart: true)
            }
            return
        }
        let swapped = ComposeHelpers.swapSignature(
            in: bodyMarkdown,
            previousSignature: nil,
            previousRange: nil,
            newSignature: sig.isEmpty ? nil : sig
        )
        bodyMarkdown = swapped.text
        appliedSignature = sig.isEmpty ? nil : sig
        appliedSignatureRange = swapped.signatureRange

        let prefixHTML = bodyHTMLInner.isEmpty ? "<div><br></div><div><br></div>" : "\(bodyHTMLInner)<div><br></div>"
        bodyHTMLInner = "\(prefixHTML)\(sigHTML)"
        isBodyEmpty = false
        editorController.setHTML(bodyHTMLInner, moveCursorToStart: true)
    }

    // MARK: - Identity Switching & Signature Swapping

    func selectIdentity(_ identity: IdentityRecord, environment: AppEnvironment) {
        // Tapping the current identity changes nothing, and must not bring back a removed Bcc.
        guard identity.id != selectedIdentity?.id || keptIdentity != nil else { return }
        if unavailableSender != nil {
            // It may be the lost identity's, not one chosen for this message, and isn't shown.
            draftReplyToJson = nil
        }
        use(identity, environment: environment)
        validationError = nil
        scheduleAutoSave(environment: environment)
    }

    private func use(_ identity: IdentityRecord, environment: AppEnvironment) {
        unavailableSender = nil
        isSenderGone = false
        keptIdentity = nil
        let previousSig = appliedSignature
        let previousRange = appliedSignatureRange
        selectedIdentityId = identity.id

        if ComposeHelpers.isWildcard(identity) {
            if !ComposeHelpers.isValidWildcardLocalPart(wildcardLocalPart) {
                wildcardLocalPart = defaultWildcardLocalPart(accountEmail: environment.accountEmail)
            }
        } else {
            wildcardLocalPart = ""
        }

        let newSig = identity.textSignature.trimmingCharacters(in: .whitespacesAndNewlines)
        let swapped = ComposeHelpers.swapSignature(
            in: bodyMarkdown,
            previousSignature: previousSig,
            previousRange: previousRange,
            newSignature: newSig.isEmpty ? nil : newSig
        )
        bodyMarkdown = swapped.text
        appliedSignature = newSig.isEmpty ? nil : newSig
        appliedSignatureRange = swapped.signatureRange
        let newSigHTML = Self.signatureHTML(for: identity)
        editorController.replaceSignature(newSigHTML)
        followsIdentityBcc = true
        applyIdentityBcc()
    }

    // MARK: - Identities That Come and Go

    /// Has the message sent from `address`: with the chosen identity, or if that is gone with another that
    /// sends as exactly that address. If there is none, the user has to choose. The text and recipients stay.
    /// - Parameter seen: The identity as it was shown, if it was.
    func setSender(_ address: String, chosenId: String?, seen: IdentityRecord? = nil) {
        let chosen = identities.first { $0.id == chosenId && ComposeHelpers.matches($0, emailAddress: address) }
        guard let identity = chosen ?? ComposeHelpers.bestMatchingIdentity(
            in: identities, for: [EmailAddressValue(email: address)]
        )?.identity else {
            unavailableSender = address
            selectedIdentityId = chosenId
            keptIdentity = seen
            return
        }
        unavailableSender = nil
        isSenderGone = false
        selectedIdentityId = identity.id
        wildcardLocalPart = ComposeHelpers.isWildcard(identity) ? ComposeHelpers.localPart(of: address) : ""
        keptIdentity = nil
        if let seen, seen.id != identity.id {
            var kept = identity
            kept.name = seen.name
            kept.replyToJson = seen.replyToJson
            keptIdentity = kept
            // The Bcc stays as it is shown, too.
            followsIdentityBcc = false
        }
    }

    /// What the From row says, for the message to go out with just that.
    func shownSender(accountId: String) -> IdentityRecord? {
        selectedIdentity ?? keptIdentity
            ?? unavailableSender.map { IdentityRecord(accountId: accountId, id: "", email: $0) }
    }

    /// Follows the stored identities while the message is open.
    func followIdentities(environment: AppEnvironment) async {
        guard isReady, let accountId = environment.accountId else { return }
        await follow(
            environment.database.reader, fetch: { try Self.readIdentities(accountId: accountId, in: $0) }
        ) { identities in
            identitiesChanged(to: identities, environment: environment)
        }
    }

    func identitiesChanged(to newIdentities: [IdentityRecord], environment: AppEnvironment) {
        guard isReady, !isClosed, newIdentities != identities else { return }
        // Nothing the user did.
        let wasDirty = isDirty
        defer { isDirty = wasDirty }

        let shown = selectedIdentity
        let address = effectiveFromEmail
        identities = newIdentities
        if let shown {
            // Still there, perhaps under a new name, which is then shown.
            if identities.contains(where: { $0.id == shown.id && $0.email == shown.email }) { return }
            setSender(address, chosenId: shown.id, seen: shown)
            isSenderGone = unavailableSender != nil
        } else if unavailableSender != nil {
            setSender(address, chosenId: selectedIdentityId, seen: keptIdentity)
        } else if let identity = resolveDefaultIdentity(accountEmail: environment.accountEmail) {
            // Opened before there were any.
            if case .editDraft = context.mode {
                selectedIdentityId = identity.id
                if ComposeHelpers.isWildcard(identity) {
                    wildcardLocalPart = defaultWildcardLocalPart(accountEmail: environment.accountEmail)
                }
            } else {
                use(identity, environment: environment)
            }
        }
    }

    /// Asks the server for the identities if the message has none to go out with: the sync may be behind.
    func checkSender(environment: AppEnvironment) async {
        guard isReady, !isClosed, selectedIdentity == nil, !environment.isOffline,
              let accountId = environment.accountId, let engine = environment.syncEngine,
              (try? await engine.refreshIdentities()) != nil,
              let current = try? await environment.database.reader.read({
                  try Self.readIdentities(accountId: accountId, in: $0)
              })
        else { return }
        identitiesChanged(to: current, environment: environment)
        isSenderGone = unavailableSender != nil
    }
}
