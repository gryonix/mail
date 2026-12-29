import Foundation

/// What a shopping list is and which aisle a thing on it lies in, as Apple's "Groceries" lists do. Words in Russian,
/// Ukrainian, German and English; everything is decided on the device.
enum Groceries {
    enum Aisle: CaseIterable {
        case produce, bakery, dairy, meat, dry, sweets, drinks, frozen, home, care, pets

        var title: String {
            switch self {
            case .produce: String(localized: "Фрукты и овощи")
            case .bakery: String(localized: "Хлеб и выпечка")
            case .dairy: String(localized: "Молочное и яйца")
            case .meat: String(localized: "Мясо и рыба")
            case .dry: String(localized: "Бакалея")
            case .sweets: String(localized: "Сладости и закуски")
            case .drinks: String(localized: "Напитки")
            case .frozen: String(localized: "Замороженное")
            case .home: String(localized: "Для дома")
            case .care: String(localized: "Гигиена и здоровье")
            case .pets: String(localized: "Для животных")
            }
        }
    }

    static var other: String { String(localized: "Другое") }
    /// As one walks through the shop, what is not known at the end.
    static let order: [String] = Aisle.allCases.map(\.title) + [other]
    static func aisle(of title: String) -> String { find(title)?.title ?? other }

    /// A list that is called so is for shopping, until the person says otherwise.
    static func isNamed(_ title: String) -> Bool {
        names.contains(title.lowercased().filter { $0.isLetter || $0 == " " }.trimmingCharacters(in: .whitespaces))
    }
    private static let names: Set<String> = [
        "покупки", "список покупок", "продукты", "список продуктов", "супермаркет", "продукти", "список продуктів",
        "einkauf", "einkäufe", "einkaufen", "einkaufsliste", "einkaufszettel", "lebensmittel", "supermarkt",
        "groceries", "grocery", "grocery list", "shopping list", "supermarket",
        "courses", "liste de courses", "lista de la compra", "lista de compras", "lista della spesa", "zakupy", "lista zakupów", "boodschappen", "boodschappenlijst",
    ]

    /// The best word decides: a whole word over the end of one ("Vollmilch" is milk), that over its beginning ("помидоры").
    /// Of two as good, the one that names the thing: the last in German and English ("apple juice"), the first in Russian.
    static func find(_ title: String) -> Aisle? {
        let line = title.lowercased().replacingOccurrences(of: "ё", with: "е")
        for (phrase, aisle) in phrases where line.contains(phrase) { return aisle }
        var best: (score: Int, aisle: Aisle)?
        for token in line.split(whereSeparator: { !$0.isLetter }).map(String.init) {
            guard let (score, aisle) = match(token) else { continue }
            let latin = token.unicodeScalars.first.map { $0.value < 0x250 } ?? false
            if best == nil || score > best!.score || score == best!.score && latin { best = (score, aisle) }
        }
        return best?.aisle
    }

    /// 3 a whole word, 2 the end of a German one, 1 the beginning.
    private static func match(_ token: String) -> (Int, Aisle)? {
        if let a = words[token] { return (3, a) }
        let latin = token.unicodeScalars.first.map { $0.value < 0x250 } ?? false, n = token.count
        if latin, n > 2 {
            // The longest end first: "Milchreis" is rice, not ice.
            for k in stride(from: n - 1, through: 2, by: -1) {
                let end = String(token.suffix(k))
                if k > 2 || end == "öl" || end == "ei", let a = words[end] { return (2, a) }
            }
        }
        for k in stride(from: n - 1, through: latin ? 4 : 3, by: -1) where k > 0 {
            if let a = words[String(token.prefix(k))] { return (1, a) }
        }
        return nil
    }

    private static let phrases: [(String, Aisle)] = [
        ("туалетная бумага", .home), ("бумажные полотенца", .home), ("средство для", .home), ("зубная", .care), ("зубную", .care), ("корм для", .pets), ("для кошек", .pets), ("для собак", .pets),
        ("сливочное масло", .dairy), ("масло сливочное", .dairy), ("ice cream", .frozen), ("olive oil", .dry), ("toilet paper", .home), ("paper towel", .home), ("dish soap", .home), ("cat food", .pets), ("dog food", .pets), ("cat litter", .pets),
        ("peanut butter", .dry), ("арахисовая паста", .dry), ("морская капуста", .dry), ("сухое молоко", .dry), ("sour cream", .dairy), ("coconut milk", .dry), ("green beans", .produce), ("sweet potato", .produce), ("bell pepper", .produce),
        ("подсолнечн", .dry), ("оливков", .dry), ("растительное масло", .dry), ("масло растительное", .dry), ("sparkling water", .drinks), ("влажные салфетки", .care), ("замороженн", .frozen), ("tiefkühl", .frozen), ("tiefgefroren", .frozen), ("frozen", .frozen),
    ]

