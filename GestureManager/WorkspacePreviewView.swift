import SwiftUI
import Cocoa
internal import UniformTypeIdentifiers

struct WorkspacePreviewView: View {
    @ObservedObject var previewManager: PreviewManager

    private struct WorkspaceWindowGroup: Identifiable {
        let workspace: String
        let windows: [AeroWindow]
        var id: String { workspace }
    }

    /// App switcher windows grouped by their workspace, in workspace order.
    private var windowGroups: [WorkspaceWindowGroup] {
        let grouped = Dictionary(grouping: previewManager.openWindows) { $0.workspace }
        return WorkspaceOrder.sorted(Array(grouped.keys)).map {
            WorkspaceWindowGroup(workspace: $0, windows: grouped[$0] ?? [])
        }
    }

    private var computedWorkspaceHeight: CGFloat {
        let maxAppCount = previewManager.workspaceApps.values.map { $0.count }.max() ?? 0
        let safeAppCount = CGFloat(max(maxAppCount, 1))
        
        // (Count * 64) + ((Count - 1) * 12) + 32
        return (safeAppCount * 64) + ((safeAppCount - 1) * 12) + 32
    }

    var body: some View {
        VStack(spacing: 0) {
            if previewManager.windowSwitcherMode {
                // APP SWITCHER - one container per workspace, in workspace order
                HStack(alignment: .top, spacing: 16) {
                    ForEach(windowGroups) { group in
                        let containsSelection = group.windows.contains {
                            $0.windowID == previewManager.selectedWindowID
                        }

                        VStack(spacing: 10) {
                            Text(group.workspace)
                                .font(.system(size: 20, weight: .black))
                                .foregroundColor(containsSelection ? Color(nsColor: .headerTextColor) : Color(nsColor: .secondaryLabelColor))
                                .shadow(color: Color.black.opacity(containsSelection ? 0.2 : 0.1), radius: containsSelection ? 4 : 2, x: 0, y: 1)
                                .frame(maxWidth: .infinity)

                            HStack(alignment: .center, spacing: 12) {
                                ForEach(group.windows, id: \.windowID) { win in
                                    WindowColumn(
                                        window: win,
                                        isSelected: win.windowID == previewManager.selectedWindowID
                                    )
                                    .onTapGesture {
                                        previewManager.switchToWindow(win.windowID)
                                    }
                                }
                            }
                        }
                        .padding(.top, 16)
                        .padding(.bottom, 12)
                        .padding(.horizontal, 12)
                        .background(containsSelection ? Color(white: 0.25).opacity(0.6) : Color.clear, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
                .padding(.vertical, 20)
                .padding(.horizontal, 20)
                .background(VisualEffectBlur(material: .hudWindow, blendingMode: .withinWindow))
                .background(Color(nsColor: .windowBackgroundColor).opacity(0.3))
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                
            } else {
                let workspaces = WorkspaceOrder.sorted(Array(previewManager.workspaceApps.keys))
                let dynamicAppsHeight = computedWorkspaceHeight

                // WORKSPACE SWITCHER - same container look as the app switcher
                HStack(alignment: .top, spacing: 16) {
                    ForEach(workspaces, id: \.self) { ws in
                        let isSelected = (ws == previewManager.selectedWorkspace)

                        VStack(spacing: 10) {
                            Text(ws)
                                .font(.system(size: 20, weight: .black))
                                .foregroundColor(isSelected ? Color(nsColor: .headerTextColor) : Color(nsColor: .secondaryLabelColor))
                                // This shadow serves as a legibility safety net on extreme light backgrounds
                                .shadow(color: Color.black.opacity(isSelected ? 0.2 : 0.1), radius: isSelected ? 4 : 2, x: 0, y: 1)
                                .frame(maxWidth: .infinity)

                            VStack(spacing: 0) {
                                Spacer(minLength: 0)

                                VStack(spacing: 12) {
                                    let apps = previewManager.workspaceApps[ws] ?? []
                                    if apps.isEmpty {
                                        Circle()
                                            .fill(Color.secondary.opacity(0.15))
                                            .frame(width: 52, height: 52)
                                    } else {
                                        ForEach(Array(apps.enumerated()), id: \.offset) { _, appName in
                                            AppIconView(
                                                appName: appName,
                                                isSelected: isSelected,
                                                size: 64
                                            )
                                        }
                                    }
                                }

                                Spacer(minLength: 0)
                            }
                            .frame(height: max(dynamicAppsHeight - 32, 64))
                        }
                        .padding(.top, 16)
                        .padding(.bottom, 12)
                        .padding(.horizontal, 12)
                        .frame(width: 110)
                        .background(isSelected ? Color(white: 0.25).opacity(0.6) : Color.clear, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .scaleEffect(isSelected ? 1.04 : 1.0)
                        .onTapGesture {
                            previewManager.switchToWorkspace(ws)
                        }
                    }
                }
                .padding(.vertical, 20)
                .padding(.horizontal, 20)
                .background(VisualEffectBlur(material: .hudWindow, blendingMode: .withinWindow))
                .background(Color(nsColor: .windowBackgroundColor).opacity(0.3))
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
        .fixedSize(horizontal: true, vertical: true)
    }
}

struct WindowColumn: View {
    let window: AeroWindow
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .center, spacing: 8) {
            Spacer(minLength: 0)
            
            AppIconView(appName: window.appName, isSelected: isSelected, size: 64)
                .padding(.bottom, 4)
            
            VStack(alignment: .center, spacing: 2) {
                Text(window.appName)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(isSelected ? .white : .primary.opacity(0.9))
                    .lineLimit(1)
                    .truncationMode(.tail)
                
                Text(window.windowTitle)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(isSelected ? .white.opacity(0.8) : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(width: 90)
            
            Spacer(minLength: 0)
        }
        .padding(.vertical, 16)
        .padding(.horizontal, 10)
        .frame(width: 110, height: 170)
        .background(
            isSelected ? Color(white: 0.25).opacity(0.6) : Color.clear,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .scaleEffect(isSelected ? 1.04 : 1.0)
    }
}

struct VisualEffectBlur: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

struct AppIconView: View {
    let appName: String
    let isSelected: Bool
    let size: CGFloat
    
    var body: some View {
        Image(nsImage: fetchIcon(for: appName))
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .shadow(color: Color.black.opacity(0.15), radius: 3, y: 1)
    }
    
    private func fetchIcon(for name: String) -> NSImage {
        if let runningApp = NSWorkspace.shared.runningApplications.first(where: {
            $0.localizedName?.lowercased() == name.lowercased()
        }), let icon = runningApp.icon {
            return icon
        }
        
        let standardPaths = [
            "/Applications/\(name).app",
            "/Applications/Utilities/\(name).app",
            "\(NSHomeDirectory())/Applications/\(name).app",
            "/System/Applications/\(name).app"
        ]
        
        for path in standardPaths {
            if FileManager.default.fileExists(atPath: path) {
                return NSWorkspace.shared.icon(forFile: path)
            }
        }
        
        return NSWorkspace.shared.icon(for: .application)
    }
}
