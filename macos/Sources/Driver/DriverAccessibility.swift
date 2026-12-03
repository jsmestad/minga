#if DEBUG
import AppKit
import ApplicationServices
import MingaUI
import os

/// Reads a driven window's accessibility tree in process, SwiftUI's own elements included (#4664).
///
/// SwiftUI builds its accessibility elements only once something asks the app for accessibility, and its elements (`AccessibilityNode`) answer the NSAccessibility methods without adopting `NSAccessibilityProtocol` in Swift. So a driven instance asks once at startup (`enable()`), and the walk reads every element through Objective-C dynamic dispatch.
@MainActor
enum DriverAccessibility {
    /// The elements of the editor window and every window over it (`DriverWindows`), front window first, in document order within each window, and the objects they were read from, index for index. Frames are in the editor window's points.
    struct Tree {
        let nodes: [DriverNode]
        let objects: [AnyObject]
        /// The layers the tree was read from, front to back.
        var layers: [DriverLayer] = []

        /// Why the tree is missing SwiftUI's elements, or nil when it has them or the window has no SwiftUI view. Without them, the chrome has no targets.
        @MainActor var swiftUIProblem: String? {
            let names = objects.map { NSStringFromClass(type(of: $0)) }
            guard names.contains(where: { $0.contains("NSHostingView") }),
                  !names.contains(where: { $0.contains("AccessibilityNode") }) else { return nil }
            return "SwiftUI accessibility unavailable: the window's SwiftUI views expose no accessibility elements, so the chrome has no targets"
                + " (the AXManualAccessibility request returned \(DriverAccessibility.enableResult.map(String.init) ?? "nothing, it was never made"),"
                + " Accessibility trusted: \(AXIsProcessTrusted()))"
        }
    }

    private static let logger = Logger(subsystem: "com.minga.editor", category: "driver")

    /// The AXError code `enable()` got back, or nil before it runs.
    private(set) static var enableResult: Int32?

    /// Asks this process for accessibility the way an assistive app does, so SwiftUI builds its elements. Needs no Accessibility permission: the request never leaves the process, and an untrusted test host gets SwiftUI's elements too. The attribute is the one Chromium and Electron honour; AppKit answers `kAXErrorAttributeUnsupported` (-25205) and SwiftUI builds its tree all the same, so the code is logged, and a tree without SwiftUI's elements is reported where targets are listed (`Tree.swiftUIProblem`).
    static func enable() {
        let result = AXUIElementSetAttributeValue(AXUIElementCreateApplication(getpid()), "AXManualAccessibility" as CFString, kCFBooleanTrue)
        enableResult = result.rawValue
        logger.info("driver accessibility request returned AXError \(result.rawValue), trusted \(AXIsProcessTrusted())")
    }

    /// Reads every layer's elements. The root element of a window over the editor names its kind as its surface (`alert`, `sheet`, `popover`), so its targets read `alert/button:Cancel`.
    static func tree(of layers: [DriverLayer], editor: NSWindow) -> Tree {
        var nodes: [DriverNode] = []
        var objects: [AnyObject] = []
        for layer in layers {
            guard let host = layer.window.contentView else { continue }
            let root = nodes.count
            walk(host, parent: nil, depth: 0, window: editor, nodes: &nodes, objects: &objects)
            if layer.kind != .editor, root < nodes.count { nodes[root].surface = layer.kind.rawValue }
        }
        return Tree(nodes: nodes, objects: objects, layers: layers)
    }

    /// The deepest element of `tree` under `point` (editor window points, top-left origin) in the window a pointer there lands in, or nil when the point hits nothing the tree holds.
    static func hit(_ point: CGPoint, in editor: NSWindow, tree: Tree) -> Int? {
        let window = tree.layers.isEmpty ? editor : DriverWindows.layer(at: point, in: tree.layers, editor: editor).window
        guard let host = window.contentView else { return nil }
        let screen = CGPoint(x: editor.frame.minX + point.x, y: editor.frame.maxY - point.y)
        var element: AnyObject? = host.accessibilityHitTest(screen) as AnyObject?
        var steps = 0
        while let current = element, steps < 128 {
            if let index = tree.objects.firstIndex(where: { $0 === current }) { return index }
            element = (current.accessibilityParent?() ?? nil) as AnyObject?
            steps += 1
        }
        // An AppKit window over the editor (an alert's buttons) may answer the accessibility hit test with nothing the walk read, so the view the window would deliver a click to stands in, with its nearest superview the tree holds. The editor window keeps the accessibility answer alone, which sees SwiftUI's elements.
        guard window !== editor else { return nil }
        let local = DriverWindows.location(point, in: window, editor: editor)
        var view = host.hitTest(host.superview?.convert(local, from: nil) ?? local)
        while let current = view {
            if let index = tree.objects.firstIndex(where: { $0 === current }) { return index }
            view = current.superview
        }
        return nil
    }

