#if DEBUG && os(iOS)
import SwiftUI
import WebKit

/// Shows letters while their view is still without a width, narrower or wider than it will be, and after another
/// letter, and looks at how large each stands in the end (`testALetterOpensInItsRightSize`). 2026-12-25: a letter
/// that had just come opened far too large or too small now and then, and right the second time.
struct LetterSizeCheck: View {
    static let path = UITest.server == nil ? nil : ProcessInfo.processInfo.environment["GM_UITEST_SIZES"]

    static let plain = "<p>Hello Anna,</p><p>the meeting is on Friday at ten, in the room on the second floor as always. Please bring the papers.</p><p>Tom</p>"
    static let wide = "<table width=600 cellpadding=0 cellspacing=0><tr><td width=300 style='padding:20px'>Left column of the letter</td><td width=300><img width=280 height=100 src=\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='280' height='100'%3E%3Crect width='280' height='100' fill='teal'/%3E%3C/svg%3E\">Right column</td></tr></table>"
    static let fluid = "<style>@media(max-width:500px){.w{width:100%!important}}</style><table class=w width=640><tr><td>A letter that fits every screen, its table as wide as the screen is.</td></tr></table>"

    @State private var html = ""
    @State private var width: CGFloat?
    @State private var height: CGFloat = 60
    @State private var round = 0

    var body: some View {
        GeometryReader { g in
            ScrollView {
                if !html.isEmpty {
                    HTMLBodyView(html: html, showRemoteContent: false, height: $height)
                        .frame(width: width ?? g.size.width, height: max(height, 60))
                        .id(round)
                }
            }
        }
        .task {
            var out: [String] = []
            for (name, page) in [("plain", Self.plain), ("wide", Self.wide), ("fluid", Self.fluid)] {
                let right = await look { html = page }
                for (how, first, wait) in [("no width", 0.0, 0.05), ("no width long", 0, 0.4), ("narrow", 90, 0.05), ("narrow long", 90, 0.4), ("broad", 1000, 0.05), ("broad long", 1000, 0.4)] {
                    let got = await look { width = first; html = page; try? await Task.sleep(for: .seconds(wait)); width = nil }
                    if !Self.same(got, right) { out.append("\(name), \(how): \(got), not \(right)") }
                }
                for (other, before) in [("plain", Self.plain), ("wide", Self.wide)] where other != name {
                    let got = await look { html = before; try? await Task.sleep(for: .seconds(0.8)); html = page }
                    if !Self.same(got, right) { out.append("\(name) after \(other): \(got), not \(right)") }
                }
                out.append("\(name) is \(right)")
                // As broad as the screen at full size, and only the broad one drawn smaller where it does not fit.
                let small = name == "wide" && UIScreen.main.bounds.width < 616
                if right.contains(" at 1.00") == small { out.append("\(name): \(right), not \(small ? "smaller" : "full size")") }
            }
            try? out.joined(separator: "\n").write(toFile: Self.path ?? "", atomically: true, encoding: .utf8)
        }
    }

    /// The heights may differ by a point.
    private static func same(_ a: String, _ b: String) -> Bool {
        func parts(_ s: String) -> [Double] { s.split { !($0.isNumber || $0 == ".") }.compactMap { Double($0) } }
        let x = parts(a), y = parts(b)
        return x.count == y.count && zip(x, y).allSatisfy { abs($0 - $1) <= ($0 < 10 ? 0.02 : 1.5) }
    }

    /// The width the page was laid out for, and how large it is drawn.
    private func look(_ show: () async -> Void) async -> String {
        html = ""; width = nil; height = 60; round += 1
        try? await Task.sleep(for: .milliseconds(150))
        await show()
        // Until nothing has changed for a while; WebKit may still be starting a process for the page.
        var last = "", still = 0
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(100))
            let now = await measure()
            still = now == last && !now.contains("content 0x0") ? still + 1 : 0
            last = now
            if still >= 4 { return last }
        }
        return "does not come to rest: " + last
    }

    private func measure() async -> String {
        guard let web = Self.web(in: UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first) else { return "no page" }
        let inner = (try? await web.evaluateJavaScript("document.documentElement.clientWidth")) as? Double ?? -1
        return "\(Int(inner)) at \(String(format: "%.2f", web.scrollView.zoomScale)), view \(Int(web.bounds.width)), content \(Int(web.scrollView.contentSize.width))x\(Int(web.scrollView.contentSize.height)), height \(Int(max(height, 60)))"
    }

    private static func web(in view: UIView?) -> WKWebView? {
        guard let view else { return nil }
        return view as? WKWebView ?? view.subviews.lazy.compactMap { web(in: $0) }.first
    }
}
#endif
