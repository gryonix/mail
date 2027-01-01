import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
import UIKit

/// "Share" in another app: into a new letter or into a note. Nothing is sent here; the app takes what was shared.
final class ShareController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let model = ShareModel(extensionContext) { [weak self] in await self?.openApp() ?? false }
        let page = UIHostingController(rootView: SharePage(model: model))
        addChild(page)
        page.view.frame = view.bounds
        page.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(page.view)
        page.didMove(toParent: self)
    }

    /// Whether the app came up. Where the system does not let an extension open it, the page says what to do.
    private func openApp() async -> Bool {
        if let scene = view.window?.windowScene, await scene.open(ShareBox.link, options: nil) { return true }
        #if GM_OPEN
        var next: UIResponder? = self
        while let r = next {
            if let app = r as? UIApplication {
                return await withCheckedContinuation { done in app.open(ShareBox.link, options: [:]) { done.resume(returning: $0) } }
            }
            next = r.next
        }
        #endif
        return false
    }
}
#else
import AppKit

final class ShareController: NSViewController {
    override func loadView() {
        let model = ShareModel(extensionContext) { NSWorkspace.shared.open(ShareBox.link) }
        view = NSHostingView(rootView: SharePage(model: model).frame(width: 380, height: 300))
        preferredContentSize = NSSize(width: 380, height: 300)
    }
}
#endif

@MainActor @Observable
final class ShareModel {
    enum Phase: Equatable { case choosing, busy, ready, noted, failed }
    private(set) var phase = Phase.choosing
    let count: Int
    @ObservationIgnored private let context: NSExtensionContext?
    @ObservationIgnored private let openApp: () async -> Bool
    @ObservationIgnored private var items: [NSExtensionItem] { context?.inputItems.compactMap { $0 as? NSExtensionItem } ?? [] }

    init(_ context: NSExtensionContext?, openApp: @escaping () async -> Bool) {
        (self.context, self.openApp) = (context, openApp)
        count = (context?.inputItems as? [NSExtensionItem])?.reduce(0) { $0 + ($1.attachments?.count ?? 0) } ?? 0
    }

    func cancel() { context?.cancelRequest(withError: CocoaError(.userCancelled)) }
    func finish() { context?.completeRequest(returningItems: nil) }

    func take(_ goal: SharedParcel.Goal) async {
        phase = .busy
        do {
            let dir = try ShareBox.open()
            var parcel = SharedParcel(goal: goal)
            for item in items {
                if parcel.subject.isEmpty, let title = item.attributedTitle?.string { parcel.subject = title }
                for p in item.attachments ?? [] { try await add(p, to: &parcel, in: dir) }
                if parcel.text.isEmpty, parcel.files.isEmpty, let words = item.attributedContentText?.string, !parcel.links.contains(words) {
                    // Safari says the title of the page here.
                    if parcel.links.isEmpty { parcel.text = words } else if parcel.subject.isEmpty { parcel.subject = words }
                }
            }
            guard !(parcel.text.isEmpty && parcel.links.isEmpty && parcel.files.isEmpty) else {
                try? FileManager.default.removeItem(at: dir)
                phase = .failed
                return
            }
            try ShareBox.close(dir, parcel)
            // A note is simply there when the app is opened next; a letter wants to be finished now.
            if goal == .note { phase = .noted; try? await Task.sleep(for: .seconds(1)); finish() }
            else if await openApp() { finish() } else { phase = .ready }
        } catch {
            phase = .failed
        }
    }

