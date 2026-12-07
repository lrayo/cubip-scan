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

  test('pulsar Registrar de nuevo tras timeout reutiliza la misma Idempotency-Key y evita doble envío', () async {
    final seenKeys = <String>[];
    final firstCompleter = Completer<http.Response>();
    var call = 0;
    final client = MockClient((req) async {
      seenKeys.add(req.headers['Idempotency-Key'] ?? '');
      call++;
      if (call == 1) {
        return firstCompleter.future;
      }
      return http.Response(
        jsonEncode({
          'receipt_id': 'rcpt-2',
          'movement_id': 'mov-2',
          'quantity': '1',
          'epcs_assigned': 1,
          'created_at': '2026-12-02T12:00:00Z',
        }),
        200,
        headers: {'Idempotent-Replay': 'true'},
      );
    });

    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true, demo: false, userId: 'op-1'),
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
      receipts: HttpInventoryReceiptRepository(
        config: AppConfig(apiBaseUrl: 'https://api.cubip.app'),
        tokenProvider: () async => 'tok-1',
        client: client,
      ),
    );
    addTearDown(controller.dispose);
    controller.selectWarehouse(wh);
    controller.selectLocation(loc);
    controller.selectProduct(prod);
    controller.store.add(
      TagRead(
        epc: 'E280117000000099',
        rssi: -40,
        antenna: 1,
        timestamp: DateTime.utc(2026, 12, 2),
      ),
    );

    // Doble pulsación simultánea: la segunda llamada retorna false sin disparar segundo HTTP
    final f1 = controller.registerScannedReceipt();
    final f2 = controller.registerScannedReceipt();
    expect(await f2, isFalse);
    await Future<void>.delayed(Duration.zero);
    expect(call, 1);

    // El primer intento vence por timeout → queda 1 pendiente
    firstCompleter.completeError(TimeoutException('timed out'));
    expect(await f1, isFalse);
    expect(controller.pendingReceipts.length, 1);

    // Usuario vuelve a pulsar el botón principal «Registrar»: reutiliza la misma clave y no crea segundo pendiente
    final ok = await controller.registerScannedReceipt();
    expect(ok, isTrue);
    expect(seenKeys.length, 2);
    expect(seenKeys[0], seenKeys[1]);
    expect(controller.pendingReceipts, isEmpty);
  });

  test('bloquea registerScannedReceipt mientras lookupEpcs sigue en vuelo (ventana de carrera)', () async {
    final rfid = _StreamRfidClient();
    final lookupGate = Completer<Map<String, EpcAssignment>>();
    final repo = _SlowLookupReceiptRepo(lookupGate);

    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true, demo: false, userId: 'op-1'),
      platformClient: rfid,
      demoClient: rfid,
      receipts: repo,
    );
    addTearDown(controller.dispose);
    controller.selectWarehouse(wh);
    controller.selectLocation(loc);
    controller.selectProduct(prod);
    controller.inventoryRunning = true;

    rfid.emit(
      TagRead(
        epc: 'E280888800000001',
        rssi: -41,
        antenna: 1,
        timestamp: DateTime.utc(2026, 12, 2),
      ),
    );
    await Future<void>.delayed(Duration.zero);

    // Mientras lookupEpcs está en vuelo, hasPendingLookupEpcs es true y no deja registrar
    expect(controller.hasPendingLookupEpcs, isTrue);
    final blocked = await controller.registerScannedReceipt();
    expect(blocked, isFalse);
    expect(repo.recorded, isEmpty);

    // Cuando lookupEpcs termina como desconocida, ya permite registrar
    lookupGate.complete(const {});
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(controller.hasPendingLookupEpcs, isFalse);
    final ok = await controller.registerScannedReceipt();
    expect(ok, isTrue);
    expect(repo.recorded.length, 1);
  });

  test('un lookup duplicado no habilita Registrar mientras otro lookup del EPC sigue en vuelo', () async {
    final rfid = _StreamRfidClient();
    final firstLookup = Completer<Map<String, EpcAssignment>>();
    final secondLookup = Completer<Map<String, EpcAssignment>>();
    final repo = _TwoLookupReceiptRepo([firstLookup, secondLookup]);
    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true, demo: false, userId: 'op-1'),
      platformClient: rfid,
      demoClient: rfid,
      receipts: repo,
    );
    addTearDown(controller.dispose);
    controller.selectWarehouse(wh);
    controller.selectLocation(loc);
    controller.selectProduct(prod);
    controller.setReceiptCountMode(ReceiptCountMode.multiple);
    controller.inventoryRunning = true;

    TagRead read() => TagRead(
          epc: 'E280888800000002',
          rssi: -41,
          antenna: 1,
          timestamp: DateTime.utc(2026, 12, 2),
        );
    rfid.emit(read());
    rfid.emit(read());
    await Future<void>.delayed(Duration.zero);
    expect(repo.lookupCount, 2);
    expect(controller.hasPendingLookupEpcs, isTrue);

    firstLookup.complete(const {});
    await Future<void>.delayed(Duration.zero);
    expect(controller.hasPendingLookupEpcs, isTrue);
    expect(await controller.registerScannedReceipt(), isFalse);
    expect(repo.recorded, isEmpty);

    secondLookup.complete(const {});
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(controller.hasPendingLookupEpcs, isFalse);
    expect(await controller.registerScannedReceipt(), isTrue);
    expect(repo.recorded, hasLength(1));
  });

  test('si falla guardar el PendingReceipt no envía y permite reintentar', () async {
    final store = _FailingPendingReceiptStore();
    final repo = FakeInventoryReceiptRepository();
    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true, demo: false, userId: 'op-1'),
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
      receipts: repo,
      pendingReceiptsStore: store,
    );
    addTearDown(controller.dispose);
    controller.selectWarehouse(wh);
    controller.selectLocation(loc);
    controller.selectProduct(prod);
    controller.store.add(TagRead(
      epc: 'E280888800000003',
      rssi: -41,
      antenna: 1,
      timestamp: DateTime.utc(2026, 12, 2),
    ));

    expect(await controller.registerScannedReceipt(), isFalse);
    expect(repo.recorded, isEmpty);
    expect(controller.pendingReceipts, isEmpty);
    expect(controller.submittingReceipt, isFalse);
    expect(controller.receiptError, contains('No se pudo guardar'));

    store.failSave = false;
    expect(await controller.registerScannedReceipt(), isTrue);
    expect(store.savedKeys, hasLength(1));
    expect(repo.recorded.single['idempotency_key'],
        store.savedKeys.single);
  });

  test('FilePendingReceiptStore no permite POST sin persistir la clave y conserva la misma clave al reintentar', () async {
    final dir = await Directory.systemTemp.createTemp('cubip_pending_write_retry_');
    addTearDown(() => dir.delete(recursive: true));
    final blocker = File('${dir.path}/blocked-parent');
    await blocker.writeAsString('file blocks directory creation');
    final pendingFile = File('${blocker.path}/pending_receipts.json');
    final store = _RecordingFilePendingReceiptStore(pendingFile);
    final repo = _DiskCheckingReceiptRepo(pendingFile);
    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true, demo: false, userId: 'op-1'),
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
      receipts: repo,
      pendingReceiptsStore: store,
    );
    addTearDown(controller.dispose);
    controller.selectWarehouse(wh);
    controller.selectLocation(loc);
    controller.selectProduct(prod);
    controller.store.add(TagRead(
      epc: 'E280888800000004',
      rssi: -41,
      antenna: 1,
      timestamp: DateTime.utc(2026, 12, 2),
    ));

    expect(await controller.registerScannedReceipt(), isFalse);
    expect(controller.receiptError, contains('No se pudo guardar'));
    expect(controller.submittingReceipt, isFalse);
    expect(repo.recorded, isEmpty);

    // El destino sigue fallando: una entrada retenida en memoria no autoriza el POST.
    final retryWhileBlocked = await controller.registerScannedReceipt();
    expect(retryWhileBlocked, isFalse);
    expect(repo.recorded, isEmpty);
    expect(store.attemptedKeys, hasLength(2));
    expect(store.attemptedKeys[0], store.attemptedKeys[1]);

    // Restablece el destino: el siguiente intento debe guardar esa misma clave antes del POST.
    await blocker.delete();
    await Directory(blocker.path).create();
    expect(await controller.registerScannedReceipt(), isTrue);
    expect(store.attemptedKeys, hasLength(3));
    expect(store.attemptedKeys[0], store.attemptedKeys[2]);
    expect(repo.recorded, hasLength(1));
    expect(repo.postedKeys, [store.attemptedKeys.first]);
    expect(repo.postedWithoutDurableKey, isFalse);
  });

  test('FilePendingReceiptStore persiste en disco, recarga tras reinicio y aísla por usuario', () async {
    final dir = await Directory.systemTemp.createTemp('cubip_pending_test_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/pending_receipts.json');

    final store1 = FilePendingReceiptStore(file);
    final itemA = PendingReceipt(
      idempotencyKey: 'key-a-1',
      userId: 'user-a',
      warehouseId: 'wh-1',
      locationId: 'loc-1',
      locationCode: 'A01',
      productId: 'prod-1',
      productSku: 'CAJA',
      productName: 'Caja',
      quantity: 2,
      epcs: const ['E2800001', 'E2800002'],
      createdAt: DateTime.utc(2026, 12, 2, 12, 0),
      lastError: 'Sin conexión',
    );
    await store1.save(itemA);

    // Nueva instancia simulando reinicio de la app
    final store2 = FilePendingReceiptStore(file);
    final loadedA = await store2.listForUser('user-a');
    expect(loadedA.length, 1);
    expect(loadedA.single.idempotencyKey, 'key-a-1');
    expect(loadedA.single.epcs, ['E2800001', 'E2800002']);
    expect(loadedA.single.lastError, 'Sin conexión');
    expect(await store2.listForUser('user-b'), isEmpty);

    await store2.remove('key-a-1');
    final store3 = FilePendingReceiptStore(file);
    expect(await store3.listForUser('user-a'), isEmpty);
  });
}