    private static let words: [String: Aisle] = {
        let lists: [(Aisle, String)] = [
            (.produce, """
            яблок яблоки банан груш апельсин мандарин лимон лайм грейпфрут виноград клубник малин черник голубик ежевик смородин вишн черешн слив персик нектарин абрикос киви манго ананас арбуз дын хурм гранат авокадо инжир фрукт ягод
            помидор томаты томат черри огур картоф картош морков лук чеснок капуст брокколи кабачк кабачок баклажан перец перцы свекл свекол редис реди салат руккол шпинат укроп петрушк кинз базилик сельдере спарж тыкв имбир гриб шампиньон зелень овощ кукуруз фасоль стручков
            яблук полуниц цибул часник буряк огірк картопл моркв помідор капуст гарбуз овоч
            apfel äpfel birne birnen banane bananen orange orangen mandarine mandarinen clementinen zitrone zitronen limette limetten grapefruit traube trauben erdbeere erdbeeren himbeeren blaubeeren heidelbeeren brombeeren beeren johannisbeeren kirschen pflaumen pfirsich pfirsiche nektarinen aprikosen kiwi mango ananas melone avocado avocados feigen granatapfel obst gemüse
            tomate tomaten gurke gurken kartoffel kartoffeln karotte karotten möhre möhren zwiebel zwiebeln knoblauch kohl blumenkohl brokkoli rosenkohl zucchini aubergine paprika salat rucola spinat feldsalat radieschen rote rüben sellerie lauch porree spargel kürbis ingwer pilze champignons petersilie schnittlauch basilikum dill koriander kräuter mais bohnen erbsen fenchel
            apple apples pear pears banana bananas oranges lemon lemons lime limes grapes strawberry strawberries raspberries blueberries berries cherries plums peach peaches pineapple watermelon melon fruit vegetables veggies
            tomato tomatoes cucumber cucumbers potato potatoes carrot carrots onion onions garlic cabbage cauliflower broccoli eggplant pepper peppers lettuce salad spinach kale celery asparagus pumpkin ginger mushroom mushrooms parsley basil cilantro herbs corn
            """),
            (.bakery, """
            хлеб хліб булк булоч батон багет лаваш лепешк круассан тост пит выпечк пирож
            brot brötchen semmel semmeln brezel brezeln baguette toast toastbrot croissant croissants fladenbrot wraps tortillas kuchen
            bread bun buns rolls bagel bagels pita tortilla
            """),
            (.dairy, """
            молок сыр сыры моцарелл пармезан брынз фет йогурт кефир ряженк сметан сливк творог творож яйц яйца масло простокваш молоко
            сир сири вершк яйця
            milch hafermilch käse joghurt jogurt butter margarine ei eier sahne schmand quark skyr kefir mozzarella parmesan feta gouda frischkäse buttermilch
            milk cheese yogurt yoghurt egg eggs cream cheddar
            """),
            (.meat, """
            мяс говядин свинин баранин телятин куриц курин куриное индейк утк фарш колбас сосиск сардельк ветчин бекон грудинк котлет стейк шашлык салями печень
            рыб лосос семг форел тунец тунц сельд скумбри треск креветк кальмар мидии икра краб
            м'яс ковбас риб
            fleisch hackfleisch hack rind rindfleisch schwein schweinefleisch lamm hähnchen huhn hühnchen pute ente schinken speck wurst würstchen salami steak schnitzel aufschnitt fisch lachs forelle thunfisch hering garnelen filet
            meat beef pork lamb chicken turkey duck ham bacon sausage sausages mince fish salmon trout tuna shrimp shrimps prawns
            """),
            (.dry, """
            макарон спагетти паст лапш рис гречк круп овсянк хлопья мюсли пшено перловк булгур кускус чечевиц горох нут мук сахар соль соли специи приправ дрожж разрыхлитель крахмал уксус майонез кетчуп горчиц соус консерв оливк маслин мед варень джем бульон тушенк
            цукор сіль борошн крупа
            nudeln nudel pasta spaghetti reis haferflocken müsli couscous bulgur linsen kichererbsen mehl zucker salz pfeffer gewürz gewürze hefe backpulver stärke essig öl mayonnaise mayo ketchup senf soße sauce pesto brühe oliven honig marmelade konserven dosentomaten tomatenmark sojasauce
            noodles rice oats oatmeal cereal lentils chickpeas flour sugar salt spices yeast vinegar oil mustard broth stock olives honey jam beans
            """),
            (.sweets, """
            шоколад конфет печень печенье вафл торт пирожн зефир мармелад халв чипс сухарик орех орешк миндал фисташк семечк попкорн крекер сладост жвачк изюм курага сухофрукт батончик
            цукерк печив горіх
            schokolade kekse keks bonbons gummibärchen waffeln torte chips nüsse mandeln erdnüsse cashews pistazien rosinen cracker popcorn süßigkeiten riegel kaugummi nutella
            chocolate candy cookies cookie cake crisps nuts almonds peanuts raisins crackers snacks
            """),
            (.drinks, """
            вод сок соки пиво вино вина шампанск водк коньяк лимонад кола квас компот морс кофе чай какао минералк напит питьев
            сік кав
            wasser mineralwasser sprudel saft bier wein sekt cola limo limonade kaffee espresso tee kakao schorle eistee getränke
            water juice beer wine champagne soda lemonade coffee tea cocoa drinks
            """),
            (.frozen, """
            мороженое пельмен вареник пицц
            морозиво
            eis pommes pizza fischstäbchen
            fries icecream dumplings
            """),
            (.home, """
            бумаг салфетк полотенц мыл порош стирал кондиционер пакет губк фольг пленк пленка батарейк лампочк свеч спичк перчатк отбеливател посуд мусорн
            папір сірник
            papier klopapier toilettenpapier küchenrolle küchenpapier taschentücher servietten seife spülmittel spülmaschinentabs waschmittel weichspüler müllbeutel müllsäcke schwämme schwamm alufolie backpapier frischhaltefolie batterien glühbirne kerzen streichhölzer putzmittel reiniger
            paper napkins tissues soap detergent softener sponge sponges foil batteries candles matches bleach cleaner bags
            """),
            (.care, """
            шампун бальзам гель дезодорант бритв прокладк тампон подгузник памперс крем ватн вата пластыр витамин лекарств медикамент таблетк аспирин щетк
            shampoo spülung duschgel deo deodorant zahnpasta zahnbürste rasierer rasierklingen binden tampons windeln feuchttücher creme sonnencreme watte pflaster vitamine tabletten medikamente
            conditioner toothpaste toothbrush razor razors pads diapers nappies wipes lotion sunscreen vitamins medicine
            """),
            (.pets, """
            корм наполнител вискас
            katzenfutter hundefutter futter katzenstreu leckerli
            petfood litter
            """),
        ]
        var out: [String: Aisle] = [:]
        for (aisle, text) in lists { for w in text.split(whereSeparator: \.isWhitespace) where out[String(w)] == nil { out[String(w)] = aisle } }
        return out
    }()

