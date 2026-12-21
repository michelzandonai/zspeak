import AppKit
import SwiftUI

/// Tokens e componentes visuais da linguagem **Liquid Aurora** (vidro espacial
/// translúcido + filamentos iridescentes de plasma neural reativos à voz).
///
/// Compartilhado entre o Modo Tray (`TrayInfoOverlayView`) e o Modo Flutuante
/// (`OverlayView`). A cadência depende do tamanho e da preferência de movimento.
enum LiquidAuroraTheme {
    // Paleta iridescente dos filamentos de plasma
    static let cyan = Color(red: 0.22, green: 0.82, blue: 0.98)
    static let sky = Color(red: 0.38, green: 0.65, blue: 1.0)
    static let indigo = Color(red: 0.46, green: 0.45, blue: 0.98)
    static let violet = Color(red: 0.72, green: 0.44, blue: 0.98)
    static let coral = Color(red: 0.98, green: 0.44, blue: 0.56)
    static let pearl = Color(red: 0.92, green: 0.97, blue: 1.0)

    // Cores de texto e badges espaciais
    static let textPrimary = Color.white.opacity(0.96)
    static let textSecondary = Color.white.opacity(0.68)
    static let textTertiary = Color.white.opacity(0.46)
    static let devPillText = Color(red: 0.73, green: 0.77, blue: 1.0)
    static let devPillFill = Color(red: 0.42, green: 0.45, blue: 0.94).opacity(0.24)
    static let devPillStroke = Color(red: 0.58, green: 0.62, blue: 1.0).opacity(0.42)

    // Superfície espacial escura translúcida (combinada com `.ultraThinMaterial`)
    static let glassTopTint = Color(red: 0.115, green: 0.130, blue: 0.168).opacity(0.76)
    static let glassMidTint = Color(red: 0.082, green: 0.095, blue: 0.128).opacity(0.84)
    static let glassBottomTint = Color(red: 0.064, green: 0.075, blue: 0.104).opacity(0.89)

    static let hairlineDivider = Color.white.opacity(0.085)

    // Acento coral para captura ativa
    static let recordingDot = Color(red: 1.0, green: 0.31, blue: 0.34)
    static let recordingCapsuleFill = Color(red: 0.96, green: 0.30, blue: 0.33).opacity(0.18)
    static let recordingCapsuleStroke = Color(red: 1.0, green: 0.42, blue: 0.45).opacity(0.38)
}

/// Física pura e determinística do filamento de plasma **Liquid Aurora**.
///
/// Toda a matemática vive fora da View para ser testada unitariamente e manter
/// snapshots 100% reproduzíveis. Em tempo real, a fase é integrada de forma
/// monotônica (`advancePhase`), permitindo acelerar suavemente quando a voz
/// sobe e desacelerar nas pausas sem saltos ou recuos visuais.
enum LiquidAuroraDynamics {

    /// Especificação de um filamento individual do feixe iridescente.
    struct FilamentSpec: Sendable {
        let frequency: Double
        let secondaryFrequency: Double
        let phaseVelocity: Double
        let phaseOffset: Double
        let amplitudeScale: CGFloat
        let verticalBias: CGFloat
        let harmonicBlend: Double
    }

    /// 4 filamentos entrelaçados (2 em fase positiva, 1 contra-fluxo coral/magenta
    /// criando efeito helicoidal 3D, e 1 núcleo especular perolado).
    static let filaments: [FilamentSpec] = [
        // 0: Seda índigo/ciano ampla (camada atmosférica)
        FilamentSpec(
            frequency: 1.85,
            secondaryFrequency: 3.10,
            phaseVelocity: 1.05,
            phaseOffset: 0.0,
            amplitudeScale: 0.96,
            verticalBias: 0.0,
            harmonicBlend: 0.28
        ),
        // 1: Filamento principal ciano elétrico
        FilamentSpec(
            frequency: 2.35,
            secondaryFrequency: 4.15,
            phaseVelocity: 1.42,
            phaseOffset: 1.15,
            amplitudeScale: 1.00,
            verticalBias: 0.0,
            harmonicBlend: 0.34
        ),
        // 2: Contra-onda coral/magenta (sentido oposto gera cruzamento 3D)
        FilamentSpec(
            frequency: 2.10,
            secondaryFrequency: 3.65,
            phaseVelocity: -1.24,
            phaseOffset: 2.35,
            amplitudeScale: 0.88,
            verticalBias: 0.0,
            harmonicBlend: 0.32
        ),
        // 3: Núcleo especular branco-perolado (acende no ataque da fala)
        FilamentSpec(
            frequency: 2.75,
            secondaryFrequency: 4.80,
            phaseVelocity: 1.70,
            phaseOffset: 0.55,
            amplitudeScale: 0.64,
            verticalBias: 0.0,
            harmonicBlend: 0.25
        ),
    ]

