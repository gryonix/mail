/// What opens in this app, by the place it grows out of (`gryonixUI/Grow.swift`): a letter out of its row, an event out of
/// its block, a new letter out of its button. Between levels (folders, settings) pages still slide sideways.
extension Grow {
    static func letter(_ m: MessageHeader) -> String { "letter|" + m.key }
    static func event(_ e: CalEvent) -> String { "event|\(e.eventID)|\(Int(e.start.timeIntervalSince1970))" }
    static func reminder(_ r: Reminder) -> String { "reminder|" + r.id }
}
