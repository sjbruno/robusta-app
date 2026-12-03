import Foundation

/// Edições do usuário: criar, editar e apagar agendas, bules cheios e doses únicas, e a recorrência nativa (E3, E4).
/// Cada operação segura a trava, aplica os passos na ordem segura e renova no fim.
public struct AgendaEditor: Sendable {
    public enum EditError: Error, Equatable, Sendable {
        case ruleNotFound
        case invalidRule
        /// Único a menos de 2 min (o `pmset` aceita, mas nunca dispara: E4).
        case tooSoon
        /// A recorrência atual tem dias desconhecidos (`Some days` sem IOKit): não dá para convertê-la.
        case nativeDaysUnknown
        case permissionMissing
        /// Já há uma dose única do mesmo tipo nesse minuto.
        case duplicate
        /// Há uma edição que não terminou: resolver antes de editar outra coisa.
        case editPending
        /// A edição não entrou: a versão anterior continua valendo.
        case notApplied(String)
        /// Não deu para completar a versão nova: o registro da edição continua.
        case incomplete(String)
        /// Uma dose que sobrou continua agendada.
        case stillScheduled(String)
        /// Nem a nova recorrência nativa entrou, nem a anterior voltou como era.
        case nativeUncertain(String)
    }

    /// Resultado de uma edição.
    public enum EditOutcome: Equatable, Sendable {
        case applied
        /// A nova está agendada, mas a anterior não saiu: o usuário decide (reverter ou apagar à mão).
        case oldNotRemoved
    }

    /// Antecedência mínima do agendamento único.
    public static let minimumLeadTime: TimeInterval = 120
    /// Tentativas de cada passo de uma edição.
    public static let editAttempts = 3

    let store: RulesStore
    let reader: any ScheduleReading
    let executor: any PmsetExecuting
    let renewal: RenewalService
    let lockURL: URL
    let log: Log
    let calendar: Calendar
    /// Pausa entre as tentativas de uma edição.
    let retryDelay: TimeInterval

    public init(store: RulesStore = RulesStore(), reader: any ScheduleReading = SystemScheduleReader(),
                executor: any PmsetExecuting = PmsetRunner(), lockURL: URL = Robusta.lockFile,
                log: Log = Log(category: "editor"), calendar: Calendar = .current, retryDelay: TimeInterval = 0.5) {
        self.store = store
        self.reader = reader
        self.executor = executor
        self.lockURL = lockURL
        self.log = log
        self.calendar = calendar
        self.retryDelay = retryDelay
        self.renewal = RenewalService(store: store, reader: reader, executor: executor, lockURL: lockURL,
                                      log: log, calendar: calendar)
    }

    // MARK: Agendas

    /// Salva a agenda e renova na hora. Com `makeNative`, segue o fluxo do E3.
    /// Devolve o relatório da renovação (a CLI avisa do limite e de falhas; o app ignora).
    @discardableResult
    public func add(_ rule: AgendaRule, makeNative: Bool = false, now: Date = Date()) throws -> RenewalReport {
        guard rule.isValid else { throw EditError.invalidRule }
        var plain = rule
        plain.isNative = false
        return try locked { () throws -> RenewalReport in
            var file = try store.load()
            file.rules.append(plain)
            try store.save(file)
            let report = try renewal.renewHoldingLock(now: now)
            if makeNative { try makeNativeHoldingLock(rule.id, now: now) }
            return report
        }
    }

    /// Apaga a agenda. Se for a nativa em vigor, tira só o lado de ligar do `repeat`.
    @discardableResult
    public func remove(ruleID: UUID, now: Date = Date()) throws -> RenewalReport {
        try locked { () throws -> RenewalReport in
            var file = try store.load()
            guard let rule = file.rules.first(where: { $0.id == ruleID }) else { throw EditError.ruleNotFound }
            if rule.isNative {
                let current = reader.read().repeatSchedule
                if rule.matches(current.powerOn) { try removeNativeSide(current) }
                file.nativeSignature = nil
            }
            file.rules.removeAll { $0.id == ruleID }
            file.dropPendingEdit(itemID: ruleID)
            try store.save(file)
            return try renewal.renewHoldingLock(now: now)
        }
    }

    // MARK: Bule cheio (E7)

