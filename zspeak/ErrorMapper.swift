import Foundation

/// Categoria de erro usada para rotear mensagens e ações na UI.
enum ErrorCategory: Sendable, Equatable {
    case permission
    case microphone
    case vad
    case paste
    case asr
    case llm
    case network
    case cancelled
    case unknown
}

/// Erros explícitos de inserção, permissão e VAD para padronizar traduções no `ErrorMapper`.
enum ZSpeakUserError: LocalizedError, Equatable {
    case accessibilityPermissionRequired
    case microphonePermissionRequired
    case noSpeechDetected
    case pasteFailedCopiedToClipboard
    case asrModelNotReady
    case llmModelNotReady

    var errorDescription: String? {
        switch self {
        case .accessibilityPermissionRequired:
            return "Permissão de Acessibilidade necessária. Autorize o zspeak em Ajustes do Sistema → Privacidade e Segurança → Acessibilidade."
        case .microphonePermissionRequired:
            return "Permissão de microfone necessária. Autorize o zspeak em Ajustes do Sistema → Privacidade e Segurança → Microfone."
        case .noSpeechDetected:
            return "Nenhuma fala detectada na gravação. Verifique se o microfone não está mudo."
        case .pasteFailedCopiedToClipboard:
            return "Não foi possível colar automaticamente no app ativo. A transcrição foi mantida no clipboard (⌘V)."
        case .asrModelNotReady:
            return "O modelo de transcrição ainda está carregando. Aguarde alguns instantes e tente novamente."
        case .llmModelNotReady:
            return "O modelo LLM local não está pronto. Baixe ou carregue o modelo em Configurações → Correção IA."
        }
    }
}

/// Traduz erros técnicos (OSStatus, CoreAudio, URLError, MLX, ASR, permissões)
/// para mensagens claras e acionáveis em português para o usuário final.
enum ErrorMapper {

    static func friendlyMessage(for error: Error) -> String {
        if error is CancellationError {
            return "Operação cancelada."
        }

        if let userError = error as? ZSpeakUserError, let description = userError.errorDescription {
            return description
        }

        if let qwenError = error as? Qwen3ASRError, let description = qwenError.errorDescription {
            return description
        }

        if let llmError = error as? LLMCorrectionManager.LLMError {
            switch llmError {
            case .modelNotReady:
                return ZSpeakUserError.llmModelNotReady.errorDescription ?? "Modelo LLM local não está pronto."
            case .generationFailed(let reason):
                return "Falha na geração do LLM local: \(reason)"
            case .runtimeUnavailable(let reason):
                return reason
            }
        }

        if let searchError = error as? HuggingFaceModelSearchError {
            switch searchError {
            case .invalidURL:
                return "Consulta de modelo inválida no Hugging Face."
            case .badStatus(let status):
                if status == 429 {
                    return "Limite de requisições do Hugging Face atingido. Tente novamente em alguns instantes."
                }
                if status >= 500 {
                    return "Hugging Face está temporariamente indisponível (HTTP \(status)). Tente novamente."
                }
                return "Hugging Face retornou erro HTTP \(status)."
            }
        }

        if let selectionError = error as? SelectedTextReadError, let description = selectionError.errorDescription {
            return description
        }

        if let urlError = error as? URLError {
            return friendlyNetworkMessage(for: urlError.code)
        }

        let ns = error as NSError

        if ns.domain == NSURLErrorDomain {
            return friendlyNetworkMessage(for: URLError.Code(rawValue: ns.code))
        }

        // Erros de captura de tela / áudio do sistema (ScreenCaptureKit)
        if ns.domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain" {
            switch ns.code {
            case -3801:
                return "Permissão de áudio do sistema negada. Autorize em Ajustes do Sistema → Privacidade e Segurança → Gravação de Tela e Áudio do Sistema."
            default:
                return "Falha na captura de áudio do computador (código \(ns.code))."
            }
        }

        // OSStatus / CoreAudio / AVAudioEngine conhecidos
        if ns.domain == NSOSStatusErrorDomain || ns.domain == "com.apple.coreaudio.avfaudio" {
            switch ns.code {
            case -10868:
                return "Formato de áudio incompatível com o microfone selecionado. Tente trocar de dispositivo."
            case -10851:
                return "Propriedade de áudio inválida no microfone selecionado."
            case -10852:
                return "Stream de áudio inválido no dispositivo selecionado."
            case -10867:
                return "Motor de áudio não inicializado. Tente iniciar a gravação novamente."
            case -10877:
                return "Dispositivo de áudio indisponível."
            case -10875:
                return "Dispositivo de áudio ocupado por outro app."
            case -10863:
                return "Hardware de áudio não suportado."
            case -50:
                return "Parâmetro de áudio inválido."
            case -66681:
                return "Falha ao iniciar o motor de áudio."
            case 1937010544: // 'stop' (kAudioHardwareNotRunningError)
                return "O dispositivo de áudio parou de responder. Tente reconectar o microfone."
            case 1852797029: // '!dat' (kAudioDeviceUnsupportedFormatError)
                return "Taxa de amostragem não suportada pelo microfone selecionado."
            default:
                break
            }
        }