    private static func walk(_ element: AnyObject, parent: Int?, depth: Int, window: NSWindow,
                             nodes: inout [DriverNode], objects: inout [AnyObject]) {
        guard depth < 64, !objects.contains(where: { $0 === element }) else { return }
        let index = nodes.count
        nodes.append(node(element, parent: parent, window: window))
        objects.append(element)
        let children = (element.accessibilityChildren?() ?? nil) ?? []
        for child in children {
            walk(child as AnyObject, parent: index, depth: depth + 1, window: window, nodes: &nodes, objects: &objects)
        }
        // Views that expose no accessibility children still host subviews that do (the Metal editor, AppKit controls).
        if children.isEmpty, let view = element as? NSView {
            for subview in view.subviews where !subview.isHidden {
                walk(subview, parent: index, depth: depth + 1, window: window, nodes: &nodes, objects: &objects)
            }
        }
    }

    private static func node(_ element: AnyObject, parent: Int?, window: NSWindow) -> DriverNode {
        let screen = element.accessibilityFrame?() ?? .zero
        let frame = CGRect(x: screen.minX - window.frame.minX, y: window.frame.maxY - screen.maxY,
                           width: screen.width, height: screen.height)
        let valueSelector = #selector(NSAccessibilityProtocol.accessibilityValue)
        let value = (element as? NSObject).flatMap { $0.responds(to: valueSelector) ? $0.perform(valueSelector)?.takeUnretainedValue() : nil }
        return DriverNode(
            parent: parent,
            role: (element.accessibilityRole?() ?? nil)?.rawValue ?? "",
            label: (element.accessibilityLabel?() ?? nil) ?? "",
            value: value as? String ?? "",
            identifier: (element.accessibilityIdentifier?() ?? nil) ?? "",
            frame: frame
        )
    }
}

/// Native file panels host their controls out of process. Query the public AX tree off the main actor, because AX may call back into AppKit.
enum DriverNativePanel {
    // AXUIElement is an immutable remote reference. All calls on it still run off the main actor.
    struct Control: @unchecked Sendable {
        enum Kind {
            case press(role: String)
            case viewOptions
            case viewChoice(menuButton: AXUIElement)
            case folder(URL)
            case file(URL, list: AXUIElement, row: AXUIElement)
            case filename
            case parentFolder(URL)
            case page(down: Bool)
            case newFolderButton
            case newFolderConfirmation
            case saveConfirmation
            case saveButton
        }

        let title: String
        let screenFrame: CGRect

        nonisolated var navigatesPanel: Bool {
            switch kind {
            case .parentFolder, .page: true
            default: false
            }
        }
        fileprivate let element: AXUIElement
        fileprivate let kind: Kind

        nonisolated var role: String {
            switch kind {
            case .press(let role): role
            case .viewOptions: "menu"
            case .viewChoice: "menuitem"
            case .folder: "folder"
            case .file: "file"
            case .filename: "field"
            case .parentFolder: "navigation"
            case .page: "scroll"
            case .newFolderButton, .newFolderConfirmation, .saveConfirmation, .saveButton: "button"
            }
        }

        nonisolated var action: String {
            switch kind {
            case .press, .viewOptions, .viewChoice, .folder, .parentFolder, .page, .newFolderButton, .newFolderConfirmation, .saveConfirmation, .saveButton: "activate"
            case .file: "select"
            case .filename: "set_filename"
            }
        }

        nonisolated var requiresReference: Bool {
            if case .saveConfirmation = kind { return true }
            return false
        }

        nonisolated var surface: String { requiresReference ? "alert" : "sheet" }

        nonisolated var name: String { "\(surface)/\(role):\(title)" }
    }

