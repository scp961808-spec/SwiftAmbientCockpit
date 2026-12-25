# Swift Cockpit — iPad Air 3 (iPadOS 15.0+, Solo Tablero Digital)

Port nativo iOS/iPadOS (**Swift 5.9 + Objective-C/C99 + CoreGraphics/CADisplayLink 60 FPS**) de `com.swiftambient.cockpit` optimizado para **iPad Air 3 (A12 Bionic, 3 GB RAM, 2224×1668 @ 60 Hz, 1112×834 pt)** en modo **exclusivo de tablero digital** (sin subsistema de luces LED externas, eliminando cualquier contienda de radio Bluetooth con `BTstack`).

Mantiene compatibilidad inmediata con el adaptador **ELM327 v1.5 Bluetooth Clásico (`AA:BB:CC:11:22:33`)** y conserva todas las correcciones basadas en los logs reales del **2020 Suzuki Swift Boosterjet 1.0L Turbo (K10C / Bosch MED17.9.63) + TA6 (Aisin TF-73SC)**.

> **Transparencia de compilación:** Esta VM es Linux, por lo que aquí se verificó localmente el protocolo de cableado C99 de BTstack (`clang -std=c99 -Wall -Wextra -Werror`, **10/10** grupos de prueba en `Tests/c_btstack_wire_test.c`), la validez XML de `Info.plist`/entitlements y la auditoría estática iOS 15.0+. La compilación Xcode, la suite `XCTest` y el empaquetado de los `.ipa` se ejecutan automáticamente en **GitHub Actions (`macos-latest`)** mediante `.github/workflows/build-ipa.yml`.

---

## Correcciones reales aplicadas (basadas en `obd_raw_20261224.log`)

1. **`multiPidEnabled = false` + control de flujo por prompt `>` + pausa de 18 ms:**
   - El clon ELM327 v1.5 devolvía tramas ISO-TP desordenadas con `010C0B0D11` (`410D00 00A 0:410C17380B22`) y cerraba el socket (`bt socket closed, read return: -1`) ante ráfagas sin pausa.
   - `Elm327Engine.swift` desactiva `multiPid` por defecto, espera estrictamente el prompt `>` y aplica un retardo configurable **15–30 ms** (por defecto **18 ms**) antes de enviar el siguiente comando.
   - Reconexión automática del socket RFCOMM en **< 2 s** (`0.7 s → 1.2 s → 1.8 s`) ante `read return: -1` / EOF.
2. **Turbo / MAP (`010B`) siempre vivo + compensación barométrica (`0133`):**
   - El bucle rápido individual intercala obligatoriamente `010C1` (RPM), `010B` (MAP) y `010D` (Velocidad).
   - Al iniciar lee `0133` (BARO, ~78 kPa en CDMX) y calcula `boostBar = (mapKpa - baroKpa) / 100.0`.
3. **Purga Demo → Real y marchas TA6 (`P/N`, `D1–D6`):**
   - Al salir de modo Demo se purgan inmediatamente `atfTempC = nil`, `boostBar = nil`, `mapKpa = nil` y `gearDisplay = "--"`.
   - Con `vssKmh <= 2.0` muestra `P/N`; en movimiento estima `D1`–`D6` (o `M1`–`M6` en Sport) mediante relaciones exactas **Aisin TF-73SC** (`4.666, 2.533, 1.555, 1.135, 0.859, 0.685`, final `3.501`, llanta `185/55 R16` = `1.916 m`) con histéresis de 3 muestras.
   - Botón opcional en **Diagnóstico** para **Barrido Seguro 7E1 (solo lectura)** sin interrumpir la telemetría normal.
4. **Standby real (`ECU_SLEEP_STANDBY`):**
   - Tras 5 respuestas `NO DATA` seguidas en el bucle rápido, si `ATRV` devuelve voltaje vivo (`> 11.8 V`), entra en `ECU_SLEEP_STANDBY` y sondea `0100` + `ATRV` cada **2.0 s** manteniendo el socket abierto.

---

## Arquitectura de transporte OBD2 (sin LEDBLE)

