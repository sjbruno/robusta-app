import Foundation

/// Sinal de vida do `robusta-renew`: ele grava a hora ao iniciar, e o app confere para saber se o
/// agente registrado realmente roda (o macOS pode aceitar o registro e matar o agente ao iniciar).
public struct RenewalHeartbeat: Sendable {
    private let url: URL

    public init(url: URL = Robusta.renewalHeartbeatFile) {
        self.url = url
    }

    public func beat(at date: Date = Date()) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(String(date.timeIntervalSince1970).utf8).write(to: url, options: .atomic)
    }

    /// O `robusta-renew` iniciou de `date` para cá?
    public func hasBeat(since date: Date) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8), let last = TimeInterval(text) else { return false }
        return last >= date.timeIntervalSince1970
    }
}
