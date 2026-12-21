import Foundation
import NikoMusicCore

public struct ProjectVaultRuntimeSnapshot: Sendable, Equatable {
    public let record: ProjectRecord
    public let transfer: VaultTransferRecord?
    public let restore: VaultRestoreRecord?

    public init(
        record: ProjectRecord,
        transfer: VaultTransferRecord?,
        restore: VaultRestoreRecord? = nil
    ) {
        self.record = record
        self.transfer = transfer
        self.restore = restore
    }
}

public extension ProjectVaultRuntimeSnapshot {
    /// The persisted verified terminal transfer, if any. This is evidence that
    /// a verified archive generation exists — never authority to delete. Any
    /// removal still needs a fresh bound confirmation evaluated against live
    /// gates at execution time. Requires a verified terminal state plus a
    /// valid manifest envelope with a matching manifestID and project binding;
    /// generation/source safety stays runtime validated elsewhere.
    var verifiedTerminalTransfer: VaultTransferRecord? {
        verifiedTerminalTransfer(envelopeCheck: Self.hasValidEnvelope)
    }

    /// The same for a caller that keeps the envelope answer of a stored manifest:
    /// the check walks every entry.
    func verifiedTerminalTransfer(envelopeCheck: (VaultManifest) -> Bool) -> VaultTransferRecord? {
        guard let transfer,
              VaultTransferOwnershipPolicy.isVerifiedTerminal(transfer.state),
              transfer.projectID == record.id,
              let manifestID = transfer.manifestID,
              let manifest = transfer.manifest,
              manifestID == manifest.id,
              envelopeCheck(manifest) else {
            return nil
        }
        return transfer
    }

    static func hasValidEnvelope(_ manifest: VaultManifest) -> Bool {
        (try? manifest.validatePersistedContentEnvelope()) != nil
    }

    /// Snapshot-backed readiness for a "Ready to free space" offer. All inputs
    /// are persisted evidence plus live location facts: a verified terminal,
    /// a bound generation path, a retained local Active copy, and no Keep
    /// Local pin. Readiness never grants deletion by itself; the offer routes
    /// through a fresh bound confirmation that rechecks every live gate.
    func isReadyToFreeSpace(
        localActiveRetained: Bool,
        isBoundGeneration: Bool,
        isKeepLocal: Bool,
        envelopeCheck: (VaultManifest) -> Bool = Self.hasValidEnvelope
    ) -> Bool {
        guard !isKeepLocal, localActiveRetained, isBoundGeneration else {
            return false
        }
        return verifiedTerminalTransfer(envelopeCheck: envelopeCheck) != nil
    }
}