    enum Activation: Sendable {
        case pressed
        case changedContents
        case openedFolder(URL)
        case openedNewFolder
        case dismissedNewFolder
        case dismissedSaveConfirmation
        case submittedSave
    }

    struct Scan: Sendable {
        let controls: [Control]
        let fileWarning: String?
        var prompt: String? = nil
    }

    enum Failure: Error, CustomStringConvertible {
        case denied
        case missing(String)
        case changedTitle(String)
        case action(AXError)
        case timeout

        nonisolated var description: String {
            switch self {
            case .denied: "Native panel controls require macOS Accessibility permission."
            case .missing(let name): "No enabled native control named \(name) supports this action. Refresh list_targets."
            case .changedTitle(let name): "The native alert control \(name) changed its title. Refresh list_targets."
            case .timeout: "Native Accessibility did not answer before the deadline."
            case .action(let error): "Native Accessibility action failed (AXError \(error.rawValue))."
            }
        }
    }

    nonisolated static func activate(_ control: Control) async throws -> Activation {
        let query = try queryForAction(control, "activate")
        switch control.kind {
        case .press(let role):
            try query.perform(control.element, kAXPressAction)
            return role == "button" ? .pressed : .changedContents
        case .newFolderButton, .newFolderConfirmation, .saveConfirmation, .saveButton:
            if case .saveConfirmation = control.kind,
               try query.attribute(control.element, kAXTitleAttribute) as? String != control.title {
                throw Failure.changedTitle(control.name)
            }
            do {
                try query.perform(control.element, kAXPressAction)
            } catch Failure.action(.attributeUnsupported), Failure.action(.cannotComplete) {
                // The remote panel may change its sheet before acknowledging the press.
            }
            if case .newFolderButton = control.kind { return .openedNewFolder }
            if case .saveConfirmation = control.kind { return .dismissedSaveConfirmation }
            if case .saveButton = control.kind { return .submittedSave }
            return .dismissedNewFolder
        case .viewOptions:
            try query.perform(control.element, kAXPressAction)
            try await waitForViewMenu(control.element, isOpen: true)
            return .changedContents
        case .viewChoice(let button):
            try query.perform(control.element, kAXPressAction)
            try await waitForViewMenu(button, isOpen: false)
            return .changedContents
        case .folder(let url):
            guard try query.attribute(control.element, kAXURLAttribute) as? URL == url,
                  let directory = (url as NSURL).filePathURL else { throw Failure.missing(control.name) }
            do {
                try query.perform(control.element, "AXOpen")
            } catch Failure.action(.attributeUnsupported), Failure.action(.cannotComplete) {
                // AppKit can navigate but return an error. The session still requires the live panel to confirm the exact directory.
            }
            return .openedFolder(directory)
        case .parentFolder(let directory):
            try query.perform(control.element, kAXPressAction)
            try await waitForViewMenu(control.element, isOpen: true)
            let menuQuery = Query()
            guard let menu = try menuQuery.viewMenu(in: control.element) else { throw Failure.missing(control.name) }
            let ancestors = try menuQuery.children(menu, limit: 2)
            guard ancestors.count == 2,
                  try ancestors.allSatisfy({ try menuQuery.attribute($0, kAXIdentifierAttribute) as? String == "retargetFromMenuItem:" }) else {
                try menuQuery.perform(menu, "AXCancel")
                throw Failure.missing(control.name)
            }
            try menuQuery.perform(ancestors[1], kAXPressAction)
            try await waitForViewMenu(control.element, isOpen: false)
            return .openedFolder(directory)
        case .page(let down):
            guard let paging = try query.filePaging(in: control.element),
                  down ? paging.value < 1 : paging.value > 0 else { throw Failure.missing(control.name) }
            let destination = min(1, max(0, paging.value + (down ? paging.step : -paging.step)))
            try query.set(paging.bar, kAXValueAttribute, destination as NSNumber)
            while true {
                guard let value = try query.attribute(paging.bar, kAXValueAttribute) as? Double, value.isFinite else {
                    throw Failure.missing(control.name)
                }
                if down ? value > paging.value : value < paging.value { break }
                try await Task.sleep(for: .milliseconds(30))
            }
            return .changedContents
        default:
            throw Failure.missing(control.name)
        }
    }

