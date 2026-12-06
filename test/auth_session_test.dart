import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cubip_scan/auth/app_auth_session.dart';
import 'package:cubip_scan/auth/auth_session.dart';
import 'package:cubip_scan/catalog/catalog_api.dart';
import 'package:cubip_scan/config/app_config.dart';
import 'package:cubip_scan/inventory/receipt_api.dart';
import 'package:cubip_scan/models/tag_read.dart';
import 'package:cubip_scan/rfid/demo_rfid_client.dart';
import 'package:cubip_scan/sink/http_reads_sink.dart';
import 'package:cubip_scan/sink/offline_queue.dart';
import 'package:cubip_scan/sink/queued_read.dart';
import 'package:cubip_scan/sink/reads_api.dart';
import 'package:cubip_scan/state/app_controller.dart';
import 'package:cubip_scan/warehouse/warehouse.dart';
import 'package:flutter/services.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:flutter_test/flutter_test.dart';

String _fakeJwt(String sub) {
  final header = base64Url.encode(utf8.encode('{"alg":"RS256"}'));
  final payload = base64Url.encode(utf8.encode('{"sub":"$sub"}'));
  return '$header.$payload.sig';
}

class _MemoryTokenStore implements SecureTokenStore {
  final Map<String, String> values = {};

  @override
  Future<void> delete(String key) async => values.remove(key);

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

class _FakeFlutterAppAuth extends FlutterAppAuth {
  _FakeFlutterAppAuth({
    this.onAuthorize,
    this.onToken,
    this.onEndSession,
  });

  final Future<AuthorizationTokenResponse> Function(AuthorizationTokenRequest)?
      onAuthorize;
  final Future<TokenResponse> Function(TokenRequest)? onToken;
  final Future<EndSessionResponse> Function(EndSessionRequest)? onEndSession;

  int authorizeCalls = 0;
  int tokenCalls = 0;
  int endSessionCalls = 0;
  AuthorizationTokenRequest? lastAuthorizeRequest;
  TokenRequest? lastTokenRequest;
  EndSessionRequest? lastEndSessionRequest;

  @override
  Future<AuthorizationTokenResponse> authorizeAndExchangeCode(
    AuthorizationTokenRequest request,
  ) async {
    authorizeCalls++;
    lastAuthorizeRequest = request;
    return onAuthorize!(request);
  }

  @override
  Future<TokenResponse> token(TokenRequest request) async {
    tokenCalls++;
    lastTokenRequest = request;
    return onToken!(request);
  }

  @override
  Future<EndSessionResponse> endSession(EndSessionRequest request) async {
    endSessionCalls++;
    lastEndSessionRequest = request;
    if (onEndSession != null) {
      return onEndSession!(request);
    }
    return EndSessionResponse(null);
  }
}

class _RecordingReadsApi implements ReadsApi {
  final List<({String token, List<String> epcs})> batches = [];

