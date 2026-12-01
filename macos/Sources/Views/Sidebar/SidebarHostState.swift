/// Observable native sidebar host state driven by semantic BEAM metadata.

import SwiftUI
import MingaProtocol

/// Sidebar metadata adapted for SwiftUI rendering.
public struct SidebarItem: Equatable {
    public let id: String
    public let displayName: String
    public let semanticKind: NativeSidebarKind
    public let icon: String
    public let order: UInt16
    public let visible: Bool
    public let focused: Bool
    public let preferredWidth: UInt16

    public init(_ wire: Wire.SidebarMetadata) {
        id = wire.id
        displayName = wire.displayName
        semanticKind = NativeSidebarKind(wire.semanticKind)
        icon = wire.icon
        order = wire.order
        visible = wire.visible
        focused = wire.focused
        preferredWidth = wire.preferredWidth
    }
}

/// Stores the BEAM-selected sidebar identities and validates semantic kinds against the compiled-in native set.
@Observable
public final class SidebarHostState {
    public init(warnedUnknownKinds: Set<String> = []) {
        self.warnedUnknownKinds = warnedUnknownKinds
        warningSink = PortLogger.warn
    }

    init(warnedUnknownKinds: Set<String> = [], warningSink: @escaping (String) -> Void) {
        self.warnedUnknownKinds = warnedUnknownKinds
        self.warningSink = warningSink
    }
    private var sidebars: [SidebarItem] = []
    public private(set) var activeId: String = "file_tree"
    @ObservationIgnored private var warnedUnknownKinds: Set<String> = []
    private let warningSink: (String) -> Void

    public var activeSidebar: SidebarItem? {
        if let active = sidebars.first(where: { $0.id == activeId && $0.visible }) {
            return active
        }

        if let focused = sidebars.filter({ $0.visible && $0.focused }).sorted(by: { lhs, rhs in lhs.order > rhs.order }).first {
            return focused
        }

        return sidebars
            .filter(\.visible)
            .sorted { lhs, rhs in lhs.order > rhs.order }
            .first
    }

    /// Applies semantic sidebar metadata from the BEAM.
    public func update(activeId: String, sidebars wireSidebars: [Wire.SidebarMetadata]) {
        let items = wireSidebars.map(SidebarItem.init).sorted { lhs, rhs in lhs.order < rhs.order }
        self.sidebars = items
        self.activeId = activeId
        warnForUnknownVisibleSidebars(items)
    }

    private func warnForUnknownVisibleSidebars(_ items: [SidebarItem]) {
        for item in items where item.visible && !item.semanticKind.isSupported {
            let semanticKind = item.semanticKind.wireValue
            if warnedUnknownKinds.insert(semanticKind).inserted {
                warningSink("Unknown sidebar kind '\(semanticKind)' for sidebar '\(item.id)'; using generic fallback")
            }
        }
    }
}
