import MingaProtocol
@testable import MingaUI

/// A committed native menu gives frame tests a shell update independent of the editor and overlays.
extension RenderCommand {
    static func shellWitness(_ labels: [String]) -> RenderCommand {
        .guiMenuBar(shellWitnessItems(labels))
    }

    static func shellWitnessItems(_ labels: [String]) -> [Wire.MenuBarItem] {
        labels.enumerated().map { index, label in
            Wire.MenuBarItem(path: "f \(index)", label: label, kind: 0, command: "file_switcher")
        }
    }
}

extension MenuBarState {
    var shellWitnessLabels: [String] { items.map(\.label) }
}
