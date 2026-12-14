import SwiftUI

/// Design system dedicado ao modo tray — alinhado à linguagem **Liquid Aurora**
/// (vidro espacial escuro translúcido + plasma neural iridescente).
enum ZSTrayTheme {
    static let panelWidth: CGFloat = 520
    static let minimumPanelWidth: CGFloat = 360
    static let minimumPanelHeight: CGFloat = 104
    static let panelMaxHeight: CGFloat = 232

    static let cornerRadius: CGFloat = 20
    static let horizontalPadding: CGFloat = 18
    static let verticalPadding: CGFloat = 14
    static let sectionSpacing: CGFloat = 10
    static let inlineSpacing: CGFloat = 12

    static let textPrimary = LiquidAuroraTheme.textPrimary
    static let textSecondary = LiquidAuroraTheme.textSecondary
    static let textTertiary = LiquidAuroraTheme.textTertiary

    static let surface = LiquidAuroraTheme.glassMidTint
    static let surfaceStroke = Color.white.opacity(0.20)
    static let divider = LiquidAuroraTheme.hairlineDivider
    static let waveform = LiquidAuroraTheme.cyan

    static let recordingAccent = LiquidAuroraTheme.recordingDot
    static let preparingAccent = ZSDesign.warningAccent
    static let processingAccent = LiquidAuroraTheme.cyan
}

/// Fita de áudio **Liquid Aurora** compacta do Modo Tray.
///
/// Usa os níveis reais do microfone com a cadência do painel compacto via
/// `LiquidAuroraPlasmaRibbon`; nos snapshots, `levelsOverride` congela um
/// perfil determinístico.
struct ZSTraySignalWaveform: View {
    let isActive: Bool
    let getAudioLevel: (() -> Float)?
    let levelsOverride: [Float]?
    let reduceMotion: Bool

    var body: some View {
        LiquidAuroraPlasmaRibbon(
            style: .compact,
            isActive: isActive,
            getAudioLevel: getAudioLevel,
            levelsOverride: levelsOverride,
            reduceMotion: reduceMotion
        )
    }
}