    private nonisolated static func waitForViewMenu(_ button: AXUIElement, isOpen: Bool) async throws {
        let query = Query()
        do {
            while (try query.viewMenu(in: button) != nil) != isOpen {
                try await Task.sleep(for: .milliseconds(30))
            }
        } catch Failure.action(.invalidUIElement) where !isOpen {
            // Changing view can replace the original button when it dismisses the menu.
        }
    }

    nonisolated static func select(_ controls: [Control]) throws {
        guard AXIsProcessTrusted() else { throw Failure.denied }
        let query = Query()
        var outline: AXUIElement?
        var rows: [AXUIElement] = []
        for control in controls {
            guard case .file(let url, let list, let row) = control.kind,
                  outline.map({ CFEqual($0, list) }) ?? true,
                  try query.attribute(control.element, kAXEnabledAttribute) as? Bool == true,
                  try query.attribute(control.element, kAXURLAttribute) as? URL == url else {
                throw Failure.missing(control.name)
            }
            outline = list
            rows.append(row)
        }
        if let outline { try query.set(outline, kAXSelectedRowsAttribute, rows as CFArray) }
    }

    private nonisolated static func supportsWritingName(_ element: AXUIElement, query: Query) throws -> Bool {
        try query.prepare(element)
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &writable) == .success && writable.boolValue
    }

    nonisolated static func setFilename(_ control: Control, filename: String) throws {
        let query = try queryForAction(control, "set_filename")
        try query.set(control.element, kAXValueAttribute, filename as CFString)
    }

    private nonisolated static func queryForAction(_ control: Control, _ action: String) throws -> Query {
        guard AXIsProcessTrusted() else { throw Failure.denied }
        let query = Query()
        guard control.action == action, try query.attribute(control.element, kAXEnabledAttribute) as? Bool == true else {
            throw Failure.missing(control.name)
        }
        return query
    }

    nonisolated static func controls(editorFrame: CGRect, panelFrame: CGRect, isOpen: Bool, directory: URL?,
                                    nestedFrame: CGRect? = nil, newFolderTitle: String? = nil) throws -> Scan {
        guard AXIsProcessTrusted() else { throw Failure.denied }
        let app = AXUIElementCreateApplication(getpid())
        let query = Query()
        let windows = try query.elements(app, kAXWindowsAttribute, limit: 32) ?? []
        let sheets = try windows.filter { window in
            guard let rect = try query.frame(window) else { return false }
            return abs(rect.midX - editorFrame.midX) <= 2 && abs(rect.midY - editorFrame.midY) <= 2
                && abs(rect.width - editorFrame.width) <= 2 && abs(rect.height - editorFrame.height) <= 2
        }.flatMap { try query.children($0) }.filter { try query.attribute($0, kAXRoleAttribute) as? String == kAXSheetRole }
        guard sheets.count == 1, let sheet = sheets.first else { return Scan(controls: [], fileWarning: nil) }
        if let nestedFrame {
            let nested = try query.children(sheet).filter { try query.attribute($0, kAXRoleAttribute) as? String == kAXSheetRole }
            guard nested.count == 1, let dialog = nested.first else { return Scan(controls: [], fileWarning: nil) }
            if let newFolderTitle {
                let folder = try newFolderControls(dialog, frame: nestedFrame, title: newFolderTitle, query: query)
                if !folder.controls.isEmpty { return folder }
            }
            guard !isOpen else { return Scan(controls: [], fileWarning: nil) }
            return try saveConfirmationControls(dialog, frame: nestedFrame, query: query)
        }

        var found: [Control] = []
        var fileList: AXUIElement?
        var hasViewOptions = false
        var viewChoices: [Control] = []
        var queue = try query.children(sheet)
        var cursor = 0
        while cursor < min(queue.count, 256) {
            let element = queue[cursor]
            cursor += 1
            let role = try query.attribute(element, kAXRoleAttribute) as? String
            switch role {
            case kAXButtonRole, kAXDisclosureTriangleRole:
                let isDisclosure = role == kAXDisclosureTriangleRole
                if isDisclosure, try query.attribute(element, kAXIdentifierAttribute) as? String != "NS_OPEN_SAVE_DISCLOSURE_TRIANGLE" { continue }
                let titleAttribute = isDisclosure ? kAXDescriptionAttribute : kAXTitleAttribute
                guard let title = try query.attribute(element, titleAttribute) as? String, !title.isEmpty,
                      let frame = try query.visibleEnabledFrame(element, in: panelFrame),
                      try query.supportsPress(element) else { continue }
                let kind: Control.Kind
                if isDisclosure {
                    kind = .press(role: "disclosure")
                } else {
                    switch try query.attribute(element, kAXIdentifierAttribute) as? String {
                    case "NewFolderButton": kind = .newFolderButton
                    case "OKButton" where !isOpen: kind = .saveButton
                    default: kind = .press(role: "button")
                    }
                }
                found.append(Control(title: title, screenFrame: frame, element: element, kind: kind))
            case kAXMenuButtonRole:
                guard try query.attribute(element, kAXIdentifierAttribute) as? String == "View Options",
                      let frame = try query.visibleEnabledFrame(element, in: panelFrame),
                      try query.supportsPress(element) else { continue }
                hasViewOptions = true
                found.append(Control(title: "View Options", screenFrame: frame, element: element, kind: .viewOptions))
                if let menu = try query.viewMenu(in: element) {
                    viewChoices = try query.viewChoices(in: menu, button: element)
                }
            case kAXPopUpButtonRole:
                guard let directory, directory.path != "/",
                      try query.attribute(element, kAXIdentifierAttribute) as? String == "where popup",
                      let frame = try query.visibleEnabledFrame(element, in: panelFrame) else { continue }
                found.append(Control(title: "Parent folder", screenFrame: frame, element: element,
                                     kind: .parentFolder(directory.deletingLastPathComponent())))
            case kAXTextFieldRole where !isOpen:
                guard try query.attribute(element, kAXIdentifierAttribute) as? String == "saveAsNameTextField",
                      let frame = try query.visibleEnabledFrame(element, in: panelFrame) else { continue }
                found.append(Control(title: "filename", screenFrame: frame, element: element, kind: .filename))
            case kAXOutlineRole, kAXTableRole:
                if try query.attribute(element, kAXIdentifierAttribute) as? String == "ListView" { fileList = element }
            case kAXGroupRole, kAXSplitGroupRole, kAXScrollAreaRole, nil:
                queue.append(contentsOf: try query.children(element, limit: 256 - queue.count))
            default:
                break
            }
        }
        var fileWarning: String?
        if !viewChoices.isEmpty {
            found = viewChoices
        } else if let fileList {
            do {
                found.append(contentsOf: try Query().fileEntries(in: fileList, panelFrame: panelFrame, isOpen: isOpen))
                found.append(contentsOf: try Query().filePages(in: fileList, panelFrame: panelFrame))
            } catch {
                fileWarning = "Could not list native file entries: \(error)"
            }
        } else if hasViewOptions {
            fileWarning = "Named files and folders require List view. Activate View Options, re-list, then activate the List menu item."
        }
        // Never guess which native control to use when two share a name.
        let counts = Dictionary(found.map { ($0.name, 1) }, uniquingKeysWith: +)
        return Scan(controls: found.filter { counts[$0.name] == 1 }, fileWarning: fileWarning)
    }

    private nonisolated static func newFolderControls(_ dialog: AXUIElement, frame: CGRect, title: String, query: Query) throws -> Scan {
        var field: Control?
        var buttons: [Control] = []
        var buttonNames: Set<String> = []
        var headingMatches = false
        for element in try query.children(dialog, limit: 16) {
            guard let bounds = try query.frame(element), frame.contains(CGPoint(x: bounds.midX, y: bounds.midY)) else { continue }
            let enabled = try query.attribute(element, kAXEnabledAttribute) as? Bool == true
            switch try query.attribute(element, kAXRoleAttribute) as? String {
            case kAXStaticTextRole:
                if try query.attribute(element, kAXValueAttribute) as? String == title { headingMatches = true }
            case kAXTextFieldRole where try supportsWritingName(element, query: query):
                guard field == nil else { return Scan(controls: [], fileWarning: nil) }
                if enabled { field = Control(title: "folder name", screenFrame: bounds, element: element, kind: .filename) }
            case kAXButtonRole:
                guard let title = try query.attribute(element, kAXTitleAttribute) as? String, !title.isEmpty else { continue }
                buttonNames.insert(title)
                if enabled, try query.supportsPress(element) {
                    buttons.append(Control(title: title, screenFrame: bounds, element: element, kind: .newFolderConfirmation))
                }
            default:
                break
            }
        }
        guard headingMatches, let field, buttonNames.count == 2 else {
            return Scan(controls: [], fileWarning: nil)
        }
        return Scan(controls: [field] + buttons, fileWarning: nil)
    }

    /// AppKit's native two-button warning above Save As. Use its visible titles and prompt, never a default press.
    private nonisolated static func saveConfirmationControls(_ dialog: AXUIElement, frame: CGRect, query: Query) throws -> Scan {
        let empty = Scan(controls: [], fileWarning: nil)
        guard let cancel = try query.attribute(dialog, kAXCancelButtonAttribute) else { return empty }
        var buttons: [Control] = []
        var prompt: [String] = []
        var hasCancel = false
        for element in try query.children(dialog, limit: 16) {
            guard let bounds = try query.visibleEnabledFrame(element, in: frame) else { continue }
            switch try query.attribute(element, kAXRoleAttribute) as? String {
            case kAXStaticTextRole:
                if let line = try query.attribute(element, kAXValueAttribute) as? String, !line.isEmpty { prompt.append(line) }
            case kAXButtonRole:
                guard let identifier = try query.attribute(element, kAXIdentifierAttribute) as? String,
                      ["action-button-1", "action-button-2"].contains(identifier),
                      let title = try query.attribute(element, kAXTitleAttribute) as? String, !title.isEmpty,
                      try query.supportsPress(element) else { return empty }
                hasCancel = hasCancel || CFEqual(element, cancel)
                buttons.append(Control(title: title, screenFrame: bounds, element: element, kind: .saveConfirmation))
            default:
                break
            }
        }
        guard hasCancel, !prompt.isEmpty, buttons.count == 2, buttons[0].name != buttons[1].name else { return empty }
        return Scan(controls: buttons, fileWarning: nil, prompt: prompt.joined(separator: "\n"))
    }

    private struct Query: Sendable {
        let deadline = DispatchTime.now() + .seconds(4)

        nonisolated func prepare(_ element: AXUIElement) throws {
            let now = DispatchTime.now()
            guard now < deadline else { throw Failure.timeout }
            let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
            let result = AXUIElementSetMessagingTimeout(element, Float(remaining))
            guard result == .success else { throw Failure.action(result) }
        }

        nonisolated func attribute(_ element: AXUIElement, _ name: String) throws -> CFTypeRef? {
            try prepare(element)
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
            switch result {
            case .success: return value
            case .noValue, .attributeUnsupported: return nil
            case .cannotComplete: throw Failure.timeout
            default: throw Failure.action(result)
            }
        }

        nonisolated func perform(_ element: AXUIElement, _ action: String) throws {
            try prepare(element)
            let error = AXUIElementPerformAction(element, action as CFString)
            guard error == .success else { throw Failure.action(error) }
        }

        nonisolated func set(_ element: AXUIElement, _ attribute: String, _ value: CFTypeRef) throws {
            try prepare(element)
            let error = AXUIElementSetAttributeValue(element, attribute as CFString, value)
            guard error == .success else { throw Failure.action(error) }
        }

        nonisolated func supportsPress(_ element: AXUIElement) throws -> Bool {
            try prepare(element)
            var actions: CFArray?
            let result = AXUIElementCopyActionNames(element, &actions)
            if result == .cannotComplete { throw Failure.timeout }
            return result == .success && (actions as? [String])?.contains(kAXPressAction) == true
        }

        nonisolated func visibleEnabledFrame(_ element: AXUIElement, in panel: CGRect) throws -> CGRect? {
            guard try attribute(element, kAXEnabledAttribute) as? Bool == true,
                  let frame = try frame(element), panel.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return nil }
            return frame
        }

        nonisolated func viewMenu(in button: AXUIElement) throws -> AXUIElement? {
            try children(button, limit: 4).first { try attribute($0, kAXRoleAttribute) as? String == kAXMenuRole }
        }

        nonisolated func viewChoices(in menu: AXUIElement, button: AXUIElement) throws -> [Control] {
            let identifiers = ["cmdViewAsIcons:", "cmdViewAsList:", "cmdViewAsColumns:"]
            return try children(menu, limit: 16).compactMap { item in
                guard let identifier = try attribute(item, kAXIdentifierAttribute) as? String, identifiers.contains(identifier),
                      try attribute(item, kAXEnabledAttribute) as? Bool == true,
                      let title = try attribute(item, kAXTitleAttribute) as? String,
                      let frame = try frame(item) else { return nil }
                return Control(title: title, screenFrame: frame, element: item, kind: .viewChoice(menuButton: button))
            }
        }

        nonisolated func filePaging(in list: AXUIElement) throws -> (bar: AXUIElement, value: Double, step: Double, frame: CGRect)? {
            guard try attribute(list, kAXIdentifierAttribute) as? String == "ListView",
                  let parent = try attribute(list, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            let area = parent as! AXUIElement
            guard try attribute(area, kAXRoleAttribute) as? String == kAXScrollAreaRole,
                  let frame = try frame(area),
                  let bar = try children(area, limit: 8).first(where: {
                      try attribute($0, kAXRoleAttribute) as? String == kAXScrollBarRole &&
                          attribute($0, kAXOrientationAttribute) as? String == kAXVerticalOrientationValue
                  }),
                  let value = try attribute(bar, kAXValueAttribute) as? Double, (0...1).contains(value),
                  let total = try count(list, kAXRowsAttribute),
                  let visible = try count(list, kAXVisibleRowsAttribute), visible > 0 else { return nil }
            if total == visible, value == 0,
               let last = try elements(list, kAXVisibleRowsAttribute, limit: 1, index: visible - 1)?.first,
               let lastFrame = try self.frame(last), lastFrame.maxY <= frame.maxY { return nil }
            // Keep the stride inside the rows the listing can show, with overlap at the edges.
            let pageRows = max(1, min(visible, 128) - 2)
            let step = min(1, Double(pageRows) / Double(max(1, total - pageRows)))
            return (bar, value, step, frame)
        }

        nonisolated func filePages(in list: AXUIElement, panelFrame: CGRect) throws -> [Control] {
            guard let paging = try filePaging(in: list),
                  panelFrame.contains(CGPoint(x: paging.frame.midX, y: paging.frame.midY)) else { return [] }
            var controls: [Control] = []
            if paging.value > 0 {
                controls.append(Control(title: "Previous page", screenFrame: paging.frame, element: list, kind: .page(down: false)))
            }
            if paging.value < 1 {
                controls.append(Control(title: "Next page", screenFrame: paging.frame, element: list, kind: .page(down: true)))
            }
            return controls
        }

        nonisolated func count(_ element: AXUIElement, _ name: String) throws -> Int? {
            try prepare(element)
            var count = 0
            switch AXUIElementGetAttributeValueCount(element, name as CFString, &count) {
            case .success: return count
            case .noValue, .attributeUnsupported: return nil
            case .cannotComplete: throw Failure.timeout
            case let error: throw Failure.action(error)
            }
        }

        nonisolated func fileEntries(in list: AXUIElement, panelFrame: CGRect, isOpen: Bool) throws -> [Control] {
            let rows = try elements(list, kAXVisibleRowsAttribute, limit: 128) ?? children(list, limit: 128)
            var entries: [Control] = []
            for row in rows where try attribute(row, kAXRoleAttribute) as? String == kAXRowRole {
                guard let nameCell = try children(row, limit: 1).first else { continue }
                for field in try children(nameCell, limit: 8) {
                    guard let url = try attribute(field, kAXURLAttribute) as? URL, url.isFileURL,
                          url.hasDirectoryPath || isOpen,
                          let title = try attribute(field, kAXValueAttribute) as? String, !title.isEmpty,
                          let frame = try visibleEnabledFrame(field, in: panelFrame) else { continue }
                    let kind: Control.Kind = url.hasDirectoryPath ? .folder(url) : .file(url, list: list, row: row)
                    entries.append(Control(title: title, screenFrame: frame, element: field, kind: kind))
                    break
                }
            }
            return entries
        }

        nonisolated func elements(_ element: AXUIElement, _ name: String, limit: Int, index: Int = 0) throws -> [AXUIElement]? {
            guard limit > 0 else { return [] }
            try prepare(element)
            var values: CFArray?
            switch AXUIElementCopyAttributeValues(element, name as CFString, index, limit, &values) {
            case .success: return values as? [AXUIElement]
            case .noValue, .attributeUnsupported: return nil
            case .illegalArgument: return [] // AppKit rejects index zero for an empty array.
            case .cannotComplete: throw Failure.timeout
            case let error: throw Failure.action(error)
            }
        }

        nonisolated func children(_ element: AXUIElement, limit: Int = 64) throws -> [AXUIElement] {
            try elements(element, kAXChildrenAttribute, limit: limit) ?? []
        }

        nonisolated func frame(_ element: AXUIElement) throws -> CGRect? {
            guard let position = try attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
                  let bounds = try attribute(element, kAXSizeAttribute), CFGetTypeID(bounds) == AXValueGetTypeID() else { return nil }
            var origin = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(bounds as! AXValue, .cgSize, &size),
                  size.width > 0, size.height > 0 else { return nil }
            return CGRect(origin: origin, size: size)
        }
    }
}
#endif