    /// Salva o bule cheio e renova (cria a dose do início nos próximos 14 dias).
    @discardableResult
    public func add(_ window: AwakeWindow, now: Date = Date()) throws -> RenewalReport {
        guard window.isValid else { throw EditError.invalidRule }
        return try locked { () throws -> RenewalReport in
            var file = try store.load()
            file.awakeWindows.append(window)
            try store.save(file)
            return try renewal.renewHoldingLock(now: now)
        }
    }

    /// Apaga o bule cheio e renova (cancela as doses de início dele).
    @discardableResult
    public func remove(windowID: UUID, now: Date = Date()) throws -> RenewalReport {
        try locked { () throws -> RenewalReport in
            var file = try store.load()
            guard file.awakeWindows.contains(where: { $0.id == windowID }) else { throw EditError.ruleNotFound }
            file.awakeWindows.removeAll { $0.id == windowID }
            file.dropPendingEdit(itemID: windowID)
            try store.save(file)
            return try renewal.renewHoldingLock(now: now)
        }
    }

    // MARK: Recorrência nativa (E3)

    /// Torna a agenda a recorrência nativa. Ordem, para nunca haver janela sem despertar:
    /// 1. a nativa anterior vira agenda do Robusta e ganha seus avulsos;
    /// 2. regrava o `repeat` com a nova, preservando o lado de dormir/desligar;
    /// 3. marca a agenda como nativa e renova (os avulsos dela são cancelados).
    public func makeNative(ruleID: UUID, now: Date = Date()) throws {
        try locked { try makeNativeHoldingLock(ruleID, now: now) }
    }

    /// Desmarca a nativa mantendo o despertar: agenda os avulsos **antes** e só então tira o `repeat`.
    public func keepOnlyInRobusta(ruleID: UUID, now: Date = Date()) throws {
        try locked {
            var file = try store.load()
            guard let index = file.rules.firstIndex(where: { $0.id == ruleID }) else { throw EditError.ruleNotFound }
            let wasActive = file.rules[index].matches(reader.read().repeatSchedule.powerOn)
            file.rules[index].isNative = false
            file.nativeSignature = nil
            try store.save(file)
            _ = try renewal.renewHoldingLock(now: now)
            if wasActive { try removeNativeSide(reader.read().repeatSchedule) }
        }
    }

    /// Adota no Robusta a recorrência nativa de origem desconhecida (E1): vira uma agenda
    /// nativa com assinatura. Não muda nada no `pmset`.
    @discardableResult
    public func adoptForeignNative() throws -> UUID {
        var id = UUID()
        try locked {
            guard let entry = reader.read().repeatSchedule.powerOn else { throw EditError.ruleNotFound }
            guard let days = entry.days, entry.type.isWake else { throw EditError.nativeDaysUnknown }
            var file = try store.load()
            if let existing = file.rules.first(where: { $0.matches(entry) }) {
                id = existing.id
                return
            }
            for i in file.rules.indices { file.rules[i].isNative = false }
            let rule = AgendaRule(id: id, hour: entry.hour, minute: entry.minute, weekdays: days,
                                  type: entry.type, isNative: true)
            file.rules.append(rule)
            file.nativeSignature = NativeSignature(type: entry.type, hour: entry.hour, minute: entry.minute, weekdays: days)
            try store.save(file)
        }
        return id
    }

    /// Tira uma recorrência nativa de origem desconhecida (pede confirmação explícita na UI: regra 2).
    public func removeForeignNative(now: Date = Date()) throws {
        try locked {
            try removeNativeSide(reader.read().repeatSchedule)
            _ = try renewal.renewHoldingLock(now: now)
        }
    }

    // MARK: Agendamento único (E4)

    public func addOnce(type: EventType, date: Date, now: Date = Date()) throws {
        guard type.isWake else { throw EditError.invalidRule }
        // Exata no minuto, como as agendas (o seletor de data herda os segundos do relógio).
        let second = Self.flooredToMinute(date)
        guard second >= now.addingTimeInterval(Self.minimumLeadTime) else { throw EditError.tooSoon }
        try locked {
            try run(.schedule(PowerEvent(type: type, date: second, owner: Robusta.OwnerID.manual)))
            var file = try store.load()
            file.dropExpiredOnce(now: now)
            file.onceEvents.append(OnceRecord(type: type, date: second))
            try store.save(file)
        }
    }

