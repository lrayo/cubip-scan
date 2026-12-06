// ignore_for_file: prefer_initializing_formals
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../config/app_config.dart';
import '../config/lan_url.dart';
import 'auth_session.dart';
import 'token_subject.dart';

typedef AuthClock = DateTime Function();

/// Almacenamiento clave-valor mínimo para tokens OIDC (permite dobles en tests).
abstract class SecureTokenStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class FlutterSecureTokenStore implements SecureTokenStore {
  const FlutterSecureTokenStore([
    this._storage = const FlutterSecureStorage(),
  ]);

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

const sessionExpiredNotice = 'Tu sesión venció. Vuelve a iniciar sesión.';

/// Login OIDC con PKCE contra Keycloak, tokens en almacenamiento seguro,
/// refresco único (single-flight) y cierre de sesión con end_session.
class AppAuthSession extends AuthSession {
  AppAuthSession({
    required AppConfig config,
    FlutterAppAuth? appAuth,
    FlutterSecureStorage? storage,
    SecureTokenStore? tokenStore,
    AuthClock clock = DateTime.now,
  })  : _config = config,
        _appAuth = appAuth ?? const FlutterAppAuth(),
        _store = tokenStore ??
            FlutterSecureTokenStore(storage ?? const FlutterSecureStorage()),
        _clock = clock;

  static const tokenAccessKey = 'cubip.oidc.access';
  static const tokenRefreshKey = 'cubip.oidc.refresh';
  static const tokenIdKey = 'cubip.oidc.id_token';
  static const tokenExpiryKey = 'cubip.oidc.expiry';
  static const tokenIssuerKey = 'cubip.oidc.issuer';

  static const _kAccess = tokenAccessKey;
  static const _kRefresh = tokenRefreshKey;
  static const _kIdToken = tokenIdKey;
  static const _kExpiry = tokenExpiryKey;
  static const _kIssuer = tokenIssuerKey;

  /// Borra los tokens sin llamar a ningún servidor.
  static Future<void> wipeStore(SecureTokenStore store) async {
    await store.delete(tokenAccessKey);
    await store.delete(tokenRefreshKey);
    await store.delete(tokenIdKey);
    await store.delete(tokenExpiryKey);
    await store.delete(tokenIssuerKey);
  }

  final AppConfig _config;
  final FlutterAppAuth _appAuth;
  final SecureTokenStore _store;
  final AuthClock _clock;

  bool _loggedIn = false;
  bool _demo = false;
  DateTime? _expiry;
  String? _userId;
  String? _sessionMessage;
  Future<String?>? _inFlightRefresh;
  int _epoch = 0;

  @override
  bool get isLoggedIn => _loggedIn;

  @override
  bool get isDemoSession => _demo;

  @override
  String? get userId => _loggedIn ? _userId : null;

  @override
  String? get sessionMessage => _sessionMessage;

  @override
  void clearSessionMessage() {
    if (_sessionMessage != null) {
      _sessionMessage = null;
      notifyListeners();
    }
  }

  @override
  Future<void> restore() async {
    final access = await _store.read(_kAccess);
    final expiryRaw = await _store.read(_kExpiry);
    if (access == null || access.isEmpty) {
      _loggedIn = false;
      _userId = null;
      notifyListeners();
      return;
    }
    final boundIssuer = await _store.read(_kIssuer);
    if (boundIssuer == null || boundIssuer != _config.trimmedIssuer) {
      await _clearLocalSession(message: sessionExpiredNotice);
      return;
    }
    _expiry = expiryRaw == null ? null : DateTime.tryParse(expiryRaw);
    _demo = false;
    _userId = subjectFromAccessToken(access);
    _loggedIn = true;

    if (_isExpired) {
      await _refresh(forceLogoutIfNoRefreshToken: true);
    }
    notifyListeners();
  }

