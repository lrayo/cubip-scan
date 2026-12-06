# Cubip Scan

App Flutter (Android e iOS) para el lector portátil UHF RFID **Geenfc GEE-UR-A7**, con la marca Cubip y la interfaz en español.

Identificador por defecto: `com.megadeep.cubipscan` (se puede cambiar con la propiedad de Gradle `CUBIP_APPLICATION_ID` o editando `PRODUCT_BUNDLE_IDENTIFIER` en Xcode).

## Qué incluye este MVP

- Conexión por Bluetooth al lector GEE-UR-A7.
- Inventario continuo, lista de etiquetas sin duplicados, conteo y última señal.
- Ajuste de potencia y banda Colombia (915–928 MHz).
- Inicio de sesión OIDC (PKCE) y selección de bodega.
- Envío de lecturas al WMS (`POST /api/v1/rfid/read-batches`) con cola offline, reintentos y `client_read_id` para no duplicar envíos.
- Contrato OpenAPI en `contracts/rfid-reads.openapi.yaml` (borrador 0.3.0-draft): lotes RFID, directorio de ubicaciones y `/healthz`.
- Modo demo, para presentar la app sin el lector físico.
- Exportación de lecturas a CSV.

## Requisitos

- Flutter 3.50 (en esta caja: `/home/box/flutter`)
- Android SDK (en esta caja: `/home/box/android-sdk`)
- JDK 17 o 21
- Para iOS: un Mac con Xcode 16. Ver [BUILD-IOS.md](BUILD-IOS.md).

## Compilar el APK de depuración (arm64)

```bash
export JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64
export ANDROID_HOME=/home/box/android-sdk
export PATH="/home/box/flutter/bin:$ANDROID_HOME/platform-tools:$PATH"
cd /workspace/cubip-scan
flutter pub get
flutter analyze
flutter test
flutter build apk --debug --flavor demo --dart-define=APP_FLAVOR=demo --target-platform android-arm64
```

El APK de depuración (flavor `demo`) queda en `build/app/outputs/flutter-apk/`.

## Compilar el APK de entrega (release, arm64)

Ni release ni profile se firman con la clave de depuración. Si faltan el keystore o sus datos, esas builds fallan. Debug sí puede usar la clave de depuración. El keystore lo crea y guarda quien publica la app, fuera del repositorio. `key.properties`, `*.jks` y `*.keystore` están en `.gitignore`.

Crea el keystore una sola vez, en una ruta que no esté dentro del repo:

```bash
keytool -genkeypair -v -keystore <ruta-fuera-del-repo>/cubip-upload.jks -keyalg RSA -keysize 2048 -validity 10000 -alias cubip-upload
```

Escribe `android/key.properties` (no se versiona). `storeFile` puede ser absoluta o relativa a la carpeta `android/`:

```properties
storeFile=<ruta-fuera-del-repo>/cubip-upload.jks
storePassword=<contraseña del almacén>
keyAlias=cubip-upload
keyPassword=<contraseña de la clave>
```

También valen las variables de entorno `CUBIP_UPLOAD_STORE_FILE`, `CUBIP_UPLOAD_STORE_PASSWORD`, `CUBIP_UPLOAD_KEY_ALIAS` y `CUBIP_UPLOAD_KEY_PASSWORD`. Si están definidas, tienen prioridad sobre el archivo.

El entorno de servidor va compilado y es uno solo: el de `CUBIP_ENV`. `prod` (el valor por defecto) usa `https://api.cubip.app`, `https://auth.cubip.app` y el realm `wms-realm`. `staging` usa `https://staging.cubip.app` (la API va en `/api/*`), `https://auth-staging.cubip.app` y el mismo realm. Otro valor falla al arrancar. Fuera de debug no se puede cambiar el servidor desde la app.

La redirect OIDC es siempre `com.megadeep.cubipscan:/oauth` (`android/app/build.gradle.kts`, `appAuthRedirectScheme`). Cambiar `CUBIP_APPLICATION_ID` a `com.megadeep.cubipscan.staging` no cambia ese esquema.

```bash
flutter build apk --release --flavor demo --dart-define=APP_FLAVOR=demo --dart-define=CUBIP_ENV=prod --split-per-abi --target-platform android-arm64
flutter build apk --release --flavor cliente --dart-define=APP_FLAVOR=cliente --dart-define=CUBIP_ENV=prod --split-per-abi --target-platform android-arm64
```

Para una APK de staging, cuando existan los hosts, usa otro `applicationId` para poder instalarla junto a la de producción:

```bash
flutter build apk --release --flavor cliente --dart-define=APP_FLAVOR=cliente --dart-define=CUBIP_ENV=staging -PCUBIP_APPLICATION_ID=com.megadeep.cubipscan.staging --split-per-abi --target-platform android-arm64
```

Los APK quedan en `build/app/outputs/flutter-apk/`. La compilación usa R8/minify. En `demo`, http solo se acepta en la LAN y solo fuera de release; en `cliente`, se rechaza todo http. En release, demo y cliente comparten el `applicationId` `com.megadeep.cubipscan`, salvo que pases `CUBIP_APPLICATION_ID`.

## Pruebas

- `flutter test` cubre parseo de lecturas, deduplicación, tablas de frecuencia y estado.
- `flutter test --update-goldens` regenera las capturas de `test/goldens/` (también se copian a `screenshots/`).

## Aviso

No se ejecutaron los binarios del SDK del fabricante (`.exe`, `.apk`, `.dll`). El inventario real contra un GEE-UR-A7 queda pendiente de prueba con el lector físico.
