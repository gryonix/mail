#if DEBUG && os(iOS)
import SwiftUI

/// Developer check of the AI look (GM_AI_TEST=1): the summary card while it
/// works and when its text comes in, and the translation strip's states.
struct IntelligenceTestView: View {
    @State private var working = true
    @State private var summary: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Писем в переписке: 1").font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    Button {} label: {
                        Label("Кратко", systemImage: "text.line.3.summary").font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.glass).controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "apple.intelligence")
                            .foregroundStyle(Intelligence.gradient(angle: .degrees(30)))
                            .symbolEffect(.breathe, isActive: working)
                        Text("Кратко").foregroundStyle(.secondary)
                    }
                    .font(.footnote.weight(.semibold))
                    if let summary {
                        RevealText(text: summary).font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ShimmerLines(lines: 3).padding(.vertical, 2)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .intelligenceGlow(working, cornerRadius: 14, settled: summary != nil)

                strip(glow: true) {
                    Image(systemName: "translate").foregroundStyle(Intelligence.gradient(angle: .degrees(30)))
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Перевожу…")
                        Capsule().fill(LinearGradient(colors: Intelligence.colors, startPoint: .leading, endPoint: .trailing))
                            .frame(width: 70, height: 4)
                    }
                    Spacer()
                    Button("Оригинал") {}.buttonStyle(.glass).controlSize(.small)
                }
                strip(settled: true) {
                    Image(systemName: "apple.intelligence").foregroundStyle(Intelligence.gradient(angle: .degrees(30)))
                    Text("Переведено ИИ (Apple)")
                    Spacer()
                    Button("Оригинал") {}.buttonStyle(.glass).controlSize(.small)
                }
                strip {
                    Image(systemName: "translate").foregroundStyle(Intelligence.gradient(angle: .degrees(30)))
                    Text("Письмо на языке: немецкий")
                    Spacer()
                    Button("Перевести") {}.buttonStyle(.glass).controlSize(.small)
                }
            }
            .padding(16)
        }
        .task {
            try? await Task.sleep(for: .seconds(3))
            withAnimation(.smooth) {
                working = false
                summary = "С 1 января 2027 года налоговые решения приходят в ELSTER; бумажную почту можно запросить отдельно."
            }
        }
    }

    private func strip<C: View>(glow: Bool = false, settled: Bool = false, @ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: 10) { c() }
            .font(.footnote)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .intelligenceGlow(glow, cornerRadius: 14, settled: settled)
    }
}
#endif