class _SlowLookupReceiptRepo extends FakeInventoryReceiptRepository {
  _SlowLookupReceiptRepo(this._gate);
  final Completer<Map<String, EpcAssignment>> _gate;

  @override
  Future<Map<String, EpcAssignment>> lookupEpcs(List<String> epcs) => _gate.future;
}

class _TwoLookupReceiptRepo extends FakeInventoryReceiptRepository {
  _TwoLookupReceiptRepo(this._gates);
  final List<Completer<Map<String, EpcAssignment>>> _gates;
  int lookupCount = 0;

  @override
  Future<Map<String, EpcAssignment>> lookupEpcs(List<String> epcs) =>
      _gates[lookupCount++].future;
}

class _FailingPendingReceiptStore implements PendingReceiptStore {
  bool failSave = true;
  final List<PendingReceipt> saved = [];
  final List<String> savedKeys = [];

  @override
  Future<List<PendingReceipt>> listForUser(String userId) async =>
      saved.where((item) => item.userId == userId).toList();

  @override
  Future<void> save(PendingReceipt receipt) async {
    if (failSave) throw const FileSystemException('disk full');
    saved.removeWhere((item) => item.idempotencyKey == receipt.idempotencyKey);
    saved.add(receipt);
    savedKeys.add(receipt.idempotencyKey);
  }