    /// Envelope de janela suave (`sin(π·u)^1.55`): garante que os filamentos
    /// nasçam e desapareçam perfeitamente na linha central nas bordas esquerda
    /// e direita, sem cortes abruptos.
    static func windowEnvelope(u: Double) -> Double {
        guard u > 0, u < 1 else { return 0 }
        return pow(sin(.pi * u), 1.55)
    }

    /// Integra a fase do plasma sem saltos quando o volume oscila.
    /// `dt` é limitado a 50 ms para proteger contra pausas de sistema/sleep.
    static func advancePhase(
        currentPhase: Double,
        deltaTime: TimeInterval,
        energy: Float,
        baseSpeed: Double = 1.65,
        energyBoost: Double = 2.45
    ) -> Double {
        let dt = min(max(deltaTime, 0), 0.05)
        let clampedEnergy = Double(min(max(energy, 0), 1))
        return currentPhase + dt * (baseSpeed + clampedEnergy * energyBoost)
    }

    /// Amostra o perfil real de áudio interpolado em `u ∈ [0, 1]`.
    /// Combina a cauda histórica suavizada com o nível instantâneo para que a
    /// onda responda imediatamente à sílaba atual enquanto preserva o relevo
    /// da frase recente.
    static func sampledEnergy(
        at u: Double,
        samples: [Float],
        liveLevel: Float,
        isActive: Bool
    ) -> Float {
        let clampedU = min(max(u, 0), 1)
        let clampedLive = min(max(liveLevel, 0), 1)

        guard isActive else {
            // Estado calmo (preparando/transcrevendo): respiração baixa e elegante.
            return 0.14
        }

        guard !samples.isEmpty else {
            return max(0.10, clampedLive)
        }

        if samples.count == 1 {
            return max(0.08, samples[0] * 0.65 + clampedLive * 0.35)
        }

        let position = clampedU * Double(samples.count - 1)
        let lowerIndex = Int(floor(position))
        let upperIndex = min(samples.count - 1, lowerIndex + 1)
        let fraction = Float(position - Double(lowerIndex))
        let historyValue = samples[lowerIndex] + (samples[upperIndex] - samples[lowerIndex]) * fraction

        // Mistura 65% do relevo histórico + 35% do nível instantâneo com piso
        // suave para manter o plasma sempre vivo mesmo entre palavras.
        let combined = historyValue * 0.65 + clampedLive * 0.35
        return min(max(max(0.08, combined), 0), 1)
    }

    /// Calcula o deslocamento vertical `dy` de um filamento no ponto `u ∈ [0, 1]`.
    static func filamentOffset(
        u: Double,
        phase: Double,
        spec: FilamentSpec,
        energy: Float,
        maxAmplitude: CGFloat
    ) -> CGFloat {
        let envelope = windowEnvelope(u: u)
        let clampedEnergy = Double(min(max(energy, 0), 1))
        // Curva perceptiva: voz normal já abre belas ondas sem precisar gritar.
        let shapedEnergy = pow(clampedEnergy, 0.72)

        let angle1 = u * spec.frequency * 2.0 * .pi - phase * spec.phaseVelocity + spec.phaseOffset
        let angle2 = u * spec.secondaryFrequency * 2.0 * .pi + phase * spec.phaseVelocity * 0.72 - spec.phaseOffset * 0.6
        let wave = sin(angle1) * (1.0 - spec.harmonicBlend) + sin(angle2) * spec.harmonicBlend

        let amplitude = Double(maxAmplitude * spec.amplitudeScale) * (0.12 + 0.88 * shapedEnergy)
        return CGFloat(wave * envelope * amplitude) + spec.verticalBias
    }

