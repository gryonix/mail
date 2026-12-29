import Foundation

/// "You forgot the attachment": a letter that speaks of a file and carries none is asked about before it goes.
/// Only what the person wrote is looked at (not the letter being answered, nor the signature), in every
/// language of the app at once: people write in others than the one their phone speaks.
enum MissingAttachment {
    /// How a letter says that something comes with it. Each stands at the beginning of a word; the end is open,
    /// for the languages that change it. "Thanks for the attachment" is no such phrase.
    private static let phrases = [
        // English
        "i attach", "i've attached", "i have attached", "i'm attaching", "i am attaching", "we attach", "we've attached", "we have attached",
        "is attached", "are attached", "attached is", "attached are", "attached please", "attached you", "attached to this",
        "find attached", "see attached", "find the attached", "see the attached", "in the attachment", "as an attachment", "see attachment",
        "i enclose", "i've enclosed", "enclosed is", "enclosed are", "enclosed please", "enclosed you", "find enclosed",
        // Russian
        "во вложени", "прикладываю", "прикладываем", "приложил", "прикрепил", "прикрепля", "прилагаю", "прилагаем", "прилагается", "прилагаются",
        "файл в приложении", "см. вложение", "смотри вложение", "смотрите вложение", "документы прилож", "файл приложен", "файл прикреплен", "вложил файл", "вложила файл",
        // Ukrainian
        "у вкладенн", "в додатку", "у додатку", "додаю файл", "прикріпив", "прикріпила", "прикріплюю", "долучаю", "долучив", "надсилаю файл",
        // Bulgarian
        "прикачвам", "прикачил", "прикачен", "прилагам", "в прикачения",
        // German
        "im anhang", "in der anlage", "als anhang", "anbei", "angehangt", "beigefugt", "hange ich", "ich hange", "fuge ich", "beiliegend",
        // French
        "en piece jointe", "ci-joint", "ci joint", "piece jointe", "je joins", "je vous joins", "vous trouverez joint",
        // Spanish
        "adjunto", "adjunta", "te adjunt", "os adjunt", "le adjunt", "les adjunt", "en archivo adjunto",
        // Italian
        "in allegato", "allego", "ti allego", "vi allego", "alleghiamo", "allegato trov", "allegata",
        // Portuguese
        "em anexo", "segue anexo", "seguem anexos", "segue em anexo", "anexo o", "anexo a", "anexei", "junto envio", "envio em anexo",
        // Dutch
        "in de bijlage", "als bijlage", "bijgevoegd", "bijgaand", "ik voeg",
        // Polish
        "w zalaczeniu", "w zalaczniku", "zalaczam", "zalaczamy", "zalaczylem", "zalaczylam", "przesylam plik", "dolaczam",
        // Czech, Slovak
        "v priloze", "prikladam", "prikladame", "prilozil", "prilozen", "v prilohe", "zasielam prilohu", "posilam prilohu", "posielam prilohu",
        // Slovenian, Croatian
        "v priponki", "v prilogi", "prilagam", "pripenjam", "pripel sem", "pripela sem", "u privitku", "u prilogu", "prilazem", "privitku",
        // Romanian
        "in atasament", "atasat", "am atasat", "atasez", "anexez", "am anexat",
        // Hungarian
        "mellekelten", "mellekelem", "csatolom", "csatoltam", "csatolva", "a mellekletben", "a csatolmanyban", "mellekeltem",
        // Danish, Swedish
        "vedhaeftet", "vedhæftet", "vedhaeft", "vedhæft", "vedlagt", "jeg vedlaegger", "jeg vedlægger", "bifogat", "bifogad", "bifogar", "i bilagan", "bifogade",
        // Finnish, Estonian
        "liitteena", "liitan", "liitteessa", "ohessa", "oheisena", "manuses", "manusena", "lisan faili", "lisasin manuse",
        // Latvian, Lithuanian
        "pielikuma", "pievienoju", "pievienots", "pievienota", "priede", "pridedu", "pridejau", "prisegu", "prisegtas", "pridedam",
        // Greek
        "συνημμεν", "επισυναπτ", "επισυναψ", "σας επισυναπτω",
        // Irish
        "ceangailte leis", "sa cheangaltan", "i gceangal",
        // Maltese
        "mehmuz", "nehmez", "hemmizt", "qed nehmez",
        // Japanese, Chinese: no spaces between words
        "添付しま", "添付いたしま", "添付の", "添付ファイル", "添付して", "附件", "附上", "随信附",
    ].map(folded)

