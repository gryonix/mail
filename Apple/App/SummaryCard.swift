import SwiftUI

/// The summary, as Apple Mail shows it: a card at the top of the page that
/// glows while the model writes and then lets the text come in.
struct SummaryCard: View {
    let summary: String?
    let working: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: Intelligence.symbol)
                    .foregroundStyle(Intelligence.gradient(angle: .degrees(30)))
                    .symbolEffect(.breathe, isActive: working && !Motion.reduces)
                Text("Кратко")
                    .foregroundStyle(.secondary)
            }
            .font(.footnote.weight(.semibold))
            if let summary {
                RevealText(text: summary)
                    .font(.callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("summary")
            } else {
                ShimmerLines(lines: 3)
                    .padding(.vertical, 2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .intelligenceGlow(working, cornerRadius: 14, settled: summary != nil)
    }
}