* **`ObdTransportProtocol`:**
  * `BTstackTransport` (default): Cliente C99/Obj-C directo al daemon `BTstack` (`/tmp/BTstack` rootful o `/var/jb/tmp/BTstack` rootless, opcional TCP `127.0.0.1:13333`), RFCOMM canal `1`, MAC `AA:BB:CC:11:22:33`, PIN `1234` / `0000`. Al eliminarse el control de luces LED BLE, `BTstack` opera sin ninguna contienda de Bluetooth.
  * `TcpObdTransport`: Cliente `Network.framework` (`NWConnection`) para ELM327 WiFi/TCP o pruebas locales.
  * `BleObdTransport`: Cliente `CoreBluetooth` preparado para adaptadores OBD2 BLE futuros (`FFF0`/`FFE0`/`18F0`).
* **Tablero 60 FPS para iPad Air 3 (`CockpitClusterView` + `CockpitDockView`):**
  * Renderizado `CoreGraphics` + `CADisplayLink` con fondo pre-horneado a `bounds.size` nativo (`1112×834 pt @ 2x`).
  * Barra inferior limpia de 60 pt: modo `SPORT / NOCHE`, selector de acento visual de agujas/halos (`ACENTO`), reinicio de pico de turbo (`PICO 0`), brillo de pantalla (`15%–100%`), `DEMO`, `DIAGNÓSTICO` y `CONEXIÓN`.

---

## Compilar el `.ipa` en GitHub Actions (sin Mac)

1. Crea un repositorio en GitHub y sube el contenido de `SwiftAmbientCockpit/`.
2. GitHub Actions ejecutará automáticamente `.github/workflows/build-ipa.yml` en `macos-latest`:
   * Prueba C99 `Tests/c_btstack_wire_test.c` (`clang -std=c99 -Wall -Wextra -Werror`).
   * `brew install xcodegen && xcodegen generate`.
   * Suite `XCTest` en simulador iPad Air.
   * Build `Release` `iphoneos` `arm64` con `CODE_SIGNING_ALLOWED=NO`.
3. Descarga el artifact **`SwiftAmbientCockpit-iPadOS15-IPAs`**, que incluye:
   * `SwiftAmbientCockpit-iPadOS15-Jailbreak.ipa` (sin firma, para **Filza + AppSync Unified**).
   * `SwiftAmbientCockpit-iPadOS15-AdHoc-TrollStore.ipa` (firmado ad-hoc con entitlements, para **TrollStore** / `ldid`).

## Instalación en iPad Air 3 (iPadOS 15.0+ Jailbreak / TrollStore)

1. **Requisitos en iPad Air 3:**
   * **Con Jailbreak (Dopamine / palera1n):** Instala **AppSync Unified** (para Filza) o **TrollStore**. Para usar el ELM327 v1.5 Bluetooth Clásico, instala **`BTstack`** compatible con tu Jailbreak (rootful `/tmp/BTstack` o rootless `/var/jb/tmp/BTstack`).
   * **Solo TrollStore (sin BTstack):** Puedes instalar `SwiftAmbientCockpit-iPadOS15-AdHoc-TrollStore.ipa` y conectar usando un adaptador ELM327 **WiFi/TCP** (`TcpObdTransport`) o **BLE** (`BleObdTransport`).
2. **Instala el `.ipa`:** Abre el `.ipa` correspondiente con **Filza** → *Instalar* o con **TrollStore**.
3. **Configuración de Bluetooth con BTstack:**
   * **Desactiva el Bluetooth nativo de iOS en Ajustes** antes de conectar por `BTstack`, para que el daemon tome el control HCI exclusivo y abra el canal RFCOMM 1 hacia `AA:BB:CC:11:22:33`.
4. **Logs y depuración:** `UIFileSharingEnabled` está activo — los archivos `events_YYYYMMDD.jsonl`, `obd_raw_YYYYMMDD.log`, `telemetry_YYYYMMDD.csv` y `tcm_7e1_scan_*.json` quedan en `Documents/Diagnostics/` (accesibles desde **Archivos**, **Filza** o el botón **Compartir Logs** en **Diagnóstico**).

## Pruebas locales en Linux/macOS

```bash
make test-c   # Compila y ejecuta Tests/c_btstack_wire_test.c con clang -std=c99 -Wall -Wextra -Werror
```
