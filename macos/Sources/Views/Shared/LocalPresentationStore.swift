import Foundation
import Observation

/// A source-owned list surface that supports frontend-local preview navigation.
public enum LocalPresentationSurface: Hashable, Sendable {
    case completion
    case picker
    case fileTree
}

/// The opaque source identity of one locally previewed item.
public struct LocalPresentationIdentity: Equatable, Sendable {
    /// The source generation that owns the item.
    public let generation: UInt32
    /// Revision of the offered list, or zero when the source has only a generation.
    public let listRevision: UInt32
    /// The source-owned item identifier within `generation`.
    public let itemID: String

    /// Creates an identity from the generation, optional list revision and item ID supplied by the BEAM.
    public init(generation: UInt32, listRevision: UInt32 = 0, itemID: String) {
        self.generation = generation
        self.listRevision = listRevision
        self.itemID = itemID
    }
}

/// Frontend-local selection previews shared by semantic list surfaces.
///
/// A preview survives only while its generation, list revision and item ID remain current.
@Observable
public final class LocalPresentationStore {
    /// Creates an empty local presentation store.
    public init() {}

    private var previews: [LocalPresentationSurface: LocalPresentationIdentity] = [:]

    /// Returns the current local preview identity for a surface.
    public func preview(for surface: LocalPresentationSurface) -> LocalPresentationIdentity? {
        previews[surface]
    }

    /// Installs a local preview, or discards it when the identity is invalid.
    public func setPreview(_ identity: LocalPresentationIdentity, for surface: LocalPresentationSurface) {
        guard identity.generation != 0, !identity.itemID.isEmpty else {
            previews[surface] = nil
            return
        }
        previews[surface] = identity
    }

    /// Reconciles a preview with the latest authoritative source model.
    ///
    /// A preview may survive document-only frames when the list is unchanged and its item remains present.
    /// A generation or revision change, missing item, acknowledged selection or hidden surface discards it.
    @discardableResult
    public func reconcile(surface: LocalPresentationSurface, generation: UInt32, listRevision: UInt32 = 0, committedItemID: String, retainedItemIDs: Set<String>, visible: Bool = true) -> String {
        guard visible, generation != 0 else {
            previews[surface] = nil
            return committedItemID
        }
        guard let preview = previews[surface],
              preview.generation == generation,
              preview.listRevision == listRevision,
              preview.itemID != committedItemID,
              retainedItemIDs.contains(preview.itemID) else {
            previews[surface] = nil
            return committedItemID
        }
        return preview.itemID
    }

    /// Discards the local preview for one surface.
    public func discard(_ surface: LocalPresentationSurface) {
        previews[surface] = nil
    }
}
