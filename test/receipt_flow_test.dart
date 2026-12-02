import 'package:cubip_scan/auth/auth_session.dart';
import 'package:cubip_scan/catalog/catalog_api.dart';
import 'package:cubip_scan/inventory/receipt_api.dart';
import 'package:cubip_scan/location/location.dart';
import 'package:cubip_scan/models/tag_read.dart';
import 'package:cubip_scan/rfid/demo_rfid_client.dart';
import 'package:cubip_scan/screens/inventory_screen.dart';
import 'package:cubip_scan/sink/api_problem.dart';
import 'package:cubip_scan/sink/fake_reads_sink.dart';
import 'package:cubip_scan/sink/http_reads_sink.dart';
import 'package:cubip_scan/sink/offline_queue.dart';
import 'package:cubip_scan/sink/queued_read.dart';
import 'package:cubip_scan/sink/reads_api.dart';
import 'package:cubip_scan/state/app_controller.dart';
import 'package:cubip_scan/theme/cubip_theme.dart';
import 'package:cubip_scan/warehouse/warehouse.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'app_state_test.dart' show FakeClient;

class _FakeReadsApi implements ReadsApi {
  int calls = 0;
  bool failWith404 = true;
  final List<List<QueuedRead>> posted = [];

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
    calls++;
    if (failWith404) {
      throw const HttpReadsException(
        404,
        problem: ApiProblem(status: 404, detail: 'Not found'),
      );
    }
    posted.add(batch);
  }
}

