import Foundation

/// What a letter says of a parcel. Kept with what else was found in it (`LetterFound`).
struct Parcel: Codable, Equatable {
    enum State: String, Codable { case onTheWay, today, ready, failed, delivered }
    var state: State
    /// What is in it, as the shop calls it; empty when the letter does not say.
    var item = ""
    /// The shop, also in a letter of the carrier.
    var shop = ""
    /// The number of the parcel, and whose it is.
    var number: String?, carrier: String?
    var orders: [String] = []
    /// Where the letter itself leads to follow it.
    var link: String?
    /// When it is to come; `until` for a window of hours.
    var day: Date?, until: Date?
}

/// Understands letters of shops and carriers, in the languages of the app, on the device.
enum ParcelReader {
    // MARK: How far it is

    private static let failed = #"nicht zugestellt|zustellung (war )?(leider )?(nicht (möglich|erfolgreich)|fehlgeschlagen)|zustellversuch|(could not|couldn['’]t|unable to|failed to) (be )?deliver|missed (your )?delivery|sorry we missed you|delivery (attempt|failed|exception)|undeliverable|не (удалось|смогли|получилось) (доставить|вручить)|не (вдалося|змогли) (доставити|вручити)|n['’]a(vons)? pas pu (être |vous )?livr|no (se ha podido|hemos podido|pudimos) entregar|não (foi possível|conseguimos) entregar|(non è stato possibile|non siamo riusciti a) consegnare|nie udało się (doręczyć|dostarczyć)|niet kunnen (bezorgen|afleveren)|nepodařilo (se )?doručit|nepodarilo (sa )?doručiť|kunne ikke leveres|kunde inte levereras|ei voitu toimittaa|nije (bilo moguće )?(isporučen|dostavljen)|sikertelen kézbesítés|nu a putut fi livrat|неуспешна доставка|nepavyko pristatyti|neizdevās piegādāt|不在|投递失败"#
    private static let ready = #"abholbereit|zur abholung|(liegt|wartet) .{0,60}(filiale|packstation|paketshop|abhol)|in (der|die|deiner|ihrer) packstation|ready (for|to) (pick ?up|be picked up|collect|be collected)|ready for collection|available for (pickup|collection)|готов[аоы]? к (выдаче|получению)|можно (забрать|получить)|ожидает (вас )?в (пункте|отделении|постамате)|прибыл[аои]? в (пункт|отделение|постамат)|прибул[аои]? (у|в|до) (відділення|поштомат|пункт)|можна забрати|очікує (вас )?(у|в) (відділенні|поштоматі)|(disponible|arrivé) (en|au|dans votre) (point|relais|bureau)|prêt à être retiré|list[oa] para (recoger|recogida)|disponible para (recoger|recogida)|pront[oa] (per il ritiro|para (recolha|levantamento))|(czeka|gotow[ay]) .{0,30}(odbi|odebr|paczkoma)|klaar om (af te halen|opgehaald)|ligt (voor je )?klaar|připraven[ao]? k (vyzvednutí|odběru)|pripraven[áý] na (vyzdvihnutie|odber)|klar til afhentning|klar til henting|(redo|finns) att hämta|noudettavissa|sprem(an|na|no) za preuzimanje|pripravljen[ao]? za prevzem|átvehető|gata (de|pentru) ridicare|готова? за (получаване|вземане)|paruošt[ao]s? atsi|gatav[as] saņemšanai|valmis kättesaamiseks|έτοιμ[οη] για παραλαβή|受け取り(可能|準備)|待取件|可取件"#
    private static let delivered = #"zugestellt|\bgeliefert|abgegeben|paket ist (da|angekommen)|\bdelivered\b|(parcel|package|order) (has )?arrived|доставлен[аоы]?\b|вручен[аоы]?\b|доставлен[аоі]\b|вручен[аоі]\b|(a été|est) (bien )?(livrée?|remise?)|(^|: )livrée?\b|entregad[oa]\b|entregue\b|consegnat[oa]\b|(doręczon|dostarczon)[aoy]\b|\b(bezorgd|afgeleverd|geleverd)\b|doručen[aoáý]?\b|\bleveret\b|\blevert\b|\blevererad?t?s?\b|toimitettu\b|\b(isporučen|dostavljen)[ao]?\b|kézbesít(ve|ettük|ésre került)|a fost livrat|е доставена?\b|\bpristatyt[ao]s?\b|\bpiegādāt[as]?\b|kohale toimetatud|παραδόθηκε|seachadta|配達(完了|しました)|お届け(済み|しました)|已(签收|送达)"#
    private static let today = #"out for delivery|in zustellung|(wird|kommt|liefern|lieferung|zustellung|zugestellt|geliefert|paket) .{0,40}\bheute\b|\bheute\b.{0,40}(zugestellt|geliefert|lieferung|bei (ihnen|dir)|zustell)|(arriv|deliver)\w* .{0,30}\btoday\b|today.{0,20}deliver|(доставим|доставка|привез[её]м|доставят|прибудет) .{0,20}сегодня|сегодня .{0,30}(доставим|доставка|привез|доставят|прибудет)|переда[нл]\p{L}* курьеру|курьер .{0,20}(в пути|выехал|вез[её]т)|(доставимо|доставка) .{0,20}сьогодні|сьогодні .{0,30}достав|передано кур.єру|en cours de livraison|livr\p{L}+ .{0,20}aujourd|en reparto|(llega|entrega\p{L}*) .{0,15}hoy|in consegna|consegna\p{L}* .{0,15}oggi|saiu para entrega|(chega|entrega) hoje|wydan[ao] do doręczenia|(dziś|dzisiaj) .{0,20}(doręcz|dostarcz)|(doręcz|dostarcz)\p{L}* .{0,20}(dziś|dzisiaj)|vandaag .{0,20}(bezorg|geleverd)|bezorg\p{L}* .{0,15}vandaag|(dnes|dneska) .{0,20}doruč|doruč\p{L}* .{0,15}dnes|(leveres|levering) .{0,10}i dag|levereras (idag|i dag)|toimitetaan tänään|danas .{0,20}(dostav|isporuč)|danes .{0,20}dostav|ma .{0,20}kézbes|(livrare|livrat) .{0,15}azi|достав\p{L}* .{0,15}днес|šiandien .{0,20}prist|šodien .{0,20}piegād|täna .{0,20}kohale|παράδοση σήμερα|配達中|本日.{0,8}お届け|派送中|正在派送"#
    private static let sent = #"versandt|versendet|verschickt|\bunterwegs\b|auf dem weg|\bshipped\b|dispatched|on (its|the) way|in transit|отправлен[аоы]?\b|отправили|в пути|передан[аоы]? в (службу )?доставк|відправлен[аоі]?\b|відправили|в дорозі|прямує|expédiée?|en (route|chemin)|\benviad[oa]\b|en camino|spedit[oa]\b|in (viaggio|arrivo)|(wysłan|nadan)[aoy]\b|w drodze|verzonden|\bonderweg\b|a caminho|expedid[oa]|odeslán[ao]?|na cestě|odoslan[áýé]|na ceste|\bafsendt|på vej|\bskickat?s?\b|på väg|lähetetty|matkalla|\bposlan[oa]?\b|na putu|na poti|feladtuk|úton van|expediat[ăe]?\b|pe drum|изпратена?\b|на път|išsiųst|nosūtīt|ceļā|teele pandud|saadetud|απεστάλη|στο δρόμο|発送(しました|済|完了)|已发货|运输中"#
    /// "You will hear from us as soon as it is shipped."
    private static let notYet = #"\b(will|sobald|when|once|if|wenn|falls|wird|werden|as soon as|как только|когда|если|будет|будут|щойно|коли|буде|lorsque|dès que|quand|sera|serez|cuando|será|quando|assim que|appena|sarà|gdy|kiedy|zostanie|zodra|wanneer|wordt|až|jakmile|bude|keď|când|va fi|amikor|amint|når|när|så snart|kun|kada|ko|bo|kai|kad|когато|ще|όταν|θα)\b|時|后"#
    private static let not = #"\b(retoure|rücksendung|rückgabe|returns?|refund|возврат|повернення|retour(s|né)?|devolu|reso|rimborso|zwrot|teruggestuurd|newsletter)\b"#
    /// What those write who are after the person's card: a parcel waits for a small payment.
    private static let bait = #"zollgebühr|versandgebühr|(customs|shipping|delivery|redelivery|handling) (fee|charge)s?|pay(ment)? .{0,40}(release|parcel|package|redeliver)|gebühr .{0,40}(bezahl|begleich)|оплатите .{0,40}(доставк|пошлин|посылк)|(frais|taxe) .{0,30}(douane|livraison).{0,30}(pay|régl)|(pagar|abonar) .{0,30}(aduana|envío)|dopłat|confirm your address|adresse (bestätigen|aktualisieren)|update your (address|delivery)"#

