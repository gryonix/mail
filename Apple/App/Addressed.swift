import Foundation

/// Whether a letter was written to the person, or to many of whom the person is one. A school sends its notices to every
/// address by itself, so the address alone tells nothing.
enum Addressed {
    /// More than this many at once are a circle, not a person.
    static let few = 4

    static func toMe(_ m: MessageHeader, text: String, audience: Audience, myNames: [String]) -> Bool {
        let first = opening(text), named = names(myNames).contains { n in first.contains { has($0, n) } }
        // What a list or a machine sends asks everybody, also when it puts the name in.
        if audience.mass { return audience.answersMe && named }
        if named || audience.answersMe { return true }
        if first.contains(where: isToMany) { return false }
        let all = (m.toAddrs + "," + m.ccAddrs).split(separator: ",").filter { !$0.allSatisfy(\.isWhitespace) }
        return all.count <= few
    }

    /// The lines a greeting may stand in.
    private static func opening(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix(">") }
            .prefix(4).map { plain(String($0.prefix(90))) }
    }

    private static func plain(_ s: String) -> String { s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased() }

    private static func names(_ all: [String]) -> Set<String> {
        Set(all.filter { !$0.contains("@") }.flatMap { plain($0).split { !$0.isLetter }.map(String.init) }.filter { $0.count > 2 })
    }

    private static func has(_ line: String, _ word: String) -> Bool { line.split { !$0.isLetter }.contains { $0 == word } }

    /// "Dear all", "Liebe Studierende", "Hallo zusammen", "Уважаемые родители": a greeting, and in it a word for many.
    private static func isToMany(_ line: String) -> Bool {
        line.range(of: greeting, options: .regularExpression) != nil && line.range(of: many, options: .regularExpression) != nil
            || line.range(of: alone, options: .regularExpression) != nil
    }

    private static let greeting = #"^(dear|hi|hello|hey|good (morning|afternoon|evening)|to all|liebe|lieber|sehr geehrte|hallo|guten (tag|morgen|abend)|moin|werte|an alle|chers?|cheres?|bonjour|bonsoir|estimad|querid|hola|buen[oa]s|cari|care|gentil|ciao|buongiorno|caros?|caras?|prezad|ola|bom dia|beste|geachte|goede|kara|hej|god|bast|hei|hyva|drodzy|szanown|witam|czesc|dzien|vazen|mil[ií]|dobry|ahoj|drag[aie]|postovan|stimat|buna|kedves|tisztelt|уважаем|дорог|здравствуйте|добр|привет|всем|шановн|вельмишановн|вітаю|скъпи|здравейте|αγαπητ|καλημερα|γεια|皆|各位|大家|gerbiam|mieli|sveiki|cien|kallid|lugupeetud|tere|spostovan|a chairde)"#
    private static let many = #"\b(all(?! (of|this|that|the|right|good|well|is|set|your|my|our)\b)|everyone|everybody|team|colleagues|students?|parents|families|members|participants|class|folks|guests|customers?|ladies|alle|allerseits|zusammen|studierenden?|student(inn)?en|student\*innen|kommiliton\w*|eltern|erziehungsberechtigten?|schuler\w*|kolleg\w*|mitglieder|teilnehme\w*|mitarbeite\w*|damen und herren|familien|kund(inn)?en|gaste|leute|tous|toutes|etudiant\w*|parents|collegues|messieurs|todos|todas|estudiantes|alumn\w*|padres|familias|colegas|tutti|tutte|studenti|studentesse|genitori|colleghi|alunos|pais|allen|iedereen|studenten|ouders|collega\W?s|alla|studerande|foraldrar|kollegor|studerende|foraeldre|kolleger|kaikki|opiskelijat|vanhemmat|panstwo|studenci|rodzice|wszyscy|vsichni|studenti|rodice|kolegove|roditelji|svi|parinti|studenti|hallgatok|szulok|mindenki)\b|все[мх]?\b|студент|родител|коллег|учащи|ученик|участник|друзья|колег|батьк|учасник|учні|клієнт|клиент|φοιτητ|γονε|συναδελφ|ολου|みなさ|皆様|皆さ|各位|大家|studentai|tevai|studenti|vecaki|opilased|vanemad|starsi"#
    /// Such a line needs no greeting in front of it.
    private static let alone = #"^(to all|an alle|a tous|a todos|a tutti|всем |до всіх|to whom it may concern|undisclosed)"#

    #if DEBUG
    static func check() -> [String] {
        func letter(_ to: String) -> MessageHeader {
            MessageHeader(accountId: "a", mailbox: "INBOX", uid: 1, subject: "", fromName: "", fromAddr: "x@school.test", toAddrs: to, ccAddrs: "", replyTo: "", messageId: "", inReplyTo: "",
                          references: "", dateUnix: 0, seen: false, flagged: false, hasAttachments: false, preview: "", size: 0)
        }
        let me = "anna@school.test", circle = (1...6).map { "p\($0)@school.test" }.joined(separator: ",") + "," + me
        let all: [(String, String, Bool, Bool, Bool)] = [
            // the letter, its addresses, by a list, an answer to me, wanted
            ("Hi Anna, can you bring the tent?", me, false, false, true), ("Can you bring the tent?", me, false, false, true),
            ("Sehr geehrte Frau Keller,\nbitte senden Sie uns das Formular.", me, false, false, true),
            ("Liebe Studierende,\nbitte melden Sie sich bis Freitag an.", me, false, false, false), ("Liebe Eltern, bitte geben Sie Ihrem Kind einen Schal mit.", me, false, false, false),
            ("Hallo zusammen,\nwer kommt am Montag?", me, false, false, false), ("Dear all,\nplease fill in the survey.", me, false, false, false),
            ("Sehr geehrte Damen und Herren,\nbitte antworten Sie.", me, false, false, false), ("Уважаемые студенты!\nПросьба ответить до пятницы.", me, false, false, false),
            ("Всем привет, кто придёт?", me, false, false, false), ("Привет, ты придёшь?", me, false, false, true), ("Chers parents, merci de répondre.", me, false, false, false),
            ("Hallo Anna,\nalle warten auf dich. Kommst du?", me, false, false, true), ("Hello, did all of it arrive?", me, false, false, true),
            ("Who can help on Sunday?", circle, false, false, false), ("Anna, could you help on Sunday?", circle, false, false, true),
            ("Please rate your course.", me, true, false, false), ("Hi Anna, rate your course?", me, true, false, false),
            ("Hallo zusammen, passt Montag?", me, false, true, true), ("Anna, passt Montag?", me, true, true, true),
        ]
        return all.compactMap { text, to, mass, answers, want in
            toMe(letter(to), text: text, audience: Audience(mass: mass, answersMe: answers), myNames: ["Anna Keller"]) == want ? nil : "written to me, wanted \(want): \(text.prefix(50))"
        }
    }
    #endif
}