    /// Cancela um avulso manual do app (owner `robusta`).
    public func cancelOnce(_ event: PowerEvent, now: Date = Date()) throws {
        try locked {
            try run(.cancel(event))
            var file = try store.load()
            let record = OnceRecord(type: event.type, date: event.date)
            // Apagou a própria versão nova: a edição acabou (a anterior segue como dose única).
            if file.pendingEdit?.new == .once(record) { file.pendingEdit = nil }
            file.onceEvents.removeAll { $0 == record }
            file.dropExpiredOnce(now: now)
            try store.save(file)
        }
    }

    // MARK: Editar

    /// Edita uma agenda (horário, dias e tipo), no mesmo `id`. Cria a versão nova, confere,
    /// só então apaga a anterior e confere de novo. Na recorrência nativa em vigor, o
    /// `repeat` troca num comando só.
    @discardableResult
    public func update(_ rule: AgendaRule, now: Date = Date()) throws -> EditOutcome {
        guard rule.isValid else { throw EditError.invalidRule }
        return try locked { () throws -> EditOutcome in
            let file = try store.load()
            guard let old = file.rules.first(where: { $0.id == rule.id }) else { throw EditError.ruleNotFound }
            var new = rule
            new.isNative = old.isNative // a chave "Recorrência nativa" é outra ação
            guard new != old else { return .applied }
            try requireNoPendingEdit(file, now: now)
            try requirePermission()
            var next = file
            if old.isNative {
                if old.matches(reader.read().repeatSchedule.powerOn) {
                    try updateNativeHoldingLock(new, file: file, now: now)
                    return .applied
                }
                // Alterada fora do Robusta: edita como agenda comum e não toca no `repeat` alheio.
                new.isNative = false
                next.nativeSignature = nil
            }
            next.replace(.agenda(old), with: .agenda(new))
            return try swapHoldingLock(PendingEdit(old: .agenda(old), new: .agenda(new)),
                                       previous: file, next: next, now: now)
        }
    }

    /// Edita um bule cheio, no mesmo `id`.
    @discardableResult
    public func update(_ window: AwakeWindow, now: Date = Date()) throws -> EditOutcome {
        guard window.isValid else { throw EditError.invalidRule }
        return try locked { () throws -> EditOutcome in
            let file = try store.load()
            guard let old = file.awakeWindows.first(where: { $0.id == window.id }) else { throw EditError.ruleNotFound }
            guard window != old else { return .applied }
            try requireNoPendingEdit(file, now: now)
            try requirePermission()
            var next = file
            next.replace(.window(old), with: .window(window))
            return try swapHoldingLock(PendingEdit(old: .window(old), new: .window(window)),
                                       previous: file, next: next, now: now)
        }
    }

    /// Edita uma dose única do app (owner `robusta`).
    @discardableResult
    public func updateOnce(_ event: PowerEvent, type: EventType, date: Date, now: Date = Date()) throws -> EditOutcome {
        guard type.isWake, event.owner == Robusta.OwnerID.manual else { throw EditError.invalidRule }
        let second = Self.flooredToMinute(date)
        return try locked { () throws -> EditOutcome in
            let events = reader.read().events
            guard event.date > now, events.contains(where: { $0.key == event.key }) else { throw EditError.ruleNotFound }
            let replacement = PowerEvent(type: type, date: second, owner: Robusta.OwnerID.manual)
            guard replacement.key != event.key else { return .applied }
            guard second >= now.addingTimeInterval(Self.minimumLeadTime) else { throw EditError.tooSoon }
            guard !events.contains(where: {
                $0.key != event.key && $0.owner == Robusta.OwnerID.manual && $0.type == type
                    && Self.flooredToMinute($0.date) == second
            }) else { throw EditError.duplicate }
            let file = try store.load()
            try requireNoPendingEdit(file, now: now)
            try requirePermission()
            let old = PendingEdit.Item.once(OnceRecord(type: event.type, date: event.date))
            let new = PendingEdit.Item.once(OnceRecord(type: type, date: second))
            var next = file
            next.dropExpiredOnce(now: now)
            next.replace(old, with: new)
            return try swapHoldingLock(PendingEdit(old: old, new: new), previous: file, next: next, now: now)
        }
    }

    // MARK: Edição que não terminou

