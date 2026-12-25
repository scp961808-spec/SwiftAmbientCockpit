import SwiftUI

/// Curated Suzuki Sport OEM+ UI dial accent presets (display-only, no external LED hardware).
struct CockpitAccentPreset: Identifiable, Equatable {
    let id: Int
    let name: String
    let r: UInt8
    let g: UInt8
    let b: UInt8

    var swiftUIColor: Color {
        Color(
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0
        )
    }

    var rgbTuple: (UInt8, UInt8, UInt8) { (r, g, b) }

    var haloTuple: (UInt8, UInt8, UInt8) {
        (
            UInt8(Double(r) * 0.72),
            UInt8(Double(g) * 0.72),
            UInt8(Double(b) * 0.72)
        )
    }

    static let curated: [CockpitAccentPreset] = [
        CockpitAccentPreset(id: 0, name: "Rojo Sport", r: 225, g: 29, b: 36),
        CockpitAccentPreset(id: 1, name: "Ámbar OEM", r: 255, g: 122, b: 0),
        CockpitAccentPreset(id: 2, name: "Cian Turbo", r: 0, g: 184, b: 230),
        CockpitAccentPreset(id: 3, name: "Blanco OEM+", r: 220, g: 230, b: 242),
        CockpitAccentPreset(id: 4, name: "Azul Track", r: 29, g: 91, b: 255),
        CockpitAccentPreset(id: 5, name: "Verde Lima", r: 34, g: 197, b: 94)
    ]
}

/// Clean landscape bottom control dock tailored for iPad Air 3 (1112x834 pt @ 2x).
/// Focused exclusively on the digital instrument cluster (no LED controls).
struct CockpitDockView: View {
    let activePreset: CockpitAccentPreset
    let screenBrightness: Double
    let cockpitStyle: CockpitStyle
    let isDemoMode: Bool
    let accentColor: Color
    let onCycleAccent: () -> Void
    let onToggleStyle: () -> Void
    let onBrightnessChanged: (Double) -> Void
    let onResetPeakBoost: () -> Void
    let onToggleDemo: () -> Void
    let onOpenDiagnostics: () -> Void
    let onOpenConnection: () -> Void

    private let dockBg = Color(red: 13/255, green: 15/255, blue: 20/255)
    private let dockBorder = Color(red: 36/255, green: 42/255, blue: 54/255)

    var body: some View {
        HStack(spacing: 10) {
            // Visual style & dial accent controls
            HStack(spacing: 7) {
                actionButton(
                    title: cockpitStyle == .suzukiSportOemPlus ? "SPORT / NOCHE" : "NOCHE / SPORT",
                    icon: cockpitStyle == .suzukiSportOemPlus ? "gauge" : "moon.fill",
                    isActive: cockpitStyle == .minimalNocturno,
                    activeTint: Color(red: 185/255, green: 28/255, blue: 28/255),
                    action: onToggleStyle
                )

                accentPresetButton

                actionButton(
                    title: "PICO 0",
                    icon: "arrow.counterclockwise",
                    isActive: false,
                    activeTint: accentColor,
                    action: onResetPeakBoost
                )
            }

            dockDivider

            // Screen Brightness Slider (iPad Air 3 display dimming)
            HStack(spacing: 7) {
                Image(systemName: cockpitStyle == .minimalNocturno ? "moon.stars.fill" : "sun.max.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color(white: 0.78))

                Slider(
                    value: Binding(
                        get: { screenBrightness },
                        set: { onBrightnessChanged($0) }
                    ),
                    in: 0.15...1.0
                )
                .accentColor(accentColor)
                .frame(width: 145)

                Text("\(Int((screenBrightness * 100.0).rounded()))%")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(Color(white: 0.74))
                    .frame(width: 38, alignment: .trailing)
            }

            Spacer(minLength: 8)

            dockDivider

            // Telemetry & Diagnostics controls
            HStack(spacing: 7) {
                actionButton(
                    title: "DEMO",
                    icon: "waveform.path.ecg",
                    isActive: isDemoMode,
                    activeTint: Color(red: 245/255, green: 158/255, blue: 11/255),
                    action: onToggleDemo
                )

                actionButton(
                    title: "DIAGNÓSTICO",
                    icon: "stethoscope",
                    isActive: false,
                    activeTint: Color(white: 0.35),
                    action: onOpenDiagnostics
                )

                actionButton(
                    title: "CONEXIÓN",
                    icon: "antenna.radiowaves.left.and.right",
                    isActive: false,
                    activeTint: Color(white: 0.35),
                    action: onOpenConnection
                )
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 60)
        .background(cockpitStyle == .minimalNocturno ? Color.black : dockBg)
        .overlay(
            Rectangle()
                .fill(cockpitStyle == .minimalNocturno ? Color(red: 36/255, green: 24/255, blue: 24/255) : dockBorder)
                .frame(height: 1),
            alignment: .top
        )
    }

    private var accentPresetButton: some View {
        Button(action: onCycleAccent) {
            HStack(spacing: 6) {
                Circle()
                    .fill(activePreset.swiftUIColor)
                    .frame(width: 9, height: 9)
                    .overlay(
                        Circle()
                            .stroke(Color.white.opacity(0.65), lineWidth: 1)
                    )
                Text(activePreset.name.uppercased())
                    .font(.system(size: 11.5, weight: .bold))
                    .lineLimit(1)
            }
            .foregroundColor(Color.white)
            .padding(.horizontal, 11)
            .frame(height: 40)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(activePreset.swiftUIColor.opacity(0.22))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(activePreset.swiftUIColor.opacity(0.85), lineWidth: 1.2)
            )
        }
        .buttonStyle(.plain)
    }

    private func actionButton(
        title: String,
        icon: String,
        isActive: Bool,
        activeTint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: .bold))
                    .lineLimit(1)
            }
            .foregroundColor(isActive ? Color.white : Color(white: 0.84))
            .padding(.horizontal, 11)
            .frame(height: 40)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isActive ? activeTint.opacity(0.32) : Color(white: 1.0, opacity: 0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isActive ? activeTint : Color(white: 1.0, opacity: 0.14), lineWidth: isActive ? 1.4 : 1.0)
            )
        }
        .buttonStyle(.plain)
    }

    private var dockDivider: some View {
        Rectangle()
            .fill(Color(white: 1.0, opacity: 0.12))
            .frame(width: 1, height: 28)
            .padding(.horizontal, 2)
    }
}