  @override
  Future<void> remove(String idempotencyKey) async {
    saved.removeWhere((item) => item.idempotencyKey == idempotencyKey);
  }
}

class _RecordingFilePendingReceiptStore extends FilePendingReceiptStore {
  _RecordingFilePendingReceiptStore(super.file);
  final List<String> attemptedKeys = [];

  @override
  Future<void> save(PendingReceipt receipt) {
    attemptedKeys.add(receipt.idempotencyKey);
    return super.save(receipt);
  }
}

class _DiskCheckingReceiptRepo extends FakeInventoryReceiptRepository {
  _DiskCheckingReceiptRepo(this.file);
  final File file;
  final List<String?> postedKeys = [];
  bool postedWithoutDurableKey = false;

  @override
  Future<ReceiptResult> recordReceipt({
    required String warehouseId,
    required String targetLocationId,
    required String productId,
    required int quantity,
    required List<String> epcs,
    String? idempotencyKey,
    String? readerCode,
    String? notes,
    List<String>? overlapAck,
    String? overlapReason,
  }) async {
    postedKeys.add(idempotencyKey);
    if (await file.exists()) {
      final rows = jsonDecode(await file.readAsString()) as List;
      postedWithoutDurableKey = !rows.any(
        (row) => row is Map && row['idempotency_key'] == idempotencyKey,
      );
    } else {
      postedWithoutDurableKey = true;
    }
    return super.recordReceipt(
      warehouseId: warehouseId,
      targetLocationId: targetLocationId,
      productId: productId,
      quantity: quantity,
      epcs: epcs,
      idempotencyKey: idempotencyKey,
      readerCode: readerCode,
      notes: notes,
      overlapAck: overlapAck,
      overlapReason: overlapReason,
    );
  }
}
