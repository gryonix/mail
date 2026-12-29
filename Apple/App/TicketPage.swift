import CoreImage
import SwiftUI

extension WalletTicket {
    struct Field: Hashable { var label: String, value: String }

    /// What is read at the door.
    struct Code: Hashable {
        var message: String, format: String, encoding: String, below: String

        /// Nil for a format there is no way to draw.
        var image: CGImage? {
            let filter: CIFilter? = switch format {
            case "PKBarcodeFormatQR": CIFilter(name: "CIQRCodeGenerator", parameters: ["inputCorrectionLevel": "M"])
            case "PKBarcodeFormatPDF417": CIFilter(name: "CIPDF417BarcodeGenerator")
            case "PKBarcodeFormatAztec": CIFilter(name: "CIAztecCodeGenerator")
            case "PKBarcodeFormatCode128": CIFilter(name: "CICode128BarcodeGenerator")
            default: nil
            }
            let coding = CFStringConvertIANACharSetNameToEncoding(encoding as CFString)
            let known = coding == kCFStringEncodingInvalidId ? String.Encoding.isoLatin1 : String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(coding))
            guard let filter, !message.isEmpty, let data = message.data(using: known) ?? message.data(using: .utf8) else { return nil }
            filter.setValue(data, forKey: "inputMessage")
            guard let made = filter.outputImage, !made.extent.isEmpty else { return nil }
            // Whole pixels, large enough for any screen: a blurred edge is harder to read.
            let size = max(1, (900 / max(made.extent.width, made.extent.height)).rounded(.down))
            let large = made.transformed(by: CGAffineTransform(scaleX: size, y: size))
            return CIContext(options: [.useSoftwareRenderer: false]).createCGImage(large, from: large.extent)
        }

        static func read(_ pass: [String: Any]) -> Code? {
            let all = (pass["barcodes"] as? [[String: Any]] ?? []) + [pass["barcode"] as? [String: Any]].compactMap { $0 }
            return all.lazy.compactMap { b -> Code? in
                guard let message = b["message"] as? String, let format = b["format"] as? String else { return nil }
                return Code(message: message, format: format, encoding: b["messageEncoding"] as? String ?? "iso-8859-1", below: b["altText"] as? String ?? "")
            }.first
        }
    }
}

/// Tickets where there is no Wallet to open them in (an iPad), or that Wallet does not take: the code for the door, large and on white, and everything the ticket says.
struct TicketPage: View {
    let tickets: [WalletTicket]
    @State var shown: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            pages
                .navigationTitle(tickets.count > 1 ? "\(at + 1) / \(tickets.count)" : "")
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .cancel) { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Закрыть")
                    }
                    #if os(macOS)
                    if tickets.count > 1 {
                        ToolbarItemGroup(placement: .primaryAction) {
                            Button { shown = tickets[at - 1].id } label: { Image(systemName: "chevron.left") }.disabled(at == 0).accessibilityLabel("Назад")
                            Button { shown = tickets[at + 1].id } label: { Image(systemName: "chevron.right") }.disabled(at == tickets.count - 1).accessibilityLabel("Вперёд")
                        }
                    }
                    #endif
                }
        }
        #if os(macOS)
        .frame(width: 460, height: 640)
        #else
        .modifier(BrightScreen())
        // On an iPad tall enough for the whole ticket.
        .presentationSizing(.page)
        #endif
    }

    private var at: Int { tickets.firstIndex { $0.id == shown } ?? 0 }

    @ViewBuilder private var pages: some View {
        #if os(iOS)
        if tickets.count > 1 {
            TabView(selection: $shown) { ForEach(tickets) { one($0).tag($0.id) } }
                .tabViewStyle(.page(indexDisplayMode: .always))
                .indexViewStyle(.page(backgroundDisplayMode: .always))
        } else if let t = tickets.first { one(t) }
        #else
        if tickets.indices.contains(at) { one(tickets[at]).id(shown) }
        #endif
    }

    private func one(_ t: WalletTicket) -> some View {
        Form {
            Section {
                VStack(spacing: 6) {
                    if !t.organization.isEmpty { Text(t.organization).font(.subheadline).foregroundStyle(.secondary) }
                    Text(t.title).font(.title2.weight(.bold))
                    if let start = t.start {
                        Text(start, format: .dateTime.weekday(.wide).day().month(.wide).year().hour().minute()).font(.callout)
                    }
                    if !t.place.isEmpty { Text(t.place).font(.callout).foregroundStyle(.secondary) }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            if let code = t.code, let image = code.image {
                Section {
                    VStack(spacing: 10) {
                        Image(decorative: image, scale: 1).resizable().interpolation(.none).scaledToFit()
                            .frame(maxWidth: 270, maxHeight: 270)
                        if !code.below.isEmpty { Text(code.below).font(.footnote.monospaced()).foregroundStyle(.black).textSelection(.enabled) }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity)
                    .background(.white, in: RoundedRectangle(cornerRadius: 16))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Код билета")
                }
                // White right up to its edge, in the dark look too: that is what a reader needs.
                .listRowBackground(Color.white)
                .listRowInsets(EdgeInsets())
            }
            if !t.fields.isEmpty {
                Section {
                    ForEach(t.fields, id: \.self) { f in
                        LabeledContent(f.label) { Text(f.value).textSelection(.enabled) }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

#if os(iOS)
/// A code is read from a bright screen: turned up while the ticket is open, and back as it was after it.
private struct BrightScreen: ViewModifier {
    @State private var before: CGFloat?
    @Environment(\.scenePhase) private var phase

    private var screen: UIScreen? { UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen }

    func body(content: Content) -> some View {
        content
            .onAppear(perform: up)
            .onDisappear(perform: back)
            .onChange(of: phase) { _, now in if now == .active { up() } else { back() } }
    }

    private func up() {
        guard before == nil, let screen else { return }
        before = screen.brightness
        screen.brightness = 1
    }

    private func back() {
        if let before { screen?.brightness = before }
        before = nil
    }
}
#endif