    /// Thanks for a file of theirs, or a question about one: nothing is missing here.
    private static let others = [
        "thanks for the att", "thank you for the att", "thanks for your att", "thank you for your att", "you attached", "did you attach", "you forgot to attach",
        "gracias por", "grazie per", "obrigado pel", "obrigada pel", "multumesc pentru", "koszonom a", "hvala za", "paldies par", "aciu uz", "ευχαριστω για",
        "ありがとう", "谢谢", "感谢",
    ].map(folded)

    private static func folded(_ s: String) -> String {
        s.replacingOccurrences(of: "ł", with: "l").replacingOccurrences(of: "Ł", with: "l")
            .replacingOccurrences(of: "’", with: "'")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US"))
    }

    /// `text` without a signature; lines that quote somebody are passed over here.
    static func isMentioned(subject: String, text: String) -> Bool {
        let own = text.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix(">") }
        // Sentence by sentence: "Thanks for the attachment. I attach mine.", "Спасибо, во вложении счёт" does speak of one.
        let sentences = ([Substring(subject)] + own).flatMap { line in
            line.split(whereSeparator: { "!?。！？;".contains($0) }).flatMap { String($0).components(separatedBy: ". ") }
        }
        return sentences.contains { sentence in
            let s = folded(sentence)
            guard !others.contains(where: s.contains) else { return false }
            return phrases.contains { mentions($0, in: s) }
        }
    }

    private static func mentions(_ phrase: String, in s: String) -> Bool {
        var from = s.startIndex
        while let r = s.range(of: phrase, range: from..<s.endIndex) {
            // Chinese and Japanese put no space before a word.
            let apart = phrase.unicodeScalars.first.map { $0.value > 0x2E80 } ?? false
            if apart || r.lowerBound == s.startIndex || !s[s.index(before: r.lowerBound)].isLetter { return true }
            from = r.upperBound
        }
        return false
    }

    #if DEBUG
    /// What it must and must not notice; the first that fails.
    static func check() -> String? {
        let yes = ["I've attached the plan.", "I’ve attached the plan", "Please find attached our offer", "Во вложении счёт за декабрь", "Прикрепила фото, посмотри!", "Im Anhang findest du den Vertrag",
                   "Anbei die Rechnung.", "Vous trouverez ci-joint le contrat", "Adjunto el documento", "In allegato la fattura", "Segue em anexo o contrato", "In de bijlage vind je het plan",
                   "W załączniku przesyłam umowę", "Załączam umowę", "V příloze posílám smlouvu", "V prílohe posielam zmluvu", "V priponki je račun", "U privitku je račun", "Găsiți în atașament factura",
                   "Mellékelten küldöm a számlát", "Vedhæftet finder du planen", "Jag bifogar planen", "Liitteenä on lasku", "Manuses on arve", "Pielikumā ir rēķins", "Pridedu sutartį",
                   "Επισυνάπτω το συμβόλαιο", "Σας στέλνω συνημμένο το αρχείο", "Tá an plean ceangailte leis seo", "Il-pjan jinsab mehmuż", "資料を添付します", "附件是合同", "Прикачвам фактурата", "У вкладенні рахунок",
                   "Thanks for the attachment. I attach mine.", "Спасибо, во вложении счёт", "Ahoj,\npřikládám plán\nJana"]
        let no = ["See you on Friday", "Thanks for the attached file", "Спасибо за вложение!", "Я очень привязан к дому", "Danke für den Anhang", "> I've attached the plan\nGot it", "Приложение работает хорошо",
                  "Did you attach the file?", "We talked about the plan", "Встретимся в приложении", "Gracias por el adjunto", "谢谢你的附件"]
        return yes.first { !isMentioned(subject: "", text: $0) }.map { "not noticed: " + $0 }
            ?? no.first { isMentioned(subject: "", text: $0) }.map { "noticed for nothing: " + $0 }
    }
    #endif
}
