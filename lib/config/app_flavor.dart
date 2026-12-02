import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Flavor de la build (`cliente` por defecto, o `demo` en desarrollo).
///
/// Se lee de `--dart-define=APP_FLAVOR=...` o, si no viene, de [appFlavor]
/// (Flutter lo define con `--flavor`). Por seguridad (fail-closed), sin define
/// el flavor por defecto es `cliente` (solo HTTPS). Para habilitar HTTP en LAN
/// durante desarrollo local, pasa `--dart-define=APP_FLAVOR=demo` en una build
/// no-release; en release (`kReleaseMode`) HTTP en LAN está siempre prohibido.
class AppFlavor {
  static const String demo = 'demo';
  static const String cliente = 'cliente';

  static const String _fromDefine = String.fromEnvironment('APP_FLAVOR');

  /// Flavor efectivo. Por defecto `cliente` (fail-closed: solo HTTPS).
  static String current() {
    if (_fromDefine.isNotEmpty) return _fromDefine;
    final fromFlutter = appFlavor;
    if (fromFlutter != null && fromFlutter.isNotEmpty) return fromFlutter;
    return cliente;
  }

  /// Permite HTTP en hosts de LAN únicamente en builds de desarrollo (`!kReleaseMode`)
  /// con flavor explícito `demo`. En release siempre devuelve `false`.
  static bool allowsLanHttp([String? flavor]) {
    if (kReleaseMode) return false;
    final name = (flavor ?? current()).toLowerCase();
    return name == demo;
  }
}