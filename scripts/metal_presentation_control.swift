import AppKit
import MetalKit

private func report(_ line: String) {
    FileHandle.standardOutput.write(Data("\(line)\n".utf8))
}

// Independent runner control for #4508. No Minga view, offscreen pass, deferred acquisition or readiness state.
@MainActor
final class Control: NSObject, NSApplicationDelegate, MTKViewDelegate {
    private enum Attempt: String {
        case waiting = "no-eligible-draw"
        case acquiring = "setup-failed"
        case submitted
    }

    private var window: NSWindow?
    private var queue: MTLCommandQueue?
    private var attempt = Attempt.waiting
    private var gpuStatus: MTLCommandBufferStatus?
    private var presentedTime: CFTimeInterval?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            report("CONTROL result=no-metal-device")
            exit(2)
        }
        self.queue = queue
        let rect = NSRect(x: 0, y: 0, width: 1200, height: 732)
        let view = MTKView(frame: rect, device: device)
        view.clearColor = MTLClearColor(red: 0.54, green: 0.17, blue: 0.76, alpha: 1)
        let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Standalone Metal presentation control"
        window.contentView = view
        window.center()
        self.window = window
        view.delegate = self
        window.makeKeyAndOrderFront(nil)
        let screen = String(describing: window.screen?.frame)
        report("CONTROL device=\(device.name) pid=\(getpid()) frame=\(window.frame) screen=\(screen)")
        report("CONTROL activation-ready pid=\(getpid())")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.finish() }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard attempt == .waiting, NSApp.isActive, let window, window.isVisible, window.isKeyWindow,
              window.occlusionState.contains(.visible) else { return }
        attempt = .acquiring
        view.isPaused = true
        guard let queue, let command = queue.makeCommandBuffer(),
              let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { finish() }
        encoder.endEncoding()
        attempt = .submitted

        drawable.addPresentedHandler { shown in
            let time = shown.presentedTime
            report("CONTROL callback=raw drawable=\(shown.drawableID) time=\(time)")
            Task { @MainActor in
                self.presentedTime = time
                self.finishIfSettled()
            }
        }
        command.addCompletedHandler { completed in
            let status = completed.status
            report("CONTROL gpu-raw=\(status.rawValue) uptime=\(ProcessInfo.processInfo.systemUptime)")
            Task { @MainActor in
                self.gpuStatus = status
                self.finishIfSettled()
            }
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        report("CONTROL submit pid=\(getpid()) drawable=\(drawable.drawableID) key=true visible=true active=true")
        report("CONTROL submit-uptime=\(uptime)")
        command.present(drawable)
        command.commit()
    }

    private func finishIfSettled() {
        if gpuStatus != nil && presentedTime != nil { finish() }
    }

    private func finish() -> Never {
        let gpu = switch gpuStatus {
        case .completed?: "completed"
        case .error?: "error"
        case let status?: "unexpected-\(status.rawValue)"
        case nil: attempt == .submitted ? "completion-timeout" : "not-submitted"
        }
        let presentation = presentedTime.map { $0 > 0 ? "positive" : "zero" } ?? "not-observed"
        report("CONTROL result=\(attempt.rawValue) gpu=\(gpu) main-presentation=\(presentation)")
        let key = window?.isKeyWindow == true
        let visible = window?.isVisible == true
        report("CONTROL window pid=\(getpid()) key=\(key) visible=\(visible) active=\(NSApp.isActive)")
        exit(0)
    }
}

// LaunchServices may create a second process when it cannot find the original. Only the watchdog's exact child may draw.
guard CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--supervised-metal-control" else {
    exit(0)
}

let app = NSApplication.shared
let control = Control()
app.setActivationPolicy(.regular)
app.delegate = control
withExtendedLifetime(control) { app.run() }
