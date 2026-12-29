import SwiftUI

/// A note as a page: on paper, as a PDF, as Markdown.
@MainActor
enum NotePrint {
    static func source(_ note: Note) -> LetterPrinter.Source {
        let lines = NotesStore.shared.lines(of: note)
        let html = NoteHTML.write(lines, picture: { NoteFileAccess.data($0) }, block: { line in
            guard line.kind == .drawing, let image = NoteDrawings.image(line, width: 500, dark: false), let png = png(image) else { return nil }
            return "<div><img style=\"max-width:100%\" src=\"data:image/png;base64,\(png.base64EncodedString())\"></div>"
        })
        return .note(title: note.title, html: html.replacingOccurrences(of: "<head>", with: "<head><meta name=\"viewport\" content=\"width=device-width\"><style>\(style)</style>"))
    }

    private static func png(_ image: NoteImage) -> Data? {
        #if os(iOS)
        image.pngData()
        #else
        image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:])
        #endif
    }

    private static let style = """
    body{font:14px -apple-system,sans-serif;color:#000;line-height:1.4;margin:0}h1{font-size:24px;margin:0 0 8px}h2{font-size:19px;margin:12px 0 4px}h3{font-size:16px;margin:10px 0 3px}\
    pre{font:12px ui-monospace,monospace;margin:0;white-space:pre-wrap}blockquote{margin:4px 0;padding-left:10px;border-left:3px solid #ccc;color:#555}ul,ol{margin:2px 0;padding-left:26px}\
    ul.check{list-style:none;padding-left:4px}ul ul.check,li ul.check{padding-left:24px}ul.check li::before{content:"○ ";color:#999}ul.check li.done{color:#777}ul.check li.done::before{content:"● ";color:#d9a005}\
    ul.dash{list-style:"–  "}img{max-width:100%;height:auto;border-radius:8px;margin:6px 0}img.s{max-width:36%}table{border-collapse:collapse;margin:8px 0}td{border:1px solid #bbb;padding:6px 9px;vertical-align:top}hr{border:0;border-top:1px solid #bbb}a{color:#b07c00}
    """

    static func markdown(_ note: Note) -> String { NoteMarkdown.write(NotesStore.shared.lines(of: note)) }

    /// Written when it is wanted: into the share sheet.
    struct Markdown: Transferable {
        let id: String
        static var transferRepresentation: some TransferRepresentation {
            FileRepresentation(exportedContentType: .init(filenameExtension: "md") ?? .plainText) { me in
                let (text, name) = await MainActor.run { () -> (String, String) in
                    guard let n = NotesStore.shared.notes[me.id] else { return ("", "") }
                    return (markdown(n), LetterPrinter.fileName(.note(title: n.title, html: "")))
                }
                let url = URL.temporaryDirectory.appending(path: name.replacingOccurrences(of: ".pdf", with: ".md"))
                try Data(text.utf8).write(to: url)
                return SentTransferredFile(url)
            }
        }
    }
}

/// "Export" in the menu of a note.
struct NoteExports: View {
    let note: Note

    var body: some View {
        Menu {
            Button { Task { await LetterPrinter.savePDF(NotePrint.source(note)) } } label: { Label("Экспортировать как PDF…", systemImage: "doc.richtext") }
            ShareLink(item: NotePrint.Markdown(id: note.id), preview: SharePreview(note.title)) { Label("Экспортировать как Markdown", systemImage: "arrow.down.doc") }
            Button { copy(NotePrint.markdown(note)) } label: { Label("Скопировать как Markdown", systemImage: "doc.on.doc") }
        } label: { Label("Экспортировать", systemImage: "square.and.arrow.up.on.square") }
        Button { Task { await LetterPrinter.print(NotePrint.source(note)) } } label: { Label("Напечатать…", systemImage: "printer") }
    }

    private func copy(_ s: String) {
        #if os(iOS)
        UIPasteboard.general.string = s
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        #endif
    }
}
