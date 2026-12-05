import MingaProtocol
import Observation

/// The BEAM's committed Diagnostics offer. Rows survive metadata-only frames for that offer.
@Observable
public final class DiagnosticsDrawerState {
    public private(set) var drawer: Wire.DiagnosticsDrawer = .hidden
    @ObservationIgnored let viewport = ListDrawerViewport()

    public init() {}

    /// Installs an offer or carries its resident rows into the next presentation update.
    public func update(_ update: Wire.DiagnosticsDrawer) {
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