    /// Volta para a versão anterior: é a mesma edição ao contrário (garante a anterior, apaga a nova).
    @discardableResult
    public func revertPendingEdit(now: Date = Date()) throws -> EditOutcome {
        try locked { () throws -> EditOutcome in
            let file = try store.load()
            guard let edit = file.pendingEdit else { return .applied }
            guard file.contains(edit.new) else { throw EditError.ruleNotFound }
            // Uma única cujo horário já passou (ou está em cima) não tem como voltar.
            if case .once(let record) = edit.old {
                let scheduled = reader.read().events.contains { $0.key == EditPlanner.manualEvent(record).key }
                guard record.date > now, scheduled || record.date >= now.addingTimeInterval(Self.minimumLeadTime) else {
                    throw EditError.tooSoon
                }
            }
            try requirePermission()
            var next = file
            next.replace(edit.new, with: edit.old)
            return try swapHoldingLock(PendingEdit(old: edit.new, new: edit.old), previous: file, next: next, now: now)
        }
    }

    /// "Apagar manualmente": fica a versão nova (completa o que faltar dela) e o que sobrou
    /// da anterior é apagado um a um.
    public func keepPendingEdit(now: Date = Date()) throws {
        try locked {
            var file = try store.load()
            guard let edit = file.pendingEdit else { return }
            try requirePermission()
            if let detail = insist({ missing(edit.new, in: file, now: now).map(PmsetCommand.schedule) }) {
                throw EditError.incomplete(detail)
            }
            file.pendingEdit?.manual = true
            try store.save(file)
            try settleHoldingLock(now: now)
        }
    }

    /// Apaga uma dose que sobrou da versão anterior. Só o que está na lista de sobras.
    public func cancelLeftover(_ event: PowerEvent, now: Date = Date()) throws {
        try locked {
            let file = try store.load()
            guard let edit = file.pendingEdit else { return }
            try requirePermission()
            let detail = insist {
                leftovers(edit.old, in: file, now: now).filter { $0.key == event.key }.map(PmsetCommand.cancel)
            }
            if let detail { throw EditError.stillScheduled(detail) }
            try settleHoldingLock(now: now)
        }
    }

    /// Descarta o registro de uma edição que já se resolveu (ex.: o reabastecimento limpou as sobras).
    public func settlePendingEdit(now: Date = Date()) throws {
        try locked { try settleHoldingLock(now: now) }
    }

    // MARK: Desinstalar

    /// Desinstalação: cancela todas as doses futuras do app (owners `robusta` e `robusta.agenda`),
    /// tira o lado de ligar da recorrência nativa se o usuário pedir (confirmação explícita na UI:
    /// regra 2) e apaga as agendas. Eventos de outros owners ficam intocados.
    /// Devolve quantas doses não puderam ser canceladas (o resto segue mesmo assim).
    @discardableResult
    public func uninstall(removeNative: Bool, now: Date = Date()) throws -> Int {
        var failures = 0
        try locked {
            guard executor.hasPermission() else { throw EditError.permissionMissing }
            let snapshot = reader.read()
            let ours = snapshot.events.filter {
                ($0.ownerKind == .robustaManual || $0.ownerKind == .robustaAgenda) && $0.type.isWake && $0.date > now
            }
            for event in ours {
                do { try run(.cancel(event)) } catch {
                    failures += 1
                    log.error("desinstalar: não cancelou \(event.type.rawValue) \(event.date): \(error)")
                }
            }
            if removeNative { try removeNativeSide(snapshot.repeatSchedule) }
            if FileManager.default.fileExists(atPath: store.url.path) {
                try FileManager.default.removeItem(at: store.url)
            }
            log.info("desinstalar: \(ours.count - failures) doses canceladas, recorrência nativa \(removeNative ? "removida" : "mantida")")
        }
        return failures
    }

    // MARK: Internos

    /// Troca `edit.old` por `edit.new` em três passos: grava o registro, cria a nova e confere,
    /// apaga a anterior e confere.
    /// - Parameters:
    ///   - previous: o arquivo antes da troca, restaurado se a nova não entrar.
    ///   - next: o arquivo com a versão nova.
    private func swapHoldingLock(_ edit: PendingEdit, previous: RulesFile, next: RulesFile, now: Date) throws -> EditOutcome {
        let before = Set(reader.read().events.map(\.key))
        var journaled = next
        journaled.pendingEdit = edit
        try store.save(journaled)

        if let detail = insist({ missing(edit.new, in: journaled, now: now).map(PmsetCommand.schedule) }) {
            try abortHoldingLock(edit, previous: previous, existing: before, now: now)
            throw EditError.notApplied(detail)
        }
        if insist({ leftovers(edit.old, in: journaled, now: now).map(PmsetCommand.cancel) }) != nil {
            log.error("edição: a versão anterior não saiu depois de \(Self.editAttempts) tentativas")
            return .oldNotRemoved
        }
        journaled.pendingEdit = nil
        try store.save(journaled)
        // O resto (limite, outras agendas) fica por conta da renovação de sempre.
        do { _ = try renewal.renewHoldingLock(now: now) } catch { log.error("edição: renovação depois da troca falhou: \(error)") }
        log.info("edição concluída")
        return .applied
    }

