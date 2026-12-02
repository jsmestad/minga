import MingaProtocol
@testable import MingaUI

/// Frame tests need one shell-domain command whose effect they can observe. With the tab strip and breadcrumb retired, the workspace snapshot's visible tab labels are that witness.
extension RenderCommand {
    static func shellWitness(_ labels: [String]) -> RenderCommand {
        .guiWorkspaces(
            version: 1,
            activeWorkspaceId: 0,
            mode: .editor,
            flags: [],
            workspaces: [],
            visibleTabs: labels.enumerated().map { index, label in
                Wire.WorkspaceTabEntry(
                    id: UInt32(index + 1),
                    workspaceId: 0,
                    kind: 0,
                    flags: 0,
                    pathHash: UInt32(index + 1),
                    tintColorRGB: 0,
                    icon: "",
                    label: label,
                    path: "/tmp/\(label)"
                )
            }
        )
    }
}

extension WorkspaceState {
    /// The labels a `RenderCommand.shellWitness` frame installed.
    var shellWitnessLabels: [String] { visibleTabs.map(\.label) }
}
