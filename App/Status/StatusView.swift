import SwiftUI

/// The contents of the status indicator: symbol, text, and what is going on. The background
/// belongs to `StatusViewController`.
struct StatusView: View {
    /// At normal size.
    static let cornerRadius: CGFloat = 19

    let line: StatusLine
    /// 1 is the normal size.
    var scale: CGFloat = 1

    var body: some View {
        WidthLimit(maximum: 390 * scale) {
            HStack(spacing: 9 * scale) {
                Image(systemName: line.symbol)
                    .font(.system(size: 15 * scale, weight: .medium))
                    .foregroundStyle(symbolColor)
                    .frame(width: 20 * scale)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2 * scale) {
                    Text(verbatim: line.title)
                        .font(.system(size: 13 * scale, weight: .medium))
                    if case .progress(let fraction, let text) = line.activity {
                        HStack(spacing: 8 * scale) {
                            ProgressView(value: fraction)
                                .controlSize(.small)
                                .accessibilityHidden(true)
                            Text(verbatim: text)
                                .font(.system(size: 11 * scale))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let detail = line.detail {
                        Text(verbatim: detail)
                            .font(.system(size: 11 * scale))
                            .foregroundStyle(.secondary)
                    }
                }
                if line.activity == .running {
                    ProgressView()
                        // The system draws it at fixed sizes only: 16 and 32 points. Enlarging the
                        // small one would blur it.
                        .controlSize(scale > 1 ? .regular : .small)
                        .scaleEffect(scale > 1 ? scale / 2 : scale)
                        .frame(width: 16 * scale, height: 16 * scale)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, 12 * scale)
            .padding(.trailing, 16 * scale)
            .padding(.vertical, 7 * scale)
            .frame(minHeight: Self.cornerRadius * 2 * scale)
        }
        .accessibilityElement(children: .combine)
    }

    private var symbolColor: Color {
        switch line.tone {
        case .neutral: .primary
        case .recording: .red
        case .warning: .orange
        }
    }
}

/// Gives a view the width it wants, but not more than `maximum`. Longer text wraps.
private struct WidthLimit: Layout {
    var maximum: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews[0].sizeThatFits(.unspecified)
        guard size.width > maximum else { return size }
        return subviews[0].sizeThatFits(ProposedViewSize(width: maximum, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