void main() {
  test('createQuickProduct + registerScannedReceipt envía movimiento RECEIPT con los 4 EPCs',
      () async {
    final receipts = FakeInventoryReceiptRepository();
    final catalog = FakeCatalogRepository();
    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true),
      demoClient: DemoRfidClient(),
      platformClient: DemoRfidClient(),
      catalog: catalog,
      receipts: receipts,
    );

    controller.selectedWarehouse = FakeWarehouseRepository.defaultWarehouses.first;
    controller.selectedLocation = const Location(
      id: 'loc-a01',
      warehouseId: FakeWarehouseRepository.bogotaId,
      code: 'A01-01-01',
      name: 'Rack 1',
    );

    final created = await controller.createQuickProduct(name: 'Caja');
    expect(created, isNotNull);
    expect(created!.sku, 'CAJA');
    expect(controller.selectedProduct?.id, created.id);

    for (var i = 1; i <= 4; i++) {
      controller.store.add(
        TagRead(
          epc: 'E28011700000020F10C0000$i',
          rssi: -45,
          antenna: 1,
          timestamp: DateTime.utc(2026, 11, 26, 15, i),
        ),
      );
    }

    final ok = await controller.registerScannedReceipt();
    expect(ok, isTrue);
    expect(receipts.recorded, hasLength(1));
    final payload = receipts.recorded.single;
    expect(payload['warehouse_id'], FakeWarehouseRepository.bogotaId);
    expect(payload['target_location_id'], 'loc-a01');
    expect(payload['product_id'], created.id);
    expect(payload['quantity'], 4);
    expect(payload['epcs'], hasLength(4));
    expect(controller.receiptMessage, contains('4 unid. de CAJA en A01-01-01'));

    controller.dispose();
  });

  test('HttpReadsSink.retryBlocked desbloquea lecturas fallidas y las envía', () async {
    final api = _FakeReadsApi();
    final queue = MemoryOfflineQueue();
    final sink = HttpReadsSink(
      api: api,
      queue: queue,
      tokenProvider: () async => 'token',
      warehouseIdProvider: () => FakeWarehouseRepository.bogotaId,
      readerIdProvider: () => 'LECTORRFIDUSBTECLADO',
    );

    await sink.publish(
      TagRead(
        epc: 'E28011700000020F10C00001',
        rssi: -50,
        antenna: 1,
        timestamp: DateTime.utc(2026, 11, 26, 15, 0),
      ),
    );
    expect(sink.pendingCount, 1);
    expect(sink.sentCount, 0);

    api.failWith404 = false;
    await sink.retryBlocked();
    expect(sink.pendingCount, 0);
    expect(sink.sentCount, 1);
    expect(api.posted.single.single.epc, 'E28011700000020F10C00001');
  });

  testWidgets('InventoryScreen en modo real muestra selector de artículo y botón de ingreso',
      (tester) async {
    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true),
      demoClient: DemoRfidClient(),
      platformClient: DemoRfidClient(),
    );
    addTearDown(controller.dispose);
    controller.selectedWarehouse = FakeWarehouseRepository.defaultWarehouses.first;
    controller.selectedLocation = const Location(
      id: 'loc-a01',
      warehouseId: FakeWarehouseRepository.bogotaId,
      code: 'A01-01-01',
      name: 'Rack 1',
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: CubipTheme.dark,
        home: InventoryScreen(controller: controller),
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('receipt-card')), findsOneWidget);
    expect(find.byKey(const Key('choose-or-create-product')), findsOneWidget);
    expect(find.byKey(const Key('register-receipt-button')), findsOneWidget);
    expect(find.byKey(const Key('count-mode-single')), findsOneWidget);
    expect(find.text('Solo 1'), findsOneWidget);
    expect(find.byKey(const Key('count-mode-multiple')), findsOneWidget);
    expect(find.byKey(const Key('qty-inc')), findsNothing);

    await tester.tap(find.byKey(const Key('count-mode-multiple')));
    await tester.pump();
    expect(find.byKey(const Key('qty-dec')), findsOneWidget);
    expect(find.byKey(const Key('qty-inc')), findsOneWidget);

    await tester.tap(find.byKey(const Key('qty-inc')));
    await tester.pump();
    expect(find.text('Registrar ingreso en cuadrante (2)'), findsOneWidget);
  });

  testWidgets('modo Solo 1 auto-detiene tras primera etiqueta y modo Varios permite quitar',
      (tester) async {
    final client = FakeClient();
    final receipts = FakeInventoryReceiptRepository();
    final catalog = FakeCatalogRepository();
    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true),
      demoClient: client,
      platformClient: client,
      catalog: catalog,
      receipts: receipts,
    );
    addTearDown(controller.dispose);

    controller.selectedWarehouse = FakeWarehouseRepository.defaultWarehouses.first;
    controller.selectedLocation = const Location(
      id: 'loc-a01',
      warehouseId: FakeWarehouseRepository.bogotaId,
      code: 'A01-01-01',
      name: 'Rack 1',
    );
    await controller.createQuickProduct(name: 'Caja');

    // Modo Solo 1: llegan 3 etiquetas en ráfaga, solo registra la 1ª y detiene inventario.
    await controller.startInventory();
    expect(controller.inventoryRunning, isTrue);
    for (var i = 1; i <= 3; i++) {
      client.readsCtrl.add(
        TagRead(
          epc: 'E2806A96000040214645660$i',
          rssi: -50,
          antenna: 1,
          timestamp: DateTime.utc(2026, 11, 26, 18, i),
        ),
      );
      await tester.pump();
    }
    expect(controller.inventoryRunning, isFalse);
    expect(controller.store.uniqueCount, 1);
    expect(controller.store.entries.single.epc, 'E2806A960000402146456601');
    expect(await controller.registerScannedReceipt(), isTrue);
    expect(receipts.recorded.last['quantity'], 1);

    // Modo Varios: lee continuo las 3 etiquetas, removeTag quita 1 y adjust ajusta.
    controller.clearInventory();
    controller.setReceiptCountMode(ReceiptCountMode.multiple);
    await controller.startInventory();
    for (var i = 1; i <= 3; i++) {
      client.readsCtrl.add(
        TagRead(
          epc: 'E2806A96000040214645660$i',
          rssi: -50,
          antenna: 1,
          timestamp: DateTime.utc(2026, 11, 26, 18, 10 + i),
        ),
      );
      await tester.pump();
    }
    expect(controller.inventoryRunning, isTrue);
    expect(controller.store.uniqueCount, 3);
    expect(controller.effectiveReceiptQuantity, 3);

    controller.removeTag('E2806A960000402146456602');
    expect(controller.store.uniqueCount, 2);
    expect(controller.effectiveReceiptQuantity, 2);

    controller.adjustReceiptQuantity(2);
    expect(controller.effectiveReceiptQuantity, 4);
    expect(await controller.registerScannedReceipt(), isTrue);
    expect(receipts.recorded.last['quantity'], 4);
  });

  testWidgets('botón Vaciar limpia las lecturas pendientes de la cola local',
      (tester) async {
    final httpSink = FakeReadsSink(autoFlush: false)..seed(pending: 3, sent: 1);
    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true),
      demoClient: DemoRfidClient(),
      platformClient: DemoRfidClient(),
      httpSink: httpSink,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: CubipTheme.dark,
        home: InventoryScreen(controller: controller),
      ),
    );
    await tester.pump();

    expect(find.text('Pendientes 3'), findsOneWidget);
    expect(find.byKey(const Key('clear-pending-reads')), findsOneWidget);

    await tester.tap(find.byKey(const Key('clear-pending-reads')));
    await tester.pumpAndSettle();

    expect(controller.pendingCount, 0);
    expect(find.text('Pendientes 0'), findsOneWidget);
    expect(find.byKey(const Key('clear-pending-reads')), findsNothing);
  });

  testWidgets('etiqueta existente en mismo cuadrante bloquea duplicado y en otro cuadrante pregunta mover',
      (tester) async {
    final client = FakeClient();
    final receipts = FakeInventoryReceiptRepository();
    final catalog = FakeCatalogRepository();
    const sameEpc = 'E2806A960000402146457001';
    const otherEpc = 'E2806A960000402146457002';

    receipts.seedAssignment(
      const EpcAssignment(
        epc: sameEpc,
        productId: 'prod-caja',
        productSku: 'CAJA-01',
        productName: 'Caja',
        locationId: 'loc-a02',
        locationCode: 'A01-01-02',
        warehouseId: FakeWarehouseRepository.bogotaId,
      ),
    );
    receipts.seedAssignment(
      const EpcAssignment(
        epc: otherEpc,
        productId: 'prod-caja',
        productSku: 'CAJA-01',
        productName: 'Caja',
        locationId: 'loc-a01',
        locationCode: 'A01-01-01',
        warehouseId: FakeWarehouseRepository.bogotaId,
      ),
    );

    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true),
      demoClient: client,
      platformClient: client,
      catalog: catalog,
      receipts: receipts,
    );
    addTearDown(controller.dispose);

    controller.selectedWarehouse = FakeWarehouseRepository.defaultWarehouses.first;
    controller.selectedLocation = const Location(
      id: 'loc-a02',
      warehouseId: FakeWarehouseRepository.bogotaId,
      code: 'A01-01-02',
      name: 'Rack 2',
    );
    await controller.createQuickProduct(name: 'Caja', sku: 'CAJA-01');

    await tester.pumpWidget(
      MaterialApp(
        theme: CubipTheme.dark,
        home: InventoryScreen(controller: controller),
      ),
    );
    await tester.pump();

    // 1. Etiqueta ya registrada en el mismo cuadrante (A01-01-02): bloquea duplicado.
    await controller.startInventory();
    client.readsCtrl.add(
      TagRead(
        epc: sameEpc,
        rssi: -48,
        antenna: 1,
        timestamp: DateTime.utc(2026, 11, 26, 19, 0),
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.receiptError, contains('ya está registrada en A01-01-02'));
    expect(await controller.registerScannedReceipt(), isFalse);
    expect(receipts.recorded, isEmpty);

    // 2. Etiqueta registrada en otro cuadrante (A01-01-01): muestra aviso y permite Mover aquí (TRANSFER).
    controller.clearInventory();
    await controller.startInventory();
    client.readsCtrl.add(
      TagRead(
        epc: otherEpc,
        rssi: -46,
        antenna: 1,
        timestamp: DateTime.utc(2026, 11, 26, 19, 1),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('move-tag-prompt')), findsOneWidget);
    expect(find.text('Etiqueta ya registrada en A01-01-01'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('confirm-move-tag')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm-move-tag')));
    await tester.pumpAndSettle();

    expect(receipts.transferred, hasLength(1));
    expect(receipts.transferred.single['source_location_id'], 'loc-a01');
    expect(receipts.transferred.single['target_location_id'], 'loc-a02');
    expect(receipts.transferred.single['quantity'], 1);
    expect(receipts.assignments[otherEpc]?.locationId, 'loc-a02');
    expect(find.byKey(const Key('move-tag-prompt')), findsNothing);
    expect(controller.store.uniqueCount, 0);

    // 3. Ignorar descarta la lectura sin trasladar.
    receipts.seedAssignment(
      const EpcAssignment(
        epc: otherEpc,
        productId: 'prod-caja',
        productSku: 'CAJA-01',
        productName: 'Caja',
        locationId: 'loc-a01',
        locationCode: 'A01-01-01',
        warehouseId: FakeWarehouseRepository.bogotaId,
      ),
    );
    await controller.startInventory();
    client.readsCtrl.add(
      TagRead(
        epc: otherEpc,
        rssi: -46,
        antenna: 1,
        timestamp: DateTime.utc(2026, 11, 26, 19, 2),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('ignore-move-tag')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('ignore-move-tag')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ignore-move-tag')));
    await tester.pumpAndSettle();
    expect(receipts.transferred, hasLength(1));
    expect(controller.store.uniqueCount, 0);
    expect(find.byKey(const Key('move-tag-prompt')), findsNothing);
  });

  testWidgets(
      'al leer etiqueta ya registrada sin cuadrante ni artículo previos auto-selecciona artículo y muestra ruta',
      (tester) async {
    final client = FakeClient();
    final receipts = FakeInventoryReceiptRepository();
    const epc = 'E2806A960000402146458001';
    receipts.seedAssignment(
      const EpcAssignment(
        epc: epc,
        productId: 'prod-caja',
        productSku: 'CAJA-01',
        productName: 'Caja',
        locationId: 'loc-a01',
        locationCode: 'A01-01-01',
        locationName: 'Rack 1',
        warehouseId: FakeWarehouseRepository.bogotaId,
      ),
    );

    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true),
      demoClient: client,
      platformClient: client,
      receipts: receipts,
    );
    addTearDown(controller.dispose);
    controller.selectedWarehouse = FakeWarehouseRepository.defaultWarehouses.first;

    await tester.pumpWidget(
      MaterialApp(
        theme: CubipTheme.dark,
        home: InventoryScreen(controller: controller),
      ),
    );
    await tester.pump();

    expect(controller.selectedProduct, isNull);
    expect(controller.selectedLocation, isNull);

    await controller.startInventory();
    client.readsCtrl.add(
      TagRead(
        epc: epc,
        rssi: -45,
        antenna: 1,
        timestamp: DateTime.utc(2026, 11, 26, 19, 30),
      ),
    );
    await tester.pumpAndSettle();

    expect(controller.selectedProduct?.id, 'prod-caja');
    expect(find.text('Artículo: Caja (CAJA-01)'), findsWidgets);
    expect(find.byKey(const Key('known-tag-info')), findsOneWidget);
    expect(find.text('Ubicación / Ruta: A01-01-01 · Rack 1'), findsOneWidget);

    await tester.tap(find.byKey(const Key('use-known-location')));
    await tester.pumpAndSettle();

    expect(controller.selectedLocation?.id, 'loc-a01');
    expect(find.text('Ubicación actual: A01-01-01'), findsOneWidget);
  });

  testWidgets(
      'modo Solo lectura soporta Solo 1 y Varios sin repetir etiqueta y muestra ubicación web',
      (tester) async {
    final client = FakeClient();
    final receipts = FakeInventoryReceiptRepository();
    const registeredEpc = 'E2806A960000402146459001';
    const unknownEpc = 'E2806A960000402146459099';
    receipts.seedAssignment(
      const EpcAssignment(
        epc: registeredEpc,
        productId: 'prod-caja',
        productSku: 'CAJA-01',
        productName: 'Caja',
        locationId: 'loc-a01',
        locationCode: 'A01-01-01',
        locationName: 'Rack 1',
        warehouseId: FakeWarehouseRepository.bogotaId,
      ),
    );

    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true),
      demoClient: client,
      platformClient: client,
      receipts: receipts,
    );
    addTearDown(controller.dispose);
    controller.selectedWarehouse = FakeWarehouseRepository.defaultWarehouses.first;

    await tester.pumpWidget(
      MaterialApp(
        theme: CubipTheme.dark,
        home: InventoryScreen(controller: controller),
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('scan-mode-readonly')), findsOneWidget);
    expect(find.byKey(const Key('receipt-card')), findsOneWidget);

    await tester.tap(find.byKey(const Key('scan-mode-readonly')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('receipt-card')), findsNothing);
    expect(find.byKey(const Key('location-bar')), findsNothing);
    expect(find.byKey(const Key('count-mode-single')), findsOneWidget);
    expect(find.byKey(const Key('count-mode-multiple')), findsOneWidget);

    // En Solo 1 (por defecto), lee 1 etiqueta, detiene la lectura y muestra su ruta web.
    await controller.startInventory();
    client.readsCtrl.add(
      TagRead(
        epc: registeredEpc,
        rssi: -42,
        antenna: 1,
        timestamp: DateTime.utc(2026, 11, 26, 20, 0),
      ),
    );
    await tester.pumpAndSettle();

    expect(controller.inventoryRunning, isFalse);
    expect(controller.store.uniqueCount, 1);
    expect(find.byKey(const Key('known-tag-info')), findsOneWidget);
    expect(find.text('Artículo: Caja (CAJA-01)'), findsOneWidget);
    expect(find.text('Ubicación / Ruta: A01-01-01 · Rack 1'), findsOneWidget);
    expect(find.byKey(const Key('use-known-location')), findsNothing);
    expect(find.text('Ubicación: A01-01-01 · Rack 1 (Caja / CAJA-01)'), findsOneWidget);

    // En Varios, continúa leyendo múltiples etiquetas sin repetir la misma EPC.
    await tester.tap(find.byKey(const Key('count-mode-multiple')));
    await tester.pumpAndSettle();
    await controller.startInventory();

    client.readsCtrl.add(
      TagRead(
        epc: registeredEpc,
        rssi: -41,
        antenna: 1,
        timestamp: DateTime.utc(2026, 11, 26, 20, 1),
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.store.uniqueCount, 1);
    expect(controller.store.totalReads, 1);
    expect(controller.inventoryRunning, isTrue);

    client.readsCtrl.add(
      TagRead(
        epc: unknownEpc,
        rssi: -44,
        antenna: 1,
        timestamp: DateTime.utc(2026, 11, 26, 20, 2),
      ),
    );
    await tester.pumpAndSettle();

    expect(controller.inventoryRunning, isTrue);
    expect(controller.store.uniqueCount, 2);
    expect(controller.store.totalReads, 2);
    expect(find.byKey(const Key('unknown-tag-info')), findsOneWidget);
    expect(find.text('Sin registrar en la web'), findsOneWidget);
    expect(
      find.text('El código $unknownEpc aún no está asignado en el sistema.'),
      findsOneWidget,
    );
  });
}
