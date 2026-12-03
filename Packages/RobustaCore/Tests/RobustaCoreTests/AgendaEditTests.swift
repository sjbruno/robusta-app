import Foundation
import Testing
@testable import RobustaCore

/// `pmset` simulado com falhas: comando que dá erro e comando que "dá certo" sem aplicar.
private final class FlakySystem: ScheduleReading, PmsetExecuting, @unchecked Sendable {
    enum Failure { case error, silent }

    private let lock = NSLock()
    private var state: SchedSnapshot
    private var log: [PmsetCommand] = []
    private var rule: ((PmsetCommand) -> Failure?)?
    var permission = true

    init(_ state: SchedSnapshot = SchedSnapshot()) { self.state = state }

    func read() -> SchedSnapshot { lock.withLock { state } }
    func hasPermission() -> Bool { permission }
    var commands: [PmsetCommand] { lock.withLock { log } }
    func clearLog() { lock.withLock { log = [] } }
    func fail(_ rule: ((PmsetCommand) -> Failure?)?) { lock.withLock { self.rule = rule } }
    func add(_ event: PowerEvent) { lock.withLock { state.events.append(event) } }

    func execute(_ command: PmsetCommand) throws {
        _ = try command.arguments()
        try lock.withLock {
            log.append(command)
            switch rule?(command) {
            case .error: throw PmsetRunner.RunError.failed(status: 1, stderr: "Error in scheduling operation")
            case .silent: return
            case nil: break
            }
            switch command {
            case .schedule(let event): state.events.append(event)
            case .cancel(let event):
                guard let i = state.events.firstIndex(where: { $0.key == event.key }) else {
                    throw PmsetRunner.RunError.failed(status: 1, stderr: "Error in scheduling operation")
                }
                state.events.remove(at: i)
            case .setRepeat(let schedule): state.repeatSchedule = schedule
            case .cancelRepeat: state.repeatSchedule = RepeatSchedule()
            }
        }
    }
}

private final class Counter: @unchecked Sendable {
    var value = 0
}

private var utc: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

private let now = Date(timeIntervalSince1970: 1_795_514_400) // terça, 24/11/2026 10:00 UTC
private let sleepWeekends = RepeatEntry(type: .sleep, hour: 0, minute: 30, days: .weekends)
private let native0759 = RepeatEntry(type: .wakeOrPowerOn, hour: 7, minute: 59, days: .weekdays)

private struct Bench {
    let system: FlakySystem
    let editor: AgendaEditor
    let store: RulesStore
    let renewal: RenewalService

    init(_ system: FlakySystem = FlakySystem(), file: RulesFile = RulesFile()) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "robusta-edit-\(UUID().uuidString)")
        let store = RulesStore(url: directory.appending(path: "rules.json"))
        try store.save(file)
        let lock = directory.appending(path: ".lock")
        let log = Log(category: "test", fileURL: nil)
        self.system = system
        self.store = store
        editor = AgendaEditor(store: store, reader: system, executor: system, lockURL: lock, log: log,
                              calendar: utc, retryDelay: 0)
        renewal = RenewalService(store: store, reader: system, executor: system, lockURL: lock, log: log, calendar: utc)
        _ = try renewal.renew(now: now)
        system.clearLog()
    }

    /// Horas:minutos distintos dos avulsos de um owner.
    func times(_ owner: String = Robusta.OwnerID.agenda) -> [String: Int] {
        system.read().events.filter { $0.owner == owner }.reduce(into: [:]) { result, event in
            let parts = utc.dateComponents([.hour, .minute], from: event.date)
            result["\(parts.hour!):\(parts.minute!)", default: 0] += 1
        }
    }

    var keys: [PowerEvent.Key] { system.read().events.map(\.key).sorted { $0.second < $1.second } }

    func status() throws -> EditPlanner.Status? {
        let file = try store.load()
        return file.pendingEdit.map { EditPlanner.status(of: $0, file: file, snapshot: system.read(), now: now, calendar: utc) }
    }
}

private let morning = AgendaRule(hour: 8, minute: 59, weekdays: .weekdays)

private func moved(_ rule: AgendaRule, hour: Int) -> AgendaRule {
    var copy = rule
    copy.hour = hour
    return copy
}

private func isCancel(_ command: PmsetCommand) -> Bool { if case .cancel = command { true } else { false } }
private func isSchedule(_ command: PmsetCommand) -> Bool { if case .schedule = command { true } else { false } }
private func hour(of command: PmsetCommand) -> Int? {
    switch command {
    case .schedule(let event), .cancel(let event): utc.component(.hour, from: event.date)
    default: nil
    }
}