#if DEBUG
/// The resolver run against the live window: what is on screen now, which targets a pointer reaches, and the point a named target resolves to.
extension DriverTargets {
    struct Scan {
        let targets: [DriverTarget]
        let tree: DriverAccessibility.Tree
        let bounds: CGRect
        let modals: [DriverModal]
    }

    /// What is on screen now in the editor window and every window over it (`DriverWindows`), with frames in the editor window's points.
    static func scan(_ editor: EditorNSView, in window: NSWindow) -> Scan {
        let layers = DriverWindows.layers(of: window)
        for layer in layers { layer.window.contentView?.layoutSubtreeIfNeeded() }
        let tree = DriverAccessibility.tree(of: layers, editor: window)
        let bounds = CGRect(origin: .zero, size: window.frame.size)
        let parts = AnatomyPartRecorder.shared?.frames ?? []
        let dividers = editor.dividerFramesForDriver.map { divider in
            DriverDivider(frame: windowFrame(editor.convert(divider.frame, to: nil), in: window), vertical: divider.vertical)
        }
        let targets = resolve(nodes: tree.nodes, parts: parts, bounds: bounds, dividers: dividers)
        return Scan(targets: targets, tree: tree, bounds: bounds,
                    modals: sheetModals(layers, in: window) + modals(nodes: tree.nodes, parts: parts))
    }