    /// A nova não entrou: volta o arquivo anterior e tira o que dela chegou a ser criado.
    private func abortHoldingLock(_ edit: PendingEdit, previous: RulesFile, existing: Set<PowerEvent.Key>, now: Date) throws {
        try store.save(previous)
        let detail = insist {
            leftovers(edit.new, in: previous, now: now).filter { !existing.contains($0.key) }.map(PmsetCommand.cancel)
        }
        guard detail != nil, previous.pendingEdit == nil else { return }
        // Sobraram doses da nova: ficam listadas para apagar à mão.
        var file = previous
        file.pendingEdit = PendingEdit(old: edit.new, new: edit.old, manual: true)
        try store.save(file)
    }

    /// Roda o que falta, relê o sistema e confere, até `editAttempts` vezes. `remaining` é
    /// recalculado a cada tentativa, então só repete o que não entrou (o `schedule` duplica).
    /// Devolve nil se conferiu; senão, o motivo (vazio se o `pmset` não reclamou).
    private func insist(_ remaining: () -> [PmsetCommand]) -> String? {
        var detail = ""
        for _ in 1...Self.editAttempts {
            let commands = remaining()
            if commands.isEmpty { return nil }
            for command in commands {
                do {
                    try executor.execute(command)
                    log.info("executado: pmset \(command.logDescription)")
                } catch {
                    detail = Self.describe(error)
                    log.error("falhou: pmset \(command.logDescription): \(error)")
                }
            }
            if remaining().isEmpty { return nil }
            Thread.sleep(forTimeInterval: retryDelay)
        }
        return remaining().isEmpty ? nil : detail
    }

    private func missing(_ item: PendingEdit.Item, in file: RulesFile, now: Date) -> [PowerEvent] {
        EditPlanner.missing(item, file: file, snapshot: reader.read(), now: now, calendar: calendar)
    }

    private func leftovers(_ item: PendingEdit.Item, in file: RulesFile, now: Date) -> [PowerEvent] {
        EditPlanner.leftovers(item, file: file, snapshot: reader.read(), now: now, calendar: calendar)
    }

    private func settleHoldingLock(now: Date) throws {
        var file = try store.load()
        guard let edit = file.pendingEdit,
              EditPlanner.status(of: edit, file: file, snapshot: reader.read(), now: now, calendar: calendar).isSettled
        else { return }
        file.pendingEdit = nil
        try store.save(file)
    }

    private func requireNoPendingEdit(_ file: RulesFile, now: Date) throws {
        guard let edit = file.pendingEdit else { return }
        guard EditPlanner.status(of: edit, file: file, snapshot: reader.read(), now: now, calendar: calendar).isSettled
        else { throw EditError.editPending }
    }

    private func requirePermission() throws {
        guard executor.hasPermission() else { throw EditError.permissionMissing }
    }

    /// Edição da recorrência nativa em vigor. O `repeat` troca num comando só: a anterior só
    /// sai quando a nova entra. Preserva o lado de dormir/desligar (regra 10).
    private func updateNativeHoldingLock(_ rule: AgendaRule, file: RulesFile, now: Date) throws {
        let current = reader.read().repeatSchedule
        let entry = RepeatEntry(type: rule.type, hour: rule.hour, minute: rule.minute, days: rule.weekdays)
        let target = RepeatSchedule(powerOn: entry, powerOff: current.powerOff)
        // Dá para regravar (e para voltar)? Confere antes de mudar qualquer coisa.
        do {
            _ = try PmsetCommand.setRepeat(target).arguments()
        } catch {
            throw EditError.nativeDaysUnknown
        }

        var next = file
        if let old = file.rules.first(where: { $0.id == rule.id }) { next.replace(.agenda(old), with: .agenda(rule)) }
        next.nativeSignature = NativeSignature(type: rule.type, hour: rule.hour, minute: rule.minute, weekdays: rule.weekdays)
        try store.save(next)

        if let detail = insist({ Self.matches(reader.read().repeatSchedule, target) ? [] : [.setRepeat(target)] }) {
            try store.save(file)
            if insist({ Self.matches(reader.read().repeatSchedule, current) ? [] : [.setRepeat(current)] }) != nil {
                throw EditError.nativeUncertain(detail)
            }
            throw EditError.notApplied(detail)
        }
        do { _ = try renewal.renewHoldingLock(now: now) } catch { log.error("edição: renovação depois da troca falhou: \(error)") }
    }

