import SwiftUI
import CrewUpCore

/// The staged pre-flight environment checklist shown during setup — a rail of
/// system checks (prohibited apps, screen sharing, displays, VM, virtual
/// camera/mic, Bluetooth) each resolving to pass / warn / blocked. Purely a
/// rendering of `[PreflightCheck]`; all evaluation lives in `PreflightEvaluator`.
struct PreflightWizardView: View {
    let checks: [PreflightCheck]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(checks.enumerated()), id: \.element.id) { index, check in
                PreflightRow(check: check, isLast: index == checks.count - 1)
            }
        }
    }
}

private struct PreflightRow: View {
    let check: PreflightCheck
    let isLast: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // Status node + connecting rail, evoking CodeTantra's staged checklist.
            VStack(spacing: 0) {
                Image(systemName: glyph)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 22, height: 20)
                if !isLast {
                    Rectangle()
                        .fill(Color(NSColor.separatorColor))
                        .frame(width: 1)
                        .frame(maxHeight: .infinity)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(check.title).font(.callout)
                    Spacer()
                    Text(statusLabel)
                        .font(.caption)
                        .foregroundStyle(check.status == .pass ? Color.secondary : tint)
                }
                if check.status != .pass, let detail = check.detail {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, isLast ? 0 : 10)
        }
        .padding(.horizontal, 14)
        .padding(.top, 9)
    }

    private var glyph: String {
        switch check.status {
        case .pass:    return "checkmark.circle.fill"
        case .warn:    return "exclamationmark.triangle.fill"
        case .blocked: return "xmark.octagon.fill"
        }
    }

    private var tint: Color {
        switch check.status {
        case .pass:    return .green
        case .warn:    return .orange
        case .blocked: return .red
        }
    }

    private var statusLabel: String {
        switch check.status {
        case .pass:    return "OK"
        case .warn:    return "Fix recommended"
        case .blocked: return "Must resolve"
        }
    }
}