  @override
  Future<void> login() async {
    if (_config.trimmedIssuer.isEmpty) {
      throw StateError('Configura la URL de Keycloak y el realm en Ajustes.');
    }
    final issuerCheck =
        validateServerUrl(_config.trimmedIssuer, label: 'URL de Keycloak / issuer');
    if (!issuerCheck.ok) {
      throw StateError(issuerCheck.message!);
    }
    final result = await _appAuth.authorizeAndExchangeCode(
      AuthorizationTokenRequest(
        AppConfig.clientId,
        AppConfig.redirectUrl,
        issuer: _config.trimmedIssuer,
        scopes: AppConfig.scopes,
        promptValues: const ['login'],
        allowInsecureConnections: _config.allowInsecureConnections,
      ),
    );
    await _persist(
      result.accessToken,
      result.refreshToken,
      result.idToken,
      result.accessTokenExpirationDateTime,
    );
    _demo = false;
    _loggedIn = true;
    _sessionMessage = null;
    _userId = subjectFromAccessToken(result.accessToken);
    notifyListeners();
  }

  @override
  Future<void> loginDemo() async {
    await logout();
    _demo = true;
    _loggedIn = true;
    _sessionMessage = null;
    _userId = 'demo-user';
    notifyListeners();
  }

  @override
  Future<void> discardStoredSession() => wipeStore(_store);

  @override
  Future<void> logout() async {
    final wasDemo = _demo;
    final idToken = await _store.read(_kIdToken);
    final issuer = _config.trimmedIssuer;
    await _clearLocalSession();
    if (!wasDemo && idToken != null && idToken.isNotEmpty && issuer.isNotEmpty) {
      try {
        await _appAuth.endSession(
          EndSessionRequest(
            idTokenHint: idToken,
            postLogoutRedirectUrl: AppConfig.redirectUrl,
            issuer: issuer,
            allowInsecureConnections: _config.allowInsecureConnections,
          ),
        );
      } catch (_) {
        // Sin conexión o cancelado: la sesión local ya se limpió y el próximo login exige credenciales.
      }
    }
  }

  @override
  Future<String?> accessToken() async {
    if (_demo) return 'demo-token';
    if (!_loggedIn) return null;
    var token = await _store.read(_kAccess);
    if (token == null || token.isEmpty) {
      await _clearLocalSession(message: sessionExpiredNotice);
      return null;
    }
    if (_needsRefresh) {
      final refreshed = await _refresh(forceLogoutIfNoRefreshToken: _isExpired);
      if (!_loggedIn) return null;
      if (refreshed != null && refreshed.isNotEmpty) {
        token = refreshed;
      }
    }
    return token;
  }

  bool get _isExpired {
    final expiry = _expiry;
    if (expiry == null) return false;
    return !_clock().isBefore(expiry);
  }

  bool get _needsRefresh {
    final expiry = _expiry;
    if (expiry == null) return false;
    return _clock().isAfter(expiry.subtract(const Duration(seconds: 60)));
  }

  @override
  Future<String?> refreshAccessToken() =>
      _refresh(forceLogoutIfNoRefreshToken: true);

  /// Refresco único (single-flight): múltiples llamadas simultáneas comparten la misma petición.
  Future<String?> _refresh({bool forceLogoutIfNoRefreshToken = false}) {
    final existing = _inFlightRefresh;
    if (existing != null) return existing;
    final future = _performRefresh(
      forceLogoutIfNoRefreshToken: forceLogoutIfNoRefreshToken,
    );
    _inFlightRefresh = future;
    future.whenComplete(() {
      if (identical(_inFlightRefresh, future)) {
        _inFlightRefresh = null;
      }
    });
    return future;
  }

