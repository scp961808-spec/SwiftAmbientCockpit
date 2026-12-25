import SwiftUI
import UIKit

/// UIKit `UIActivityViewController` wrapper for iPadOS 15.0+ (replaces iOS 16+ `ShareLink`).
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    var onComplete: (() -> Void)? = nil

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            if let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first,
               var topVC = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController {
                while let presented = topVC.presentedViewController {
                    topVC = presented
                }
                let anchorView = topVC.view ?? controller.view
                popover.sourceView = anchorView
                popover.sourceRect = CGRect(x: (anchorView?.bounds.midX ?? 0), y: (anchorView?.bounds.midY ?? 0), width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
        }
        controller.completionWithItemsHandler = { _, _, _, _ in
            onComplete?()
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Dark OEM+ configuration, diagnostics, TCM 7E1 scanner, and Black-Box log console sheet.
struct DebugConsoleView: View {
    @ObservedObject var store: CockpitStore
    @Environment(\.presentationMode) private var presentationMode

    @State private var selectedTab: DebugConsoleTab = .diagnostics
    @State private var draftConfig = CockpitConnectionConfig()
    @State private var btstackTcpPortText: String = "13333"
    @State private var tcpPortText: String = "35000"
    @State private var showSavedToast: Bool = false

    @State private var shareFiles: [URL] = []
    @State private var isSharePresented: Bool = false
    @State private var shareMessage: String = ""

    private let sheetBg = Color(red: 11/255, green: 13/255, blue: 18/255)
    private let cardBg = Color(red: 19/255, green: 22/255, blue: 29/255)
    private let cardBorder = Color(red: 36/255, green: 42/255, blue: 54/255)
    private let sportRed = Color(red: 225/255, green: 29/255, blue: 36/255)
    private let amber = Color(red: 245/255, green: 158/255, blue: 11/255)
    private let emerald = Color(red: 34/255, green: 197/255, blue: 94/255)

    var body: some View {
        NavigationView {
            ZStack {
                sheetBg.ignoresSafeArea()

                VStack(spacing: 10) {
                    tabPicker
                        .padding(.horizontal, 16)
                        .padding(.top, 8)

                    ScrollView {
                        VStack(spacing: 12) {
                            if selectedTab == .connection {
                                connectionContent
                            } else {
                                diagnosticsContent
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 22)
                    }
                }
            }
            .navigationTitle(selectedTab == .connection ? "Conexión OBD2" : "Diagnóstico & Logs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: { presentationMode.wrappedValue.dismiss() }) {
                        Text("Cerrar")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Color(white: 0.85))
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(action: { store.refreshDiagnosticsNow() }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Color(white: 0.85))
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(.dark)
        .onAppear {
            selectedTab = store.debugSheetTab
            loadDraftFromStore()
            store.refreshDiagnosticsNow()
        }
        .sheet(isPresented: $isSharePresented) {
            ActivityShareSheet(items: shareFiles) {
                isSharePresented = false
            }
        }
    }

    // MARK: - Top Tab Picker

    private var tabPicker: some View {
        HStack(spacing: 8) {
            ForEach(DebugConsoleTab.allCases) { tab in
                let isSelected = (selectedTab == tab)
                Button(action: { selectedTab = tab }) {
                    HStack(spacing: 6) {
                        Image(systemName: tab == .connection ? "antenna.radiowaves.left.and.right" : "stethoscope")
                            .font(.system(size: 12, weight: .semibold))
                        Text(tab.title.uppercased())
                            .font(.system(size: 12, weight: .bold))
                    }
                    .foregroundColor(isSelected ? Color.white : Color(white: 0.65))
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(isSelected ? sportRed.opacity(0.28) : cardBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(isSelected ? sportRed : cardBorder, lineWidth: isSelected ? 1.4 : 1.0)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Connection Settings Tab

    private var connectionContent: some View {
        VStack(spacing: 12) {
            // Transport selector
            card(title: "TRANSPORTE OBD2") {
                HStack(spacing: 6) {
                    transportOptionButton(kind: .btstack, label: "BTstack RFCOMM")
                    transportOptionButton(kind: .tcp, label: "TCP WiFi")
                    transportOptionButton(kind: .ble, label: "BLE OBD")
                }

                HStack {
                    Text("BTstack instalada:")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(Color(white: 0.68))
                    Text(store.btstackInstalled ? "Sí" : "No")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(store.btstackInstalled ? emerald : amber)
                    Spacer()
                    if draftConfig.transportKind == .btstack && !store.btstackInstalled {
                        Text("Requiere jailbreak / daemon")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(amber)
                    }
                }
                .padding(.top, 2)
            }

            // BTstack settings
            if draftConfig.transportKind == .btstack {
                card(title: "ELM327 · BTSTACK RFCOMM") {
                    labeledField(title: "ELM327 MAC", placeholder: "AA:BB:CC:11:22:33", text: $draftConfig.elmMacAddress)

                    Stepper(value: $draftConfig.rfcommChannel, in: 1...30) {
                        HStack {
                            Text("Canal RFCOMM")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(Color(white: 0.85))
                            Spacer()
                            Text("\(draftConfig.rfcommChannel)")
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                                .foregroundColor(Color.white)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text("PIN")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(Color(white: 0.85))
                            Spacer()
                            pinPresetButton("1234")
                            pinPresetButton("0000")
                            TextField("1234", text: $draftConfig.elmPin)
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .multilineTextAlignment(.center)
                                .keyboardType(.numberPad)
                                .padding(.vertical, 6)
                                .frame(width: 82)
                                .background(Color(red: 12/255, green: 14/255, blue: 19/255))
                                .cornerRadius(7)
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(cardBorder, lineWidth: 1))
                        }
                    }

                    Toggle(isOn: $draftConfig.btstackUseTcpDaemon) {
                        Text("BTstack TCP daemon (127.0.0.1:13333)")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(Color(white: 0.88))
                    }
                    .accentColor(sportRed)

                    if draftConfig.btstackUseTcpDaemon {
                        HStack(spacing: 10) {
                            labeledField(title: "Daemon Host", placeholder: "127.0.0.1", text: $draftConfig.btstackTcpHost)
                            labeledField(title: "Puerto", placeholder: "13333", text: $btstackTcpPortText, keyboard: .numberPad)
                                .frame(width: 110)
                        }
                    }

                    Text("Desactiva el Bluetooth nativo en Ajustes de iPadOS antes de conectar BTstack RFCOMM para que el daemon tome el control exclusivo del chip.")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(amber)
                }
            }

            // TCP WiFi settings
            if draftConfig.transportKind == .tcp {
                card(title: "ELM327 · TCP WIFI") {
                    HStack(spacing: 10) {
                        labeledField(title: "Host WiFi", placeholder: "192.168.0.10", text: $draftConfig.tcpHost)
                        labeledField(title: "Puerto", placeholder: "35000", text: $tcpPortText, keyboard: .numberPad)
                            .frame(width: 110)
                    }
                    Text("Compatible con adaptadores WiFi Vgate/ELM327 y pruebas locales TCP.")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(white: 0.62))
                }
            }

            // BLE OBD settings
            if draftConfig.transportKind == .ble {
                card(title: "ELM327 · COREBLUETOOTH BLE") {
                    labeledField(title: "Filtro de nombre (opcional)", placeholder: "OBD / VEEPEAK / VGATE", text: $draftConfig.bleNameHint)
                    Text("Escanea perfiles UART FFF0, FFE0 y 18F0 para adaptadores OBD2 BLE.")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(white: 0.62))
                }
            }

            // ELM327 Timing & Multi-PID safety
            card(title: "ESTABILIDAD ELM327 V1.5") {
                Stepper(value: $draftConfig.interCommandDelayMs, in: 15...30) {
                    HStack {
                        Text("Retardo anti-saturación")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(Color(white: 0.85))
                        Spacer()
                        Text("\(draftConfig.interCommandDelayMs) ms")
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                            .foregroundColor(Color.white)
                    }
                }

                Toggle(isOn: $draftConfig.multiPidEnabled) {
                    Text("Multi-PID (experimental)")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Color(white: 0.88))
                }
                .accentColor(sportRed)

                if draftConfig.multiPidEnabled {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(sportRed)
                        Text("ADVERTENCIA: Los clones ELM327 v1.5 suelen corromper tramas ISO-TP o devolver NO DATA con Multi-PID activo (010C0B0D11). Mantén OFF para estabilidad real.")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(sportRed)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(sportRed.opacity(0.14))
                    .cornerRadius(8)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(sportRed.opacity(0.65), lineWidth: 1))
                } else {
                    Text("Recomendado OFF para clones ELM327 v1.5 (polling serializado 010C1 / 010B / 010D).")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(white: 0.58))
                }
            }

            // Apply & Reconnect Button
            Button(action: applyAndReconnect) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 14, weight: .bold))
                    Text("APLICAR Y RECONECTAR")
                        .font(.system(size: 14, weight: .heavy))
                }
                .foregroundColor(Color.white)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(sportRed)
                )
            }
            .buttonStyle(.plain)

            if showSavedToast {
                Text("Configuración guardada. Reconectando transporte...")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(emerald)
            }
        }
    }

    // MARK: - Diagnostics & Logs Tab

    private var diagnosticsContent: some View {
        VStack(spacing: 12) {
            // System summary strip
            card(title: "SISTEMA · iPad Air 3") {
                HStack(spacing: 12) {
                    metricPill(label: "FPS", value: String(format: "%.1f", store.currentFps), tint: store.currentFps >= 50 ? emerald : amber)
                    metricPill(label: "BTstack", value: store.btstackInstalled ? "Sí" : "No", tint: store.btstackInstalled ? emerald : amber)
                    metricPill(label: "OBD Hz", value: String(format: "%.1f", store.obdDiagnostics.pollHz), tint: store.accentColor)
                    if store.isDemoMode {
                        metricPill(label: "ORIGEN", value: "DEMO", tint: amber)
                    }
                }
            }

            // Live OBD2 Diagnostics Card
            card(title: "DIAGNÓSTICO OBD2") {
                let d = store.obdDiagnostics
                diagGrid([
                    ("Estado", d.state.rawValue, obdColor(d.state)),
                    ("Transporte", d.transportKind.displayName, Color.white),
                    ("Frecuencia", String(format: "%.1f Hz", d.pollHz), Color.white),
                    ("RTT", String(format: "%.1f ms", d.lastRttMs), Color.white),
                    ("Reconexiones", "\(d.reconnectCount)", d.reconnectCount > 0 ? amber : Color.white),
                    ("socketRxCloses", "\(d.socketRxCloses)", d.socketRxCloses > 0 ? amber : Color.white),
                    ("NO DATA seg.", "\(d.consecutiveNoData)", d.consecutiveNoData >= 3 ? amber : Color.white),
                    ("Adaptador", d.adapterBanner, Color(white: 0.80))
                ])

                if !d.lastError.isEmpty {
                    Text("Último error: \(d.lastError)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(sportRed)
                        .padding(.top, 2)
                }
            }

            // Safe 7E1 TCM Scan Card
            card(title: "ESCÁNER SEGURO TCM TA6 (7E1 / 7E9)") {
                Button(action: { store.runSafeTcm7E1Scan() }) {
                    HStack(spacing: 8) {
                        if store.isTcmScanning {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                .scaleEffect(0.85)
                        } else {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 13, weight: .bold))
                        }
                        Text(store.isTcmScanning ? "ESCANEANDO 7E1..." : "Barrido Seguro 7E1 (TCM TA6)")
                            .font(.system(size: 13, weight: .bold))
                    }
                    .foregroundColor(Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 42)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(store.isDemoMode ? Color(white: 0.25) : Color(red: 29/255, green: 91/255, blue: 255/255))
                    )
                }
                .buttonStyle(.plain)
                .disabled(store.isTcmScanning)

                Text(store.tcmScanStatus)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundColor(store.isDemoMode ? amber : Color(white: 0.80))

                if let report = store.lastTcmReport {
                    if let url = report.reportFileURL {
                        Text("JSON: \(url.lastPathComponent)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(emerald)
                    }
                    if !report.positiveResponses.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(report.positiveResponses) { entry in
                                Text("\(entry.command) -> \(entry.rawResponse)")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundColor(emerald)
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(emerald.opacity(0.10))
                        .cornerRadius(7)
                    }
                }
            }

            // Share Logs Card
            card(title: "EXPORTAR BLACK-BOX (Documents/Diagnostics/)") {
                Button(action: shareDiagnosticLogs) {
                    HStack(spacing: 8) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 13, weight: .bold))
                        Text("Compartir Logs (Filza/AirDrop)")
                            .font(.system(size: 13, weight: .bold))
                    }
                    .foregroundColor(Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 42)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(red: 46/255, green: 54/255, blue: 70/255))
                    )
                }
                .buttonStyle(.plain)

                if !shareMessage.isEmpty {
                    Text(shareMessage)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(amber)
                }
            }

            // Live scrolling last 60 DiagnosticBlackBox events
            card(title: "ÚLTIMOS 60 EVENTOS (DiagnosticBlackBox)") {
                if store.recentEvents.isEmpty {
                    Text("Sin eventos registrados.")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundColor(Color(white: 0.55))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(store.recentEvents) { event in
                                Text(event.compactLine)
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundColor(eventColor(event.level))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(8)
                    }
                    .frame(height: 220)
                    .background(Color(red: 8/255, green: 10/255, blue: 14/255))
                    .cornerRadius(8)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(cardBorder, lineWidth: 1))
                }
            }
        }
    }

    // MARK: - Subviews & Helpers

    private func card<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(.system(size: 10.5, weight: .heavy))
                .foregroundColor(Color(white: 0.56))
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(cardBorder, lineWidth: 1)
        )
    }

    private func transportOptionButton(kind: ObdTransportKind, label: String) -> some View {
        let isSelected = (draftConfig.transportKind == kind)
        return Button(action: { draftConfig.transportKind = kind }) {
            Text(label)
                .font(.system(size: 11, weight: .bold))
                .lineLimit(1)
                .foregroundColor(isSelected ? Color.white : Color(white: 0.68))
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? sportRed.opacity(0.28) : Color(red: 12/255, green: 14/255, blue: 19/255))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(isSelected ? sportRed : cardBorder, lineWidth: isSelected ? 1.4 : 1.0)
                )
        }
        .buttonStyle(.plain)
    }

    private func labeledField(
        title: String,
        placeholder: String,
        text: Binding<String>,
        keyboard: UIKeyboardType = .asciiCapable
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Color(white: 0.65))
            TextField(placeholder, text: text)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundColor(Color.white)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .keyboardType(keyboard)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(red: 12/255, green: 14/255, blue: 19/255))
                .cornerRadius(8)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(cardBorder, lineWidth: 1))
        }
    }

    private func pinPresetButton(_ pinValue: String) -> some View {
        let isSelected = (draftConfig.elmPin == pinValue)
        return Button(action: { draftConfig.elmPin = pinValue }) {
            Text(pinValue)
                .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                .foregroundColor(isSelected ? Color.white : Color(white: 0.70))
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isSelected ? sportRed.opacity(0.32) : Color(white: 1.0, opacity: 0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(isSelected ? sportRed : cardBorder, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    private func metricPill(label: String, value: String, tint: Color) -> some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundColor(Color(white: 0.55))
            Text(value)
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(tint)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(Color(red: 12/255, green: 14/255, blue: 19/255))
        .cornerRadius(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(cardBorder, lineWidth: 1))
    }

    private func diagGrid(_ rows: [(String, String, Color)]) -> some View {
        VStack(spacing: 5) {
            ForEach(0..<rows.count, id: \.self) { idx in
                let row = rows[idx]
                HStack {
                    Text(row.0)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(Color(white: 0.62))
                    Spacer()
                    Text(row.1)
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundColor(row.2)
                        .lineLimit(1)
                }
            }
        }
    }

    private func loadDraftFromStore() {
        draftConfig = store.connectionConfig
        btstackTcpPortText = "\(store.connectionConfig.btstackTcpPort)"
        tcpPortText = "\(store.connectionConfig.tcpPort)"
    }

    private func applyAndReconnect() {
        if let btPort = Int(btstackTcpPortText.trimmingCharacters(in: .whitespaces)) {
            draftConfig.btstackTcpPort = btPort
        }
        if let wPort = Int(tcpPortText.trimmingCharacters(in: .whitespaces)) {
            draftConfig.tcpPort = wPort
        }
        store.applyConnectionConfigAndReconnect(draftConfig)
        loadDraftFromStore()
        showSavedToast = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            showSavedToast = false
        }
    }

    private func shareDiagnosticLogs() {
        let files = DiagnosticBlackBox.shared.exportDiagnosticBundleFiles()
        guard !files.isEmpty else {
            shareMessage = "No hay archivos de log generados todavía."
            return
        }
        shareMessage = ""
        shareFiles = files
        isSharePresented = true
    }

    private func obdColor(_ state: ObdConnectionState) -> Color {
        switch state {
        case .streaming: return emerald
        case .ecuSleepStandby, .initializingElm, .connecting, .reconnecting: return amber
        case .error: return sportRed
        case .disconnected: return Color(white: 0.55)
        }
    }

    private func eventColor(_ level: String) -> Color {
        switch level.uppercased() {
        case "E": return sportRed
        case "W": return amber
        case "I": return Color(white: 0.82)
        default: return Color(white: 0.58)
        }
    }
}