    /// Gera os pontos da curva de um filamento ao longo da largura `size.width`.
    static func filamentPoints(
        spec: FilamentSpec,
        sampleCount: Int,
        size: CGSize,
        phase: Double,
        samples: [Float],
        liveLevel: Float,
        isActive: Bool,
        maxAmplitude: CGFloat
    ) -> [CGPoint] {
        guard sampleCount >= 2, size.width > 0 else { return [] }
        let centerY = size.height / 2
        var points: [CGPoint] = []
        points.reserveCapacity(sampleCount)

        for i in 0..<sampleCount {
            let u = Double(i) / Double(sampleCount - 1)
            let localEnergy = sampledEnergy(
                at: u,
                samples: samples,
                liveLevel: liveLevel,
                isActive: isActive
            )
            let dy = filamentOffset(
                u: u,
                phase: phase,
                spec: spec,
                energy: localEnergy,
                maxAmplitude: maxAmplitude
            )
            points.append(CGPoint(x: CGFloat(u) * size.width, y: centerY + dy))
        }
        return points
    }
}

/// Estado mutável isolado fora do `@State` do SwiftUI para integrar a fase
/// frame-a-frame dentro do `TimelineView` sem disparar invalidações extras de
/// view nem stalls no MainActor.
@MainActor
final class LiquidAuroraClockState {
    var accumulatedPhase: Double = 0
    var lastFrameTime: TimeInterval?

    func phase(at now: TimeInterval, energy: Float, frozenPhase: TimeInterval?) -> Double {
        if let frozenPhase {
            return frozenPhase
        }
        guard let last = lastFrameTime else {
            lastFrameTime = now
            return accumulatedPhase
        }
        let dt = now - last
        lastFrameTime = now
        accumulatedPhase = LiquidAuroraDynamics.advancePhase(
            currentPhase: accumulatedPhase,
            deltaTime: dt,
            energy: energy
        )
        return accumulatedPhase
    }

    func reset() {
        accumulatedPhase = 0
        lastFrameTime = nil
    }
}

/// Renderizador de filamentos de plasma neural **Liquid Aurora** em `Canvas`
/// nativo, com animação apenas durante a gravação.
///
/// Suporta dois presets de escala:
/// - `.compact` — faixa elegante do Modo Tray (altura ~30 pt)
/// - `.hero` — protagonista holográfica do Modo Flutuante (altura ~62 pt)
struct LiquidAuroraPlasmaRibbon: View {
    enum Style {
        case compact
        case hero

        var minimumFrameInterval: TimeInterval {
            self == .compact ? 1.0 / 30.0 : 1.0 / 60.0
        }

        var samplePointCount: Int {
            switch self {
            case .compact: return 56
            case .hero: return 76
            }
        }

        var defaultHeight: CGFloat {
            switch self {
            case .compact: return 30
            case .hero: return 62
            }
        }

        var maxAmplitudeRatio: CGFloat {
            switch self {
            case .compact: return 0.44
            case .hero: return 0.43
            }
        }

        var glowStrokeWidth: CGFloat {
            switch self {
            case .compact: return 5.5
            case .hero: return 9.5
            }
        }

        var midStrokeWidth: CGFloat {
            switch self {
            case .compact: return 2.4
            case .hero: return 3.8
            }
        }

        var coreStrokeWidth: CGFloat {
            switch self {
            case .compact: return 1.15
            case .hero: return 1.55
            }
        }
    }

    let style: Style
    let isActive: Bool
    let getAudioLevel: (() -> Float)?
    let getMicClipping: (() -> Bool)?
    let onMicClippingChange: ((Bool) -> Void)?
    let levelsOverride: [Float]?
    let levelOverride: Float?
    let phaseOverride: TimeInterval?
    let reduceMotion: Bool

    private let historyCapacity = 42
    private let samplePeriod: TimeInterval = 0.040

