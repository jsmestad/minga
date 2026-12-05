import MingaProtocol
import Observation

/// The BEAM's committed quickfix list. Rows survive metadata-only frames for the same offer.
@Observable
public final class QuickfixDrawerState {
    public private(set) var drawer: Wire.QuickfixDrawer = .hidden
    @ObservationIgnored let viewport = ListDrawerViewport()

    public init() {}

    /// Installs a new list or carries its resident rows into the next presentation update.
    public func update(_ update: Wire.QuickfixDrawer) {
        var next = update
        if !next.replaceRows {
            guard next.offer == drawer.offer else { return }
            next.rows = drawer.rows
        }
        guard next != drawer else { return }
        drawer = next
    }

    /// Clears resident rows when the frontend loses its committed base.
    public func hide() {
        viewport.reset()
        update(.hidden)
    }
}
