import Foundation

/// Snapshot imutável do estado do app companheiro emitido por `RemoteSessionBroker`.
struct RemoteCompanionStatusSnapshot: Sendable, Equatable {
    let isConnected: Bool
    let state: String
}

/// Broker em memória que conecta o App Companheiro iOS e a Keyboard Extension
/// através do servidor do Mac — eliminando a necessidade de App Groups pagos no iOS.
actor RemoteSessionBroker {

    /// Janela de tolerância entre polls consecutivos do app companheiro.
    static let companionHeartbeatWindowSeconds: TimeInterval = 35

    private struct CompanionWaiter {
        let id: UUID
        let sessionID: String
        let timeoutTask: Task<Void, Never>
        let continuation: CheckedContinuation<RemoteCompanionEvent, Never>
    }

    private struct ResultWaiter {
        let id: UUID
        let timeoutTask: Task<Void, Never>
        let continuation: CheckedContinuation<RemoteResultResponse, Never>
    }

    private struct PreviewEntry {
        var version: Int
        var text: String
        var finished: Bool
    }

    private struct PreviewWaiter {
        let id: UUID
        let afterVersion: Int
        let timeoutTask: Task<Void, Never>
        let continuation: CheckedContinuation<RemotePreviewResponse, Never>
    }

    private var companionWaiters: [CompanionWaiter] = []
    private var companionLastSeenAt: Date?
    private var activeCompanionSessionID: String?
    private var companionStateValue: String = "offline"
    private var pendingCommands: [RemoteCompanionEvent] = []

    private var resultsByRequestID: [String: RemoteResultResponse] = [:]
    private var resultInsertionOrder: [String] = []
    private var resultWaiters: [String: [ResultWaiter]] = [:]
    private var latestWaiters: [ResultWaiter] = []
    private var latestResult: RemoteResultResponse?
    private var latestSequenceNumber: Int = 0

    private var previewsByRequestID: [String: PreviewEntry] = [:]
    private var previewInsertionOrder: [String] = []
    private var previewWaiters: [String: [PreviewWaiter]] = [:]

    private var statusContinuations: [UUID: AsyncStream<RemoteCompanionStatusSnapshot>.Continuation] = [:]
    private var lastBroadcastedStatus: RemoteCompanionStatusSnapshot?
    private var heartbeatExpiryTask: Task<Void, Never>?

    private static let maxCachedResults = 50
    private static let maxCachedPreviews = 16

    /// Indica se o app companheiro está conectado ou esteve ativo nos últimos segundos.
    var isCompanionConnected: Bool {
        if !companionWaiters.isEmpty { return true }
        guard companionStateValue != "offline", let lastSeen = companionLastSeenAt else {
            return false
        }
        return Date().timeIntervalSince(lastSeen) <= Self.companionHeartbeatWindowSeconds
    }

    var companionState: String {
        if !isCompanionConnected { return "offline" }
        return companionStateValue == "offline" ? "ready" : companionStateValue
    }

    var currentLatestSequence: Int {
        latestSequenceNumber
    }

    /// Quantidade atual de waiters ativos do companheiro (útil para diagnósticos e testes).
    var activeCompanionWaiterCount: Int {
        companionWaiters.count
    }

    /// Retorna um `AsyncStream` orientado a eventos com mudanças de conectividade/estado do companheiro.
    func companionStatusStream() -> AsyncStream<RemoteCompanionStatusSnapshot> {
        let observerID = UUID()
        let initialSnapshot = currentStatusSnapshot()

        return AsyncStream { continuation in
            statusContinuations[observerID] = continuation
            continuation.yield(initialSnapshot)
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in
                    await self?.removeStatusObserver(id: observerID)
                }
            }
        }
    }

    private func removeStatusObserver(id: UUID) {
        statusContinuations.removeValue(forKey: id)
    }

    private func currentStatusSnapshot() -> RemoteCompanionStatusSnapshot {
        RemoteCompanionStatusSnapshot(isConnected: isCompanionConnected, state: companionState)
    }

    private func notifyStatusObserversIfChanged() {
        scheduleHeartbeatExpiryIfNeeded()
        let snapshot = currentStatusSnapshot()
        guard snapshot != lastBroadcastedStatus else { return }
        lastBroadcastedStatus = snapshot
        for continuation in statusContinuations.values {
            continuation.yield(snapshot)
        }
    }

    private func scheduleHeartbeatExpiryIfNeeded() {
        heartbeatExpiryTask?.cancel()
        heartbeatExpiryTask = nil

        guard companionWaiters.isEmpty,
              companionStateValue != "offline",
              let lastSeen = companionLastSeenAt else {
            return
        }

        let remaining = Self.companionHeartbeatWindowSeconds - Date().timeIntervalSince(lastSeen)
        guard remaining > 0 else { return }

        let delayMs = max(50, Int((remaining + 0.05) * 1000))
        heartbeatExpiryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled else { return }
            await self?.handleHeartbeatExpiry()
        }
    }

    private func handleHeartbeatExpiry() {
        heartbeatExpiryTask = nil
        notifyStatusObserversIfChanged()
    }

    // MARK: - Companion Long-Poll

    /// Aguarda o próximo comando para o app companheiro iOS.
    /// Substitui automaticamente qualquer waiter anterior da mesma sessão para evitar travamentos após troca de rede.
    func pollCompanion(sessionID: String, timeoutSeconds: Double = 25) async -> RemoteCompanionEvent {
        let cleanSession = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSession = cleanSession.isEmpty ? "default" : cleanSession

        // Substitui waiters antigos da mesma sessão (ex.: reconexão Wi-Fi <-> 5G antes do timeout do socket antigo).
        replaceCompanionWaiters(for: normalizedSession)

        activeCompanionSessionID = normalizedSession
        companionLastSeenAt = Date()
        if companionStateValue == "offline" {
            companionStateValue = "ready"
        }

        if !pendingCommands.isEmpty {
            notifyStatusObserversIfChanged()
            return pendingCommands.removeFirst()
        }

        let waiterID = UUID()
        let clampedTimeout = max(0.05, min(timeoutSeconds, 30))

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: RemoteCompanionEvent(type: "noop", requestId: nil))
                    notifyStatusObserversIfChanged()
                    return
                }

                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(Int(clampedTimeout * 1000)))
                    guard !Task.isCancelled else { return }
                    await self?.timeoutCompanionWaiter(id: waiterID)
                }

                companionWaiters.append(
                    CompanionWaiter(
                        id: waiterID,
                        sessionID: normalizedSession,
                        timeoutTask: timeoutTask,
                        continuation: continuation
                    )
                )
                notifyStatusObserversIfChanged()
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelCompanionWaiter(id: waiterID)
            }
        }
    }

    private func replaceCompanionWaiters(for sessionID: String) {
        var remaining: [CompanionWaiter] = []
        var replaced: [CompanionWaiter] = []
        for waiter in companionWaiters {
            if waiter.sessionID == sessionID {
                replaced.append(waiter)
            } else {
                remaining.append(waiter)
            }
        }
        guard !replaced.isEmpty else { return }
        companionWaiters = remaining
        for waiter in replaced {
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(returning: RemoteCompanionEvent(type: "noop", requestId: nil))
        }
    }

    /// Cancela um waiter específico (ex.: quando o socket TCP cai ou fecha durante long-poll).
    func cancelCompanionWaiter(id: UUID) {
        guard let idx = companionWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = companionWaiters.remove(at: idx)
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(returning: RemoteCompanionEvent(type: "noop", requestId: nil))
        notifyStatusObserversIfChanged()
    }

    private func timeoutCompanionWaiter(id: UUID) {
        guard let idx = companionWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = companionWaiters.remove(at: idx)
        waiter.timeoutTask.cancel()
        companionLastSeenAt = Date()
        waiter.continuation.resume(returning: RemoteCompanionEvent(type: "noop", requestId: nil))
        notifyStatusObserversIfChanged()
    }

    // MARK: - Comandos do Teclado

    /// Processa comando enviado pelo teclado iOS (`start`, `stop`, `cancel`).
    func sendCommand(action: String, requestId: String) -> RemoteCommandResponse {
        let normalizedAction = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch normalizedAction {
        case "start":
            guard isCompanionConnected else {
                return RemoteCommandResponse(
                    ok: false,
                    state: "offline",
                    reason: "companion_offline",
                    requestId: requestId
                )
            }
            companionStateValue = "recording"
            dispatchToCompanion(RemoteCompanionEvent(type: "start", requestId: requestId))
            return RemoteCommandResponse(
                ok: true,
                state: "recording",
                reason: nil,
                requestId: requestId
            )

        case "stop":
            companionStateValue = "transcribing"
            dispatchToCompanion(RemoteCompanionEvent(type: "stop", requestId: requestId))
            return RemoteCommandResponse(
                ok: true,
                state: "transcribing",
                reason: nil,
                requestId: requestId
            )

        case "cancel":
            if isCompanionConnected {
                companionStateValue = "ready"
                dispatchToCompanion(RemoteCompanionEvent(type: "cancel", requestId: requestId))
            }
            finishPreview(requestId: requestId)
            return RemoteCommandResponse(
                ok: true,
                state: "idle",
                reason: nil,
                requestId: requestId
            )

        default:
            return RemoteCommandResponse(
                ok: false,
                state: companionState,
                reason: "invalid_action",
                requestId: requestId
            )
        }
    }

    private func dispatchToCompanion(_ event: RemoteCompanionEvent) {
        // Prioriza o waiter mais recente da sessão ativa para evitar entregar comandos a sockets órfãos.
        if let activeSession = activeCompanionSessionID,
           let idx = companionWaiters.lastIndex(where: { $0.sessionID == activeSession }) {
            let waiter = companionWaiters.remove(at: idx)
            waiter.timeoutTask.cancel()
            companionLastSeenAt = Date()
            waiter.continuation.resume(returning: event)
            notifyStatusObserversIfChanged()
            return
        }

        if let waiter = companionWaiters.popLast() {
            waiter.timeoutTask.cancel()
            companionLastSeenAt = Date()
            waiter.continuation.resume(returning: event)
            notifyStatusObserversIfChanged()
            return
        }

        pendingCommands.append(event)
        if pendingCommands.count > 16 {
            pendingCommands.removeFirst(pendingCommands.count - 16)
        }
        notifyStatusObserversIfChanged()
    }

    // MARK: - Status & Resultados

    func updateStatus(requestId: String?, state: String, detail: String?) {
        let normalized = state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "offline" {
            companionStateValue = "offline"
            companionLastSeenAt = nil
            pendingCommands.removeAll()
        } else {
            companionStateValue = normalized.isEmpty ? "ready" : normalized
            if !companionWaiters.isEmpty || companionLastSeenAt != nil {
                companionLastSeenAt = Date()
            }
        }
        notifyStatusObserversIfChanged()

        if normalized == "error", let requestId, !requestId.isEmpty {
            finishPreview(requestId: requestId)
            publishResult(
                requestId: requestId,
                text: "",
                durationSeconds: 0,
                processingMs: 0,
                error: detail ?? "Erro no microfone do iPhone."
            )
        }
    }

    @discardableResult
    func publishResult(
        requestId: String?,
        text: String,
        durationSeconds: Double,
        processingMs: Int,
        error: String? = nil
    ) -> Int {
        latestSequenceNumber += 1
        let sequence = latestSequenceNumber
        if isCompanionConnected {
            companionStateValue = "ready"
            companionLastSeenAt = Date()
        }

        if let requestId, !requestId.isEmpty {
            finishPreview(requestId: requestId)
        }

        let response = RemoteResultResponse(
            ok: error == nil,
            ready: true,
            requestId: requestId,
            text: error == nil ? text : nil,
            durationSeconds: durationSeconds,
            processingMs: processingMs,
            sequence: sequence,
            error: error
        )

        latestResult = response

        if let requestId, !requestId.isEmpty {
            if resultsByRequestID[requestId] == nil {
                resultInsertionOrder.append(requestId)
            }
            resultsByRequestID[requestId] = response
            if resultInsertionOrder.count > Self.maxCachedResults {
                let oldest = resultInsertionOrder.removeFirst()
                resultsByRequestID.removeValue(forKey: oldest)
            }

            let waiters = resultWaiters.removeValue(forKey: requestId) ?? []
            for waiter in waiters {
                waiter.timeoutTask.cancel()
                waiter.continuation.resume(returning: response)
            }
        }

        let allLatestWaiters = latestWaiters
        latestWaiters.removeAll()
        for waiter in allLatestWaiters {
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(returning: response)
        }

        notifyStatusObserversIfChanged()
        return sequence
    }

    /// Aguarda o resultado de um `requestId` específico via long-poll.
    func waitForResult(requestId: String, timeoutSeconds: Double = 25) async -> RemoteResultResponse {
        if let cached = resultsByRequestID[requestId] {
            return cached
        }

        let waiterID = UUID()
        let clampedTimeout = max(0.05, min(timeoutSeconds, 30))

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: emptyPendingResult(requestId: requestId))
                    return
                }

                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(Int(clampedTimeout * 1000)))
                    guard !Task.isCancelled else { return }
                    await self?.timeoutResultWaiter(requestId: requestId, waiterID: waiterID)
                }

                resultWaiters[requestId, default: []].append(
                    ResultWaiter(id: waiterID, timeoutTask: timeoutTask, continuation: continuation)
                )
            }
        } onCancel: {
            Task { [weak self] in
                await self?.timeoutResultWaiter(requestId: requestId, waiterID: waiterID)
            }
        }
    }

    private func emptyPendingResult(requestId: String?) -> RemoteResultResponse {
        RemoteResultResponse(
            ok: true,
            ready: false,
            requestId: requestId,
            text: nil,
            durationSeconds: nil,
            processingMs: nil,
            sequence: latestSequenceNumber,
            error: nil
        )
    }

    private func timeoutResultWaiter(requestId: String, waiterID: UUID) {
        guard var list = resultWaiters[requestId],
              let idx = list.firstIndex(where: { $0.id == waiterID })
        else { return }

        let waiter = list.remove(at: idx)
        waiter.timeoutTask.cancel()
        if list.isEmpty {
            resultWaiters.removeValue(forKey: requestId)
        } else {
            resultWaiters[requestId] = list
        }

        waiter.continuation.resume(returning: emptyPendingResult(requestId: requestId))
    }

    /// Retorna ou aguarda qualquer transcrição mais nova que `afterSequence`.
    func waitForLatest(afterSequence: Int, timeoutSeconds: Double = 20) async -> RemoteResultResponse {
        if let latestResult, latestResult.sequence > afterSequence {
            return latestResult
        }

        let waiterID = UUID()
        let clampedTimeout = max(0.05, min(timeoutSeconds, 30))

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: emptyPendingResult(requestId: nil))
                    return
                }

                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(Int(clampedTimeout * 1000)))
                    guard !Task.isCancelled else { return }
                    await self?.timeoutLatestWaiter(id: waiterID)
                }

                latestWaiters.append(
                    ResultWaiter(id: waiterID, timeoutTask: timeoutTask, continuation: continuation)
                )
            }
        } onCancel: {
            Task { [weak self] in
                await self?.timeoutLatestWaiter(id: waiterID)
            }
        }
    }

    private func timeoutLatestWaiter(id: UUID) {
        guard let idx = latestWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = latestWaiters.remove(at: idx)
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(returning: emptyPendingResult(requestId: nil))
    }

    // MARK: - Relay de Prévia ao Vivo

    func publishPreview(requestId: String, text: String) {
        let cleanID = requestId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return }

        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var entry = previewsByRequestID[cleanID] ?? PreviewEntry(version: 0, text: "", finished: false)
        if !trimmedText.isEmpty && trimmedText != entry.text {
            entry.version += 1
            entry.text = trimmedText
        }
        previewsByRequestID[cleanID] = entry

        if !previewInsertionOrder.contains(cleanID) {
            previewInsertionOrder.append(cleanID)
            if previewInsertionOrder.count > Self.maxCachedPreviews {
                let oldest = previewInsertionOrder.removeFirst()
                previewsByRequestID.removeValue(forKey: oldest)
            }
        }

        guard let existingWaiters = previewWaiters[cleanID], !existingWaiters.isEmpty else { return }

        // Acorda somente waiters cuja `afterVersion` é estritamente menor que a versão atual (ou se já finalizado).
        var toWake: [PreviewWaiter] = []
        var stillWaiting: [PreviewWaiter] = []
        for waiter in existingWaiters {
            if entry.version > waiter.afterVersion || entry.finished {
                toWake.append(waiter)
            } else {
                stillWaiting.append(waiter)
            }
        }

        if stillWaiting.isEmpty {
            previewWaiters.removeValue(forKey: cleanID)
        } else {
            previewWaiters[cleanID] = stillWaiting
        }

        guard !toWake.isEmpty else { return }
        let response = RemotePreviewResponse(
            ok: true,
            requestId: cleanID,
            text: entry.text,
            version: entry.version,
            finished: entry.finished
        )
        for waiter in toWake {
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(returning: response)
        }
    }

    func finishPreview(requestId: String) {
        let cleanID = requestId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return }

        var entry = previewsByRequestID[cleanID] ?? PreviewEntry(version: 0, text: "", finished: true)
        entry.finished = true
        previewsByRequestID[cleanID] = entry

        let waiters = previewWaiters.removeValue(forKey: cleanID) ?? []
        let response = RemotePreviewResponse(
            ok: true,
            requestId: cleanID,
            text: entry.text,
            version: entry.version,
            finished: true
        )
        for waiter in waiters {
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(returning: response)
        }
    }

    func waitForPreview(
        requestId: String,
        afterVersion: Int = 0,
        timeoutSeconds: Double = 8
    ) async -> RemotePreviewResponse {
        let cleanID = requestId.trimmingCharacters(in: .whitespacesAndNewlines)
        if let entry = previewsByRequestID[cleanID],
           entry.version > afterVersion || entry.finished {
            return RemotePreviewResponse(
                ok: true,
                requestId: cleanID,
                text: entry.text,
                version: entry.version,
                finished: entry.finished
            )
        }

        let waiterID = UUID()
        let clampedTimeout = max(0.05, min(timeoutSeconds, 10))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    let entry = previewsByRequestID[cleanID]
                    continuation.resume(
                        returning: RemotePreviewResponse(
                            ok: true,
                            requestId: cleanID,
                            text: entry?.text ?? "",
                            version: entry?.version ?? 0,
                            finished: entry?.finished ?? false
                        )
                    )
                    return
                }

                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(Int(clampedTimeout * 1000)))
                    guard !Task.isCancelled else { return }
                    await self?.timeoutPreviewWaiter(requestId: cleanID, waiterID: waiterID)
                }

                previewWaiters[cleanID, default: []].append(
                    PreviewWaiter(
                        id: waiterID,
                        afterVersion: afterVersion,
                        timeoutTask: timeoutTask,
                        continuation: continuation
                    )
                )
            }
        } onCancel: {
            Task { [weak self] in
                await self?.timeoutPreviewWaiter(requestId: cleanID, waiterID: waiterID)
            }
        }
    }

    private func timeoutPreviewWaiter(requestId: String, waiterID: UUID) {
        guard var list = previewWaiters[requestId],
              let idx = list.firstIndex(where: { $0.id == waiterID })
        else { return }

        let waiter = list.remove(at: idx)
        waiter.timeoutTask.cancel()
        if list.isEmpty {
            previewWaiters.removeValue(forKey: requestId)
        } else {
            previewWaiters[requestId] = list
        }

        let entry = previewsByRequestID[requestId]
        waiter.continuation.resume(
            returning: RemotePreviewResponse(
                ok: true,
                requestId: requestId,
                text: entry?.text ?? "",
                version: entry?.version ?? 0,
                finished: entry?.finished ?? false
            )
        )
    }

    /// Encerra todos os long-polls pendentes no shutdown do servidor.
    func shutdown() {
        heartbeatExpiryTask?.cancel()
        heartbeatExpiryTask = nil

        let companions = companionWaiters
        companionWaiters.removeAll()
        for waiter in companions {
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(returning: RemoteCompanionEvent(type: "noop", requestId: nil))
        }

        let reqWaiters = resultWaiters
        resultWaiters.removeAll()
        for (reqID, list) in reqWaiters {
            for waiter in list {
                waiter.timeoutTask.cancel()
                waiter.continuation.resume(
                    returning: RemoteResultResponse(
                        ok: false,
                        ready: false,
                        requestId: reqID,
                        text: nil,
                        durationSeconds: nil,
                        processingMs: nil,
                        sequence: latestSequenceNumber,
                        error: "Servidor encerrado."
                    )
                )
            }
        }

        let latest = latestWaiters
        latestWaiters.removeAll()
        for waiter in latest {
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(
                returning: RemoteResultResponse(
                    ok: false,
                    ready: false,
                    requestId: nil,
                    text: nil,
                    durationSeconds: nil,
                    processingMs: nil,
                    sequence: latestSequenceNumber,
                    error: "Servidor encerrado."
                )
            )
        }

        let previews = previewWaiters
        previewWaiters.removeAll()
        for (reqID, list) in previews {
            for waiter in list {
                waiter.timeoutTask.cancel()
                waiter.continuation.resume(
                    returning: RemotePreviewResponse(
                        ok: false,
                        requestId: reqID,
                        text: "",
                        version: 0,
                        finished: true
                    )
                )
            }
        }
        previewsByRequestID.removeAll()
        previewInsertionOrder.removeAll()

        pendingCommands.removeAll()
        activeCompanionSessionID = nil
        companionStateValue = "offline"
        companionLastSeenAt = nil

        let offlineSnapshot = RemoteCompanionStatusSnapshot(isConnected: false, state: "offline")
        lastBroadcastedStatus = offlineSnapshot
        let observers = Array(statusContinuations.values)
        statusContinuations.removeAll()
        for continuation in observers {
            continuation.yield(offlineSnapshot)
            continuation.finish()
        }
    }
}