    @State private var history: [Float] = []
    @State private var smoothedHistory: [Float] = []
    @State private var smoothedLevel: Float = 0
    @State private var previousSmoothedLevel: Float = 0
    @State private var lastSampleAt: TimeInterval = Date.timeIntervalSinceReferenceDate
    @State private var sampleTask: Task<Void, Never>?
    @State private var clockState = LiquidAuroraClockState()

    init(
        style: Style,
        isActive: Bool,
        getAudioLevel: (() -> Float)? = nil,
        getMicClipping: (() -> Bool)? = nil,
        onMicClippingChange: ((Bool) -> Void)? = nil,
        levelsOverride: [Float]? = nil,
        levelOverride: Float? = nil,
        phaseOverride: TimeInterval? = nil,
        reduceMotion: Bool = false
    ) {
        self.style = style
        self.isActive = isActive
        self.getAudioLevel = getAudioLevel
        self.getMicClipping = getMicClipping
        self.onMicClippingChange = onMicClippingChange
        self.levelsOverride = levelsOverride
        self.levelOverride = levelOverride
        self.phaseOverride = phaseOverride
        self.reduceMotion = reduceMotion
    }

    var isFrozen: Bool {
        !isActive || reduceMotion || phaseOverride != nil || levelsOverride != nil
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: style.minimumFrameInterval, paused: isFrozen)) { context in
            let now = context.date.timeIntervalSinceReferenceDate
            let progress: Float = isFrozen
                ? 0
                : Float(min(max((now - lastSampleAt) / samplePeriod, 0), 1))

            let liveLevel: Float = resolvedLiveLevel(progress: progress)
            let attack: Float = isFrozen ? 0 : max(0, smoothedLevel - previousSmoothedLevel)
            let phase = clockState.phase(
                at: now,
                energy: isActive ? liveLevel : 0.12,
                frozenPhase: phaseOverride ?? (levelsOverride != nil ? 2.4 : (isFrozen ? 1.8 : nil))
            )
            let samples = resolvedSamples(phase: phase, liveLevel: liveLevel)

            Canvas(rendersAsynchronously: !isFrozen) { canvas, size in
                drawPlasma(
                    in: &canvas,
                    size: size,
                    phase: phase,
                    samples: samples,
                    liveLevel: liveLevel,
                    attack: attack
                )
            }
            .frame(height: style.defaultHeight)
        }
        .accessibilityHidden(true)
        .onAppear {
            clockState.reset()
            startSamplingIfNeeded()
        }
        .onChange(of: isActive) { _, _ in
            startSamplingIfNeeded()
        }
        .onChange(of: reduceMotion) { _, _ in
            startSamplingIfNeeded()
        }
        .onDisappear {
            stopSampling()
            onMicClippingChange?(false)
        }
    }

    private func resolvedLiveLevel(progress: Float) -> Float {
        if let levelOverride {
            return min(max(levelOverride, 0), 1)
        }
        if let levelsOverride, !levelsOverride.isEmpty {
            let peak = levelsOverride.max() ?? 0.5
            let mean = levelsOverride.reduce(0, +) / Float(levelsOverride.count)
            return min(max(mean * 0.55 + peak * 0.45, 0), 1)
        }
        return WaveformDynamics.interpolatedLevel(
            previous: previousSmoothedLevel,
            current: smoothedLevel,
            progress: progress
        )
    }

    private func resolvedSamples(phase: Double, liveLevel: Float) -> [Float] {
        if let levelsOverride {
            return WaveformDynamics.smoothedProfile(levelsOverride)
        }
        if let levelOverride {
            let synthetic = WaveformDynamics.syntheticSpeechHistory(
                count: historyCapacity,
                level: levelOverride,
                phase: phase
            )
            return WaveformDynamics.smoothedProfile(synthetic)
        }
        if smoothedHistory.isEmpty {
            return Array(repeating: max(0.08, liveLevel), count: 8)
        }
        return smoothedHistory
    }

    private func drawPlasma(
        in context: inout GraphicsContext,
        size: CGSize,
        phase: Double,
        samples: [Float],
        liveLevel: Float,
        attack: Float
    ) {
        guard size.width > 4, size.height > 4 else { return }

        let centerY = size.height / 2
        let maxAmp = size.height * style.maxAmplitudeRatio
        let energyBoost = Double(min(max(liveLevel + attack * 0.5, 0), 1))
        let start = CGPoint(x: 0, y: centerY)
        let end = CGPoint(x: size.width, y: centerY)

        // 0. Halo atmosférico radial sem bordas cortadas (fade completo antes de y=0/height)
        if style == .hero {
            let haloRadiusY = size.height * 0.48
            let centers: [(CGFloat, Color, Double)] = [
                (0.32, LiquidAuroraTheme.cyan, 0.14 + energyBoost * 0.12),
                (0.52, LiquidAuroraTheme.indigo, 0.16 + energyBoost * 0.14),
                (0.70, LiquidAuroraTheme.coral, 0.12 + energyBoost * 0.10),
            ]
            for (xFrac, color, alpha) in centers {
                var haloContext = context
                let cx = size.width * xFrac
                haloContext.translateBy(x: cx, y: centerY)
                haloContext.scaleBy(x: 2.8, y: 1.0)
                let rect = CGRect(
                    x: -haloRadiusY,
                    y: -haloRadiusY,
                    width: haloRadiusY * 2,
                    height: haloRadiusY * 2
                )
                haloContext.fill(
                    Path(ellipseIn: rect),
                    with: .radialGradient(
                        Gradient(stops: [
                            .init(color: color.opacity(alpha), location: 0.0),
                            .init(color: color.opacity(alpha * 0.35), location: 0.45),
                            .init(color: color.opacity(0.0), location: 1.0),
                        ]),
                        center: .zero,
                        startRadius: 0,
                        endRadius: haloRadiusY
                    )
                )
            }
        }

        // 1. Linha de horizonte luminosa fina (âncora óptica da referência)
        var horizon = Path()
        horizon.move(to: start)
        horizon.addLine(to: end)
        context.stroke(
            horizon,
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: LiquidAuroraTheme.cyan.opacity(0.0), location: 0.0),
                    .init(color: LiquidAuroraTheme.cyan.opacity(0.22 + energyBoost * 0.14), location: 0.22),
                    .init(color: LiquidAuroraTheme.pearl.opacity(0.32 + energyBoost * 0.22), location: 0.50),
                    .init(color: LiquidAuroraTheme.violet.opacity(0.22 + energyBoost * 0.14), location: 0.78),
                    .init(color: LiquidAuroraTheme.coral.opacity(0.0), location: 1.0),
                ]),
                startPoint: start,
                endPoint: end
            ),
            lineWidth: style == .hero ? 0.85 : 0.65
        )

        // Calcula os 4 filamentos com a física compartilhada
        let specs = LiquidAuroraDynamics.filaments
        let allPoints = specs.map { spec in
            LiquidAuroraDynamics.filamentPoints(
                spec: spec,
                sampleCount: style.samplePointCount,
                size: size,
                phase: phase,
                samples: samples,
                liveLevel: liveLevel,
                isActive: isActive,
                maxAmplitude: maxAmp
            )
        }

        // 2. Preenchimento translúcido iridescente entre o filamento 0 e o 2
        // (cria o volume gasoso/holográfico entre as ondas)
        if allPoints[0].count >= 2, allPoints[2].count >= 2 {
            let ribbonFill = closedRibbonPath(upper: allPoints[0], lower: allPoints[2])
            context.fill(
                ribbonFill,
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: LiquidAuroraTheme.cyan.opacity(0.0), location: 0.0),
                        .init(color: LiquidAuroraTheme.cyan.opacity(0.13 + energyBoost * 0.10), location: 0.24),
                        .init(color: LiquidAuroraTheme.indigo.opacity(0.18 + energyBoost * 0.12), location: 0.50),
                        .init(color: LiquidAuroraTheme.coral.opacity(0.14 + energyBoost * 0.10), location: 0.76),
                        .init(color: LiquidAuroraTheme.violet.opacity(0.0), location: 1.0),
                    ]),
                    startPoint: start,
                    endPoint: end
                )
            )
        }

        // 3. Traços luminosos aditivos (.plusLighter) em 3 passagens (halo, corpo, núcleo)
        context.blendMode = .plusLighter

        let palettes: [Gradient] = [
            // Filamento 0 — Índigo / Ciano profundo
            Gradient(stops: [
                .init(color: LiquidAuroraTheme.cyan.opacity(0.0), location: 0.0),
                .init(color: LiquidAuroraTheme.sky.opacity(0.75), location: 0.22),
                .init(color: LiquidAuroraTheme.indigo.opacity(0.90), location: 0.52),
                .init(color: LiquidAuroraTheme.violet.opacity(0.72), location: 0.80),
                .init(color: LiquidAuroraTheme.violet.opacity(0.0), location: 1.0),
            ]),
            // Filamento 1 — Ciano elétrico → Violeta → Coral
            Gradient(stops: [
                .init(color: LiquidAuroraTheme.cyan.opacity(0.0), location: 0.0),
                .init(color: LiquidAuroraTheme.cyan.opacity(0.95), location: 0.22),
                .init(color: LiquidAuroraTheme.sky.opacity(0.98), location: 0.44),
                .init(color: LiquidAuroraTheme.violet.opacity(0.92), location: 0.68),
                .init(color: LiquidAuroraTheme.cyan.opacity(0.82), location: 0.86),
                .init(color: LiquidAuroraTheme.cyan.opacity(0.0), location: 1.0),
            ]),
            // Filamento 2 — Contra-onda Coral / Magenta / Lavanda
            Gradient(stops: [
                .init(color: LiquidAuroraTheme.indigo.opacity(0.0), location: 0.0),
                .init(color: LiquidAuroraTheme.violet.opacity(0.78), location: 0.22),
                .init(color: LiquidAuroraTheme.coral.opacity(0.94), location: 0.52),
                .init(color: LiquidAuroraTheme.violet.opacity(0.84), location: 0.78),
                .init(color: LiquidAuroraTheme.cyan.opacity(0.0), location: 1.0),
            ]),
            // Filamento 3 — Núcleo especular branco perolado
            Gradient(stops: [
                .init(color: LiquidAuroraTheme.pearl.opacity(0.0), location: 0.0),
                .init(color: LiquidAuroraTheme.cyan.opacity(0.55 + energyBoost * 0.25), location: 0.24),
                .init(color: LiquidAuroraTheme.pearl.opacity(0.82 + energyBoost * 0.18), location: 0.50),
                .init(color: LiquidAuroraTheme.coral.opacity(0.55 + energyBoost * 0.25), location: 0.76),
                .init(color: LiquidAuroraTheme.pearl.opacity(0.0), location: 1.0),
            ]),
        ]

        let glowOpacities: [Double] = [0.16, 0.20, 0.18, 0.12]
        let midOpacities: [Double] = [0.34, 0.46, 0.40, 0.28]
        let coreOpacities: [Double] = [0.68, 0.92, 0.84, 0.78 + energyBoost * 0.20]

        for idx in 0..<allPoints.count {
            let pts = allPoints[idx]
            guard pts.count >= 2 else { continue }
            let path = smoothCurvePath(points: pts)
            let gradient = palettes[idx]
            let strokeStyle = StrokeStyle(lineWidth: style.glowStrokeWidth, lineCap: .round, lineJoin: .round)

            // Halo largo suave
            context.opacity = glowOpacities[idx] * (0.75 + energyBoost * 0.45)
            context.stroke(
                path,
                with: .linearGradient(gradient, startPoint: start, endPoint: end),
                style: strokeStyle
            )

            // Corpo luminoso intermediário
            context.opacity = midOpacities[idx] * (0.80 + energyBoost * 0.30)
            context.stroke(
                path,
                with: .linearGradient(gradient, startPoint: start, endPoint: end),
                style: StrokeStyle(
                    lineWidth: idx == 3 ? style.midStrokeWidth * 0.72 : style.midStrokeWidth,
                    lineCap: .round,
                    lineJoin: .round
                )
            )

            // Núcleo nítido de alta definição
            context.opacity = min(1.0, coreOpacities[idx])
            context.stroke(
                path,
                with: .linearGradient(gradient, startPoint: start, endPoint: end),
                style: StrokeStyle(
                    lineWidth: idx == 3 ? style.coreStrokeWidth * 0.80 : style.coreStrokeWidth,
                    lineCap: .round,
                    lineJoin: .round
                )
            )
        }
    }

    private func smoothCurvePath(points: [CGPoint]) -> Path {
        var path = Path()
        guard points.count > 1 else { return path }
        path.move(to: points[0])
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        for i in 1..<(points.count - 1) {
            let current = points[i]
            let next = points[i + 1]
            let mid = CGPoint(x: (current.x + next.x) * 0.5, y: (current.y + next.y) * 0.5)
            path.addQuadCurve(to: mid, control: current)
        }
        if let last = points.last, points.count >= 2 {
            path.addQuadCurve(to: last, control: points[points.count - 2])
        }
        return path
    }

    private func closedRibbonPath(upper: [CGPoint], lower: [CGPoint]) -> Path {
        var path = smoothCurvePath(points: upper)
        let reversedLower = Array(lower.reversed())
        if let firstLower = reversedLower.first {
            path.addLine(to: firstLower)
            if reversedLower.count > 2 {
                for i in 1..<(reversedLower.count - 1) {
                    let current = reversedLower[i]
                    let next = reversedLower[i + 1]
                    let mid = CGPoint(x: (current.x + next.x) * 0.5, y: (current.y + next.y) * 0.5)
                    path.addQuadCurve(to: mid, control: current)
                }
                if let last = reversedLower.last {
                    path.addQuadCurve(to: last, control: reversedLower[reversedLower.count - 2])
                }
            } else if let last = reversedLower.last {
                path.addLine(to: last)
            }
        }
        path.closeSubpath()
        return path
    }

    @MainActor
    private func startSamplingIfNeeded() {
        stopSampling()
        guard isActive, levelsOverride == nil, levelOverride == nil, phaseOverride == nil else { return }

        if reduceMotion {
            // Mantém o aviso de saturação sem atualizar a forma da onda.
            guard let getMicClipping, let onMicClippingChange else { return }
            sampleTask = Task { @MainActor in
                while !Task.isCancelled {
                    onMicClippingChange(getMicClipping())
                    try? await Task.sleep(for: .milliseconds(120))
                }
            }
            return
        }

        lastSampleAt = Date.timeIntervalSinceReferenceDate
        sampleTask = Task { @MainActor in
            while !Task.isCancelled {
                let now = Date.timeIntervalSinceReferenceDate
                let nextDeadline = lastSampleAt + samplePeriod
                if nextDeadline > now {
                    try? await Task.sleep(for: .seconds(nextDeadline - now))
                }
                guard !Task.isCancelled else { break }
                appendPendingSamples()
            }
        }
    }

    @MainActor
    private func stopSampling() {
        sampleTask?.cancel()
        sampleTask = nil
    }

    @MainActor
    private func appendPendingSamples() {
        let now = Date.timeIntervalSinceReferenceDate
        let slots = WaveformDynamics.pendingSampleSlots(
            scheduledLastSampleAt: lastSampleAt,
            now: now,
            samplePeriod: samplePeriod,
            maximumSlots: historyCapacity
        )
        guard slots > 0 else { return }

        let raw = getAudioLevel?() ?? 0
        for _ in 0..<slots {
            previousSmoothedLevel = smoothedLevel
            smoothedLevel = WaveformDynamics.nextDisplayLevel(
                rawLevel: raw,
                previousLevel: smoothedLevel
            )
            history = WaveformDynamics.appending(
                smoothedLevel,
                to: history,
                capacity: historyCapacity
            )
        }
        smoothedHistory = WaveformDynamics.smoothedProfile(history)

        if slots >= historyCapacity {
            lastSampleAt = now
        } else {
            lastSampleAt += Double(slots) * samplePeriod
        }

        if let getMicClipping, let onMicClippingChange {
            onMicClippingChange(getMicClipping())
        }
    }
}

