import SwiftUI

/// Application entry point targeting iPad Air 3 (2224x1668 landscape @ 60 Hz, iPadOS 15.0+).
@main
struct SwiftAmbientCockpitApp: App {
    @StateObject private var store = CockpitStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            CockpitRootView(store: store)
                .statusBar(hidden: true)
                .ignoresSafeArea()
                .preferredColorScheme(.dark)
                .onChange(of: scenePhase) { newPhase in
                    store.handleScenePhaseChange(newPhase)
                }
        }
    }
}

/// Fullscreen landscape cockpit shell pairing the decoupled 60 FPS `CockpitClusterUIView`
/// with the compact bottom `CockpitDockView` and modal `DebugConsoleView` sheet.
struct CockpitRootView: View {
    @ObservedObject var store: CockpitStore

    var body: some View {
        VStack(spacing: 0) {
            CockpitClusterRepresentable(
                telemetry: store.currentTelemetry(),
                obdState: store.obdDiagnostics.state,
                transportKind: store.obdDiagnostics.transportKind,
                obdHz: store.obdDiagnostics.pollHz,
                obdRttMs: store.obdDiagnostics.lastRttMs,
                btstackInstalled: store.btstackInstalled,
                accentRGB: store.effectiveAccentBytes,
                haloRGB: store.effectiveHaloBytes,
                isNightMode: store.cockpitStyle == .minimalNocturno,
                thermalWarning: store.thermalWarningActive,
                style: store.cockpitStyle,
                onStyleToggle: {
                    store.toggleCockpitStyle()
                },
                onFpsSample: { fps in
                    store.recordFpsSample(fps)
                },
                onViewReady: { uiView in
                    store.attachClusterView(uiView)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)

            CockpitDockView(
                activePreset: store.activePreset,
                screenBrightness: store.screenBrightness,
                cockpitStyle: store.cockpitStyle,
                isDemoMode: store.isDemoMode,
                accentColor: store.accentColor,
                onCycleAccent: { store.cycleAccentPreset() },
                onToggleStyle: { store.toggleCockpitStyle() },
                onBrightnessChanged: { value in store.setScreenBrightness(value) },
                onResetPeakBoost: { store.resetPeakBoost() },
                onToggleDemo: { store.toggleDemoMode() },
                onOpenDiagnostics: { store.openDebugSheet(tab: .diagnostics) },
                onOpenConnection: { store.openDebugSheet(tab: .connection) }
            )
        }
        .background(Color.black)
        .ignoresSafeArea()
        .onAppear {
            store.start()
        }
        .sheet(isPresented: $store.isDebugSheetPresented) {
            DebugConsoleView(store: store)
        }
    }
}