@Suite struct AgendaEditTests {
    @Test func editCreatesEverythingBeforeCancellingAnything() throws {
        let bench = try Bench(file: RulesFile(rules: [morning]))
        #expect(try bench.editor.update(moved(morning, hour: 11), now: now) == .applied)

        #expect(bench.times() == ["11:59": 10])
        let file = try bench.store.load()
        #expect(file.rules == [moved(morning, hour: 11)])
        #expect(file.pendingEdit == nil)
        let commands = bench.system.commands
        let lastSchedule = commands.lastIndex(where: isSchedule)!
        let firstCancel = commands.firstIndex(where: isCancel)!
        #expect(lastSchedule < firstCancel)
    }

    @Test func changingOnlyTheDaysKeepsTheSharedShots() throws {
        let bench = try Bench(file: RulesFile(rules: [morning]))
        var wider = morning
        wider.weekdays = .everyDay
        #expect(try bench.editor.update(wider, now: now) == .applied)
        #expect(bench.system.commands.allSatisfy(isSchedule))
        #expect(bench.system.commands.count == 4) // só os fins de semana
    }

    @Test func unchangedEditDoesNothing() throws {
        let bench = try Bench(file: RulesFile(rules: [morning]))
        #expect(try bench.editor.update(morning, now: now) == .applied)
        #expect(bench.system.commands.isEmpty)
    }

    @Test(arguments: [FlakySystem.Failure.error, .silent])
    fileprivate func ifTheNewVersionDoesNotGoInNothingChanges(failure: FlakySystem.Failure) throws {
        let bench = try Bench(file: RulesFile(rules: [morning]))
        let before = (try bench.store.load(), bench.keys)
        // Uma das novas não entra (as outras entram e precisam ser tiradas).
        let counter = Counter()
        bench.system.fail { command in
            guard isSchedule(command), hour(of: command) == 11 else { return nil }
            counter.value += 1
            return counter.value == 3 || counter.value > 10 ? failure : nil
        }
        #expect(throws: AgendaEditor.EditError.self) { try bench.editor.update(moved(morning, hour: 11), now: now) }
        #expect(try bench.store.load() == before.0)
        #expect(bench.keys == before.1)
        // A anterior nunca foi tocada.
        #expect(!bench.system.commands.contains { isCancel($0) && hour(of: $0) == 8 })
    }

    /// A nova entra pela metade e o que entrou não sai: a anterior continua valendo e as
    /// sobras ficam listadas para apagar à mão.
    @Test func halfCreatedVersionThatCannotBeRemovedIsListed() throws {
        let bench = try Bench(file: RulesFile(rules: [morning]))
        let counter = Counter()
        bench.system.fail { command in
            if isCancel(command) { return .error }
            counter.value += 1
            return counter.value > 4 ? .error : nil
        }
        #expect(throws: AgendaEditor.EditError.self) { try bench.editor.update(moved(morning, hour: 11), now: now) }
        let file = try bench.store.load()
        #expect(file.rules == [morning])
        #expect(file.pendingEdit?.manual == true)
        #expect(try bench.status()?.leftovers.count == 4)
        #expect(bench.times() == ["8:59": 9, "11:59": 4])
    }

    @Test func retriesOnlyWhatIsStillMissing() throws {
        let bench = try Bench(file: RulesFile(rules: [morning]))
        let counter = Counter()
        bench.system.fail { command in
            guard isSchedule(command) else { return nil }
            counter.value += 1
            return counter.value == 1 ? .silent : nil
        }
        #expect(try bench.editor.update(moved(morning, hour: 11), now: now) == .applied)
        #expect(bench.times() == ["11:59": 10]) // sem duplicar
    }

    @Test func oldVersionLeavesOnTheThirdAttempt() throws {
        let bench = try Bench(file: RulesFile(rules: [morning]))
        let counter = Counter()
        bench.system.fail { command in
            guard isCancel(command) else { return nil }
            counter.value += 1
            return counter.value <= 18 ? .error : nil // 9 doses × 2 tentativas
        }
        #expect(try bench.editor.update(moved(morning, hour: 11), now: now) == .applied)
        #expect(bench.times() == ["11:59": 10])
        #expect(try bench.store.load().pendingEdit == nil)
    }

