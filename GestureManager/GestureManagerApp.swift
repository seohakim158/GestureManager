import SwiftUI
import Cocoa

func checkAccessibilityPermissions() {
    let options = [
        kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true
    ]
    if !AXIsProcessTrustedWithOptions(options as CFDictionary) {
        let bundleID = Bundle.main.bundleIdentifier ?? "GestureManager"
        _ = try? Process.run(
            URL(filePath: "/usr/bin/tccutil"),
            arguments: ["reset", "Accessibility", bundleID]
        )
        NSApp.terminate(nil)
    }
}

@main
struct GestureManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        MenuBarExtra {
            WindowManagerMenuView()
        } label: {
            Image(systemName: "hand.draw")
        }
        .menuBarExtraStyle(.menu)

        Settings {
            EmptyView()
        }
    }
}

struct WindowManagerMenuView: View {
    @AppStorage(WindowManagerKind.defaultsKey) private var windowManagerKind: WindowManagerKind = .aerospace

    var body: some View {
        Picker("Window Manager", selection: $windowManagerKind) {
            ForEach(WindowManagerKind.allCases) { kind in
                Text(kind.displayName).tag(kind)
            }
        }
        .pickerStyle(.inline)

        Divider()

        Button("Quit GestureManager") {
            NSApp.terminate(nil)
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var previewManager: PreviewManager!
    var previewWindow: NSPanel?
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        checkAccessibilityPermissions()
        
        previewManager = PreviewManager()
        previewManager.onShowPreview = { [weak self] in
            self?.showPreviewWindow()
        }
        previewManager.onHidePreview = { [weak self] in
            self?.hidePreviewWindow()
        }
        previewManager.start()
    }
    
    private func showPreviewWindow() {
        if previewWindow == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 0, height: 0),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .transient]
            panel.isMovableByWindowBackground = false
            panel.hasShadow = false
            panel.ignoresMouseEvents = false
            
            let hostingView = NSHostingView(rootView: WorkspacePreviewView(previewManager: previewManager))
            hostingView.sizingOptions = [.intrinsicContentSize]
            
            panel.contentView = hostingView
            previewWindow = panel
        }
        
        if let panel = previewWindow, let screen = NSScreen.main {
            panel.contentView?.layoutSubtreeIfNeeded()
            
            let targetSize = panel.contentView?.intrinsicContentSize ?? NSSize(width: 400, height: 200)
            let rawFrame = screen.frame
            let x = rawFrame.minX + (rawFrame.width - targetSize.width) / 2
            let y = rawFrame.minY + (rawFrame.height - targetSize.height) / 2.2
            
            panel.setFrame(NSRect(x: x, y: y, width: targetSize.width, height: targetSize.height), display: true, animate: false)

            // No fade: the switcher appears immediately.
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }
    }
    
    private func hidePreviewWindow() {
        // No fade: the switcher disappears immediately.
        previewWindow?.orderOut(nil)
    }
}
