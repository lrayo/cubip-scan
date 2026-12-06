import 'package:flutter/foundation.dart';

import 'app_config.dart';
import 'lan_url.dart';

/// Política de la sección de servidor. Bloqueada en release y en profile (`!kDebugMode`).
class ServerConfigPolicy {
  const ServerConfigPolicy({required this.locked});

  /// La que usa la app: bloqueada en toda build que no sea debug.
  static const ServerConfigPolicy releaseDefault =
      ServerConfigPolicy(locked: !kDebugMode);

  /// Profile cuenta como bloqueada: no es debug.
  static bool lockedFor({required bool debugMode}) => !debugMode;

  final bool locked;
}

/// Hosts de un solo entorno, el de `CUBIP_ENV` al compilar.
class ServerEnvironment {
  const ServerEnvironment._(this.name, this.endpoints);

  final String name;
  final ServerEndpoints endpoints;

  static const String _raw =
      String.fromEnvironment('CUBIP_ENV', defaultValue: 'prod');

  /// Solo el entorno compilado. El otro brazo no forma parte de la constante.
  static const ServerEndpoints compiledEndpoints = _raw == 'staging'
      ? ServerEndpoints(
          apiBaseUrl: 'https://staging.cubip.app',
          keycloakUrl: 'https://auth-staging.cubip.app',
          realm: 'wms-realm',
        )
      : ServerEndpoints(
          apiBaseUrl: 'https://api.cubip.app',
          keycloakUrl: 'https://auth.cubip.app',
          realm: 'wms-realm',
        );

  static ServerEnvironment current() {
    final name = _raw.trim().isEmpty ? 'prod' : _raw.trim();
    if (name != 'prod' && name != 'staging') {
      throw StateError(
        'CUBIP_ENV=$name no es un entorno conocido. Usa prod o staging.',
      );
    }
    return ServerEnvironment._(name, compiledEndpoints);
  }

  /// Para pruebas. La app usa [current], así que el otro entorno no entra en la APK.
  factory ServerEnvironment.parse(String raw) {
    final name = raw.trim().isEmpty ? 'prod' : raw.trim();
    switch (name) {
      case 'prod':
        return const ServerEnvironment._(
          'prod',
          ServerEndpoints(
            apiBaseUrl: 'https://api.cubip.app',
            keycloakUrl: 'https://auth.cubip.app',
            realm: 'wms-realm',
          ),
        );
      case 'staging':
        return const ServerEnvironment._(
          'staging',
          ServerEndpoints(
            apiBaseUrl: 'https://staging.cubip.app',
            keycloakUrl: 'https://auth-staging.cubip.app',
            realm: 'wms-realm',
          ),
        );
      default:
        throw StateError(
          'CUBIP_ENV=$name no es un entorno conocido. Usa prod o staging.',
        );
    }
  }
}

class ServerEndpoints {
  const ServerEndpoints({
    required this.apiBaseUrl,
    required this.keycloakUrl,
    required this.realm,
  });

  final String apiBaseUrl;
  final String keycloakUrl;
  final String realm;

  String get issuer => '${trimTrailingSlash(keycloakUrl)}/realms/$realm';
}

/// Valores leídos de SharedPreferences antes de decidir si valen.
class StoredServerPrefs {
  const StoredServerPrefs({
    this.issuer,
    this.apiBase,
    this.keycloak,
    this.realm,
  });

  final String? issuer;
  final String? apiBase;
  final String? keycloak;
  final String? realm;
}

class ServerConfigResolution {
  const ServerConfigResolution({
    required this.config,
    required this.clearSession,
    required this.rewritePrefs,
  });

  final AppConfig config;
  final bool clearSession;
  final bool rewritePrefs;
}

String _canonical(String value) => trimTrailingSlash(value.trim());

bool _storedDiffers(String? stored, String expected) {
  if (stored == null) return false;
  return _canonical(stored) != _canonical(expected);
}

/// En release la configuración efectiva es la de la build. Las preferencias
/// distintas se sustituyen y obligan a cerrar la sesión. En desarrollo se
/// respetan las preferencias.
ServerConfigResolution resolveServerConfig({
  required ServerConfigPolicy policy,
  required ServerEnvironment environment,
  required StoredServerPrefs stored,
}) {
  if (!policy.locked) {
    return ServerConfigResolution(
      config: AppConfig(
        issuer: stored.issuer ?? '',
        apiBaseUrl: stored.apiBase,
        keycloakUrl: stored.keycloak,
        realm: (stored.realm == null || stored.realm!.trim().isEmpty)
            ? AppConfig.defaultRealm
            : stored.realm!.trim(),
      ),
      clearSession: false,
      rewritePrefs: false,
    );
  }

  final env = environment.endpoints;
  final config = AppConfig(
    issuer: '',
    apiBaseUrl: env.apiBaseUrl,
    keycloakUrl: env.keycloakUrl,
    realm: env.realm,
  );
  final issuerOverride = stored.issuer != null && stored.issuer!.trim().isNotEmpty;
  final clearSession = issuerOverride ||
      _storedDiffers(stored.apiBase, env.apiBaseUrl) ||
      _storedDiffers(stored.keycloak, env.keycloakUrl) ||
      _storedDiffers(stored.realm, env.realm);
  final missing = stored.issuer == null ||
      stored.apiBase == null ||
      stored.keycloak == null ||
      stored.realm == null;
  final notCanonical = (stored.apiBase != null && stored.apiBase != env.apiBaseUrl) ||
      (stored.keycloak != null && stored.keycloak != env.keycloakUrl) ||
      (stored.realm != null && stored.realm != env.realm) ||
      (stored.issuer != null && stored.issuer!.isNotEmpty);
  return ServerConfigResolution(
    config: config,
    clearSession: clearSession,
    rewritePrefs: clearSession || missing || notCanonical,
  );
}

/// Texto de la pantalla de inicio. En release indica el entorno; en desarrollo, solo el host.
String loginServerLabel({
  required String issuer,
  required ServerConfigPolicy policy,
  required String environmentName,
}) {
  final parsed = Uri.tryParse(issuer.trim());
  final host = parsed?.host ?? '';
  final shown = host.isEmpty ? issuer.trim() : host;
  if (!policy.locked) return 'Servidor: $shown';
  final suffix = switch (environmentName) {
    'prod' => ' (Producción)',
    'staging' => ' (Staging)',
    _ => '',
  };
  return 'Servidor: $shown$suffix';
}
