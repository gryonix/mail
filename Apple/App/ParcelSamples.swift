#if DEBUG
import Foundation

/// Invented letters of shops and carriers, and what the app must understand of them.
enum ParcelSamples {
    struct Sample {
        var subject: String, body: String, from: String, address = "info@shop.test"
        /// Nil: no parcel.
        var state: Parcel.State?
        var item = "", number: String?, carrier: String?, shop: String?
        /// Days from now, and the window.
        var day: Int?, window: String?
        var orders: [String] = []
    }

    private static func on(_ n: Int, _ style: String = "dd.MM.yyyy", _ language: String = "de") -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: language)
        f.dateFormat = style
        return f.string(from: Calendar.current.date(byAdding: .day, value: n, to: .now)!)
    }

    static var all: [Sample] {
        [
            .init(subject: "Ihr Paket ist unterwegs", body: "Guten Tag,\nIhre Sendung wurde an DHL übergeben.\nSendungsnummer: 00340434161094021501\nVoraussichtliche Lieferung: \(on(2))", from: "Lampenladen", state: .onTheWay, number: "00340434161094021501", carrier: "DHL", shop: "Lampenladen", day: 2),
            .init(subject: "Ihre DHL Sendung kommt heute", body: "Ihre Sendung von Lampenladen wird heute zwischen 13:45 – 17:45 Uhr zugestellt.\nSendungsnummer 00340434161094021501", from: "DHL Paket", address: "noreply@dhl.de", state: .today, number: "00340434161094021501", carrier: "DHL", shop: "Lampenladen", day: 0, window: "13:45–17:45"),
            .init(subject: "Ihr Paket wurde zugestellt", body: "Ihr Paket wurde heute an der Haustür abgelegt.\nSendungsnummer: 00340434161094021501", from: "DHL Paket", address: "noreply@dhl.de", state: .delivered, number: "00340434161094021501", carrier: "DHL"),
            .init(subject: "Ihr Paket liegt zur Abholung bereit", body: "Ihre Sendung liegt in der Packstation 123 zur Abholung bereit.\nSendungsnummer: JJD000390007812345678", from: "DHL Paket", address: "noreply@dhl.de", state: .ready, number: "JJD000390007812345678", carrier: "DHL"),
            .init(subject: "Zustellung leider nicht möglich", body: "Wir konnten Ihr Paket heute nicht zustellen.\nPaketnummer: 01505012345678", from: "DPD", address: "noreply@service.dpd.de", state: .failed, number: "01505012345678", carrier: "DPD"),
            .init(subject: "Bestellbestätigung", body: "Vielen Dank für Ihre Bestellung 88123412!\nSobald Ihr Paket versendet wurde, erhalten Sie eine E-Mail mit der Sendungsnummer.", from: "Lampenladen", state: nil, orders: ["88123412"]),
            .init(subject: "Dispatched: ‘Coat Stand with 8 Hooks - 3...’", body: "Your order has been dispatched.\nOrder # 306-2704238-5981933\nArriving \(on(3, "EEEE d MMMM", "en"))\nTrack your package: https://www.amazon.test/progress", from: "Amazon.co.uk", address: "shipment@amazon.test", state: .onTheWay, item: "Coat Stand with 8 Hooks", carrier: "Amazon", shop: "Amazon.co.uk", day: 3, orders: ["306-2704238-5981933"]),
            .init(subject: "Out for delivery: ‘Coat Stand with 8 Hooks - 3...’", body: "Arriving today 13:45 – 17:45\nOrder # 306-2704238-5981933", from: "Amazon.co.uk", address: "shipment@amazon.test", state: .today, item: "Coat Stand with 8 Hooks", carrier: "Amazon", day: 0, window: "13:45–17:45", orders: ["306-2704238-5981933"]),
            .init(subject: "Delivered: ‘Coat Stand with 8 Hooks - 3...’", body: "Your package was left in the mailbox.\nOrder # 306-2704238-5981933", from: "Amazon.co.uk", address: "shipment@amazon.test", state: .delivered, item: "Coat Stand with 8 Hooks", orders: ["306-2704238-5981933"]),
            .init(subject: "Your order has shipped", body: "Good news! Your parcel is on its way.\nTracking number: 1Z999AA10123456784\nEstimated delivery: \(on(4, "MMMM d, yyyy", "en"))", from: "Blue Kettle", state: .onTheWay, number: "1Z999AA10123456784", carrier: "UPS", shop: "Blue Kettle", day: 4),
            .init(subject: "Thanks for your order", body: "We will email you once your parcel has been shipped.\nOrder number: 77120045", from: "Blue Kettle", state: nil, orders: ["77120045"]),
            .init(subject: "Your parcel is ready to collect", body: "Your parcel is ready for collection at Corner Store.\nParcel number: 15501234567890", from: "DPD", address: "no-reply@dpd.test", state: .ready, number: "15501234567890", carrier: "DPD"),
            .init(subject: "Your parcel is waiting", body: "Your parcel could not be delivered. Pay the customs fee of 1.99 to release it.\nTracking number: 4471234567", from: "Post Service", state: nil),
            .init(subject: "Lunch", body: "Hi,\nI sent the package this morning, it is on its way!\nTom", from: "Tom", address: "tom@friends.test", state: nil),
            .init(subject: "Your return was delivered", body: "We have your parcel. Refund follows.\nTracking number: 1Z999AA10123456784", from: "Blue Kettle", state: nil),
            .init(subject: "Ваш заказ отправлен", body: "Посылка передана в доставку СДЭК.\nТрек-номер: 1234567890\nОжидаемая дата доставки: \(on(5))", from: "Книжный дом", state: .onTheWay, number: "1234567890", carrier: "СДЭК", shop: "Книжный дом", day: 5),
            .init(subject: "Посылка доставлена", body: "Ваша посылка вручена получателю.\nТрек-номер: RA123456785RU\nПочта России", from: "Почта России", state: .delivered, number: "RA123456785RU", carrier: "Почта России"),
            .init(subject: "Заказ готов к выдаче", body: "Посылка ожидает вас в пункте выдачи.\nТрек-номер: 1234567890", from: "СДЭК", state: .ready, number: "1234567890", carrier: "СДЭК"),
            .init(subject: "Заказ принят", body: "Когда посылка будет отправлена, мы пришлём трек-номер.\nНомер заказа 55512388", from: "Книжный дом", state: nil, orders: ["55512388"]),
            .init(subject: "Ваше замовлення відправлено", body: "Посилка вже в дорозі.\nНомер накладної: 20450123456789\nНова пошта", from: "Книгарня", state: .onTheWay, number: "20450123456789", carrier: "Нова пошта", shop: "Книгарня"),
            .init(subject: "Посилка прибула у відділення", body: "Посилку можна забрати у відділенні 12.\nТТН 20450123456789", from: "Нова пошта", state: .ready, number: "20450123456789", carrier: "Нова пошта"),
            .init(subject: "Votre colis a été expédié", body: "Votre colis est en route.\nNuméro de suivi : 1Z999AA10123456784\nLivraison prévue le \(on(3, "d MMMM yyyy", "fr"))", from: "La Boutique", state: .onTheWay, number: "1Z999AA10123456784", carrier: "UPS", day: 3),
            .init(subject: "Votre colis a été livré", body: "Votre colis a été livré ce matin.\nNuméro de colis : 15501234567890", from: "DPD France", state: .delivered, number: "15501234567890", carrier: "DPD"),
            .init(subject: "Tu pedido está en camino", body: "Tu paquete ha sido enviado.\nNúmero de seguimiento: 1Z999AA10123456784", from: "La Tienda", state: .onTheWay, number: "1Z999AA10123456784", carrier: "UPS"),
            .init(subject: "Paquete entregado", body: "Tu paquete ha sido entregado.\nNúmero de seguimiento: 1Z999AA10123456784", from: "La Tienda", state: .delivered, number: "1Z999AA10123456784", carrier: "UPS"),
            .init(subject: "Il tuo ordine è stato spedito", body: "Il pacco è in viaggio.\nNumero di spedizione: 1Z999AA10123456784\nConsegna prevista: \(on(2, "d MMMM yyyy", "it"))", from: "Il Negozio", state: .onTheWay, number: "1Z999AA10123456784", carrier: "UPS", day: 2),
            .init(subject: "Il pacco è in consegna", body: "Consegna oggi.\nNumero di tracking 1Z999AA10123456784", from: "Il Negozio", state: .today, number: "1Z999AA10123456784", carrier: "UPS", day: 0),
            .init(subject: "Twoja paczka została nadana", body: "Paczka jest w drodze.\nNumer przesyłki: 620012345678901234567890\nInPost", from: "Sklep", state: .onTheWay, number: "620012345678901234567890", carrier: "InPost"),
            .init(subject: "Paczka czeka na odbiór w Paczkomacie", body: "Numer przesyłki: 620012345678901234567890", from: "InPost", state: .ready, number: "620012345678901234567890", carrier: "InPost"),
            .init(subject: "Je pakket is onderweg", body: "Je bestelling is verzonden met PostNL.\nTrack & trace-code: 3SABCD012345678", from: "De Winkel", state: .onTheWay, number: "3SABCD012345678", carrier: "PostNL"),
            .init(subject: "Je pakket is bezorgd", body: "Track & trace: 3SABCD012345678", from: "PostNL", state: .delivered, number: "3SABCD012345678", carrier: "PostNL"),
            .init(subject: "A sua encomenda foi enviada", body: "A encomenda está a caminho.\nNúmero de encomenda: 1Z999AA10123456784", from: "A Loja", state: .onTheWay, number: "1Z999AA10123456784", carrier: "UPS"),
            .init(subject: "Vaše zásilka je na cestě", body: "Číslo zásilky: 13812345678901\nDPD", from: "Obchod", state: .onTheWay, number: "13812345678901", carrier: "DPD"),
            .init(subject: "Din pakke er på vej", body: "Pakkenummer: 1Z999AA10123456784", from: "Butikken", state: .onTheWay, number: "1Z999AA10123456784", carrier: "UPS"),
            .init(subject: "Ditt paket är på väg", body: "Kollinummer: 1Z999AA10123456784", from: "Butiken", state: .onTheWay, number: "1Z999AA10123456784", carrier: "UPS"),
            .init(subject: "ご注文の商品を発送しました", body: "荷物を発送しました。\n追跡番号：123456789012", from: "お店", state: .onTheWay, number: "123456789012"),
            .init(subject: "您的包裹已发货", body: "包裹运输中\n运单号：1234567890123", from: "商店", state: .onTheWay, number: "1234567890123"),
            .init(subject: "Ihre Rechnung", body: "Rechnung zu Ihrer Bestellung 88123412. Lieferung am \(on(-3)). Zahlbar bis \(on(10)).", from: "Lampenladen", state: nil, orders: ["88123412"]),
            .init(subject: "Free delivery on all orders this week", body: "Your order is delivered free of charge when you spend 50.\nShop now", from: "Blue Kettle", state: nil),
            .init(subject: "Ihr Kontoauszug wurde versendet", body: "Ihr Auszug steht bereit.\nKundennummer: 1234567890", from: "Bank", state: nil),
        ]
    }

    static func check() -> [String] {
        var wrong: [String] = []
        for s in all {
            func same<T: Equatable>(_ what: String, _ got: T, _ want: T) { if got != want { wrong.append("parcel, \(s.subject): \(what) \(got), not \(want)") } }
            let p = ParcelReader.read(subject: s.subject, words: s.body, html: nil, from: s.from, address: s.address, sent: .now, orders: s.orders)
            same("state", p?.state, s.state)
            guard let p, s.state != nil else { continue }
            same("item", p.item, s.item)
            same("number", p.number, s.number)
            if s.carrier != nil { same("carrier", p.carrier, s.carrier) }
            if s.shop != nil { same("shop", p.shop, s.shop) }
            same("day", p.day.map { Calendar.current.startOfDay(for: $0) }, s.day.map { Calendar.current.startOfDay(for: Calendar.current.date(byAdding: .day, value: $0, to: .now)!) })
            if let u = p.until, let d = p.day { same("window", "\(LetterSamples.hour(d))–\(LetterSamples.hour(u))", s.window ?? "none") } else { same("window", nil, s.window) }
        }
        // All the letters about one parcel are one line, and it leaves when it has come.
        func item(_ n: Int, _ age: Double) -> (letter: MessageHeader, parcel: Parcel) {
            let s = all[n], date = Date.now.addingTimeInterval(-age * 3600)
            let m = MessageHeader(accountId: "a", mailbox: "INBOX", uid: UInt32(n + 1), subject: s.subject, fromName: s.from, fromAddr: s.address, toAddrs: "", ccAddrs: "", replyTo: "", messageId: "<\(n)@x>", inReplyTo: "", references: "",
                                  dateUnix: Int64(date.timeIntervalSince1970), seen: true, flagged: false, hasAttachments: false, preview: "", size: 0)
            return (m, ParcelReader.read(subject: s.subject, words: s.body, html: nil, from: s.from, address: s.address, sent: date, orders: s.orders)!)
        }
        func lines(_ l: [(letter: MessageHeader, parcel: Parcel)], hidden: Set<String> = []) -> [String] { Parcels.list(l, hidden: hidden, now: .now).map { "\($0.parcel.shop) \($0.parcel.state.rawValue) \($0.parcel.item)" } }
        for (what, got, want) in [("the shop, then the carrier", lines([item(1, 0), item(0, 5)]), ["Lampenladen today "]), ("it has come", lines([item(2, 0), item(1, 1), item(0, 5)]), []),
                                  ("by its order", lines([item(7, 0), item(6, 20)]), ["Amazon.co.uk today Coat Stand with 8 Hooks"]), ("taken out by hand", lines([item(7, 0)], hidden: ["order:306-2704238-5981933"]), []),
                                  ("no news for a month", lines([item(9, 720)]), []), ("two of them", lines([item(9, 2), item(0, 5)]), ["Lampenladen onTheWay ", "Blue Kettle onTheWay "])] where got != want { wrong.append("parcels, \(what): \(got), not \(want)") }
        return wrong
    }
}

extension LetterSamples {
    static func hour(_ d: Date) -> String { let c = Calendar.current.dateComponents([.hour, .minute], from: d); return String(format: "%02d:%02d", c.hour!, c.minute!) }
}
#endif
