import Foundation

/// Conteúdo do `rules.json`.
public struct RulesFile: Codable, Hashable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var rules: [AgendaRule]
    /// Agendamentos únicos criados pelo app (E4): o `pmset` não sabe que são "únicos".
    public var onceEvents: [OnceRecord]
    /// Recorrência nativa que o Robusta gravou (E1). Se a atual divergir, foi mexida por fora.
    public var nativeSignature: NativeSignature?
    /// Bules cheios (E7): dose no início e Mac acordado até o fim, na tomada.
    public var awakeWindows: [AwakeWindow]
    /// Edição que não terminou: a versão anterior ainda pode ter doses agendadas.
    public var pendingEdit: PendingEdit?

    public init(rules: [AgendaRule] = [], onceEvents: [OnceRecord] = [], nativeSignature: NativeSignature? = nil,
                awakeWindows: [AwakeWindow] = [], pendingEdit: PendingEdit? = nil) {
        self.version = Self.currentVersion
        self.rules = rules
        self.onceEvents = onceEvents
        self.nativeSignature = nativeSignature
        self.awakeWindows = awakeWindows
        self.pendingEdit = pendingEdit
    }

    /// Agendas mais as doses de início dos bules cheios: o que a renovação mantém.
    public var renewalRules: [AgendaRule] { rules + awakeWindows.filter(\.isValid).map(\.startRule) }

    /// Tolerante: campo que falta vira vazio, para versões antigas do arquivo abrirem.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        rules = try container.decodeIfPresent([AgendaRule].self, forKey: .rules) ?? []
        onceEvents = try container.decodeIfPresent([OnceRecord].self, forKey: .onceEvents) ?? []
        nativeSignature = try container.decodeIfPresent(NativeSignature.self, forKey: .nativeSignature)
        awakeWindows = try container.decodeIfPresent([AwakeWindow].self, forKey: .awakeWindows) ?? []
        // Um registro de edição ilegível não pode impedir a leitura das agendas.
        pendingEdit = (try? container.decodeIfPresent(PendingEdit.self, forKey: .pendingEdit)) ?? nil
    }

    /// O item está no arquivo? (única: pelo registro de tipo e data)
    public func contains(_ item: PendingEdit.Item) -> Bool {
        switch item {
        case .agenda(let rule): rules.contains { $0.id == rule.id }
        case .window(let window): awakeWindows.contains { $0.id == window.id }
        case .once(let record): onceEvents.contains(record)
        }
    }

    /// Troca uma versão do item pela outra (agenda e bule: pelo `id`; única: pelo registro).
    public mutating func replace(_ old: PendingEdit.Item, with new: PendingEdit.Item) {
        switch (old, new) {
        case (.agenda(let before), .agenda(let after)):
            if let index = rules.firstIndex(where: { $0.id == before.id }) { rules[index] = after }
        case (.window(let before), .window(let after)):
            if let index = awakeWindows.firstIndex(where: { $0.id == before.id }) { awakeWindows[index] = after }
        case (.once(let before), .once(let after)):
            onceEvents.removeAll { $0 == before || $0 == after }
            onceEvents.append(after)
        default:
            break // versões de tipos diferentes: não existe edição assim
        }
    }

    /// Remove os únicos já vencidos (E4).
    public mutating func dropExpiredOnce(now: Date) {
        onceEvents.removeAll { $0.date <= now }
    }
}

/// Registro de uma edição enquanto ela não termina. É gravado **antes** de mexer no `pmset`:
/// se o app cair no meio, a janela retoma daqui.
public struct PendingEdit: Codable, Hashable, Sendable {
    public enum Item: Codable, Hashable, Sendable {
        case agenda(AgendaRule)
        case window(AwakeWindow)
        case once(OnceRecord)
    }

    /// A versão que está saindo: as doses dela precisam ser apagadas.
    public var old: Item
    /// A versão que vale (já está nas listas).
    public var new: Item
    /// O usuário escolheu ficar com a nova e apagar à mão o que sobrou.
    public var manual: Bool

    public init(old: Item, new: Item, manual: Bool = false) {
        self.old = old
        self.new = new
        self.manual = manual
    }
}

public struct OnceRecord: Codable, Hashable, Sendable {
    public var type: EventType
    public var date: Date
    public init(type: EventType, date: Date) {
        self.type = type
        self.date = date
    }
}

public struct NativeSignature: Codable, Hashable, Sendable {
    public var type: EventType
    public var hour: Int
    public var minute: Int
    public var weekdays: Weekdays

    public init(type: EventType, hour: Int, minute: Int, weekdays: Weekdays) {
        self.type = type
        self.hour = hour
        self.minute = minute
        self.weekdays = weekdays
    }

    public func matches(_ entry: RepeatEntry?) -> Bool {
        guard let entry else { return false }
        return entry.type == type && entry.hour == hour && entry.minute == minute && entry.days == weekdays
    }
}

/// Lê e grava o `rules.json`. Arquivo ausente = sem agendas. Gravação atômica.
public struct RulesStore: Sendable {
    public let url: URL

    public init(url: URL = Robusta.rulesFile) {
        self.url = url
    }

    public func load() throws -> RulesFile {
        guard FileManager.default.fileExists(atPath: url.path) else { return RulesFile() }
        let data = try Data(contentsOf: url)
        return try Self.decoder.decode(RulesFile.self, from: data)
    }

    public func save(_ file: RulesFile) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder.encode(file).write(to: url, options: .atomic)
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
