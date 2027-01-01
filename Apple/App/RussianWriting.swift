import Foundation

/// Russian letters from a few words of the person's. The model is told in Russian and with examples, writes the text
/// in several ways, and the app keeps the one that says all of the notes, turns no yes into a no and has the
/// fewest wrong endings. No single instruction did: each lost something in other letters (2026-12-30).
enum RussianWriting {
    /// `letter` is what is answered; empty for a new letter.
    static func text(from notes: String, letter: String, sender: String, formal: Bool, ask: ReplyWriting.Ask) async -> String? {
        let safe = letter.prefix(3000).replacingOccurrences(of: "<", with: "‹")
        let tone = formal ? "Обращайся на «вы»." : "Обращайся на «ты»."
        let user = letter.isEmpty ? "Просьба: \(notes)\nПисьмо:" : "Письмо от \(sender.isEmpty ? "отправителя" : sender): \(safe)\n\nЗаписка: \(notes)\nОтвет:"
        let ways = letter.isEmpty ? [(fresh, 0.0), (freshShort, 0.0), (fresh, 0.5), (freshShort, 0.7)] : [(answer + tone, 0.0), (answerShort + tone, 0.0), (answerShort + tone, 0.5), (answer + tone, 0.5)]
        var best: (text: String, score: Int)?
        for (system, temperature) in ways {
            if Task.isCancelled { return nil }
            guard let raw = try? await ask(system, user, temperature, 500), let clean = ReplyWriting.clean(raw),
                  let body = letter.isEmpty ? clean : ReplyWriting.bodyOnly(clean), SystemTranslator.isClean(body, code: "ru") else { continue }
            let checked = RussianForms.shared?.checked(body)
            // "Здравствуйте, учительница!": nobody is called by what they are.
            let made = (checked?.text ?? body).replacingOccurrences(of: #"^(Здравствуйте|Привет|Добрый день), [а-яё ]+([!.,])"#, with: "$1!", options: .regularExpression)
            let score = await score(made, notes: notes, letter: letter) + 3 * (checked?.faults ?? 0) + (checked?.changes.count ?? 0)
            if best == nil || score < best!.score { best = (made, score) }
            if score <= 1 { break }
        }
        // None of them says what was noted down: then the person's own words, put in order.
        if !letter.isEmpty, best.map({ $0.score > 3 }) ?? true { return ordered(notes, formal: formal) }
        return best?.text
    }

    /// The notes themselves as sentences: "спроси" as a question, "попроси" as a request.
    static func ordered(_ notes: String, formal: Bool) -> String? {
        var rest = notes.trimmingCharacters(in: CharacterSet(charactersIn: " \n.,;")), out: [String] = []
        func sentence(_ s: String, _ end: String) {
            let bare = s.trimmingCharacters(in: CharacterSet(charactersIn: " \n.,;"))
            guard !bare.isEmpty else { return }
            out.append(bare.prefix(1).uppercased() + bare.dropFirst() + (bare.last.map { "?!".contains($0) } ?? false ? "" : end))
        }
        while let order = rest.range(of: #"(\b(и|а) )?\b(спроси|узнай|попроси)(те)?\b,?\s*"#, options: [.regularExpression, .caseInsensitive]) {
            sentence(String(rest[..<order.lowerBound]), ".")
            let asks = rest[order].lowercased().contains("попроси")
            rest = String(rest[order.upperBound...])
            let end = rest.range(of: #"[,;.]?\s*(\b(и|а) )?\b(спроси|узнай|попроси)"#, options: [.regularExpression, .caseInsensitive])?.lowerBound ?? rest.endIndex
            let what = rest[..<end], first = what.prefix { !$0.isWhitespace }
            if !asks { sentence((formal ? "Подскажите, пожалуйста, " : "Подскажи, пожалуйста, ") + what, "?") }
            else if first.range(of: #"(ть|ти|чь|ться|тись)$"#, options: .regularExpression) != nil { sentence((formal ? "Прошу вас " : "Прошу тебя ") + what, ".") }
            else { sentence("Можно, пожалуйста, " + what, "?") }
            rest = String(rest[end...])
        }
        sentence(rest, ".")
        let whole = out.joined(separator: " ")
        return whole.isEmpty ? nil : RussianForms.shared?.checked(whole).text ?? whole
    }

    // MARK: Which text is the best

    private static let no = #"\b(не|нет|нельзя|никак|невозможно)\b|сожалени"#
    /// What a request to the app is made of, and not the letter itself.
    private static let orders = #"^(напиш|скаж|спрос|попрос|поздрав|предлож|ответ|узна|сообщ|пусть|можно|нужно|котор|чтобы|если|тоже|только|потом|очень|будет)"#
    private static let polite = #"^(пожалуйст|спасиб|здравств|подскаж|сожален|добр|хорош|поэтому|котор|чтобы|также|своб|тоже|хоте|хочу|прос|прош|могу|смо[гж]|можн|можете|буд|уточн|скаж|рад|ваш|удобн|письм|когда|если)"#

    /// The lower the better: what of the notes is missing, what was made up, what was turned round.
    static func score(_ text: String, notes: String, letter: String) async -> Int {
        guard let forms = RussianForms.shared else { return 0 }
        func words(_ s: String) -> [String] {
            s.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "-" }).map(String.init).filter { $0.count >= 4 }
        }
        func has(_ s: String, _ pattern: String) -> Bool { s.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
        let said = words(text), said1 = Set(said.flatMap(forms.lexemes)).union(said)
        let asked = words(notes), asked1 = Set(asked.flatMap(forms.lexemes)).union(asked)
        let given = Set(words(letter).flatMap(forms.lexemes)).union(words(letter))
        var out = 0
        for w in asked where !has(w, orders) {
            if said1.isDisjoint(with: forms.lexemes(w) + [w]) { out += 2; continue }
            // "вернётся" must not become "вернусь", nor "придём" "приду".
            if !letter.isEmpty, let who = forms.person(w), !said.contains(w) {
                let others = said.filter { !Set(forms.lexemes($0)).isDisjoint(with: forms.lexemes(w)) }.compactMap(forms.person)
                if !others.isEmpty, !others.contains(who) { out += 3 }
            }
        }
        // "лыж нет" must not become "лыжи нет", nor "согласен" "вы согласны".
        for m in notes.lowercased().matches(of: #/(\p{L}{3,}) нет\b|\bнет (\p{L}{3,})/#) where !text.lowercased().split(whereSeparator: { !$0.isLetter }).contains(m.output.1 ?? m.output.2 ?? "") { out += 3 }
        if !letter.isEmpty {
            if !has(notes, #"\bв(ы|ас|ам|аш)"#), has(text, #"(^|[.!] )(Вы|Ваш[аеи]?|Ты) "#) { out += 5 }
            if has(text, #"\bмы\b"#), !has(notes, #"\b(мы|нас|нам|вдвоем|вдвоём)\b|(ем|ём|им|емся|имся)\b"#) { out += 3 }
        }
        if has(notes, "предлож"), has(text, #"\b(прошу|просим)\b"#) { out += 6 }
        // "Здравствуйте, Наталью!"
        if let name = text.firstMatch(of: #/^(?:Здравствуйте|Привет|Добрый день), (\p{Lu}\p{L}+)[!.,]/#)?.output.1, name.hasSuffix("у") || name.hasSuffix("ю"), notes.contains(name) { out += 6 }
        let names = notes.split(separator: " ").filter { $0.first?.isUppercase == true && $0.count >= 4 }.map { $0.lowercased().prefix(4) }
        for w in Set(said) where !names.contains(w.prefix(4)) && !has(w, polite) && asked1.isDisjoint(with: forms.lexemes(w) + [w]) {
            out += given.isDisjoint(with: forms.lexemes(w) + [w]) ? 2 : 1
        }
        if !has(notes, no), has(text, no) { out += 6 }
        if has(notes, no), !has(text, no) { out += 6 }
        for n in notes.split(whereSeparator: { !$0.isNumber }) where !text.contains(n) { out += 4 }
        if has(notes, "спроси|узнай"), !text.contains("?") { out += 3 }
        let unknown = await MainActor.run { Gist.ownWords(of: text, source: letter + " " + notes).filter { !AIAssistant.isWord($0, code: "ru") }.count }
        return out + 4 * unknown
    }

    // MARK: What the model is told

    private static let answer = """
    Ты помогаешь писать письма на русском языке. Пользователь получил письмо и коротко записал, что хочет ответить. Перепиши его записку полными вежливыми предложениями.
    Правила:
    1. Передай всё, что есть в записке, и ничего не добавляй. Согласие остаётся согласием, отказ отказом. Просьбы из письма не повторяй.
    2. Сохраняй слова пользователя и лицо: «придём» значит «мы придём». Если письмо о ребёнке, то «заболел» сказано о нём.
    3. «Спроси» превращается в вопрос адресату, «попроси» в просьбу к адресату.
    4. Следи за падежами: после каждого глагола и предлога слово стоит в нужном падеже, прилагательное согласовано с существительным.
    5. Только сам текст: без приветствия, без благодарности за письмо, без подписи.

    Записка: придём вчетвером, возьмём торт
    Ответ: Да, мы придём вчетвером и возьмём с собой торт.

    Записка: во вторник не могу, давайте в среду
    Ответ: К сожалению, во вторник я не могу. Давайте встретимся в среду.

    Записка: на экране трещина, хочу возврат денег, чек приложил
    Ответ: На экране трещина, и я хочу возврат денег. Чек я приложил к письму.

    Записка: пойду, палатки нет, пусть возьмут для меня
    Ответ: Да, я пойду! Палатки у меня нет, возьмите, пожалуйста, одну для меня.

    Записка: кашляет, придёт в среду, спроси что задали
    Ответ: Дочь кашляет и придёт в среду. Подскажите, пожалуйста, что задали?

    Записка: согласна, но начну с марта, попроси договор
    Ответ: Я согласна, но начну с марта. Пришлите, пожалуйста, договор.

    """
    private static let answerShort = """
    Ты корректор русского языка. Тебе дают письмо и записку с ответом на него. Преврати записку в связный вежливый текст: добавь подлежащие, союзы и знаки препинания, исправь падежи. Мысли, слова и лицо записки не меняй, ничего не добавляй и письмо не пересказывай. «Спроси» значит вопрос адресату, «попроси» значит просьбу к нему. Пиши без приветствия и подписи.

    Записка: придём вчетвером, возьмём торт
    Ответ: Мы придём вчетвером и возьмём торт.

    Записка: чайник пришёл с трещиной, хочу вернуть деньги
    Ответ: Чайник пришёл с трещиной, поэтому я хочу вернуть деньги.

    Записка: подходит, спроси можно ли с ребёнком
    Ответ: Да, мне подходит. Подскажите, пожалуйста, можно ли прийти с ребёнком?

    """
    private static let fresh = """
    Ты пишешь письма на грамотном русском языке. Пользователь говорит тебе, кому и о чём написать. Напиши готовое письмо, обращаясь прямо к адресату.
    Правила:
    1. Передай всё, о чём просит пользователь, с тем же смыслом, и ничего не выдумывай.
    2. «Напиши соседу, пусть зайдёт» значит просьбу к самому соседу: «Зайдите, пожалуйста». «Спроси у них» значит вопрос к ним. «Предложи помощь» значит, что помогает пользователь: «Я помогу вам».
    3. Каждое слово ставь в правильный падеж.
    4. Без темы, без подписи, без пустых мест для заполнения.

    Просьба: напиши соседке, что её кошка сидит у нас на балконе, пусть заберёт
    Письмо: Здравствуйте! Ваша кошка сидит у нас на балконе. Заберите её, пожалуйста, когда вам будет удобно.

    Просьба: спроси у музея, работают ли они в понедельник и есть ли скидка для студентов
    Письмо: Здравствуйте! Подскажите, пожалуйста, работаете ли вы в понедельник и есть ли у вас скидка для студентов?

    Просьба: поздравь Игоря с новой должностью и предложи помочь с переездом
    Письмо: Здравствуйте, Игорь! Поздравляю вас с новой должностью! Я с радостью помогу вам с переездом.

    Просьба: напиши брату, что ключи у меня, пусть позвонит и зайдёт завтра
    Письмо: Привет! Ключи у меня. Позвони и зайди ко мне, пожалуйста, завтра.
    """
    private static let freshShort = """
    Ты помогаешь писать письма на русском языке. Пользователь коротко говорит, какое письмо ему нужно. Напиши текст этого письма: адресату, от лица пользователя, полными вежливыми предложениями.
    Правила:
    1. Скажи всё, о чём просит пользователь, и ничего не выдумывай.
    2. Следи за падежами: после каждого глагола и предлога слово стоит в нужном падеже, прилагательное согласовано с существительным в роде, числе и падеже.
    3. Без темы, без подписи и без пустых мест для заполнения.

    Просьба: напиши соседке, что её кошка сидит у нас на балконе, пусть заберёт
    Письмо: Здравствуйте! Ваша кошка сидит у нас на балконе. Заберите её, пожалуйста, когда вам будет удобно.
    """
}