/// Superfície **Liquid Glass** espacial compartilhada pelos dois overlays:
/// vidro fosco escuro translúcido + brilho especular prismático superior/inferior.
struct LiquidAuroraGlassBackground: View {
    let cornerRadius: CGFloat

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    var body: some View {
        ZStack {
            shape.fill(.ultraThinMaterial)

            shape.fill(
                LinearGradient(
                    colors: [
                        LiquidAuroraTheme.glassTopTint,
                        LiquidAuroraTheme.glassMidTint,
                        LiquidAuroraTheme.glassBottomTint,
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )

            // Reflexo óptico superior discreto (dá profundidade de vidro refrativo)
            shape.fill(
                LinearGradient(
                    stops: [
                        .init(color: Color.white.opacity(0.08), location: 0.0),
                        .init(color: LiquidAuroraTheme.sky.opacity(0.03), location: 0.18),
                        .init(color: Color.clear, location: 0.45),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }
}

/// Borda prismática com reflexos especulares superior e inferior, respeitando
/// cores semânticas de alerta/erro quando presentes.
struct LiquidAuroraGlassBorder: View {
    let cornerRadius: CGFloat
    var semanticTint: Color? = nil
    var lineWidth: CGFloat = 0.9

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    var body: some View {
        ZStack {
            if let semanticTint {
                shape.strokeBorder(semanticTint, lineWidth: max(lineWidth, 1.0))
            } else {
                // Contorno óptico contínuo
                shape.strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(0.32), location: 0.0),
                            .init(color: LiquidAuroraTheme.sky.opacity(0.18), location: 0.28),
                            .init(color: Color.white.opacity(0.11), location: 0.72),
                            .init(color: Color.white.opacity(0.24), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: lineWidth
                )

                // Glint especular prismático na borda superior
                shape.strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.04),
                            .init(color: Color.white.opacity(0.55), location: 0.24),
                            .init(color: LiquidAuroraTheme.cyan.opacity(0.34), location: 0.36),
                            .init(color: .clear, location: 0.56),
                        ],
                        startPoint: .topLeading,
                        endPoint: .topTrailing
                    ),
                    lineWidth: 1.0
                )
                .mask(
                    VStack(spacing: 0) {
                        Rectangle().frame(height: 16)
                        Spacer(minLength: 0)
                    }
                )
            }
        }
    }
}

/// Pill translúcida de contexto (`dev` / `global`) no estilo Liquid Aurora.
struct LiquidAuroraContextPill: View {
    let isDev: Bool

