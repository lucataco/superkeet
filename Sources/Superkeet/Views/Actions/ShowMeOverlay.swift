import AppKit
import SwiftUI

/// Each panel covers only its ring. It never takes focus or receives a click.
@MainActor
final class ShowMeOverlay {
    private var panels: [NSPanel] = []

    var frames: [CGRect] { panels.map(\.frame) }

    func update(_ controls: [ShowMeControl]) {
        guard let primary = NSScreen.screens.first else { clear(); return }
        while panels.count > controls.count { panels.removeLast().orderOut(nil) }
        for (index, control) in controls.enumerated() {
            if index == panels.count { panels.append(Self.makePanel()) }
            let panel = panels[index]
            let rect = control.frame.appKitFrame(primaryTop: primary.frame.maxY)
            let number = controls.count > 1 ? index + 1 : nil
            let ring = ShowMeRing(number: number, enabled: control.enabled)
            if let hosting = panel.contentView as? NSHostingView<ShowMeRing> {
                if hosting.rootView != ring { hosting.rootView = ring }
            } else {
                panel.contentView = NSHostingView(rootView: ring)
            }
            panel.setFrame(rect.insetBy(dx: -18, dy: -18).integral, display: true)
            panel.orderFrontRegardless()
        }
    }

    func clear() {
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
    }

    static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        panel.setAccessibilityElement(false)
        return panel
    }
}

struct ShowMeRing: View, Equatable {
    let number: Int?
    let enabled: Bool

    var body: some View {
        let color: Color = enabled ? .blue : .orange
        let ring = RoundedRectangle(cornerRadius: 8, style: .continuous)
        ring.fill(color.opacity(0.08))
            .overlay(ring.stroke(.white, lineWidth: 6))
            .overlay(ring.stroke(color, lineWidth: 3))
            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
            .overlay(alignment: .topLeading) {
                if let number {
                    Text("\(number)")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(color, in: Circle())
                        .overlay(Circle().stroke(.white, lineWidth: 1.5))
                        .offset(x: -10, y: -10)
                }
            }
            .padding(13)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
