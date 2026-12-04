import AppKit
import SwiftUI
import ApplicationServices

@MainActor
final class OnboardingState: ObservableObject {
    @Published var accessibility = AXIsProcessTrusted()
    @Published var automation = false
    /// Close by itself once both are allowed, but only if one was missing when the window opened.
    var closeWhenDone = false
}

@MainActor
final class OnboardingController {
    let state = OnboardingState()
    private var window: NSWindow?

    func show() {
        refreshAutomation()
        if window == nil {
            let view = OnboardingView(state: state, close: { [weak self] in self?.window?.close() },
                                      requestAutomation: { [weak self] in self?.requestAutomation() })
            let host = NSHostingView(rootView: view)
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 420),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false
            // Open on the desktop in use, even over an app in full screen.
            w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            w.backgroundColor = .black
            w.appearance = NSAppearance(named: .darkAqua)
            w.contentView = host
            w.setContentSize(host.fittingSize)
            w.center()
            window = w
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    private func refreshAutomation() {
        Permissions.checkAutomation { [weak self] granted in
            guard let s = self?.state else { return }
            s.closeWhenDone = !(s.accessibility && granted)
            s.automation = granted
        }
    }

    private func requestAutomation() {
        Permissions.checkAutomation(ask: true) { [weak self] granted in
            self?.state.automation = granted
            if !granted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

/// Just the mark and the two permission buttons, white on black.
struct OnboardingView: View {
    @ObservedObject var state: OnboardingState
    let close: () -> Void
    let requestAutomation: () -> Void

    var body: some View {
        VStack(spacing: 44) {
            OrbitMark()
                .frame(width: 220, height: 180)
            VStack(spacing: 12) {
                PermissionButton(title: "Accessibility", granted: state.accessibility,
                                 action: Permissions.requestAccessibility)
                PermissionButton(title: "Finder", granted: state.automation, action: requestAutomation)
            }
        }
        .padding(.top, 64)
        .padding(.bottom, 48)
        .frame(width: 420)
        .background(Color.black)
        .environment(\.colorScheme, .dark)
        // Once both are granted, the window has done its job.
        .onChange(of: state.accessibility && state.automation) { _, done in
            if done && state.closeWhenDone { DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { close() } }
        }
    }
}

struct PermissionButton: View {
    let title: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed")
                    .contentTransition(.symbolEffect(.replace))
                Text(title)
            }
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 220)
            .padding(.vertical, 4)
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .disabled(granted)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: granted)
    }
}