    /// Compara o `repeat` lido com o desejado. Dias desconhecidos na leitura (reserva em texto,
    /// sem a IOKit) não contam contra.
    private static func matches(_ read: RepeatSchedule, _ wanted: RepeatSchedule) -> Bool {
        func same(_ a: RepeatEntry?, _ b: RepeatEntry?) -> Bool {
            guard let a, let b else { return a == nil && b == nil }
            return a.type == b.type && a.hour == b.hour && a.minute == b.minute && (a.days == nil || a.days == b.days)
        }
        return same(read.powerOn, wanted.powerOn) && same(read.powerOff, wanted.powerOff)
    }

    private static func describe(_ error: Error) -> String {
        if case PmsetRunner.RunError.failed(_, let stderr) = error { return stderr }
        return String(describing: error)
    }

    private static func flooredToMinute(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded(.down) * 60)
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileLock.withLock(at: lockURL, body)
    }

    private func run(_ command: PmsetCommand) throws {
        guard executor.hasPermission() else { throw EditError.permissionMissing }
        try executor.execute(command)
        log.info("executado: pmset \(command.logDescription)")
    }

    private func makeNativeHoldingLock(_ ruleID: UUID, now: Date) throws {
        var file = try store.load()
        guard let index = file.rules.firstIndex(where: { $0.id == ruleID }) else { throw EditError.ruleNotFound }
        file.dropPendingEdit(itemID: ruleID)
        let target = file.rules[index]
        let current = reader.read().repeatSchedule

        // 1. A nativa anterior vira agenda do Robusta, sem deixar de acontecer.
        if let old = current.powerOn, !target.matches(old) {
            if let existing = file.rules.firstIndex(where: { $0.matches(old) }) {
                file.rules[existing].isNative = false
            } else {
                guard let days = old.days, old.type.isWake else { throw EditError.nativeDaysUnknown }
                file.rules.append(AgendaRule(hour: old.hour, minute: old.minute, weekdays: days, type: old.type))
            }
        }
        for i in file.rules.indices where i != index { file.rules[i].isNative = false }
        file.rules[index].isNative = false
        try store.save(file)
        _ = try renewal.renewHoldingLock(now: now)

        // 2. Regrava o repeat com a nova, preservando o outro lado.
        let entry = RepeatEntry(type: target.type, hour: target.hour, minute: target.minute, days: target.weekdays)
        try run(.setRepeat(RepeatSchedule(powerOn: entry, powerOff: current.powerOff)))

        // 3. Marca como nativa; a renovação cancela os avulsos dela.
        file.rules[index].isNative = true
        file.nativeSignature = NativeSignature(type: target.type, hour: target.hour, minute: target.minute,
                                               weekdays: target.weekdays)
        try store.save(file)
        _ = try renewal.renewHoldingLock(now: now)
    }

    /// Tira o lado de ligar do `repeat`. `repeat cancel` só sem o lado de dormir/desligar (regra 10).
    private func removeNativeSide(_ current: RepeatSchedule) throws {
        guard current.powerOn != nil else { return }
        if let off = current.powerOff {
            try run(.setRepeat(RepeatSchedule(powerOn: nil, powerOff: off)))
        } else {
            try run(.cancelRepeat)
        }
    }
}

private extension RulesFile {
    /// O item editado foi apagado ou mudou por outra ação: o registro da edição perde o sentido
    /// (a renovação limpa o que sobrar de `robusta.agenda`).
    mutating func dropPendingEdit(itemID: UUID) {
        switch pendingEdit?.new {
        case .agenda(let rule) where rule.id == itemID: pendingEdit = nil
        case .window(let window) where window.id == itemID: pendingEdit = nil
        default: break
        }
    }
}