    private func add(_ p: NSItemProvider, to parcel: inout SharedParcel, in dir: URL) async throws {
        let types = p.registeredTypeIdentifiers.compactMap(UTType.init)
        // A link; the address of a file is the file.
        if types.contains(where: { $0.conforms(to: .url) && !$0.conforms(to: .fileURL) }), !types.contains(where: { $0.conforms(to: .image) || $0.conforms(to: .movie) }) {
            if let url = await load(p, URL.self), !url.isFileURL { parcel.links.append(url.absoluteString); return }
        }
        if types.allSatisfy({ $0.conforms(to: .text) }), p.suggestedName == nil, let text = await load(p, NSString.self) as String? {
            parcel.text += (parcel.text.isEmpty ? "" : "\n") + text
            return
        }
        // Photos has a picture in several forms: the one everybody can open.
        let kinds = types.filter { $0.conforms(to: .data) && !$0.conforms(to: .url) }
        guard let type = kinds.first(where: { $0 == .jpeg }) ?? kinds.first ?? types.first(where: { $0.conforms(to: .fileURL) }) else { return }
        let stored = "\(parcel.files.count)", to = dir.appending(path: stored)
        guard let name = await copy(p, type, to: to) else { throw CocoaError(.fileReadUnknown) }
        let ext = (name as NSString).pathExtension
        parcel.files.append(.init(name: name, stored: stored, type: (UTType(filenameExtension: ext) ?? type).preferredMIMEType ?? "application/octet-stream"))
    }

    private func load<T: _ObjectiveCBridgeable>(_ p: NSItemProvider, _ kind: T.Type) async -> T? where T._ObjectiveCType: NSItemProviderReading {
        await withCheckedContinuation { done in _ = p.loadObject(ofClass: kind) { value, _ in done.resume(returning: value) } }
    }

    private func load(_ p: NSItemProvider, _ kind: NSString.Type) async -> String? {
        await withCheckedContinuation { done in _ = p.loadObject(ofClass: kind) { value, _ in done.resume(returning: value as? String) } }
    }

    /// The file is only there until the closure ends. Its name; nil when it could not be read.
    private func copy(_ p: NSItemProvider, _ type: UTType, to: URL) async -> String? {
        let suggested = p.suggestedName
        if type.conforms(to: .fileURL) {
            guard let url = await load(p, URL.self) else { return nil }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return (try? FileManager.default.copyItem(at: url, to: to)) == nil ? nil : url.lastPathComponent
        }
        return await withCheckedContinuation { done in
            _ = p.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                guard let url, (try? FileManager.default.copyItem(at: url, to: to)) != nil else { return done.resume(returning: nil) }
                let ext = url.pathExtension.isEmpty ? type.preferredFilenameExtension ?? "" : url.pathExtension
                let name = suggested.map { ($0 as NSString).pathExtension.lowercased() == ext.lowercased() || ext.isEmpty ? $0 : $0 + "." + ext } ?? url.lastPathComponent
                done.resume(returning: name)
            }
        }
    }
}

struct SharePage: View {
    let model: ShareModel

    var body: some View {
        NavigationStack {
            Group {
                switch model.phase {
                case .choosing:
                    Form {
                        Section {
                            choice("Новое письмо", "square.and.pencil", .letter)
                            choice("Новая заметка", "note.text.badge.plus", .note)
                        } footer: { if model.count > 1 { Text("Вложений: \(model.count)") } }
                    }
                    .formStyle(.grouped)
                case .busy: ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
                case .ready: said("Письмо готово", "envelope", "Откройте приложение: письмо ждёт там.")
                case .noted: said("Заметка сохранена", "checkmark.circle", nil)
                case .failed: said("Не получилось", "exclamationmark.triangle", "Этим поделиться не удалось.")
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "")
            .toolbar {
                if model.phase == .choosing { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { model.cancel() } } }
                if model.phase == .ready || model.phase == .failed { ToolbarItem(placement: .confirmationAction) { Button("Готово") { model.finish() } } }
            }
        }
    }

    private func choice(_ title: LocalizedStringKey, _ symbol: String, _ goal: SharedParcel.Goal) -> some View {
        Button { Task { await model.take(goal) } } label: { Label(title, systemImage: symbol).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }
            #if os(macOS)
            .buttonStyle(.plain)
            #endif
            .accessibilityIdentifier("share." + goal.rawValue)
    }

    private func said(_ title: LocalizedStringKey, _ symbol: String, _ more: LocalizedStringKey?) -> some View {
        ContentUnavailableView { Label(title, systemImage: symbol) } description: { if let more { Text(more) } }
    }
}
