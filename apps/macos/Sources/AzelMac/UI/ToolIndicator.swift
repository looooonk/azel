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
        let mixedResults = Set(totals.keys) == [.failed, .finished]
        let runningCommands = leading == .running && kind == .command
        if calls.count > 1 && leading != .finished && !mixedResults && !runningCommands {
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
        Group {
            switch progress {
            case .running:
                if motion == nil {
                    Circle().inset(by: 1).trim(from: 0, to: 0.7)
                        .stroke(PanelColor.secondaryInk, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                } else {
                    ToolSpinner()
                }
            case .finished: Image(systemName: "checkmark")
            case .failed: Image(systemName: "xmark")
            case .stopped: Image(systemName: "minus")
            }
        }
        .font(.system(size: 7, weight: .bold))
        .foregroundStyle(progress == .failed ? Color.red : PanelColor.secondaryInk)
        .frame(width: 9, height: 9)
        .background(PanelColor.canvas, in: Circle())
        .offset(x: side * 0.5, y: side * 0.38)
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
        view.ring.strokeColor = PanelColor.secondaryInk.resolve(in: context.environment).cgColor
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