  @override
  Future<void> postBatch(
    List<QueuedRead> batch,
    String accessToken, {
    required String warehouseId,
    required String readerId,
    String? locationId,
    String? idempotencyKey,
    String? correlationId,
  }) async {
    batches.add((
      token: accessToken,
      epcs: [for (final item in batch) item.epc],
    ));
  }
}

void main() {
  test('refresh concurrente ejecuta una sola llamada a token() (single-flight)', () async {
    var now = DateTime.utc(2026, 12, 2, 12, 0, 0);
    final store = _MemoryTokenStore();
    final completer = Completer<TokenResponse>();
    final fakeAuth = _FakeFlutterAppAuth(
      onToken: (_) => completer.future,
    );
    final session = AppAuthSession(
      config: AppConfig(),
      appAuth: fakeAuth,
      tokenStore: store,
      clock: () => now,
    );
    final jwt = _fakeJwt('user-a');
    await store.write('cubip.oidc.access', jwt);
    await store.write('cubip.oidc.refresh', 'rt-1');
    await store.write(AppAuthSession.tokenIssuerKey, AppConfig().trimmedIssuer);
    await store.write(
      'cubip.oidc.expiry',
      now.add(const Duration(seconds: 30)).toIso8601String(),
    );
    await session.restore();

    final f1 = session.accessToken();
    final f2 = session.accessToken();
    final f3 = session.refreshAccessToken();

    final freshJwt = _fakeJwt('user-a');
    completer.complete(
      TokenResponse(
        freshJwt,
        'rt-2',
        now.add(const Duration(minutes: 10)),
        'id-tok-2',
        'Bearer',
        const ['openid'],
        null,
      ),
    );

    final results = await Future.wait([f1, f2, f3]);
    expect(fakeAuth.tokenCalls, 1);
    expect(results, [freshJwt, freshJwt, freshJwt]);
    expect(session.isLoggedIn, isTrue);
  });

  test('refresh con invalid_grant cierra sesión y deja aviso en español', () async {
    final now = DateTime.utc(2026, 12, 2, 12, 0, 0);
    final store = _MemoryTokenStore();
    final fakeAuth = _FakeFlutterAppAuth(
      onToken: (_) async => throw PlatformException(
        code: 'token_failed',
        message: 'Failed to get token: invalid_grant Session not active',
      ),
    );
    final session = AppAuthSession(
      config: AppConfig(),
      appAuth: fakeAuth,
      tokenStore: store,
      clock: () => now,
    );
    await store.write('cubip.oidc.access', _fakeJwt('user-a'));
    await store.write('cubip.oidc.refresh', 'rt-expired');
    await store.write(AppAuthSession.tokenIssuerKey, AppConfig().trimmedIssuer);
    await store.write(
      'cubip.oidc.expiry',
      now.add(const Duration(minutes: 5)).toIso8601String(),
    );
    await session.restore();
    expect(session.isLoggedIn, isTrue);

    final refreshed = await session.refreshAccessToken();
    expect(refreshed, isNull);
    expect(session.isLoggedIn, isFalse);
    expect(session.sessionMessage, sessionExpiredNotice);
    expect(store.values, isEmpty);
  });

  test('fallo de red en refresh mantiene la sesión intacta', () async {
    final now = DateTime.utc(2026, 12, 2, 12, 0, 0);
    final store = _MemoryTokenStore();
    final fakeAuth = _FakeFlutterAppAuth(
      onToken: (_) async => throw const SocketException('Failed host lookup'),
    );
    final session = AppAuthSession(
      config: AppConfig(),
      appAuth: fakeAuth,
      tokenStore: store,
      clock: () => now,
    );
    await store.write('cubip.oidc.access', _fakeJwt('user-a'));
    await store.write('cubip.oidc.refresh', 'rt-1');
    await store.write(AppAuthSession.tokenIssuerKey, AppConfig().trimmedIssuer);
    await store.write(
      'cubip.oidc.expiry',
      now.subtract(const Duration(minutes: 1)).toIso8601String(),
    );

    await session.restore();
    expect(session.isLoggedIn, isTrue);
    expect(session.userId, 'user-a');
    expect(session.sessionMessage, isNull);
  });

  test('restore con sesión vencida y refresh rechazado lleva al login', () async {
    final now = DateTime.utc(2026, 12, 2, 12, 0, 0);
    final store = _MemoryTokenStore();
    final fakeAuth = _FakeFlutterAppAuth(
      onToken: (_) async => throw PlatformException(
        code: 'token_failed',
        message: 'invalid_grant',
      ),
    );
    final session = AppAuthSession(
      config: AppConfig(),
      appAuth: fakeAuth,
      tokenStore: store,
      clock: () => now,
    );
    await store.write('cubip.oidc.access', _fakeJwt('user-a'));
    await store.write('cubip.oidc.refresh', 'rt-bad');
    await store.write(AppAuthSession.tokenIssuerKey, AppConfig().trimmedIssuer);
    await store.write(
      'cubip.oidc.expiry',
      now.subtract(const Duration(minutes: 5)).toIso8601String(),
    );

    await session.restore();
    expect(session.isLoggedIn, isFalse);
    expect(session.sessionMessage, sessionExpiredNotice);
  });

  test('login pide prompt=login y logout llama endSession con idTokenHint', () async {
    final now = DateTime.utc(2026, 12, 2, 12, 0, 0);
    final store = _MemoryTokenStore();
    final fakeAuth = _FakeFlutterAppAuth(
      onAuthorize: (_) async => AuthorizationTokenResponse(
        _fakeJwt('user-a'),
        'rt-1',
        now.add(const Duration(minutes: 10)),
        'id-token-abc',
        'Bearer',
        const ['openid', 'profile'],
        null,
        null,
      ),
    );
    final session = AppAuthSession(
      config: AppConfig(),
      appAuth: fakeAuth,
      tokenStore: store,
      clock: () => now,
    );

    await session.login();
    expect(fakeAuth.lastAuthorizeRequest?.promptValues, ['login']);
    expect(session.isLoggedIn, isTrue);
    expect(session.userId, 'user-a');

    await session.logout();
    expect(fakeAuth.endSessionCalls, 1);
    expect(fakeAuth.lastEndSessionRequest?.idTokenHint, 'id-token-abc');
    expect(
      fakeAuth.lastEndSessionRequest?.postLogoutRedirectUrl,
      AppConfig.redirectUrl,
    );
    expect(session.isLoggedIn, isFalse);
    expect(store.values, isEmpty);
  });

  test('logout sin conexión limpia la sesión local aunque endSession falle', () async {
    final store = _MemoryTokenStore();
    final fakeAuth = _FakeFlutterAppAuth(
      onEndSession: (_) async => throw const SocketException('offline'),
    );
    final session = AppAuthSession(
      config: AppConfig(),
      appAuth: fakeAuth,
      tokenStore: store,
    );
    await store.write('cubip.oidc.access', _fakeJwt('user-a'));
    await store.write('cubip.oidc.id_token', 'id-token-offline');
    await store.write(AppAuthSession.tokenIssuerKey, AppConfig().trimmedIssuer);
    await session.restore();

    await session.logout();
    expect(session.isLoggedIn, isFalse);
    expect(store.values, isEmpty);
  });

  test('cola de lecturas separa pendientes por sub y nunca envía lecturas de otro usuario', () async {
    final queue = MemoryOfflineQueue();
    final api = _RecordingReadsApi();
    String? currentUser = 'user-a';
    String? currentToken;

    final sink = HttpReadsSink(
      api: api,
      queue: queue,
      tokenProvider: () async => currentToken,
      warehouseIdProvider: () => 'wh-1',
      readerIdProvider: () => 'reader-1',
      userIdProvider: () => currentUser,
    );

    // Usuario A encola una lectura sin token (queda pendiente)
    await sink.publish(
      TagRead(
        epc: 'E280117000000001',
        rssi: -45,
        antenna: 1,
        timestamp: DateTime.utc(2026, 12, 2, 12, 0),
      ),
    );
    expect(sink.pendingCount, 1);
    expect(api.batches, isEmpty);

    // Cambia a usuario B con token válido: no ve ni envía pendientes de A
    currentUser = 'user-b';
    currentToken = 'token-b';
    expect(sink.pendingCount, 0);
    await sink.flush();
    expect(api.batches, isEmpty);
    expect(queue.length, 1);

    // Regresa usuario A con token válido: ahora sí se envía su lectura
    currentUser = 'user-a';
    currentToken = 'token-a';
    expect(sink.pendingCount, 1);
    await sink.retryBlocked();
    expect(api.batches.length, 1);
    expect(api.batches.single.token, 'token-a');
    expect(api.batches.single.epcs, ['E280117000000001']);
    expect(sink.pendingCount, 0);
  });

  test('AppController.logout limpia etiquetas, producto, bodega y mensajes en pantalla', () async {
    final auth = MemoryAuthSession(loggedIn: true, userId: 'user-a');
    final controller = AppController(auth: auth, platformClient: DemoRfidClient(), demoClient: DemoRfidClient());
    addTearDown(controller.dispose);

    controller.selectWarehouse(FakeWarehouseRepository.defaultWarehouses.first);
    controller.selectProduct(
      const CatalogProduct(id: 'p1', sku: 'SKU-1', name: 'Caja'),
    );
    controller.store.add(
      TagRead(
        epc: 'E280000000000001',
        rssi: -40,
        antenna: 1,
        timestamp: DateTime.utc(2026, 12, 2),
      ),
    );
    controller.knownEpcs['E280000000000001'] = const EpcAssignment(
      epc: 'E280000000000001',
      productId: 'p1',
    );
    controller.receiptMessage = 'OK';
    controller.receiptError = 'Err';

    await controller.logout();

    expect(controller.isLoggedIn, isFalse);
    expect(controller.store.entries, isEmpty);
    expect(controller.selectedProduct, isNull);
    expect(controller.products, isEmpty);
    expect(controller.selectedWarehouse, isNull);
    expect(controller.selectedLocation, isNull);
    expect(controller.knownEpcs, isEmpty);
    expect(controller.receiptMessage, isNull);
    expect(controller.receiptError, isNull);
  });

  test('issuer distinto al guardado borra la sesión sin llamar a token()', () async {
    final now = DateTime.utc(2026, 12, 2, 12, 0, 0);
    final store = _MemoryTokenStore();
    final config = AppConfig();
    final fakeAuth = _FakeFlutterAppAuth(
      onToken: (_) async => TokenResponse(
        _fakeJwt('user-a'),
        'rt-2',
        now.add(const Duration(minutes: 5)),
        null,
        'Bearer',
        const ['openid'],
        null,
      ),
    );
    final session = AppAuthSession(
      config: config,
      appAuth: fakeAuth,
      tokenStore: store,
      clock: () => now,
    );
    await store.write('cubip.oidc.access', _fakeJwt('user-a'));
    await store.write('cubip.oidc.refresh', 'rt-1');
    await store.write(AppAuthSession.tokenIssuerKey, config.trimmedIssuer);
    await store.write(
      'cubip.oidc.expiry',
      now.add(const Duration(minutes: 5)).toIso8601String(),
    );
    await session.restore();
    expect(session.isLoggedIn, isTrue);

    config.setIssuer('https://evil.example/realms/wms-realm');
    final refreshed = await session.refreshAccessToken();

    expect(refreshed, isNull);
    expect(fakeAuth.tokenCalls, 0);
    expect(session.isLoggedIn, isFalse);
    expect(store.values, isEmpty);
    expect(session.sessionMessage, sessionExpiredNotice);
  });

  test('sesión sin issuer guardado pide iniciar sesión y no llama a token()', () async {
    final store = _MemoryTokenStore();
    final fakeAuth = _FakeFlutterAppAuth(
      onToken: (_) async => throw StateError('no debería llamarse'),
    );
    final session = AppAuthSession(
      config: AppConfig(),
      appAuth: fakeAuth,
      tokenStore: store,
    );
    await store.write('cubip.oidc.access', _fakeJwt('user-a'));
    await store.write('cubip.oidc.refresh', 'rt-1');

    await session.restore();

    expect(session.isLoggedIn, isFalse);
    expect(fakeAuth.tokenCalls, 0);
    expect(store.values, isEmpty);
    expect(session.sessionMessage, sessionExpiredNotice);
  });

  test('cambiar API, Keycloak, realm o issuer cierra la sesión antes de aplicar el valor', () async {
    final now = DateTime.utc(2026, 12, 2, 12, 0, 0);
    final store = _MemoryTokenStore();
    final config = AppConfig();
    final fakeAuth = _FakeFlutterAppAuth(
      onAuthorize: (_) async => AuthorizationTokenResponse(
        _fakeJwt('user-a'),
        'rt-new',
        now.add(const Duration(minutes: 10)),
        'id-new',
        'Bearer',
        const ['openid'],
        null,
        null,
      ),
    );
    final session = AppAuthSession(
      clock: () => now,
      config: config,
      appAuth: fakeAuth,
      tokenStore: store,
    );
    await store.write('cubip.oidc.access', _fakeJwt('user-a'));
    await store.write('cubip.oidc.refresh', 'rt-1');
    await store.write('cubip.oidc.id_token', 'id-1');
    await store.write(AppAuthSession.tokenIssuerKey, config.trimmedIssuer);
    await session.restore();
    final controller = AppController(
      auth: session,
      config: config,
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
    );
    addTearDown(controller.dispose);

    await controller.setApiBaseUrl('https://evil.example');
    expect(controller.isLoggedIn, isFalse);
    expect(store.values, isEmpty);
    expect(fakeAuth.tokenCalls, 0);
    expect(config.trimmedApiBase, 'https://evil.example');
    expect(fakeAuth.endSessionCalls, 1);
    expect(fakeAuth.lastEndSessionRequest?.issuer, 'https://auth.cubip.app/realms/wms-realm');

    await session.login();
    expect(store.values, isNotEmpty);
    await controller.setKeycloakUrl('https://auth.evil.example');
    expect(controller.isLoggedIn, isFalse);
    expect(store.values, isEmpty);
    expect(config.keycloakUrl, 'https://auth.evil.example');

    await session.login();
    await controller.setRealm('otro');
    expect(controller.isLoggedIn, isFalse);
    expect(config.realm, 'otro');

    await session.login();
    await controller.setIssuer('https://issuer.evil.example/realms/otro');
    expect(controller.isLoggedIn, isFalse);
    expect(config.issuer, 'https://issuer.evil.example/realms/otro');

    await controller.setApiBaseUrl('https://evil.example');
    expect(controller.isLoggedIn, isFalse);
  });

  test('cambiar la API sin sesión activa borra el refresh token y no llama a la red', () async {
    final store = _MemoryTokenStore();
    final config = AppConfig();
    final fakeAuth = _FakeFlutterAppAuth(
      onToken: (_) async => throw StateError('no debería llamarse'),
    );
    final session = AppAuthSession(
      config: config,
      appAuth: fakeAuth,
      tokenStore: store,
    );
    await store.write('cubip.oidc.refresh', 'rt-dormant');
    await store.write(AppAuthSession.tokenIssuerKey, config.trimmedIssuer);
    expect(session.isLoggedIn, isFalse);
    final controller = AppController(
      auth: session,
      config: config,
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
    );
    addTearDown(controller.dispose);

    await controller.setApiBaseUrl('https://evil.example');

    expect(store.values, isEmpty);
    expect(fakeAuth.tokenCalls, 0);
    expect(fakeAuth.endSessionCalls, 0);
    expect(config.trimmedApiBase, 'https://evil.example');
  });
}