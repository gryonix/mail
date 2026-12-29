#if DEBUG
import Foundation

/// Invented letters of every kind the app meets, with what it has to find in each: `check()` reads them all.
enum LetterSamples {
    struct Sample {
        var name: String, subject: String, body: String
        /// Nil when the letter is about no event at all.
        var want: Want?
        var sent = Date.now
    }

    struct Want {
        var title: String, start: Date
        var end: Date?
        var place: String?
        var allDay = false
        /// How many events there are (there and back).
        var count = 1
        var cancelled = false
    }

    /// The day the letters are about.
    static let day = Calendar.current.date(byAdding: .day, value: 20, to: Calendar.current.startOfDay(for: .now))!

    static func at(_ h: Int, _ m: Int = 0, plus days: Int = 0) -> Date {
        let cal = Calendar.current
        return cal.date(bySettingHour: h, minute: m, second: 0, of: cal.date(byAdding: .day, value: days, to: day)!)!
    }

    static func say(_ format: String, _ language: String = "en_GB", plus days: Int = 0) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: language)
        f.dateFormat = format
        return f.string(from: Calendar.current.date(byAdding: .day, value: days, to: day)!)
    }

    static var all: [Sample] { shows + tables + trips + others + nothing + languages + more + last + answers }

    // MARK: Answers

    /// The line above a quoted letter names a day and an hour; the answer names none. As the app writes it in every language.
    private static var answers: [Sample] {
        let heads = ["{date}, {who} писал(а):", "{date}, {who} написа:", "{date}, {who} napsal(a):", "{date}, {who} skrev:", "{date}, {who} schrieb:", "{date}, {who} έγραψε:", "{date}, {who} wrote:", "{date}, {who} escribió:", "{date}, {who} kirjutas:", "{date}, {who} kirjoitti:", "Le {date}, {who} a écrit :", "{date}, scríobh {who}:", "{date}, {who} je napisao/la:", "{date}, {who} írta:", "{date}, {who} ha scritto:", "{date}、{who} のメッセージ:", "{date}, {who} rašė:", "{date}, {who} rakstīja:", "{date}, {who} kiteb/kitbet:", "{date}, {who} schreef:", "{date}, {who} napisał(a):", "{date}, {who} escreveu:", "{date}, {who} a scris:", "{date}, {who} napísal(a):", "{date}, {who} je napisal(a):", "{date}, {who} skrev:", "{date}, {who} написав(ла):", "{date}，{who} 写道：",
                     "On {date} {who} <tom@friends.test> wrote:", "Am {date} schrieb {who}:", "El {date}, {who} escribió:"]
        return heads.flatMap { head -> [Sample] in
            let line = head.replacingOccurrences(of: "{date}", with: say("d MMM yyyy, 16:08")).replacingOccurrences(of: "{who}", with: "Tom Berger")
            return [Sample(name: "an answer: " + head, subject: "Re: Tent for Sunday", body: "Yes, the big one.\n\n\(line)\n> Hi Ben,\n> Can you bring the tent on Sunday?\n> Tom"),
                    // The quote without its marks, as a formatted letter gives it.
                    Sample(name: "a formatted answer: " + head, subject: "AW: Tent", body: "Yes, the big one.\n\n\(line)\nHi Ben,\nCan you bring the tent?\nTom")]
        } + [
            Sample(name: "an answer that names a day", subject: "Re: Dinner", body: "Let us meet on \(say("d MMMM yyyy")) at 19:00.\n\nOn \(say("d MMM yyyy", plus: -5)), 16:08, Tom Berger wrote:\n> When?", want: Want(title: "Dinner", start: at(19))),
            Sample(name: "passed on", subject: "Fwd: Your tickets", body: "Look!\n\n---------- Forwarded message ----------\nFrom: Tickets\nThe Lighthouse\n\(say("d MMMM yyyy")) at 19:30\nHarbour Stage", want: Want(title: "The Lighthouse", start: at(19, 30), place: "Harbour Stage")),
        ]
    }

    // MARK: Shows

    private static var shows: [Sample] {
        let de = say("dd.MM.yyyy"), long = say("EEEE, d. MMMM yyyy", "de_DE")
        return [
            Sample(name: "doors and beginning", subject: "Deine Tickets", body: "Hallo Max,\nschön, dass du dabei bist!\nMondlicht Tour 2027\n\(long)\nEinlass: 18:30 Uhr\nBeginn: 20:00 Uhr\nHalle am Fluss\nUferweg 4, 10115 Berlin\n2x Stehplatz",
                   want: Want(title: "Mondlicht Tour 2027", start: at(20), place: "Halle am Fluss")),
            Sample(name: "labels after the hours", subject: "Ticketbestätigung", body: "Die Seemänner\n\(de) · 19:00 Uhr Einlass · 20:00 Uhr Beginn\nHafenbühne\nIhre Tickets finden Sie im Anhang.",
                   want: Want(title: "Die Seemänner", start: at(20), place: "Hafenbühne")),
            Sample(name: "a deadline before the show", subject: "Ihre Bestellung", body: "Ihre Eintrittskarten\nBestelldatum: \(say("dd.MM.yyyy HH:mm", plus: -20))\nStornierung möglich bis \(say("dd.MM.yyyy", plus: -5)), 18:00 Uhr\nVeranstaltung: Lachabend\nDatum: \(de)\nUhrzeit: 19:30 Uhr\nOrt: Kleines Haus",
                   want: Want(title: "Lachabend", start: at(19, 30), place: "Kleines Haus")),
            Sample(name: "cinema", subject: "Your cinema tickets", body: "Enjoy the film!\nThe Long Orbit\n\(say("EEE d MMM yyyy")) 20:15\nScreen 5, Row G, Seats 7-8\nLumen Cinema, High Street 1",
                   want: Want(title: "The Long Orbit", start: at(20, 15))),
            Sample(name: "the subject has the name", subject: "Your tickets for The Paper Moons are confirmed", body: "Hi Anna,\nThanks for your purchase!\nDate: \(say("MMMM d, yyyy", "en_US"))\nDoors: 6:30 PM\nShow: 7:30 PM\nVenue: Riverside Hall\nOrder total: $98.00",
                   want: Want(title: "The Paper Moons", start: at(19, 30), place: "Riverside Hall")),
            Sample(name: "an American date", subject: "Order confirmed: Winter Gala", body: "You have 2 tickets.\nWinter Gala\n\(say("MM/dd/yyyy")) 7:30 PM\nGrand Theater\nTotal: $120.00",
                   want: Want(title: "Winter Gala", start: at(19, 30), place: "Grand Theater")),
            Sample(name: "an ISO date", subject: "Ticket confirmation", body: "Event: Open Data Day\nWhen: \(say("yyyy-MM-dd")) 09:30 - 17:00\nWhere: Science Park",
                   want: Want(title: "Open Data Day", start: at(9, 30), end: at(17), place: "Science Park")),
            Sample(name: "days without an hour", subject: "Dein Festivalticket", body: "Dein Ticket ist da!\nWiesenklang Festival\n\(de) – \(say("dd.MM.yyyy", plus: 2))\nSeewiese Musterstadt",
                   want: Want(title: "Wiesenklang Festival", start: day, end: Calendar.current.date(byAdding: .day, value: 3, to: day), allDay: true)),
            Sample(name: "a museum day", subject: "Ihre Eintrittskarten", body: "Museum der Farben\nDatum: \(de)\n2 x Erwachsene\nGesamt: 24,00 €", want: Want(title: "Museum der Farben", start: day, allDay: true)),
            Sample(name: "one line", subject: "E-Ticket", body: "Vielen Dank! Ihr Ticket: Kammerkonzert, \(say("EE dd.MM.yy", "de_DE")), 18.30 Uhr, Rathaussaal", want: Want(title: "Kammerkonzert", start: at(18, 30))),
            Sample(name: "opened long after it was sent", subject: "Your tickets", body: "The Lighthouse\n\(say("d MMMM yyyy")) at 19:30\nHarbour Stage", want: Want(title: "The Lighthouse", start: at(19, 30), place: "Harbour Stage"), sent: .now.addingTimeInterval(-200 * 86400)),
            Sample(name: "a sports match", subject: "Your match tickets", body: "Red Rovers vs. Blue United\n\(say("EEEE d MMMM yyyy")), kick-off 15:30\nGreenfield Stadium", want: Want(title: "Red Rovers vs. Blue United", start: at(15, 30), place: "Greenfield Stadium")),
        ]
    }

    // MARK: Tables and rooms

    private static var tables: [Sample] {
        [
            Sample(name: "a table", subject: "Your reservation at Osteria Bella is confirmed", body: "Table for 2\n\(say("EEEE, MMMM d, yyyy", "en_US")) at 7:30 PM\nOsteria Bella\n12 Market Street", want: Want(title: "Osteria Bella", start: at(19, 30))),
            Sample(name: "a table in German", subject: "Reservierungsbestätigung – Gasthaus Linde", body: "Hallo Max,\nwir freuen uns auf deinen Besuch!\nDatum: \(say("dd.MM.yyyy"))\nUhrzeit: 19:00 Uhr\nPersonen: 4\nRestaurant: Gasthaus Linde", want: Want(title: "Gasthaus Linde", start: at(19))),
            Sample(name: "a hotel", subject: "Booking confirmation 48213377", body: "Your booking is confirmed.\nHotel Seeblick\nCheck-in: \(say("EEE, d MMM yyyy")) (from 15:00)\nCheck-out: \(say("EEE, d MMM yyyy", plus: 3)) (until 11:00)\nFree cancellation until \(say("d MMM yyyy", plus: -2)) 23:59\nTotal: € 312.00",
                   want: Want(title: "Hotel Seeblick", start: day, end: Calendar.current.date(byAdding: .day, value: 4, to: day), allDay: true)),
            Sample(name: "a hotel in German", subject: "Ihre Buchung im Hotel Alpenblick", body: "Anreise\n\(say("dd.MM.yyyy")) ab 15:00 Uhr\nAbreise\n\(say("dd.MM.yyyy", plus: 2)) bis 10:00 Uhr\nZimmer: Doppelzimmer", want: Want(title: "Hotel Alpenblick", start: day, end: Calendar.current.date(byAdding: .day, value: 3, to: day), allDay: true)),
        ]
    }

    // MARK: Trips

    private static var trips: [Sample] {
        [
            Sample(name: "a train", subject: "Ihre Fahrkarte (Auftrag 123456789012)", body: "Hinfahrt am \(say("dd.MM.yyyy"))\nBerlin Hbf → München Hbf\nICE 1005\nab 10:05 Uhr Gleis 3\nan 14:02 Uhr Gleis 18\nWagen 7, Sitzplatz 45", want: Want(title: "Berlin Hbf → München Hbf", start: at(10, 5), end: at(14, 2))),
            Sample(name: "there and back", subject: "Buchungsbestätigung", body: "Ihre Fahrkarten\nHinfahrt: \(say("dd.MM.yyyy"))\nKöln Hbf → Hamburg Hbf\nAbfahrt: 08:10 Ankunft: 12:14\nRückfahrt: \(say("dd.MM.yyyy", plus: 2))\nHamburg Hbf → Köln Hbf\nAbfahrt: 17:46 Ankunft: 21:50",
                   want: Want(title: "Köln Hbf → Hamburg Hbf", start: at(8, 10), end: at(12, 14), count: 2)),
            Sample(name: "a flight", subject: "Your booking confirmation ABC123", body: "Flight LX 1072\nFrankfurt (FRA) – Zurich (ZRH)\n\(say("d MMM yyyy"))\nDeparture: 10:05\nArrival: 11:00\nCheck-in closes 45 minutes before departure.", want: Want(title: "Frankfurt (FRA) → Zurich (ZRH)", start: at(10, 5), end: at(11))),
            Sample(name: "a flight with from and to", subject: "Boarding pass", body: "From: Lisbon\nTo: Porto\nDate: \(say("dd/MM/yyyy"))\nBoarding: 07:20\nDeparture: 08:00\nArrival: 08:55\nSeat 12A\nTicket 123", want: Want(title: "Lisbon → Porto", start: at(8), end: at(8, 55))),
            Sample(name: "a train in Russian", subject: "Электронный билет", body: "Поезд 017А Москва — Казань\nОтправление: \(say("dd.MM.yyyy")) 21:08\nПрибытие: \(say("dd.MM.yyyy", plus: 1)) 08:43\nВагон 5, место 12", want: Want(title: "Москва → Казань", start: at(21, 8), end: at(8, 43, plus: 1))),
            Sample(name: "a train in French", subject: "Confirmation de votre voyage", body: "Vos billets\nParis Gare de Lyon → Lyon Part-Dieu\n\(say("EEEE d MMMM yyyy", "fr_FR"))\nDépart 14h00\nArrivée 15h58\nTGV 6621", want: Want(title: "Paris Gare de Lyon → Lyon Part-Dieu", start: at(14), end: at(15, 58))),
            Sample(name: "a bus", subject: "Deine Buchung #300412", body: "Dresden – Prag\n\(say("EE, dd.MM.yyyy", "de_DE"))\n09:15 Dresden, Hauptbahnhof\n11:10 Prag, Busbahnhof\nDein Busticket ist im Anhang.", want: Want(title: "Dresden → Prag", start: at(9, 15), end: at(11, 10))),
        ]
    }

    // MARK: Without tickets

    private static var others: [Sample] {
        [
            Sample(name: "a doctor", subject: "Terminbestätigung", body: "Sehr geehrter Herr Muster,\nhiermit bestätigen wir Ihren Termin am \(say("dd.MM.yyyy")) um 10:30 Uhr.\nPraxis Dr. Beispiel", want: Want(title: "Terminbestätigung", start: at(10, 30))),
            Sample(name: "a doctor in a table", subject: "Terminerinnerung", body: "Datum: \(say("dd.MM.yyyy"))\nUhrzeit: 10:30 Uhr\nBehandler: Dr. Beispiel", want: Want(title: "Terminerinnerung", start: at(10, 30))),
            Sample(name: "an old letter without a year", subject: "Dinner", body: "See you on \(say("d MMMM")) at 19:30.", want: nil, sent: .now.addingTimeInterval(-400 * 86400)),
            Sample(name: "a school", subject: "Elternabend 7b", body: "Liebe Eltern,\nder Elternabend findet am \(say("EEEE, 'den' d. MMMM", "de_DE")), von 19.00 bis 20.30 Uhr in Raum 12 statt.", want: Want(title: "Elternabend 7b", start: at(19), end: at(20, 30))),
            Sample(name: "a call in Spanish", subject: "Reunión de proyecto", body: "Hola, nos vemos el \(say("d 'de' MMMM 'de' yyyy", "es_ES")) a las 16:00.", want: Want(title: "Reunión de proyecto", start: at(16))),
            Sample(name: "a call in Polish", subject: "Spotkanie", body: "Dzień dobry, spotykamy się \(say("d MMMM yyyy", "pl_PL")) o godz. 16:00.", want: Want(title: "Spotkanie", start: at(16))),
            Sample(name: "a call in Dutch", subject: "Overleg", body: "We zien elkaar op \(say("d MMMM yyyy", "nl_NL")) om 16.00 uur.", want: Want(title: "Overleg", start: at(16))),
        ]
    }

    private static var nothing: [Sample] {
        [
            Sample(name: "an invoice", subject: "Rechnung 2026-1234", body: "Rechnungsdatum: \(say("dd.MM.yyyy", plus: -21))\nZahlbar bis \(say("dd.MM.yyyy"))\nGesamt: 49,00 €", want: nil),
            Sample(name: "a help desk", subject: "Ticket #4182 updated", body: "Your ticket #4182 has been updated.\nWe will reply by \(say("d MMMM yyyy")).", want: nil),
            Sample(name: "a ticket shop's newsletter", subject: "Die besten Shows im Winter", body: "Jetzt Tickets sichern!\nMondlicht Tour\n\(say("dd.MM.yyyy")), 20:00 Uhr\nLachabend\n\(say("dd.MM.yyyy", plus: 1)), 19:30 Uhr\nKammerkonzert\n\(say("dd.MM.yyyy", plus: 4)), 18:00 Uhr\nWinter Gala\n\(say("dd.MM.yyyy", plus: 9)), 20:00 Uhr", want: nil),
            Sample(name: "a ticket that is valid until", subject: "Dein Gutschein", body: "Dein Gutschein für 2 Tickets ist gültig bis \(say("dd.MM.yyyy")).", want: nil),
            Sample(name: "tickets for sale", subject: "Vorverkauf startet", body: "Der Ticketverkauf startet bald. Mehr dazu auf unserer Seite.", want: nil),
            Sample(name: "a shop order", subject: "Order confirmed", body: "Order placed: \(say("d MMMM yyyy", plus: -20)) 10:12\n1 x Coat stand\nReturns accepted until \(say("d MMMM yyyy")).", want: nil),
        ]
    }

    // MARK: Written after the rules, as other senders write

    private static var more: [Sample] {
        let after = { (n: Int) in Calendar.current.date(byAdding: .day, value: n, to: day) }
        return [
            Sample(name: "from … to", subject: "Your order for Startup Night", body: "You're going!\nStartup Night\n\(say("EEEE, MMMM d, yyyy", "en_US")) from 7:00 PM to 10:00 PM (CET)\nThe Loft\nAdd to calendar", want: Want(title: "Startup Night", start: at(19), end: at(22), place: "The Loft")),
            Sample(name: "in a sentence", subject: "Reservation confirmed", body: "Dear Anna,\nyour reservation for 4 people at Villa Verde on \(say("EEEE d MMMM")) at 19:30 is confirmed.\nWe look forward to seeing you!", want: Want(title: "Villa Verde", start: at(19, 30))),
            Sample(name: "in a German sentence", subject: "Dein Tisch bei Sakura ist reserviert", body: "Hallo Max,\ndein Tisch für 2 Personen ist am \(say("EE, dd.MM.yyyy", "de_DE")) um 19 Uhr reserviert.", want: Want(title: "Sakura", start: at(19))),
            Sample(name: "a whole hour", subject: "Ihre Konzertkarten", body: "Winterserenade\n\(say("EE., d. MMMM yyyy", "de_DE")), 20 Uhr\nSchlosskirche\nReihe 4, Platz 12", want: Want(title: "Winterserenade", start: at(20), place: "Schlosskirche")),
            Sample(name: "stops in a table", subject: "Ihre Online-Fahrkarte", body: "Ihre Verbindung: Berlin Hbf → Leipzig Hbf\nHalt Datum Zeit Gleis\nBerlin Hbf \(say("dd.MM.")) ab 10:05 3\nLeipzig Hbf \(say("dd.MM.")) an 11:18 11", want: Want(title: "Berlin Hbf → Leipzig Hbf", start: at(10, 5), end: at(11, 18))),
            Sample(name: "an Italian train", subject: "Il tuo biglietto", body: "Roma Termini - Milano Centrale\nPartenza: \(say("dd/MM/yyyy")) ore 10:00\nArrivo: \(say("dd/MM/yyyy")) ore 13:10\nTreno 9620, Carrozza 4", want: Want(title: "Roma Termini → Milano Centrale", start: at(10), end: at(13, 10))),
            Sample(name: "a Spanish cinema", subject: "Tus entradas de cine", body: "Película: La isla de papel\nFecha: \(say("dd/MM/yyyy"))\nHora: 20:15h\nCine: Cines Alameda\nSala 3", want: Want(title: "La isla de papel", start: at(20, 15))),
            Sample(name: "a Polish theatre", subject: "Potwierdzenie zakupu biletów", body: "Dziękujemy za zakup!\nWydarzenie: Nocny pociąg\nData: \(say("d MMMM yyyy", "pl_PL"))\nGodzina: 19:00\nMiejsce: Teatr Mały", want: Want(title: "Nocny pociąg", start: at(19), place: "Teatr Mały")),
            Sample(name: "a Russian theatre", subject: "Ваш заказ оформлен", body: "Спектакль «Ночной поезд»\n\(say("d MMMM yyyy", "ru_RU")), 19:00\nМалая сцена\nБилеты: 2 шт.\nОплачено: 3000 ₽", want: Want(title: "Спектакль «Ночной поезд»", start: at(19), place: "Малая сцена")),
            Sample(name: "a Ukrainian train", subject: "Ваш квиток", body: "Поїзд 091К Київ – Львів\nВідправлення: \(say("dd.MM.yyyy")) 22:41\nПрибуття: \(say("dd.MM.yyyy", plus: 1)) 06:02", want: Want(title: "Київ → Львів", start: at(22, 41), end: at(6, 2, plus: 1))),
            Sample(name: "a hotel with hours", subject: "Danke! Ihre Buchung in der Unterkunft Haus am See ist bestätigt", body: "Haus am See\nCheck-in \(say("EEEE, d. MMMM yyyy", "de_DE")) (15:00–22:00)\nCheck-out \(say("EEEE, d. MMMM yyyy", "de_DE", plus: 2)) (07:00–11:00)\nIhre Reservierung: 2 Nächte, 1 Zimmer", want: Want(title: "Haus am See", start: day, end: after(3), allDay: true)),
            Sample(name: "a stay in one line", subject: "Reservation confirmed for Blue Cottage", body: "Blue Cottage\nCheck-in: \(say("MMM d, yyyy", "en_US"))\nCheckout: \(say("MMM d, yyyy", "en_US", plus: 3))\n3 nights, 2 guests", want: Want(title: "Blue Cottage", start: day, end: after(4), allDay: true)),
            Sample(name: "forwarded", subject: "Fwd: Your tickets", body: "---------- Forwarded message ---------\nFrom: Ticket Shop <shop@example.test>\nDate: \(say("EEE, d MMM yyyy", plus: -20)) at 10:12\nSubject: Your tickets\nTo: Anna <anna@example.test>\n\nThe Glass Garden\n\(say("EEE d MMMM yyyy")), 19:30\nOld Mill", want: Want(title: "The Glass Garden", start: at(19, 30), place: "Old Mill")),
            Sample(name: "a barber", subject: "Appointment confirmed", body: "Hi Max, your appointment is on \(say("EEEE, MMMM d", "en_US")) at 3:15 PM with Sam.", want: Want(title: "Appointment confirmed", start: at(15, 15))),
            Sample(name: "a webinar", subject: "You are registered: Gardening Basics", body: "Gardening Basics\nDate & time: \(say("MMM d, yyyy", "en_US")) 05:00 PM\nJoin: https://meet.google.com/abc-defg-hij", want: Want(title: "Gardening Basics", start: at(17))),
            Sample(name: "called off", subject: "Abgesagt: Winterserenade", body: "Leider muss die Veranstaltung abgesagt werden. Ihre Tickets werden erstattet.\nWinterserenade\n\(say("dd.MM.yyyy")), 20:00 Uhr", want: Want(title: "Winterserenade", start: at(20), cancelled: true)),
            Sample(name: "moved", subject: "Terminverlegung: Winterserenade", body: "Die Veranstaltung wird vom \(say("dd.MM.yyyy")) auf den \(say("dd.MM.yyyy", plus: 7)), 20:00 Uhr, verlegt. Ihre Tickets bleiben gültig.\nWinterserenade", want: Want(title: "Winterserenade", start: at(20, plus: 7))),
            Sample(name: "a flight there and back in a table", subject: "Booking reference QX7P2L", body: "Your flights\nOutbound \(say("EEE d MMM yyyy"))\nLondon Heathrow (LHR) → Rome Fiumicino (FCO)\n07:15 – 10:50\nReturn \(say("EEE d MMM yyyy", plus: 4))\nRome Fiumicino (FCO) → London Heathrow (LHR)\n18:05 – 19:55\nTotal paid: £210.40",
                   want: Want(title: "London Heathrow (LHR) → Rome Fiumicino (FCO)", start: at(7, 15), end: at(10, 50), count: 2)),
            Sample(name: "two shows in one order", subject: "Bestellbestätigung", body: "Ihre Tickets\nWinterserenade\n\(say("dd.MM.yyyy")), 20:00 Uhr\nSchlosskirche\nLachabend\n\(say("dd.MM.yyyy", plus: 3)), 19:30 Uhr\nKleines Haus", want: Want(title: "Winterserenade", start: at(20), place: "Schlosskirche", count: 2)),
            Sample(name: "a tour", subject: "Your ticket: Castle Tour", body: "Castle Tour\nEntry time: \(say("d MMM yyyy")), 11:30\nMeeting point: Main gate", want: Want(title: "Castle Tour", start: at(11, 30))),
            Sample(name: "a Dutch show", subject: "Je tickets voor De Vuurtoren", body: "De Vuurtoren\n\(say("EEEE d MMMM yyyy", "nl_NL"))\nZaal open: 19.30 uur\nAanvang: 20.15 uur\nStadsschouwburg", want: Want(title: "De Vuurtoren", start: at(20, 15), place: "Stadsschouwburg")),
            Sample(name: "a Czech show", subject: "Vaše vstupenky", body: "Noční vlak\n\(say("d. MMMM yyyy", "cs_CZ")) v 19:00\nDivadlo Pod věží\nVstupenky: 2", want: Want(title: "Noční vlak", start: at(19), place: "Divadlo Pod věží")),
            Sample(name: "a Japanese ticket", subject: "【予約完了】チケット", body: "公演名: 冬の音楽会\n日時: \(say("yyyy年M月d日(EEE)", "ja_JP")) 開場 18:30 開演 19:00\n会場: みなとホール", want: Want(title: "冬の音楽会", start: at(19), place: "みなとホール")),
            Sample(name: "a subscription that renews", subject: "Your subscription", body: "Your plan renews on \(say("d MMMM yyyy")). No action needed.", want: nil),
            Sample(name: "opening hours", subject: "Danke für Ihre Reservierung", body: "Wir melden uns in Kürze mit einer Bestätigung.\nÖffnungszeiten: 10:00 – 18:00 Uhr", want: nil),
            Sample(name: "a sale", subject: "Nur bis Sonntag: 20 % auf alle Tickets", body: "Aktion gültig vom \(say("dd.MM.yyyy", plus: -18)) bis \(say("dd.MM.yyyy")).\nJetzt Tickets sichern!", want: nil),
        ]
    }

    private static var last: [Sample] {
        let after = { (n: Int) in Calendar.current.date(byAdding: .day, value: n, to: day) }
        let filler = String(repeating: "Bitte beachten Sie die Hausordnung und kommen Sie rechtzeitig, damit alle einen schönen Abend haben.\n", count: 60)
        return [
            Sample(name: "the hour above the day", subject: "Your e-ticket", body: "Harbour Lights\n7:30 PM\n\(say("EEEE, MMMM d, yyyy", "en_US"))\nPier Stage\nGeneral admission x2", want: Want(title: "Harbour Lights", start: at(19, 30), place: "Pier Stage")),
            Sample(name: "small print with hours", subject: "Ihre Tickets für Lachabend", body: "Lachabend\n\(say("EEEE, dd.MM.yyyy", "de_DE"))\n19:30 Uhr\nKleines Haus\nAbendkasse ab 18:00 Uhr geöffnet\nHotline: Mo–Fr 9:00–18:00 Uhr\nBestellt am \(say("dd.MM.yyyy", plus: -20))", want: Want(title: "Lachabend", start: at(19, 30), place: "Kleines Haus")),
            Sample(name: "a long letter", subject: "Ihre Eintrittskarten", body: "Winterserenade\n\(say("dd.MM.yyyy")), 20:00 Uhr\nSchlosskirche\n" + filler, want: Want(title: "Winterserenade", start: at(20), place: "Schlosskirche")),
            Sample(name: "a French show", subject: "Confirmation de réservation - Le Petit Théâtre", body: "Bonjour,\nVotre réservation est confirmée.\nSpectacle : La Nuit des Lampions\nDate : \(say("EEEE d MMMM yyyy", "fr_FR")) à 20h30\nLieu : Le Petit Théâtre\n2 places", want: Want(title: "La Nuit des Lampions", start: at(20, 30), place: "Le Petit Théâtre")),
            Sample(name: "a French restaurant", subject: "Votre table chez Lucette", body: "Votre réservation pour 2 personnes chez Lucette le \(say("d MMMM", "fr_FR")) à 20h est confirmée.", want: Want(title: "Lucette", start: at(20))),
            Sample(name: "an Italian table", subject: "Prenotazione confermata", body: "Trattoria da Nino\n\(say("EEEE d MMMM", "it_IT")), ore 20:30\n4 persone", want: Want(title: "Trattoria da Nino", start: at(20, 30))),
            Sample(name: "a Portuguese concert", subject: "Os seus bilhetes", body: "Noite de Fado\nData: \(say("dd/MM/yyyy"))\nHora: 21h30\nLocal: Casa da Música", want: Want(title: "Noite de Fado", start: at(21, 30), place: "Casa da Música")),
            Sample(name: "a Swedish train", subject: "Din biljett", body: "Stockholm C - Göteborg C\n\(say("d MMMM yyyy", "sv_SE"))\nAvgång 08.14\nAnkomst 11.20\nTåg 421, vagn 3, plats 12", want: Want(title: "Stockholm C → Göteborg C", start: at(8, 14), end: at(11, 20))),
            Sample(name: "a flight in German", subject: "Buchungsbestätigung – XY12AB", body: "Ihr Flug\nXY 456\nVon: Berlin (BER)\nNach: Wien (VIE)\nDatum: \(say("d. MMM yyyy", "de_DE"))\nAbflug: 06:45\nAnkunft: 08:00\nBoarding: 06:15", want: Want(title: "Berlin (BER) → Wien (VIE)", start: at(6, 45), end: at(8))),
            Sample(name: "a boarding pass in capitals", subject: "Your boarding pass", body: "BER - VIE\n\(say("ddMMM", "en_US").uppercased())\nFlight XY456 \(say("d MMM yyyy")) Departure 06:45", want: Want(title: "BER → VIE", start: at(6, 45))),
            Sample(name: "a night train", subject: "Reservierung Nachtzug", body: "Wien Hbf → Venezia S.L.\nAbfahrt: \(say("dd.MM.yyyy")), 21:27 Uhr\nAnkunft: \(say("dd.MM.yyyy", plus: 1)), 08:34 Uhr\nAbteil 21", want: Want(title: "Wien Hbf → Venezia S.L.", start: at(21, 27), end: at(8, 34, plus: 1))),
            Sample(name: "a bus in Polish", subject: "Twój bilet autobusowy", body: "Kraków – Wrocław\nOdjazd: \(say("dd.MM.yyyy")) 12:15\nPrzyjazd: \(say("dd.MM.yyyy")) 15:40", want: Want(title: "Kraków → Wrocław", start: at(12, 15), end: at(15, 40))),
            Sample(name: "a rented car", subject: "Your car rental reservation", body: "Pick-up: \(say("d MMM yyyy")) 10:00\nReturn: \(say("d MMM yyyy", plus: 3)) 09:00\nLocation: Airport desk", want: Want(title: "Your car rental reservation", start: at(10), end: at(9, plus: 3))),
            Sample(name: "a festival by its days", subject: "Your festival pass", body: "Greenwood Festival\n\(say("d")) - \(say("d MMMM yyyy", plus: 2))\nGreenwood Park\nWeekend ticket", want: Want(title: "Greenwood Festival", start: day, end: after(3), allDay: true)),
            Sample(name: "a day pass for the pool", subject: "Dein Online-Ticket", body: "Tageskarte Sonnenbad\nGültig am \(say("dd.MM.yyyy"))\n1x Erwachsener", want: Want(title: "Tageskarte Sonnenbad", start: day, allDay: true)),
            Sample(name: "a vaccination", subject: "Ваша запись подтверждена", body: "Вы записаны к врачу \(say("d MMMM", "ru_RU")) в 14:20.\nКабинет 12", want: Want(title: "Ваша запись подтверждена", start: at(14, 20))),
            Sample(name: "a meeting among other words", subject: "Projektstand", body: "Hallo zusammen,\nder Bericht vom \(say("dd.MM.yyyy", plus: -30)) ist fertig. Nächstes Treffen: \(say("dd.MM.")), 14:00 Uhr, Raum Elbe.", want: Want(title: "Projektstand", start: at(14))),
            Sample(name: "a price alert", subject: "Flight prices dropped", body: "Berlin → Rome from €49\nBook by \(say("d MMMM yyyy", plus: -10)) 23:59.\nFly between February and May.", want: nil),
            Sample(name: "a bank", subject: "Ihre neue Kreditkarte", body: "Ihre Karte ist gültig bis \(say("MM/yy")). Bitte aktivieren Sie sie bis zum \(say("dd.MM.yyyy")).", want: nil),
            Sample(name: "a rating after the visit", subject: "How was your booking?", body: "You visited Villa Verde on \(say("d MMMM yyyy", plus: -25)) at 19:30. Tell us how it was!", want: nil),
            Sample(name: "a thank you", subject: "Danke", body: "Danke für die Karten! Liebe Grüße", want: nil),
            Sample(name: "a deadline at a help desk", subject: "Your support ticket", body: "Ticket ID: 88213\nCreated: \(say("d MMM yyyy", plus: -20)) 10:12\nSLA due: \(say("d MMM yyyy")) 18:00", want: Want(title: "Your support ticket", start: at(18))),
        ]
    }

    // MARK: Every language of the app

    /// The same booking as a shop writes it in each language, with the date the way that language writes it.
    private static var languages: [Sample] {
        [("bg", "Вашите билети", "Билети: 2"), ("cs", "Vaše vstupenky", "Vstupenky: 2"), ("da", "Dine billetter", "Billetter: 2"), ("de", "Ihre Karten", "Karten: 2"), ("el", "Τα εισιτήριά σας", "Εισιτήρια: 2"),
         ("en_GB", "Your tickets", "Tickets: 2"), ("en_US", "Your tickets", "Tickets: 2"), ("es", "Tus entradas", "Entradas: 2"), ("et", "Sinu piletid", "Piletid: 2"), ("fi", "Lippusi", "Liput: 2"),
         ("fr", "Vos billets", "Billets : 2"), ("ga", "Do thicéid", "Ticéid: 2"), ("hr", "Vaše ulaznice", "Ulaznice: 2"), ("hu", "Az Ön jegyei", "Jegyek: 2"), ("it", "I tuoi biglietti", "Biglietti: 2"),
         ("ja", "チケットのご予約", "チケット: 2"), ("lt", "Jūsų bilietai", "Bilietai: 2"), ("lv", "Jūsu biļetes", "Biļetes: 2"), ("mt", "Il-biljetti tiegħek", "Biljetti: 2"), ("nl", "Je kaartjes", "Kaartjes: 2"),
         ("pl", "Twoje bilety", "Bilety: 2"), ("pt_PT", "Os seus bilhetes", "Bilhetes: 2"), ("ro", "Biletele dvs.", "Bilete: 2"), ("ru", "Ваши билеты", "Билеты: 2"), ("sk", "Vaše vstupenky", "Vstupenky: 2"),
         ("sl", "Vaše vstopnice", "Vstopnice: 2"), ("sv", "Dina biljetter", "Biljetter: 2"), ("uk", "Ваші квитки", "Квитки: 2"), ("zh_Hans", "您的门票", "门票: 2"), ("tr", "Biletleriniz", "Bilet: 2"), ("nb", "Dine billetter", "Billetter: 2")]
            .flatMap { language, subject, tickets in
                [DateFormatter.Style.full, .long].map { style in
                    let f = DateFormatter()
                    f.locale = Locale(identifier: language)
                    f.dateStyle = style
                    f.timeStyle = .short
                    return Sample(name: "\(language) \(style == .full ? "full" : "long")", subject: subject, body: "Aurora Borealis\n\(f.string(from: at(19, 30)))\nTeatro Aurora Arena\n\(tickets)", want: Want(title: "Aurora Borealis", start: at(19, 30)))
                }
            }
    }

    /// What goes wrong, a line each.
    static func check() -> [String] {
        // As plain words, as a page of rows, and as a table with the label and what it says in cells of their own.
        let ways: [(String, (String) -> String)] = [("", { $0 }), (" (page)", { page($0, cells: false) }), (" (table)", { page($0, cells: true) })]
        return all.flatMap { s in ways.flatMap { read(s, as: $0.0, $0.1(s.body)) } }
    }

    private static func page(_ body: String, cells: Bool) -> String {
        let rows = body.split(separator: "\n").map { line -> String in
            let safe = line.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            guard cells, let r = safe.range(of: ": ") else { return "<tr>\n<td style=\"color:#333\">\(safe)</td>\n</tr>" }
            return "<tr>\n  <td>\(safe[..<r.upperBound])</td>\n  <td><b>\(safe[r.upperBound...])</b></td></tr>"
        }
        return MailEvents.plain(html: "<html><head><title>1.1.2030 10:00</title></head><body><table>\n" + rows.joined(separator: "\n") + "\n</table></body></html>")
    }

    private static func read(_ s: Sample, as way: String, _ body: String) -> [String] {
        [s].flatMap { s -> [String] in
            let got = MailEvents.inWords(subject: s.subject, body: body, sent: s.sent)
            guard let want = s.want else { return got.isEmpty ? [] : ["\(s.name)\(way): \(got.map { "\($0.title) \($0.start)" }) where there is nothing"] }
            guard let e = got.first else { return ["\(s.name)\(way): nothing found"] }
            var wrong: [String] = []
            func same<T: Equatable>(_ what: String, _ got: T, _ want: T) { if got != want { wrong.append("\(s.name)\(way): \(what) \(got), not \(want)") } }
            same("title", e.title, want.title)
            same("start", e.start, want.start)
            same("all day", e.allDay, want.allDay)
            same("events", got.count, want.count)
            same("cancelled", e.cancelled, want.cancelled)
            if let end = want.end { same("end", e.end, end) }
            if let place = want.place, !e.location.hasPrefix(place) { wrong.append("\(s.name)\(way): place \(e.location), not \(place)") }
            return wrong
        }
    }
}
#endif
