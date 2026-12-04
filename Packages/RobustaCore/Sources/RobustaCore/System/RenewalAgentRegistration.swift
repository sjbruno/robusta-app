import Foundation

/// Registra um `robusta-renew` novo (instalação ou atualização) até ele realmente iniciar.
///
/// Causa, comprovada no macOS 27: o item do agente guarda a exigência de assinatura (o `cdhash`) do
/// binário anterior, e registrar de novo reaproveita o item. O macOS só descarta essa exigência numa
/// **segunda tentativa de iniciar** depois da recusa (`Requesting LWCR update on next spawn`).
/// Por isso, entre um registro e outro, o app pede essa tentativa (`launchctl kickstart`).
@MainActor
public struct RenewalAgentRegistration {
    /// Desfaz o registro anterior, se houver, e registra.
    public var register: () async throws -> Void
    /// O agente iniciou desde esta data? (`RenewalHeartbeat`)
    public var hasStarted: (Date) -> Bool
    /// O macOS espera o usuário aprovar em Itens de Início: insistir não adianta.
    public var needsApproval: () -> Bool
    /// Pede ao launchd uma nova tentativa de iniciar o agente já registrado.
    public var requestStart: () async -> Void
    public var pause: (Duration) async -> Void

    public static let attempts = 3
    /// Tempo para o launchd iniciar o agente recém-registrado.
    public static let startWait = Duration.seconds(5)
    /// Tempo para o macOS descartar a exigência antiga depois da nova tentativa (levou 5 s).
    public static let invalidationWait = Duration.seconds(10)

    public init(register: @escaping () async throws -> Void,
                hasStarted: @escaping (Date) -> Bool,
                needsApproval: @escaping () -> Bool,
                requestStart: @escaping () async -> Void,
                pause: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.register = register
        self.hasStarted = hasStarted
        self.needsApproval = needsApproval
        self.requestStart = requestStart
        self.pause = pause
    }

    /// Verdadeiro se o registro ficou valendo. Lança o erro do último registro, se ele falhou.
    public func run() async throws -> Bool {
        var failure: Error?
        for _ in 1...Self.attempts {
            let since = Date()
            do {
                try await register()
                failure = nil
            } catch {
                failure = error
                await pause(Self.startWait)
                continue
            }
            await pause(Self.startWait)
            if hasStarted(since) || needsApproval() { return true }
            await requestStart()
            await pause(Self.invalidationWait)
        }
        if let failure { throw failure }
        return false
    }
}
