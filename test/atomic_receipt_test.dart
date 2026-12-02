import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cubip_scan/auth/auth_session.dart';
import 'package:cubip_scan/catalog/catalog_api.dart';
import 'package:cubip_scan/config/app_config.dart';
import 'package:cubip_scan/inventory/pending_receipt.dart';
import 'package:cubip_scan/inventory/receipt_api.dart';
import 'package:cubip_scan/location/location.dart';
import 'package:cubip_scan/models/tag_read.dart';
import 'package:cubip_scan/net/api_error.dart';
import 'package:cubip_scan/rfid/demo_rfid_client.dart';
import 'package:cubip_scan/state/app_controller.dart';
import 'package:cubip_scan/warehouse/warehouse.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _StreamRfidClient extends DemoRfidClient {
  final StreamController<TagRead> _reads = StreamController<TagRead>.broadcast();
  @override
  Stream<TagRead> get reads => _reads.stream;
  void emit(TagRead read) => _reads.add(read);
  @override
  void dispose() {
    _reads.close();
    super.dispose();
  }
}

void main() {
  const wh = Warehouse(id: 'wh-1', code: 'BOG-01', name: 'Bogotá');
  const loc = Location(id: 'loc-1', warehouseId: 'wh-1', code: 'A01-01-01', name: 'A01');
  const loc2 = Location(id: 'loc-2', warehouseId: 'wh-1', code: 'A01-01-02', name: 'A02');
  const prod = CatalogProduct(id: 'prod-1', sku: 'CAJA-01', name: 'Caja');

  test('replay tras timeout reutiliza la misma Idempotency-Key y confirma un solo ingreso', () async {
    final seenKeys = <String>[];
    var callCount = 0;
    final client = MockClient((req) async {
      expect(req.url.path, HttpInventoryReceiptRepository.receiptsPath);
      expect(req.headers[AppConfig.clientVersionHeader], AppConfig.clientVersion);
      final key = req.headers['Idempotency-Key'] ?? '';
      expect(key, isNotEmpty);
      seenKeys.add(key);
      callCount++;
      if (callCount == 1) {
        throw TimeoutException('request timed out');
      }
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      expect(body['warehouse_id'], 'wh-1');
      expect(body['location_id'], 'loc-1');
      expect(body['product_id'], 'prod-1');
      expect(body['quantity'], '1');
      expect(body['epcs'], ['E280117000000001']);
      return http.Response(
        jsonEncode({
          'receipt_id': 'rcpt-1',
          'movement_id': 'mov-1',
          'quantity': '1',
          'epcs_assigned': 1,
          'created_at': '2026-12-02T12:00:00Z',
        }),
        200,
        headers: {'Idempotent-Replay': 'true'},
      );
    });

    final pendingStore = MemoryPendingReceiptStore();
    final repo = HttpInventoryReceiptRepository(
      config: AppConfig(apiBaseUrl: 'https://api.cubip.app'),
      tokenProvider: () async => 'tok-1',
      client: client,
    );
    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true, demo: false, userId: 'op-1'),
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
      receipts: repo,
      pendingReceiptsStore: pendingStore,
    );
    addTearDown(controller.dispose);
    controller.selectWarehouse(wh);
    controller.selectLocation(loc);
    controller.selectProduct(prod);
    controller.store.add(
      TagRead(
        epc: 'E280117000000001',
        rssi: -40,
        antenna: 1,
        timestamp: DateTime.utc(2026, 12, 2),
      ),
    );

    // 1er intento: timeout → queda pendiente, NO marca knownEpcs (sin estado optimista)
    final ok1 = await controller.registerScannedReceipt();
    expect(ok1, isFalse);
    expect(controller.pendingReceipts.length, 1);
    expect(controller.knownEpcs, isEmpty);
    expect(controller.receiptError, contains('tardó demasiado'));

    // 2do intento (reintento): misma Idempotency-Key → 200 replay → confirmado
    final key = controller.pendingReceipts.single.idempotencyKey;
    final ok2 = await controller.retryPendingReceipt(key);
    expect(ok2, isTrue);
    expect(seenKeys.length, 2);
    expect(seenKeys[0], seenKeys[1]);
    expect(controller.pendingReceipts, isEmpty);
    expect(controller.knownEpcs['E280117000000001'], isNotNull);
    expect(controller.receiptMessage, contains('ya estaba registrado'));
  });

  test('cada 409 y 422 del contrato devuelve mensaje en español y no marca asignado', () async {
    final cases = <({int status, String code, String expectedSubstring})>[
      (status: 409, code: 'EPC_OTHER_WAREHOUSE', expectedSubstring: 'otra bodega'),
      (status: 409, code: 'EPC_ALREADY_ACTIVE', expectedSubstring: 'E2800001'),
      (status: 409, code: 'IDEMPOTENCY_CONFLICT', expectedSubstring: 'otros datos'),
      (status: 422, code: 'LOCATION_NOT_IN_WAREHOUSE', expectedSubstring: 'no pertenece a esta bodega'),
      (status: 422, code: 'QUANTITY_RULE', expectedSubstring: 'cantidad'),
      (status: 422, code: 'PRODUCT_INACTIVE', expectedSubstring: 'inactivo'),
      (status: 422, code: 'PRODUCT_TRACKING_UNSUPPORTED', expectedSubstring: 'lote o serie'),
    ];

    for (final c in cases) {
      final client = MockClient((_) async => http.Response(
            jsonEncode({
              'status': c.status,
              'code': c.code,
              'detail': 'English technical error',
              if (c.code == 'EPC_ALREADY_ACTIVE') 'epcs': ['E2800001'],
            }),
            c.status,
          ));
      final repo = HttpInventoryReceiptRepository(
        config: AppConfig(apiBaseUrl: 'https://api.cubip.app'),
        tokenProvider: () async => 'tok-1',
        client: client,
      );
      final controller = AppController(
        auth: MemoryAuthSession(loggedIn: true, demo: false, userId: 'op-1'),
        platformClient: DemoRfidClient(),
        demoClient: DemoRfidClient(),
        receipts: repo,
      );
      controller.selectWarehouse(wh);
      controller.selectLocation(loc);
      controller.selectProduct(prod);
      controller.store.add(
        TagRead(
          epc: 'E2800001',
          rssi: -40,
          antenna: 1,
          timestamp: DateTime.utc(2026, 12, 2),
        ),
      );

      final ok = await controller.registerScannedReceipt();
      expect(ok, isFalse, reason: c.code);
      expect(controller.knownEpcs, isEmpty, reason: c.code);
      expect(controller.pendingReceipts, isEmpty, reason: c.code);
      expect(controller.receiptError!.toLowerCase(), contains(c.expectedSubstring.toLowerCase()), reason: c.code);
      expect(controller.receiptError, isNot(contains('English technical error')), reason: c.code);
      controller.dispose();
    }
  });

  test('lookup de EPC en tres estados: error de red bloquea el ingreso hasta reintentar (CA5)', () async {
    final rfid = _StreamRfidClient();
    final fakeReceipts = FakeInventoryReceiptRepository();
    fakeReceipts.nextLookupError = const SocketException('offline');

    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true, demo: false, userId: 'op-1'),
      platformClient: rfid,
      demoClient: rfid,
      receipts: fakeReceipts,
    );
    addTearDown(controller.dispose);
    controller.selectWarehouse(wh);
    controller.selectLocation(loc);
    controller.selectProduct(prod);
    controller.inventoryRunning = true;

    rfid.emit(
      TagRead(
        epc: 'E280777700000001',
        rssi: -42,
        antenna: 1,
        timestamp: DateTime.utc(2026, 12, 2),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Error de lookup: NO se trata como desconocida y bloquea el registro
    expect(controller.hasFailedLookupEpcs, isTrue);
    expect(controller.unregisteredEpcs, isEmpty);
    final blocked = await controller.registerScannedReceipt();
    expect(blocked, isFalse);
    expect(fakeReceipts.recorded, isEmpty);

    // Al reintentar el lookup con red recuperada, pasa a desconocida y permite registrar
    await controller.retryFailedLookups();
    expect(controller.hasFailedLookupEpcs, isFalse);
    expect(controller.unregisteredEpcs, contains('E280777700000001'));

    final ok = await controller.registerScannedReceipt();
    expect(ok, isTrue);
    expect(fakeReceipts.recorded.length, 1);
  });

  test('assignEpcs nunca silencia 404 ni SocketException y Mover no marca optimista si falla', () async {
    final client404 = MockClient((_) async => http.Response('{"status":404}', 404));
    final repo404 = HttpInventoryReceiptRepository(
      config: AppConfig(apiBaseUrl: 'https://api.cubip.app'),
      tokenProvider: () async => 'tok-1',
      client: client404,
    );
    await expectLater(
      repo404.assignEpcs(
        warehouseId: 'wh-1',
        locationId: 'loc-2',
        productId: 'prod-1',
        epcs: ['E2800001'],
      ),
      throwsA(isA<ApiError>().having((e) => e.statusCode, 'statusCode', 404)),
    );

    final clientNet = MockClient((_) async => throw const SocketException('offline'));
    final repoNet = HttpInventoryReceiptRepository(
      config: AppConfig(apiBaseUrl: 'https://api.cubip.app'),
      tokenProvider: () async => 'tok-1',
      client: clientNet,
    );
    await expectLater(
      repoNet.assignEpcs(
        warehouseId: 'wh-1',
        locationId: 'loc-2',
        productId: 'prod-1',
        epcs: ['E2800001'],
      ),
      throwsA(isA<ApiError>().having((e) => e.kind, 'kind', ApiErrorKind.network)),
    );

    // confirmMovePendingTag no actualiza knownEpcs si assignEpcs falla
    final fakeReceipts = FakeInventoryReceiptRepository()
      ..nextAssignError = ApiError.network();
    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true, demo: false, userId: 'wm-1'),
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
      receipts: fakeReceipts,
    );
    addTearDown(controller.dispose);
    controller.selectWarehouse(wh);
    controller.selectLocation(loc2);
    controller.pendingMovePrompt = const EpcAssignment(
      epc: 'E2800009',
      productId: 'prod-1',
      locationId: 'loc-1',
      warehouseId: 'wh-1',
    );
    final moved = await controller.confirmMovePendingTag();
    expect(moved, isFalse);
    expect(controller.knownEpcs['E2800009'], isNull);
    expect(controller.receiptError, contains('Sin conexión'));
  });
}