    private func stuck() throws -> Bench {
        let bench = try Bench(file: RulesFile(rules: [morning]))
        bench.system.fail { isCancel($0) && hour(of: $0) == 8 ? .error : nil }
        #expect(try bench.editor.update(moved(morning, hour: 11), now: now) == .oldNotRemoved)
        // Nenhuma dose perdida, registro gravado, três tentativas por dose.
        #expect(bench.times() == ["8:59": 9, "11:59": 10])
        #expect(try bench.store.load().pendingEdit == PendingEdit(old: .agenda(morning), new: .agenda(moved(morning, hour: 11))))
        #expect(bench.system.commands.filter(isCancel).count == 9 * AgendaEditor.editAttempts)
        return bench
    }

    @Test func whenTheOldOneStaysTheUserCanRevert() throws {
        let bench = try stuck()
        bench.system.fail(nil)
        #expect(try bench.editor.revertPendingEdit(now: now) == .applied)
        #expect(bench.times() == ["8:59": 9])
        #expect(try bench.store.load().rules == [morning])
        #expect(try bench.store.load().pendingEdit == nil)
    }

    @Test func revertThatCannotRemoveTheNewOneAsksAgain() throws {
        let bench = try stuck()
        bench.system.fail { isCancel($0) && hour(of: $0) == 11 ? .error : nil }
        #expect(try bench.editor.revertPendingEdit(now: now) == .oldNotRemoved)
        #expect(try bench.store.load().rules == [morning])
        #expect(try bench.status()?.leftovers.count == 10)
        #expect(bench.times() == ["8:59": 9, "11:59": 10])
    }

    @Test func revertThatCannotRecreateTheOldOneKeepsTheQuestion() throws {
        let bench = try stuck()
        // O reabastecimento ou o usuário tirou uma das antigas; recriá-la falha.
        let gone = bench.system.read().events.first { utc.component(.hour, from: $0.date) == 8 }!
        bench.system.fail(nil)
        try bench.system.execute(.cancel(gone))
        let before = (try bench.store.load(), bench.keys)
        bench.system.fail { isSchedule($0) ? .error : nil }
        #expect(throws: AgendaEditor.EditError.self) { try bench.editor.revertPendingEdit(now: now) }
        #expect(try bench.store.load() == before.0)
        #expect(bench.keys == before.1)
    }

