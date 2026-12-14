import AppKit
import SwiftUI

enum ToolProgress: String {
    case running = "Running"
    case finished = "Finished"
    case failed = "Failed"
    case stopped = "Stopped"
}

extension ChatMessage {
    var progress: ToolProgress {
        switch toolStatus {
        case "inProgress": .running
        case "failed": .failed
        case "declined", "interrupted", "cancelled", "disconnected": .stopped
        default: .finished
        }
    }
}

/// A mixed group can still be running after another call failed.
struct ToolSummary {
    let progress: ToolProgress
    let kind: ToolKind
    let counts: String?

    init(_ calls: [ChatMessage]) {
        var totals: [ToolProgress: Int] = [:]
        var first: [ToolProgress: ToolKind] = [:]
        for call in calls {
            let state = call.progress
            totals[state, default: 0] += 1
            if first[state] == nil { first[state] = call.toolKind }
        }
        let priority: [ToolProgress] = [.running, .failed, .stopped, .finished]
        let leading = priority.first { first[$0] != nil } ?? .finished
        progress = leading
        kind = first[leading] ?? .other
        if leading != .finished && calls.count > 1 {
            counts = priority.compactMap { status in
                totals[status].map { "\($0) \(status.rawValue.lowercased())" }
            }.joined(separator: " · ")
        } else {
            counts = nil
        }
    }
}

struct ToolIndicator: View {
    @Environment(\.desktopMotion) private var motion
    let progress: ToolProgress
    let side: CGFloat

    var body: some View {
        if progress == .running {
            if motion == nil {
                Circle().trim(from: 0.1, to: 0.9).stroke(PanelColor.accent, lineWidth: 1.5)
                    .frame(width: side + 6, height: side + 6)
            } else {
                ToolSpinner().frame(width: side + 8, height: side + 8)
            }
        } else {
            let symbol = switch progress {
            case .finished: "checkmark"
            case .failed: "xmark"
            default: "minus"
            }
            Image(systemName: symbol).font(.system(size: 7, weight: .bold))
                .foregroundStyle(progress == .failed ? Color.red : PanelColor.secondaryInk)
                .frame(width: 9, height: 9)
                .background(PanelColor.canvas, in: Circle())
                .offset(x: side * 0.5, y: side * 0.38)
        }
    }
}

/// Rotate only the ring in Core Animation, leaving the tool glyph and transcript at rest.
private struct ToolSpinner: NSViewRepresentable {
    func makeNSView(context: Context) -> Ring {
        let view = Ring()
        view.wantsLayer = true
        let ring = view.ring
        view.layer?.addSublayer(ring)
        ring.fillColor = nil
        ring.lineWidth = 1.5
        ring.lineCap = .round
        ring.strokeEnd = 0.7
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = -2 * Double.pi
        ring.add(LayerMotion.repeating(turn, period: 1.2, on: ring), forKey: "toolRotation")
        return view
    }

    func updateNSView(_ view: Ring, context: Context) {
        view.ring.strokeColor = PanelColor.accent.resolve(in: context.environment).cgColor
    }

    final class Ring: NSView {
        let ring = CAShapeLayer()

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            ring.bounds = bounds
            ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
            ring.path = CGPath(ellipseIn: bounds.insetBy(dx: 1, dy: 1), transform: nil)
        }
    }
}