    #if DEBUG
    /// `-gmGroceryTest YES`: names of things and lists, none of them anybody's.
    static func test() {
        guard UserDefaults.standard.bool(forKey: "gmGroceryTest") else { return }
        let asked: [(String, Aisle?)] = [
            ("Помидоры черри", .produce), ("Свинина", .meat), ("Вино красное", .drinks), ("Виноград", .produce), ("Яблочный сок", .drinks), ("Сок яблочный", .drinks), ("Масло подсолнечное", .dry), ("Масло", .dairy), ("Мёд", .dry), ("Печенье", .sweets), ("Печень", .meat), ("Туалетная бумага", .home), ("Корм для кошек", .pets), ("Рис 1 кг", .dry), ("Мука", .dry), ("Пельмени", .frozen), ("Перчатки", .home), ("Сырки", .dairy), ("Водка", .drinks),
            ("Vollmilch", .dairy), ("Apfelsaft", .drinks), ("Milchreis", .dry), ("Olivenöl", .dry), ("Rindersteak", .meat), ("Kräutertee", .drinks), ("Zahnpasta", .care), ("6 Eier", .dairy), ("Tiefkühlgemüse", .frozen), ("Vanilleeis", .frozen), ("Tomatensoße", .dry),
            ("Apple juice", .drinks), ("Steak", .meat), ("Paper bags", .home), ("Peanut butter", .dry), ("Sour cream", .dairy), ("Zzz", nil), ("Отвёртка", nil), ("", nil),
        ]
        var wrong = asked.filter { find($0.0) != $0.1 }.map { "\($0.0) → \(find($0.0).map { "\($0)" } ?? "-")" }
        if !isNamed("🛒 Einkaufsliste") || !isNamed("Покупки") || isNamed("Работа") || isNamed("Покупки для машины") { wrong.append("names") }
        DebugLog.write("GROCERYTEST \(asked.count + 1 - wrong.count) of \(asked.count + 1), wrong: \(wrong)")
    }
    #endif
}