        // Erros com mensagem localizada específica de ASR / VAD / Permissões / Paste
        if let localized = error as? LocalizedError, let desc = localized.errorDescription, !desc.isEmpty {
            return normalizeLocalizedDescription(desc)
        }

        let rawDescription = ns.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawDescription.isEmpty {
            let lowered = rawDescription.lowercased()
            if lowered.contains("accessibility") || lowered.contains("acessibilidade") {
                return ZSpeakUserError.accessibilityPermissionRequired.errorDescription!
            }
            if lowered.contains("microphone") || lowered.contains("microfone") {
                return ZSpeakUserError.microphonePermissionRequired.errorDescription!
            }
            if lowered.contains("no speech") || lowered.contains("vad") || lowered.contains("silencio") || lowered.contains("silêncio") {
                return ZSpeakUserError.noSpeechDetected.errorDescription!
            }
            if lowered.contains("paste") || lowered.contains("clipboard") || lowered.contains("cgevent") {
                return ZSpeakUserError.pasteFailedCopiedToClipboard.errorDescription!
            }
            if lowered.contains("invalidaudiodata") || lowered.contains("audio too short") {
                return "Áudio muito curto ou inválido para transcrição."
            }
            if lowered.contains("not initialized") || lowered.contains("nao inicializado") || lowered.contains("não inicializado") {
                return ZSpeakUserError.asrModelNotReady.errorDescription!
            }
        }

        return "Erro inesperado (código \(ns.code))."
    }

    /// Classifica um erro em uma categoria de domínio para telemetria/ícones na UI.
    static func category(for error: Error) -> ErrorCategory {
        if error is CancellationError { return .cancelled }
        if let userError = error as? ZSpeakUserError {
            switch userError {
            case .accessibilityPermissionRequired, .microphonePermissionRequired: return .permission
            case .noSpeechDetected: return .vad
            case .pasteFailedCopiedToClipboard: return .paste
            case .asrModelNotReady: return .asr
            case .llmModelNotReady: return .llm
            }
        }
        if error is Qwen3ASRError { return .asr }
        if error is LLMCorrectionManager.LLMError || error is HuggingFaceModelSearchError { return .llm }
        if let selectionError = error as? SelectedTextReadError {
            return selectionError == .accessibilityNotGranted ? .permission : .paste
        }
        if error is URLError { return .network }

        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return .network }
        if ns.domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain" { return .permission }
        if ns.domain == NSOSStatusErrorDomain || ns.domain == "com.apple.coreaudio.avfaudio" { return .microphone }

        let lowered = ns.localizedDescription.lowercased()
        if lowered.contains("acessibilidade") || lowered.contains("accessibility") || lowered.contains("permiss") {
            return .permission
        }
        if lowered.contains("microfone") || lowered.contains("microphone") || lowered.contains("áudio") {
            return .microphone
        }
        if lowered.contains("vad") || lowered.contains("fala") { return .vad }
        if lowered.contains("paste") || lowered.contains("clipboard") || lowered.contains("colar") { return .paste }
        if lowered.contains("llm") || lowered.contains("mlx") || lowered.contains("metallib") { return .llm }
        if lowered.contains("asr") || lowered.contains("parakeet") || lowered.contains("transcri") { return .asr }
        return .unknown
    }

    private static func friendlyNetworkMessage(for code: URLError.Code) -> String {
        switch code {
        case .notConnectedToInternet:
            return "Sem conexão com a internet. Verifique sua rede e tente novamente."
        case .timedOut:
            return "Tempo limite de conexão esgotado. Tente novamente em instantes."
        case .cannotFindHost, .dnsLookupFailed:
            return "Não foi possível localizar o servidor. Verifique sua conexão ou DNS."
        case .cannotConnectToHost, .networkConnectionLost:
            return "Conexão interrompida ao falar com o servidor. Tente novamente."
        case .secureConnectionFailed, .serverCertificateUntrusted:
            return "Falha de segurança (TLS/SSL) ao conectar ao servidor."
        case .cancelled:
            return "Requisição de rede cancelada."
        default:
            return "Erro de rede (código \(code.rawValue)). Verifique sua conexão."
        }
    }

    private static func normalizeLocalizedDescription(_ description: String) -> String {
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "Modelo LLM nao esta pronto" {
            return ZSpeakUserError.llmModelNotReady.errorDescription!
        }
        return trimmed
    }
}