    @Test func keepingTheNewOneAllowsRemovingLeftoversOneByOne() throws {
        let bench = try stuck()
        try bench.editor.keepPendingEdit(now: now)
        #expect(try bench.store.load().pendingEdit?.manual == true)
        let first = try #require(try bench.status()?.leftovers.first)
        #expect(throws: AgendaEditor.EditError.self) { try bench.editor.cancelLeftover(first, now: now) }

        bench.system.fail(nil)
        for event in try #require(try bench.status()).leftovers {
            try bench.editor.cancelLeftover(event, now: now)
        }
        #expect(try bench.store.load().pendingEdit == nil)
        #expect(bench.times() == ["11:59": 10])
    }

    @Test func anotherEditWaitsForThePendingOne() throws {
        let bench = try stuck()
        #expect(throws: AgendaEditor.EditError.editPending) {
            try bench.editor.update(moved(morning, hour: 15), now: now)
        }
    }

    /// O reabastecimento diário limpa as sobras de `robusta.agenda`; o registro é descartado.
    @Test func renewalCleansTheLeftoversAndTheRecordIsDropped() throws {
        let bench = try stuck()
        bench.system.fail(nil)
        _ = try bench.renewal.renew(now: now)
        try bench.editor.settlePendingEdit(now: now)
        #expect(try bench.store.load().pendingEdit == nil)
        #expect(bench.times() == ["11:59": 10])
    }

    /// Queda entre gravar o registro e criar a nova: a anterior está lá e a nova falta.
    @Test func interruptedEditCanBeFinished() throws {
        let bench = try Bench(file: RulesFile(rules: [morning]))
        var file = try bench.store.load()
        file.rules = [moved(morning, hour: 11)]
        file.pendingEdit = PendingEdit(old: .agenda(morning), new: .agenda(moved(morning, hour: 11)))
        try bench.store.save(file)
        #expect(try bench.status()?.missing.count == 10)
        try bench.editor.keepPendingEdit(now: now)
        #expect(bench.times() == ["8:59": 9, "11:59": 10])
        #expect(try bench.status()?.leftovers.count == 9)
    }

    @Test func removingTheEditedAgendaDropsTheRecord() throws {
        let bench = try stuck()
        bench.system.fail(nil)
        try bench.editor.remove(ruleID: morning.id, now: now)
        #expect(try bench.store.load().pendingEdit == nil)
        #expect(bench.times().isEmpty)
    }

    /// Uma falha em outra agenda não derruba a edição.
    @Test func unrelatedFailuresDoNotRevertTheEdit() throws {
        let evening = AgendaRule(hour: 20, minute: 0, weekdays: .weekdays)
        let bench = try Bench(file: RulesFile(rules: [morning]))
        var file = try bench.store.load()
        file.rules.append(evening) // ainda sem avulsos, e criar vai falhar
        try bench.store.save(file)
        bench.system.fail { hour(of: $0) == 20 ? .error : nil }
        #expect(try bench.editor.update(moved(morning, hour: 11), now: now) == .applied)
        #expect(bench.times() == ["11:59": 10])
    }

    @Test func editWithoutPermissionChangesNothing() throws {
        let bench = try Bench(file: RulesFile(rules: [morning]))
        let before = try bench.store.load()
        bench.system.permission = false
        #expect(throws: AgendaEditor.EditError.permissionMissing) {
            try bench.editor.update(moved(morning, hour: 11), now: now)
        }
        #expect(bench.system.commands.isEmpty)
        #expect(try bench.store.load() == before)
    }

    // MARK: Bule cheio

    private let pot = AwakeWindow(startHour: 9, startMinute: 0, endHour: 18, endMinute: 0, weekdays: .weekdays)

    @Test func movingTheStartOfAFullPotSwapsItsShots() throws {
        let bench = try Bench(file: RulesFile(awakeWindows: [pot]))
        var later = pot
        later.startHour = 12
        #expect(try bench.editor.update(later, now: now) == .applied)
        #expect(bench.times() == ["12:0": 10])
        #expect(try bench.store.load().awakeWindows == [later])
    }

    @Test func changingOnlyTheEndOfAFullPotSendsNoCommand() throws {
        let bench = try Bench(file: RulesFile(awakeWindows: [pot]))
        var shorter = pot
        shorter.endHour = 12
        #expect(try bench.editor.update(shorter, now: now) == .applied)
        #expect(bench.system.commands.isEmpty)
        #expect(try bench.store.load().awakeWindows == [shorter])
    }

    // MARK: Dose única

    private func single() throws -> (Bench, PowerEvent) {
        let bench = try Bench()
        try bench.editor.addOnce(type: .wake, date: now.addingTimeInterval(3600), now: now)
        bench.system.clearLog()
        return (bench, bench.system.read().events[0])
    }

    @Test func editSingleShot() throws {
        let (bench, event) = try single()
        let later = now.addingTimeInterval(7200)
        #expect(try bench.editor.updateOnce(event, type: .wakeOrPowerOn, date: later.addingTimeInterval(20), now: now) == .applied)
        let replacement = PowerEvent(type: .wakeOrPowerOn, date: later, owner: Robusta.OwnerID.manual)
        #expect(bench.system.read().events == [replacement])
        #expect(bench.system.commands == [.schedule(replacement), .cancel(event)])
        #expect(try bench.store.load().onceEvents == [OnceRecord(type: .wakeOrPowerOn, date: later)])
    }

    @Test func editSingleShotRefusals() throws {
        let (bench, event) = try single()
        #expect(throws: AgendaEditor.EditError.tooSoon) {
            try bench.editor.updateOnce(event, type: .wake, date: now.addingTimeInterval(60), now: now)
        }
        try bench.editor.addOnce(type: .wake, date: now.addingTimeInterval(7200), now: now)
        #expect(throws: AgendaEditor.EditError.duplicate) {
            try bench.editor.updateOnce(event, type: .wake, date: now.addingTimeInterval(7200), now: now)
        }
        let ghost = PowerEvent(type: .wake, date: now.addingTimeInterval(9000), owner: Robusta.OwnerID.manual)
        #expect(throws: AgendaEditor.EditError.ruleNotFound) {
            try bench.editor.updateOnce(ghost, type: .wake, date: now.addingTimeInterval(9600), now: now)
        }
    }

    @Test func singleShotThatCannotBeCreatedStaysAsItWas() throws {
        let (bench, event) = try single()
        let before = try bench.store.load()
        bench.system.fail { isSchedule($0) ? .silent : nil }
        #expect(throws: AgendaEditor.EditError.notApplied("")) {
            try bench.editor.updateOnce(event, type: .wake, date: now.addingTimeInterval(7200), now: now)
        }
        #expect(bench.system.read().events == [event])
        #expect(try bench.store.load() == before)
        #expect(bench.system.commands.count == AgendaEditor.editAttempts)
    }

    @Test func singleShotWhoseOldOneStaysCanBeRevertedOrKept() throws {
        let (bench, event) = try single()
        bench.system.fail { $0 == .cancel(event) ? .error : nil }
        let later = now.addingTimeInterval(7200)
        #expect(try bench.editor.updateOnce(event, type: .wake, date: later, now: now) == .oldNotRemoved)
        #expect(bench.system.read().events.count == 2)

        bench.system.fail(nil)
        #expect(try bench.editor.revertPendingEdit(now: now) == .applied)
        #expect(bench.system.read().events == [event])
        #expect(try bench.store.load().onceEvents == [OnceRecord(type: .wake, date: event.date)])
        #expect(try bench.store.load().pendingEdit == nil)
    }

    /// Reverter para um horário que já passou apagaria a única dose que resta: recusa.
    @Test func cannotRevertToAPastSingleShot() throws {
        let (bench, event) = try single()
        bench.system.fail { $0 == .cancel(event) ? .error : nil }
        _ = try bench.editor.updateOnce(event, type: .wake, date: now.addingTimeInterval(7200), now: now)
        bench.system.fail(nil)
        let before = bench.keys
        #expect(throws: AgendaEditor.EditError.tooSoon) {
            try bench.editor.revertPendingEdit(now: now.addingTimeInterval(4000))
        }
        #expect(bench.keys == before)
    }

    // MARK: Recorrência nativa

    private func nativeBench() throws -> (Bench, AgendaRule) {
        let native = AgendaRule(hour: 7, minute: 59, weekdays: .weekdays, isNative: true)
        let system = FlakySystem(SchedSnapshot(repeatSchedule: RepeatSchedule(powerOn: native0759, powerOff: sleepWeekends)))
        return (try Bench(system, file: RulesFile(rules: [native])), native)
    }

    @Test func editNativeRewritesTheRepeatKeepingTheSleepSide() throws {
        let (bench, native) = try nativeBench()
        #expect(try bench.editor.update(moved(native, hour: 6), now: now) == .applied)
        let entry = RepeatEntry(type: .wakeOrPowerOn, hour: 6, minute: 59, days: .weekdays)
        #expect(bench.system.commands == [.setRepeat(RepeatSchedule(powerOn: entry, powerOff: sleepWeekends))])
        let file = try bench.store.load()
        #expect(file.rules.first?.isNative == true)
        #expect(file.nativeSignature?.matches(entry) == true)
    }

    @Test(arguments: [FlakySystem.Failure.error, .silent])
    fileprivate func nativeEditThatFailsKeepsEverything(failure: FlakySystem.Failure) throws {
        let (bench, native) = try nativeBench()
        let before = (try bench.store.load(), bench.system.read())
        bench.system.fail { _ in failure }
        #expect(throws: AgendaEditor.EditError.self) { try bench.editor.update(moved(native, hour: 6), now: now) }
        #expect(try bench.store.load() == before.0)
        #expect(bench.system.read() == before.1)
        #expect(!bench.system.commands.contains(.cancelRepeat))
    }

    /// Recorrência mexida por fora: edita como agenda comum e não toca no `repeat` alheio.
    @Test func editingADivergedNativeKeepsTheForeignRepeat() throws {
        let native = AgendaRule(hour: 7, minute: 59, weekdays: .weekdays, isNative: true)
        let foreign = RepeatEntry(type: .wake, hour: 9, minute: 0, days: .everyDay)
        let system = FlakySystem(SchedSnapshot(repeatSchedule: RepeatSchedule(powerOn: foreign)))
        let bench = try Bench(system, file: RulesFile(rules: [native]))
        #expect(try bench.editor.update(moved(native, hour: 6), now: now) == .applied)
        #expect(bench.system.read().repeatSchedule.powerOn == foreign)
        #expect(bench.times() == ["6:59": 9])
        #expect(try bench.store.load().rules.first?.isNative == false)
    }

    // MARK: Arquivo

    @Test func rulesFileWithoutOrWithBrokenEditRecordStillOpens() throws {
        let bench = try Bench()
        try Data(#"{"version":1,"rules":[]}"#.utf8).write(to: bench.store.url)
        #expect(try bench.store.load().pendingEdit == nil)
        try Data(#"{"version":1,"rules":[],"pendingEdit":{"old":1}}"#.utf8).write(to: bench.store.url)
        #expect(try bench.store.load().pendingEdit == nil)
    }
}
