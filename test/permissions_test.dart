import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cubip_scan/auth/auth_session.dart';
import 'package:cubip_scan/auth/permissions.dart';
import 'package:cubip_scan/config/app_config.dart';
import 'package:cubip_scan/models/tag_read.dart';
import 'package:cubip_scan/net/api_error.dart';
import 'package:cubip_scan/rfid/demo_rfid_client.dart';
import 'package:cubip_scan/screens/inventory_screen.dart';
import 'package:cubip_scan/sink/fake_reads_sink.dart';
import 'package:cubip_scan/state/app_controller.dart';
import 'package:cubip_scan/theme/cubip_theme.dart';
import 'package:cubip_scan/warehouse/warehouse.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

class _StreamRfidClient extends DemoRfidClient {
  final StreamController<TagRead> _customReads = StreamController<TagRead>.broadcast();
  @override
  Stream<TagRead> get reads => _customReads.stream;
  void emit(TagRead read) => _customReads.add(read);
  @override
  void dispose() {
    _customReads.close();
    super.dispose();
  }
}

Widget _wrap(Widget child) => MaterialApp(
      theme: CubipTheme.dark,
      home: child,
    );

void main() {
  const whA = Warehouse(id: 'wh-a', code: 'BOD-A', name: 'Bodega A');
  const whB = Warehouse(id: 'wh-b', code: 'BOD-B', name: 'Bodega B');

  test('HttpPermissionsRepository parsea warehouse_permissions y global_permissions y cachea por sub', () async {
    final cache = MemoryPermissionsCache();
    var offline = false;
    final client = MockClient((req) async {
      expect(req.url.path, HttpPermissionsRepository.path);
      expect(req.headers[AppConfig.clientVersionHeader], AppConfig.clientVersion);
      if (offline) throw const SocketException('offline');
      return http.Response(
        jsonEncode({
          'user': {'id': 'u1', 'sub': 'sub-op'},
          'is_tenant_admin': false,
          'all_warehouses': false,
          'global_permissions': <String>[],
          'warehouse_permissions': {
            'wh-a': ['inbound:receive', 'inventory:view'],
          },
          'permissions': ['inbound:receive', 'inventory:view'],
        }),
        200,
      );
    });

    String currentSub = 'sub-op';
    final repo = HttpPermissionsRepository(
      config: AppConfig(apiBaseUrl: 'https://api.cubip.app'),
      tokenProvider: () async => 'tok-op',
      userIdProvider: () async => currentSub,
      cache: cache,
      client: client,
    );

    final live = await repo.load();
    expect(live.fromCache, isFalse);
    expect(live.permissions.canReceiveIn('wh-a'), isTrue);
    expect(live.permissions.canReceiveIn('wh-b'), isFalse);
    expect(live.permissions.canCreateProduct(), isFalse);
    expect(live.permissions.canMoveIn('wh-a'), isFalse);

    // Sin red para el mismo sub → usa caché
    offline = true;
    final cached = await repo.load();
    expect(cached.fromCache, isTrue);
    expect(cached.permissions.canReceiveIn('wh-a'), isTrue);

    // Sin red para otro sub → nunca hereda caché del usuario anterior
    currentSub = 'sub-other';
    await expectLater(repo.load(), throwsA(isA<ApiError>()));
  });

  testWidgets('OPERATOR ve Ingresar en su bodega pero NO ve Crear artículo ni Mover', (tester) async {
    final auth = MemoryAuthSession(loggedIn: true, demo: false, userId: 'op-1');
    final permsRepo = FakePermissionsRepository(
      UserPermissions(
        userId: 'op-1',
        isTenantAdmin: false,
        allWarehouses: false,
        globalPermissions: const {},
        warehousePermissions: const {
          'wh-a': {'inbound:receive', 'inventory:view'},
        },
        fetchedAt: DateTime.utc(2026, 12, 2),
      ),
    );
    final controller = AppController(
      auth: auth,
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
      permissionsRepository: permsRepo,
    );
    addTearDown(controller.dispose);
    controller.selectWarehouse(whA);
    await controller.loadPermissions();
    controller.setScanMode(ScanScreenMode.receive);

    await tester.pumpWidget(_wrap(InventoryScreen(controller: controller)));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('scan-mode-receive')), findsOneWidget);
    expect(find.byKey(const Key('receipt-card')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('choose-or-create-product')), matching: find.text('Elegir')), findsOneWidget);
    expect(find.text('Elegir / Crear'), findsNothing);

    await tester.tap(find.byKey(const Key('choose-or-create-product')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-product-name')), findsNothing);
    expect(find.byKey(const Key('quick-product-submit')), findsNothing);
  });

  testWidgets('usuario con permiso en bodega A y no en B pierde Ingresar al cambiar a B (CA4)', (tester) async {
    final auth = MemoryAuthSession(loggedIn: true, demo: false, userId: 'wm-a');
    final permsRepo = FakePermissionsRepository(
      UserPermissions(
        userId: 'wm-a',
        isTenantAdmin: false,
        allWarehouses: false,
        globalPermissions: const {},
        warehousePermissions: const {
          'wh-a': {'inbound:receive', 'inventory:manage'},
        },
        fetchedAt: DateTime.utc(2026, 12, 2),
      ),
    );
    final controller = AppController(
      auth: auth,
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
      permissionsRepository: permsRepo,
    );
    addTearDown(controller.dispose);
    await controller.loadPermissions();
    controller.selectWarehouse(whA);
    controller.setScanMode(ScanScreenMode.receive);

    await tester.pumpWidget(_wrap(InventoryScreen(controller: controller)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('scan-mode-receive')), findsOneWidget);

    controller.selectWarehouse(whB);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('scan-mode-receive')), findsNothing);
    expect(find.byKey(const Key('receipt-card')), findsNothing);
    expect(controller.scanMode, ScanScreenMode.readOnly);
  });

  testWidgets('AUDITOR queda en solo consulta y sus lecturas no se encolan (CA3)', (tester) async {
    final auth = MemoryAuthSession(loggedIn: true, demo: false, userId: 'aud-1');
    final demoClient = _StreamRfidClient();
    final httpSink = FakeReadsSink(autoFlush: false);
    final permsRepo = FakePermissionsRepository(
      UserPermissions(
        userId: 'aud-1',
        isTenantAdmin: false,
        allWarehouses: true,
        globalPermissions: const {'inventory:view', 'audit:view'},
        warehousePermissions: const {},
        fetchedAt: DateTime.utc(2026, 12, 2),
      ),
    );
    final controller = AppController(
      auth: auth,
      platformClient: demoClient,
      demoClient: demoClient,
      httpSink: httpSink,
      permissionsRepository: permsRepo,
    );
    addTearDown(controller.dispose);
    controller.selectWarehouse(whA);
    await controller.loadPermissions();

    await tester.pumpWidget(_wrap(InventoryScreen(controller: controller)));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('scan-mode-receive')), findsNothing);
    expect(find.byKey(const Key('receipt-card')), findsNothing);
    expect(controller.canPublishReads, isFalse);

    controller.inventoryRunning = true;
    demoClient.emit(
      TagRead(
        epc: 'E280999900000001',
        rssi: -42,
        antenna: 1,
        timestamp: DateTime.utc(2026, 12, 2),
      ),
    );
    await tester.pump();
    expect(controller.store.uniqueCount, 1);
    expect(httpSink.pendingCount, 0);
  });

  testWidgets('si falla /iam/me sin caché queda en solo consulta con aviso y botón Reintentar (CA5)', (tester) async {
    final auth = MemoryAuthSession(loggedIn: true, demo: false, userId: 'op-2');
    final permsRepo = FakePermissionsRepository(
      UserPermissions.readOnly('op-2'),
      error: ApiError.network(),
    );
    final controller = AppController(
      auth: auth,
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
      permissionsRepository: permsRepo,
    );
    addTearDown(controller.dispose);
    controller.selectWarehouse(whA);
    await controller.loadPermissions();

    await tester.pumpWidget(_wrap(InventoryScreen(controller: controller)));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('permissions-error-banner')), findsOneWidget);
    expect(find.byKey(const Key('retry-permissions')), findsOneWidget);
    expect(find.byKey(const Key('scan-mode-receive')), findsNothing);

    // Al recuperarse la red y pulsar Reintentar, aparecen sus acciones
    permsRepo.error = null;
    permsRepo.permissions = UserPermissions(
      userId: 'op-2',
      isTenantAdmin: false,
      allWarehouses: false,
      globalPermissions: const {},
      warehousePermissions: const {'wh-a': {'inbound:receive'}},
      fetchedAt: DateTime.utc(2026, 12, 2),
    );
    await tester.tap(find.byKey(const Key('retry-permissions')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('permissions-error-banner')), findsNothing);
    expect(find.byKey(const Key('scan-mode-receive')), findsOneWidget);
  });

  test('al cambiar de usuario no hereda permisos del anterior (CA6)', () async {
    final auth = MemoryAuthSession(loggedIn: true, demo: false, userId: 'admin-1');
    final permsRepo = FakePermissionsRepository(
      UserPermissions.allowAll(userId: 'admin-1'),
    );
    final controller = AppController(
      auth: auth,
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
      permissionsRepository: permsRepo,
    );
    addTearDown(controller.dispose);
    controller.selectWarehouse(whA);
    await controller.loadPermissions();
    expect(controller.canCreateProduct, isTrue);
    expect(controller.canReceiveInSelectedWarehouse, isTrue);

    await controller.logout();
    expect(controller.permissions, isNull);
    expect(controller.canCreateProduct, isFalse);
    expect(controller.canReceiveInSelectedWarehouse, isFalse);
  });

  test('canPublishReadsIn comprueba rfid:reads:write por bodega y logout borra caché de permisos en disco', () async {
    final perms = UserPermissions(
      userId: 'op-rw',
      isTenantAdmin: false,
      allWarehouses: false,
      globalPermissions: const {},
      warehousePermissions: const {
        'wh-a': {'rfid:reads:write', 'inbound:receive'},
        'wh-b': {'inbound:receive'},
      },
      fetchedAt: DateTime.utc(2026, 12, 2),
    );
    expect(perms.canPublishReadsIn('wh-a'), isTrue);
    expect(perms.canPublishReadsIn('wh-b'), isFalse);

    final dir = await Directory.systemTemp.createTemp('cubip_perms_cache_');
    addTearDown(() => dir.delete(recursive: true));
    final cache = FilePermissionsCache(dir);
    await cache.write('op-rw', perms);
    expect(await cache.read('op-rw'), isNotNull);

    final repo = HttpPermissionsRepository(
      config: AppConfig(apiBaseUrl: 'https://api.cubip.app'),
      tokenProvider: () async => 'tok',
      cache: cache,
    );
    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true, demo: false, userId: 'op-rw'),
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
      permissionsRepository: repo,
      initialPermissions: perms,
    );
    addTearDown(controller.dispose);

    await controller.logout();
    expect(await cache.read('op-rw'), isNull);
  });
}