    /// An open alert or sheet holds the whole window under it until it closes, so every target outside it is covered.
    static func sheetModals(_ layers: [DriverLayer], in window: NSWindow) -> [DriverModal] {
        layers.filter(\.kind.isModal).map { layer in
            DriverModal(panel: DriverWindows.frame(of: layer.window, in: window),
                        description: "the open \(layer.kind.rawValue), which takes every click until it closes")
        }
    }

    /// A rect in window base coordinates (bottom-left origin) as window points with a top-left origin.
    static func windowFrame(_ rect: CGRect, in window: NSWindow) -> CGRect {
        CGRect(x: rect.minX, y: window.frame.height - rect.maxY, width: rect.width, height: rect.height)
    }

    /// The targets a pointer at their centre lands on, so every listed name is one an action can use.
    static func listed(_ scan: Scan, in window: NSWindow) -> [DriverTarget] {
        scan.targets.filter { (try? checkReachable($0, scan: scan, in: window)) != nil }
    }

    /// The target `name` names, once a pointer at its centre is known to land on it.
    static func aim(_ name: String, scan: Scan, in window: NSWindow) throws -> DriverTarget {
        let target = try find(name, in: scan.targets)
        try checkReachable(target, scan: scan, in: window)
        return target
    }

    /// Why a pointer at the target's centre would not land on it, or nil when it would.
    static func problem(_ target: DriverTarget, scan: Scan, in window: NSWindow) -> String? {
        do {
            try checkReachable(target, scan: scan, in: window)
            return nil
        } catch {
            return String(describing: error)
        }
    }

    static func checkReachable(_ target: DriverTarget, scan: Scan, in window: NSWindow) throws {
        let hit = DriverAccessibility.hit(target.center, in: window, tree: scan.tree)
        try checkReachable(target, hit: hit, nodes: scan.tree.nodes, targets: scan.targets, bounds: scan.bounds,
                           modals: scan.modals)
    }
}
#endif
