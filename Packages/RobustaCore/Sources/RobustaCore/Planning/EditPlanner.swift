import Foundation

/// O que falta e o que sobra numa edição. Funções puras, usadas pelo `AgendaEditor` para
/// agir e conferir e pela UI para listar as sobras.
public enum EditPlanner {
    public struct Status: Hashable, Sendable {
        /// Doses da versão nova que ainda não estão agendadas.
        public var missing: [PowerEvent]
        /// Doses da versão anterior que continuam agendadas e não deveriam.
        public var leftovers: [PowerEvent]

        /// A edição terminou: a nova está completa e não sobrou nada da anterior.
        public var isSettled: Bool { missing.isEmpty && leftovers.isEmpty }
    }

    /// - Parameter file: o `rules.json` já com a versão nova.
    public static func status(of edit: PendingEdit, file: RulesFile, snapshot: SchedSnapshot, now: Date,
                              calendar: Calendar = .current) -> Status {
        Status(missing: missing(edit.new, file: file, snapshot: snapshot, now: now, calendar: calendar),
               leftovers: leftovers(edit.old, file: file, snapshot: snapshot, now: now, calendar: calendar))
    }

    /// Doses de `item` (presente em `file`) que ainda precisam ser criadas.
    public static func missing(_ item: PendingEdit.Item, file: RulesFile, snapshot: SchedSnapshot, now: Date,
                               calendar: Calendar = .current) -> [PowerEvent] {
        switch item {
        case .once(let record):
            let event = manualEvent(record)
            guard record.date > now, !snapshot.events.contains(where: { $0.key == event.key }) else { return [] }
            return [event]
        case .agenda, .window:
            // Só o que é deste item: uma pendência de outra agenda não conta contra a edição.
            let own = keys(of: item, now: now, calendar: calendar)
            return RenewalPlanner.plan(file: file, snapshot: snapshot, now: now, calendar: calendar)
                .toCreate.filter { own.contains($0.key) }
        }
    }

    /// Doses de `item` (que saiu de `file`) que continuam agendadas. Horários que outra
    /// agenda também quer ficam: não são sobra.
    public static func leftovers(_ item: PendingEdit.Item, file: RulesFile, snapshot: SchedSnapshot, now: Date,
                                 calendar: Calendar = .current) -> [PowerEvent] {
        switch item {
        case .once(let record):
            guard !file.onceEvents.contains(record) else { return [] }
            let key = manualEvent(record).key
            return snapshot.events.filter { $0.key == key && $0.date > now }
        case .agenda, .window:
            let own = keys(of: item, now: now, calendar: calendar)
            return RenewalPlanner.plan(file: file, snapshot: snapshot, now: now, calendar: calendar)
                .toCancel.filter { own.contains($0.key) }
        }
    }

    static func manualEvent(_ record: OnceRecord) -> PowerEvent {
        PowerEvent(type: record.type, date: record.date, owner: Robusta.OwnerID.manual)
    }

    /// Chaves dos avulsos `robusta.agenda` que a agenda (ou o bule) gera na janela da renovação.
    private static func keys(of item: PendingEdit.Item, now: Date, calendar: Calendar) -> Set<PowerEvent.Key> {
        let rule: AgendaRule
        switch item {
        case .agenda(let agenda): rule = agenda
        case .window(let window): rule = window.startRule
        case .once: return []
        }
        let end = calendar.date(byAdding: .day, value: Robusta.renewalHorizonDays, to: calendar.startOfDay(for: now))!
        return Set(RenewalPlanner.occurrences(of: rule, from: now, to: end, calendar: calendar)
            .map { PowerEvent(type: rule.type, date: $0, owner: Robusta.OwnerID.agenda).key })
    }
}
