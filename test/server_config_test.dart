import 'dart:convert';

import 'package:cubip_scan/auth/app_auth_session.dart';
import 'package:cubip_scan/auth/permissions.dart';
import 'package:cubip_scan/auth/token_subject.dart';
import 'package:cubip_scan/config/app_config.dart';
import 'package:cubip_scan/config/server_bootstrap.dart';
import 'package:cubip_scan/config/server_env.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryTokenStore implements SecureTokenStore {
  final Map<String, String> values = {};

  @override
  Future<void> delete(String key) async => values.remove(key);

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

String _jwt(String sub) {
  final header = base64Url.encode(utf8.encode('{"alg":"none"}'));
  final payload = base64Url.encode(utf8.encode('{"sub":"$sub"}'));
  return '$header.$payload.sig';
}

void main() {
  test('la política bloquea profile y release, no debug', () {
    expect(ServerConfigPolicy.releaseDefault.locked, !kDebugMode);
    expect(ServerConfigPolicy.lockedFor(debugMode: false), isTrue);
    expect(ServerConfigPolicy.lockedFor(debugMode: true), isFalse);
  });

  test('CUBIP_ENV vacío es prod, staging usa los hosts confirmados y otro valor falla', () {
    expect(ServerEnvironment.parse('').name, 'prod');
    expect(ServerEnvironment.parse('prod').endpoints.apiBaseUrl, 'https://api.cubip.app');
    expect(ServerEnvironment.parse('prod').endpoints.keycloakUrl, 'https://auth.cubip.app');
    expect(ServerEnvironment.parse('prod').endpoints.realm, 'wms-realm');
    expect(() => ServerEnvironment.parse('otro'), throwsStateError);
    final staging = ServerEnvironment.parse('staging');
    expect(staging.endpoints.apiBaseUrl, 'https://staging.cubip.app');
    expect(staging.endpoints.keycloakUrl, 'https://auth-staging.cubip.app');
    expect(staging.endpoints.realm, 'wms-realm');
    expect(staging.endpoints.issuer, 'https://auth-staging.cubip.app/realms/wms-realm');
    expect(ServerEnvironment.current().name, 'prod');
    expect(ServerEnvironment.current().endpoints.apiBaseUrl, 'https://api.cubip.app');
    expect(ServerEnvironment.compiledEndpoints.apiBaseUrl, 'https://api.cubip.app');
    expect(ServerEnvironment.compiledEndpoints.keycloakUrl, 'https://auth.cubip.app');
  });

  test('en release una preferencia ajena vuelve a prod y borra la sesión', () async {
    final store = _MemoryTokenStore();
    final cache = MemoryPermissionsCache();
    final jwt = _jwt('op-1');
    expect(subjectFromAccessToken(jwt), 'op-1');
    await store.write(AppAuthSession.tokenAccessKey, jwt);
    await store.write(AppAuthSession.tokenRefreshKey, 'rt-evil');
    await store.write(AppAuthSession.tokenIssuerKey, 'https://evil.example/realms/wms-realm');
    await cache.write(
      'op-1',
      UserPermissions.readOnly('op-1'),
    );
    AppConfig? written;
    final config = await loadAppConfig(
      stored: const StoredServerPrefs(
        issuer: 'https://evil.example/realms/wms-realm',
        apiBase: 'https://evil.example',
        keycloak: 'https://evil.example',
        realm: 'wms-realm',
      ),
      writePrefs: (next) async => written = next,
      policy: const ServerConfigPolicy(locked: true),
      environment: ServerEnvironment.parse('prod'),
      tokenStore: store,
      permissionsCache: cache,
    );

    expect(config.trimmedApiBase, 'https://api.cubip.app');
    expect(config.keycloakUrl, 'https://auth.cubip.app');
    expect(config.realm, 'wms-realm');
    expect(config.issuer, isEmpty);
    expect(config.trimmedIssuer, 'https://auth.cubip.app/realms/wms-realm');
    expect(store.values, isEmpty);
    expect(await cache.read('op-1'), isNull);
    expect(written?.trimmedApiBase, 'https://api.cubip.app');
  });

  test('preferencias que ya son las de prod no borran la sesión', () {
    final resolution = resolveServerConfig(
      policy: const ServerConfigPolicy(locked: true),
      environment: ServerEnvironment.parse('prod'),
      stored: const StoredServerPrefs(
        issuer: '',
        apiBase: 'https://api.cubip.app',
        keycloak: 'https://auth.cubip.app',
        realm: 'wms-realm',
      ),
    );
    expect(resolution.clearSession, isFalse);
    expect(resolution.rewritePrefs, isFalse);
    expect(resolution.config.trimmedIssuer, 'https://auth.cubip.app/realms/wms-realm');
  });

  test('en desarrollo se conservan las preferencias', () {
    final resolution = resolveServerConfig(
      policy: const ServerConfigPolicy(locked: false),
      environment: ServerEnvironment.parse('prod'),
      stored: const StoredServerPrefs(
        apiBase: 'http://192.168.1.10:8080',
        keycloak: 'http://192.168.1.10:8081',
        realm: 'wms-realm',
      ),
    );
    expect(resolution.clearSession, isFalse);
    expect(resolution.config.apiBaseUrl, 'http://192.168.1.10:8080');
  });

  test('el aviso de login muestra el host y el entorno solo si está bloqueado', () {
    const issuer = 'https://auth.cubip.app/realms/wms-realm';
    expect(
      loginServerLabel(
        issuer: issuer,
        policy: const ServerConfigPolicy(locked: false),
        environmentName: 'prod',
      ),
      'Servidor: auth.cubip.app',
    );
    expect(
      loginServerLabel(
        issuer: issuer,
        policy: const ServerConfigPolicy(locked: true),
        environmentName: 'prod',
      ),
      'Servidor: auth.cubip.app (Producción)',
    );
    expect(
      loginServerLabel(
        issuer: 'https://auth-staging.cubip.app/realms/wms-realm',
        policy: const ServerConfigPolicy(locked: true),
        environmentName: 'staging',
      ),
      'Servidor: auth-staging.cubip.app (Staging)',
    );
  });
}