  Future<String?> _performRefresh({
    required bool forceLogoutIfNoRefreshToken,
  }) async {
    if (_demo) return 'demo-token';
    final epoch = _epoch;
    final boundIssuer = await _store.read(_kIssuer);
    if (epoch != _epoch) return null;
    if (boundIssuer == null || boundIssuer != _config.trimmedIssuer) {
      await _clearLocalSession(message: sessionExpiredNotice);
      return null;
    }
    final refresh = await _store.read(_kRefresh);
    if (refresh == null || refresh.isEmpty || _config.trimmedIssuer.isEmpty) {
      if (forceLogoutIfNoRefreshToken) {
        await _clearLocalSession(message: sessionExpiredNotice);
      }
      return null;
    }
    try {
      final result = await _appAuth.token(
        TokenRequest(
          AppConfig.clientId,
          AppConfig.redirectUrl,
          issuer: _config.trimmedIssuer,
          scopes: AppConfig.scopes,
          refreshToken: refresh,
          allowInsecureConnections: _config.allowInsecureConnections,
        ),
      );
      if (epoch != _epoch) return null;
      if (result.accessToken == null || result.accessToken!.isEmpty) {
        await _clearLocalSession(message: sessionExpiredNotice);
        return null;
      }
      await _persist(
        result.accessToken,
        result.refreshToken ?? refresh,
        result.idToken,
        result.accessTokenExpirationDateTime,
      );
      return result.accessToken;
    } catch (error) {
      if (_isTransientNetworkError(error)) {
        // Fallo de red: conservar sesión y pendientes (US-CS-04 CA2).
        return null;
      }
      if (_isPermanentAuthError(error)) {
        await _clearLocalSession(message: sessionExpiredNotice);
        return null;
      }
      // Error de plataforma no transitorio del endpoint de token → cerrar sesión.
      if (error is PlatformException) {
        await _clearLocalSession(message: sessionExpiredNotice);
        return null;
      }
      return null;
    }
  }

  static bool _isTransientNetworkError(Object error) {
    if (error is SocketException || error is TimeoutException) {
      return true;
    }
    final text = _errorText(error);
    const networkMarkers = [
      'socketexception',
      'failed host lookup',
      'unable to resolve host',
      'unknownhostexception',
      'network is unreachable',
      'connection refused',
      'connection reset',
      'connection closed',
      'connection timed out',
      'timed out',
      'timeout',
      'no internet',
      'ioexception',
      'network error',
      'offline',
    ];
    for (final marker in networkMarkers) {
      if (text.contains(marker)) return true;
    }
    return false;
  }

  static bool _isPermanentAuthError(Object error) {
    final text = _errorText(error);
    const permanentMarkers = [
      'invalid_grant',
      'invalid_token',
      'expired_token',
      'unauthorized_client',
      'invalid_client',
      'access_denied',
      'session not active',
      'token is not active',
      'stale token',
      'invalid refresh token',
    ];
    for (final marker in permanentMarkers) {
      if (text.contains(marker)) return true;
    }
    return false;
  }

  static String _errorText(Object error) {
    if (error is PlatformException) {
      return '${error.code} ${error.message ?? ''} ${error.details ?? ''}'
          .toLowerCase();
    }
    return '$error'.toLowerCase();
  }

  Future<void> _clearLocalSession({String? message}) async {
    _epoch++;
    _inFlightRefresh = null;
    await wipeStore(_store);
    _expiry = null;
    _loggedIn = false;
    _demo = false;
    _userId = null;
    _sessionMessage = message;
    notifyListeners();
  }

  Future<void> _persist(
    String? access,
    String? refresh,
    String? idToken,
    DateTime? expiry,
  ) async {
    if (access != null) {
      await _store.write(_kAccess, access);
      _userId = subjectFromAccessToken(access) ?? _userId;
    }
    if (refresh != null) {
      await _store.write(_kRefresh, refresh);
    }
    if (idToken != null && idToken.isNotEmpty) {
      await _store.write(_kIdToken, idToken);
    }
    _expiry = expiry;
    if (expiry != null) {
      await _store.write(_kExpiry, expiry.toIso8601String());
    }
    await _store.write(_kIssuer, _config.trimmedIssuer);
  }
}