    private static func has(_ s: String, _ p: String) -> Bool { LetterDays.has(s, p) }

    private static func state(subject: String, text: String) -> Parcel.State? {
        if has(subject, failed) { return .failed }
        if has(subject, ready), !has(subject, notYet) { return .ready }
        if has(subject, today) { return .today }
        if has(subject, delivered), !has(subject, notYet) { return .delivered }
        let onTheWay = has(subject, sent) && !has(subject, notYet)
        // The subject says it, or a sentence of the letter that is about now.
        let sentences = String(text.prefix(2500)).split(whereSeparator: { "\n.!?。！？".contains($0) }).map(String.init).filter { $0.count < 300 }
        for (words, state, always) in [(failed, .failed, true), (ready, .ready, false), (today, .today, true), (delivered, .delivered, false), (sent, .onTheWay, false)] as [(String, Parcel.State, Bool)] {
            if onTheWay, state == .onTheWay { break }
            if sentences.contains(where: { has($0, words) && (always || !has($0, notYet)) && Gist.isAboutParcel(subject + "\n" + $0) }) { return state }
        }
        return onTheWay ? .onTheWay : nil
    }

    // MARK: Its number

    private static let carriers: [(name: String, words: String, number: String, page: String?)] = [
        ("UPS", #"\bUPS\b"#, #"^1Z[0-9A-Z]{16}$"#, "https://www.ups.com/track?tracknum="),
        ("DHL", #"\bDHL\b"#, #"^(JJD\d{12,20}|JVGL\d{10,20}|00340\d{15}|[A-Z]{2}\d{9}DE|\d{12}|\d{20})$"#, "https://www.dhl.de/de/privatkunden/pakete-empfangen/verfolgen.html?piececode="),
        ("Hermes", #"\b(my)?hermes\b"#, #"^([HJ]\d{19}|H\d{19}|\d{14,16}|\d{20})$"#, "https://www.myhermes.de/empfangen/sendungsverfolgung/sendungsinformation/#"),
        ("DPD", #"\bDPD\b"#, #"^\d{14}[0-9A-Z]?$"#, "https://tracking.dpd.de/status/de_DE/parcel/"),
        ("GLS", #"\bGLS\b"#, #"^[0-9A-Z]{8,14}$"#, nil),
        ("FedEx", #"\bfedex\b"#, #"^(\d{12}|\d{15}|\d{20})$"#, "https://www.fedex.com/fedextrack/?trknbr="),
        ("USPS", #"\bUSPS\b"#, #"^(9\d{19,25}|[A-Z]{2}\d{9}US)$"#, "https://tools.usps.com/go/TrackConfirmAction?tLabels="),
        ("Royal Mail", #"royal ?mail"#, #"^[A-Z]{2}\d{9}GB$"#, nil),
        ("Нова пошта", #"нова пошта|nova ?poshta|novaposhta"#, #"^\d{14}$"#, "https://novaposhta.ua/tracking/?cargo_number="),
        ("Укрпошта", #"укрпошта|ukrposhta"#, #"^(\d{13}|[A-Z]{2}\d{9}UA)$"#, "https://track.ukrposhta.ua/tracking_UA.html?barcode="),
        ("Почта России", #"почта россии|почты россии|pochta\.ru"#, #"^(\d{14}|[A-Z]{2}\d{9}RU)$"#, "https://www.pochta.ru/tracking#"),
        ("СДЭК", #"сдэк|\bcdek\b"#, #"^\d{10}$"#, "https://www.cdek.ru/ru/tracking?order_id="),
        ("InPost", #"\binpost\b|paczkomat"#, #"^\d{24}$"#, "https://inpost.pl/sledzenie-przesylek?number="),
        ("Österreichische Post", #"österreichische post|post\.at"#, #"^\d{16,22}$"#, nil),
        ("PostNL", #"\bpostnl\b"#, #"^3S[0-9A-Z]{8,16}$"#, nil),
        ("Amazon", #"\bamazon\b"#, #"^TB[A-Z]\d{12}$"#, nil),
    ]

    private static let numberWords = #"(sendungs|paket|sendungsverfolgungs|tracking|trackings|versand)[- ]?(nummer|nr\.?|code|id)|tracking[- ]?(number|no\.?|id|code|#)|shipment (number|id)|parcel (number|id)|трек[- ]?(номер|код)|номер (отправления|посылки|накладной|для отслеживания|відправлення|накладної)|ттн|numéro de (suivi|colis)|número de (seguimiento|rastreio|seguimento|envío|objeto|encomenda)|(numero|codice) (di )?(tracking|spedizione|tracciamento)|numer (przesyłki|paczki|śledzenia)|track ?(&|en|and|\+) ?trace([- ]?(code|nummer|number))?|(číslo|kód) (zásilky|zásielky|balíku)|(sporings|pakke|spårnings|kolli)-?(nummer|id)|(seurantakoodi|lähetystunnus)|broj (pošiljke|za praćenje)|številka pošiljke|(csomag|nyomkövetési )szám|(număr(ul)? )?awb|номер на (пратката?|товарителницата?)|siuntos numer\p{L}*|sūtījuma numur\p{L}*|saadetise (number|kood)|αριθμός (αποστολής|παρακολούθησης)|(追跡|伝票|お問い合わせ)番号|(运单|快递单|物流)号"#

    private static func numbers(in text: String) -> [String] {
        var out: [String] = []
        func add(_ s: String) {
            let v = s.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
            if (8...34).contains(v.count), v.filter(\.isNumber).count >= 6, !out.contains(v) { out.append(v) }
        }
        for (p, group) in [("(?:" + numberWords + #")\s*(?:is|ist|lautet)?\s*[:：#]?\s*((?-i:[A-Z0-9](?:[ -]?[A-Z0-9]){7,33}))"#, true),
                           (#"\b1Z[0-9A-Z]{16}\b|\b[A-Z]{2}\d{9}[A-Z]{2}\b|\bJJD\d{12,20}\b|\bJVGL\d{10,20}\b|\b00340\d{15}\b"#, false)] {
            guard let re = try? NSRegularExpression(pattern: p, options: group ? .caseInsensitive : []) else { continue }
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let r = Range(m.range(at: group ? m.numberOfRanges - 1 : 0), in: text) { add(String(text[r])) }
            }
        }
        return out
    }

    /// Whose number it is: by its shape, when the letter or its sender names the carrier too, or the shape is one of a kind.
    private static func carrier(of number: String?, sender: String, text: String) -> (name: String, page: String?)? {
        let named = carriers.filter { has(sender, $0.words) } + carriers.filter { !has(sender, $0.words) && has(text, $0.words) }
        if let number {
            if let c = named.first(where: { has(number, $0.number) }) { return (c.name, c.page) }
            if let c = carriers.first(where: { ["UPS", "Amazon"].contains($0.name) && has(number, $0.number) }) { return (c.name, c.page) }
            if number.hasPrefix("JJD") || number.hasPrefix("00340") { return ("DHL", carriers[1].page) }
        }
        return named.first.map { ($0.name, nil) }
    }

    /// The carrier's own page for this parcel; the letter's link otherwise.
    static func page(_ p: Parcel) -> URL? {
        if let n = p.number, let c = carriers.first(where: { $0.name == p.carrier }), let page = c.page, has(n, c.number), let url = URL(string: page + n) { return url }
        return p.link.flatMap { URL(string: $0) }
    }

    // MARK: Its name

    private static func item(subject: String, text: String) -> String {
        var name = ""
        if let r = subject.range(of: #"[‘'"„“«]([^’'"“”»„«]{3,})"#, options: .regularExpression) {
            name = String(subject[r]).trimmingCharacters(in: CharacterSet(charactersIn: "‘’'\"„“”«»"))
        } else if let r = text.range(of: #"(?m)^\s*(artikel|item|product|produkt|товар|article|artículo|articolo|artigo|producto|prodotto|produit|商品名?)\s*[:：]\s*\S.{2,}$"#, options: [.regularExpression, .caseInsensitive]) {
            name = text[r].split(maxSplits: 1, whereSeparator: { ":：".contains($0) }).last.map(String.init) ?? ""
        } else if let colon = subject.firstIndex(of: ":"), has(String(subject[..<colon]), [failed, ready, today, delivered, sent].joined(separator: "|")) {
            name = String(subject[subject.index(after: colon)...])
        }
        // Shops cut long names ("… - 3..."): up to the first dash, comma or cut.
        if let r = name.range(of: #"\s[-–—|]\s|,|\.\.\.|…"#, options: .regularExpression) { name = String(name[..<r.lowerBound]) }
        name = name.split(whereSeparator: \.isWhitespace).prefix(7).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " -–—:.,!"))
        guard name.count > 2, name.contains(where: \.isLetter), !Gist.isAboutParcel(name), !has(name, #"bestell|\border\b|заказ|замовлен|commande|pedido|ordine|zamówien|objednáv|\d{6,}"#) else { return "" }
        return name
    }

    private static func shop(from: String, address: String, text: String) -> String {
        guard carriers.dropLast().contains(where: { has(from + " " + address, $0.words) }) else { return from.isEmpty ? address.split(separator: "@").last.map(String.init) ?? "" : from }
        // A carrier's letter names who sent the parcel.
        if let r = text.range(of: #"(?m)(^|\s)(absender|versender|sender|shipper|отправитель|відправник|expéditeur|remitente|remetente|mittente|nadawca|afzender|odesílatel|odosielateľ|afsender|avsändare|lähettäjä|feladó)\s*[:：]\s*\S.{1,50}$"#, options: [.regularExpression, .caseInsensitive]) {
            let v = text[r].split(maxSplits: 1, whereSeparator: { ":：".contains($0) }).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            if v.contains(where: \.isLetter) { return v }
        }
        if let r = text.range(of: #"(?:sendung|paket|parcel|package|посылка|colis|paquete|pacco|przesyłka|pakket)\s(?:von|from|от|de|da|od|van)\s(?-i:\p{Lu})[\p{L}\d&.'-]{1,30}"#, options: [.regularExpression, .caseInsensitive]) {
            let v = text[r].split(whereSeparator: \.isWhitespace).last.map { $0.trimmingCharacters(in: .punctuationCharacters) } ?? ""
            if !has(v, #"^(DHL|DPD|GLS|UPS|Hermes)$"#) { return v }
        }
        return from
    }

    private static let trackWords = #"(sendung|paket|bestellung|lieferung)\p{L}* (jetzt |live )?(ver)?folgen|sendungsverfolgung|track (your |my |the )?(package|parcel|order|shipment|delivery|item)|\btrack(ing)?\b|отслед|где (посылка|заказ)|відстеж|відслідк|suivre|suivi|seguir|seguimiento|rastrear|rastreio|traccia|segui (il|la)|śledź|volg (je|uw)|\bvolgen\b|sledovat|sledovať|\bspor\b|følg|spåra|följ|seuraa|prati(te)?\b|\bsledi(te)?\b|nyomkövet|urmăr|проследи|sekti|izseko|jälgi|παρακολούθ|追跡|配送状況|查看物流|跟踪"#

    private static func link(html: String?, text: String) -> String? {
        if let html, !html.isEmpty, let re = try? NSRegularExpression(pattern: #"<a\b[^>]*?\bhref\s*=\s*(?:"([^"]*)"|'([^']*)')[^>]*>([\s\S]*?)</a>"#, options: .caseInsensitive) {
            for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                guard let words = Range(m.range(at: 3), in: html), let href = Range(m.range(at: 1), in: html) ?? Range(m.range(at: 2), in: html), html[words].utf8.count < 3000,
                      has(MailEvents.plain(html: String(html[words])), trackWords) else { continue }
                let url = html[href].replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespacesAndNewlines)
                if url.lowercased().hasPrefix("https://"), URL(string: url) != nil { return url }
            }
            return nil
        }
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        for (i, line) in lines.enumerated() {
            guard let r = line.range(of: #"https://[^\s<>"')\]]+"#, options: .regularExpression), has((i > 0 ? lines[i - 1] : "") + " " + line, trackWords) else { continue }
            return String(line[r])
        }
        return nil
    }

    // MARK: The letter

    /// Nil when the letter is about no parcel on its way, or looks like bait.
    static func read(subject: String, words: String, html: String?, from: String, address: String, sent date: Date, orders: [String]) -> Parcel? {
        let subject = MailEvents.cleanSubject(subject), text = MailEvents.withoutFooter(String(Gist.answerAlone(subject: subject, words).prefix(12_000)))
        guard Gist.isAboutParcel(subject + "\n" + text) || !orders.isEmpty, !has(subject, not), !has(subject + "\n" + text, bait), let state = state(subject: subject, text: text) else { return nil }
        let number = numbers(in: text + "\n" + subject).first { !orders.contains($0) }
        let who = carrier(of: number, sender: from + " " + address, text: text)
        var p = Parcel(state: state, item: item(subject: subject, text: text), shop: shop(from: from, address: address, text: text), number: number, carrier: who?.name, orders: orders, link: link(html: html, text: words))
        // A letter of a friend who says that something was sent has none of these.
        guard number != nil || !orders.isEmpty || p.link != nil && (who != nil || !p.item.isEmpty) else { return nil }
        if state != .delivered { (p.day, p.until) = arrival(subject: subject, text: text, state: state, sent: date) }
        return p
    }

    private static func arrival(subject: String, text: String, state: Parcel.State, sent: Date) -> (Date?, Date?) {
        let read = LetterDays(subject + "\n" + text, sent: sent), day = Calendar.current.startOfDay(for: sent)
        let words = #"liefer|zustell|ankunft|arriv|deliver|expected|estimated|доставк|прибы|получ|прибут|livraison|livré|entrega|llega|consegna|dostaw|doręcz|bezorg|lever|doruč|dodani|toimitus|isporuk|dostav|kézbes|livrare|prist|piegād|παράδοση|お届け|配達|送达|预计"#
        let i = read.days.indices.first { n in
            let d = read.days[n]
            return d.date >= day && d.date < day.addingTimeInterval(60 * 86_400) && !LetterDays.isAboutTheOrder(d.label) && (has(d.label, words) || has(read.lines[d.line], words) && !has(read.lines[d.line], #"rechnung|invoice|zahl|payment|оплат"#))
        }
        guard state == .today || i != nil else { return (nil, nil) }
        let on = state == .today ? day : i.map { read.days[$0].date } ?? day
        // The window: "13:45 – 17:45", on the line of the day or in the sentence that speaks of the delivery.
        let clocks = i.map { read.hours(of: $0, reach: 3) } ?? read.clocks
        guard let c = clocks.first(where: { $0.until != nil }), let until = c.until,
              let a = Calendar.current.date(bySettingHour: c.hour, minute: c.minute, second: 0, of: on), let b = Calendar.current.date(bySettingHour: until.hour, minute: until.minute, second: 0, of: on), b > a else { return (on, nil) }
        return (a, b)
    }
}

/// One parcel, from all the letters about it.
struct ParcelItem: Identifiable, Equatable {
    var parcel: Parcel
    /// The newest letter about it.
    var letter: MessageHeader
    var marks: [String]
    var id: String { marks.first ?? "" }
    static func == (a: Self, b: Self) -> Bool { a.parcel == b.parcel && a.marks == b.marks && a.letter.accountId == b.letter.accountId && a.letter.mailbox == b.letter.mailbox && a.letter.uid == b.letter.uid }

    func comes(on day: Date) -> Bool { parcel.state != .failed && parcel.state != .ready && parcel.day.map { Calendar.current.isDate($0, inSameDayAs: day) } == true }
}

enum Parcels {
    private static let hiddenKey = "parcelsHidden"
    private static var hiddenAll: [String: Double] { UserDefaults.standard.dictionary(forKey: hiddenKey) as? [String: Double] ?? [:] }
    /// "I have it": also what later letters say of it stays away.
    static func hide(_ p: ParcelItem) {
        var all = hiddenAll.filter { $0.value > Date.now.timeIntervalSince1970 }
        for m in p.marks { all[m] = Date.now.timeIntervalSince1970 + 60 * 86_400 }
        UserDefaults.standard.set(all, forKey: hiddenKey)
    }
    static func hidden() -> Set<String> { Set(hiddenAll.keys) }

    /// `letters`: the newest first. What has come leaves, and so does what nobody has written of for three weeks.
    static func list(_ letters: [(letter: MessageHeader, parcel: Parcel)], hidden: Set<String>, now: Date) -> [ParcelItem] {
        var out: [ParcelItem] = []
        for (letter, p) in letters {
            let domain = letter.fromAddr.lowercased().split(separator: "@").last.map(String.init) ?? ""
            var marks = (p.number.map { ["number:" + $0] } ?? []) + p.orders.map { "order:" + $0 }
            if !p.item.isEmpty { marks.append("item:" + domain + "|" + p.item.lowercased()) }
            if marks.isEmpty { marks = ["letter:\(letter.accountId)|\(letter.mailbox)|\(letter.uid)"] }
            // One order may come in two parcels: two numbers are two parcels.
            if let i = out.firstIndex(where: { o in !Set(o.marks).isDisjoint(with: marks) && (p.number == nil || o.parcel.number == nil || p.number == o.parcel.number) }) {
                var o = out[i].parcel
                if o.item.isEmpty { o.item = p.item }
                if o.number == nil { o.number = p.number; o.carrier = p.carrier ?? o.carrier }
                if o.carrier == nil { o.carrier = p.carrier }
                if o.link == nil { o.link = p.link }
                if o.day == nil { (o.day, o.until) = (p.day, p.until) }
                // The carrier wrote last, the shop before it.
                if o.shop == out[i].letter.fromName, o.carrier.map({ o.shop.localizedCaseInsensitiveContains($0) }) == true { o.shop = p.shop }
                o.orders += p.orders.filter { !o.orders.contains($0) }
                out[i].parcel = o
                out[i].marks += marks.filter { !out[i].marks.contains($0) }
            } else {
                out.append(ParcelItem(parcel: p, letter: letter, marks: marks))
            }
        }
        let today = Calendar.current.startOfDay(for: now)
        return out.map { i in
            var i = i
            // "Today" was yesterday, and nothing was heard since.
            if i.parcel.state == .today, let d = i.parcel.day, d < today { i.parcel.state = .onTheWay }
            if i.parcel.state == .onTheWay, let d = i.parcel.day, Calendar.current.isDate(d, inSameDayAs: now) { i.parcel.state = .today }
            if let d = i.parcel.day, d < today { i.parcel.day = nil; i.parcel.until = nil }
            return i
        }
        .filter { i in i.parcel.state != .delivered && now.timeIntervalSince1970 - Double(i.letter.dateUnix) < 21 * 86_400 && hidden.isDisjoint(with: i.marks) }
        .sorted { rank($0) == rank($1) ? ($0.parcel.day ?? .distantFuture, -$0.letter.dateUnix) < ($1.parcel.day ?? .distantFuture, -$1.letter.dateUnix) : rank($0) < rank($1) }
    }

    private static func rank(_ i: ParcelItem) -> Int { switch i.parcel.state { case .failed: 0; case .ready: 1; case .today: 2; default: 3 } }
}