    var body: some View {
        Text(isDev ? "dev" : "global")
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(isDev ? LiquidAuroraTheme.devPillText : LiquidAuroraTheme.textSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                Capsule().fill(
                    isDev
                        ? LiquidAuroraTheme.devPillFill
                        : Color.white.opacity(0.07)
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    isDev
                        ? LiquidAuroraTheme.devPillStroke
                        : Color.white.opacity(0.15),
                    lineWidth: 0.6
                )
            )
    }
}

/// Mini-keycap translúcido de dica (`Esc` / `Esc ×2`) para o Modo Tray.
struct LiquidAuroraKeycap: View {
    let text: String
    var isWarning: Bool = false

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: isWarning ? .semibold : .medium, design: .rounded))
            .foregroundStyle(isWarning ? ZSDesign.warningAccent : LiquidAuroraTheme.textSecondary)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isWarning ? ZSDesign.warningAccent.opacity(0.14) : Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isWarning ? ZSDesign.warningAccent.opacity(0.45) : Color.white.opacity(0.16),
                        lineWidth: 0.6
                    )
            )
            .lineLimit(1)
            .fixedSize()
    }
}

/// Ponto luminoso coral-vermelho com halo suave de captura ativa.
struct LiquidAuroraRecordingDot: View {
    let reduceMotion: Bool
    var phaseOverride: TimeInterval? = nil
    var diameter: CGFloat = 8
    var isActive: Bool = true

    var body: some View {
        if !isActive || reduceMotion || phaseOverride != nil {
            dot(opacity: 1.0)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                let pulse = 0.62 + 0.38 * (sin(t * 3.4) + 1.0) * 0.5
                dot(opacity: pulse)
            }
        }
    }

    private func dot(opacity: Double) -> some View {
        Circle()
            .fill(LiquidAuroraTheme.recordingDot.opacity(opacity))
            .frame(width: diameter, height: diameter)
            .shadow(color: LiquidAuroraTheme.recordingDot.opacity(opacity * 0.65), radius: 4.5)
            .accessibilityHidden(true)
    }
}
