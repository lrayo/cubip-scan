import 'dart:async';
import 'dart:convert';

import 'package:cubip_scan/auth/auth_session.dart';
import 'package:cubip_scan/catalog/catalog_api.dart';
import 'package:cubip_scan/config/app_config.dart';
import 'package:cubip_scan/inventory/pending_receipt.dart';
import 'package:cubip_scan/inventory/receipt_api.dart';
import 'package:cubip_scan/location/location.dart';
import 'package:cubip_scan/models/tag_read.dart';
import 'package:cubip_scan/net/api_error.dart';
import 'package:cubip_scan/rfid/demo_rfid_client.dart';
import 'package:cubip_scan/screens/inventory_screen.dart';
import 'package:cubip_scan/state/app_controller.dart';
import 'package:cubip_scan/theme/cubip_theme.dart';
import 'package:cubip_scan/warehouse/warehouse.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

const _wh = Warehouse(id: 'wh-1', code: 'BOG-01', name: 'Bogotá');
const _loc = Location(id: 'loc-1', warehouseId: 'wh-1', code: 'A01-01-01', name: 'A01');
const _prod = CatalogProduct(id: 'prod-1', sku: 'CAJA-01', name: 'Caja');

WebReceiptOverlap _row(String id, String number, DateTime at, {String name = 'Ana Ruiz'}) {
  return WebReceiptOverlap(
    movementId: id,
    movementNumber: number,
    quantity: '3',
    createdAt: at,
    performedByName: name,
  );
}

ApiError _overlapError({
  required bool canAcknowledge,
  required List<WebReceiptOverlap> overlaps,
}) {
  return ApiError(
    kind: ApiErrorKind.conflict,
    message: rfidReceiptOverlapMessage,
    statusCode: 409,
    code: 'RFID_RECEIPT_OVERLAP',
    canAcknowledge: canAcknowledge,
    overlaps: overlaps,
  );
}

class _QueueRepo extends FakeInventoryReceiptRepository {
  _QueueRepo(this.errors);
  final List<Object?> errors;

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
    if (errors.isNotEmpty) {
      final next = errors.removeAt(0);
      if (next != null) throw next;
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

Future<AppController> _controller(_QueueRepo repo, {bool demo = false}) async {
  final controller = AppController(
    auth: MemoryAuthSession(loggedIn: true, demo: demo, userId: 'op-1'),
    platformClient: DemoRfidClient(),
    demoClient: DemoRfidClient(),
    receipts: demo ? null : repo,
    demoReceipts: demo ? repo : null,
    pendingReceiptsStore: MemoryPendingReceiptStore(),
  );
  controller.demoMode = demo;
  controller.selectWarehouse(_wh);
  controller.selectLocation(_loc);
  controller.selectProduct(_prod);
  controller.store.add(
    TagRead(
      epc: 'E280117000000001',
      rssi: -40,
      antenna: 1,
      timestamp: DateTime.utc(2026, 12, 5),
    ),
  );
  return controller;
}

void main() {
  test('la cola no guarda el motivo ni los ids del solape', () {
    const raw = '''
{"idempotency_key":"k1","user_id":"op-1","warehouse_id":"wh-1","location_id":"loc-1","location_code":"A01","product_id":"prod-1","product_sku":"CAJA","product_name":"Caja","quantity":1,"epcs":["E1"],"created_at":"2026-12-05T15:04:00Z","overlap_ack":["mov-1"],"overlap_reason":"texto que no debe volver"}
''';
    final loaded = PendingReceipt.fromJson(jsonDecode(raw) as Map);
    expect(loaded.idempotencyKey, 'k1');
    expect(loaded.overlapAck, isNull);
    expect(loaded.overlapReason, isNull);
    final json = loaded.withOverlap(
      overlapAck: ['mov-1', 'mov-2'],
      overlapReason: 'es otra mercancía',
    ).toJson();
    expect(json.containsKey('overlap_ack'), isFalse);
    expect(json.containsKey('overlap_reason'), isFalse);
    expect(json['user_id'], 'op-1');
  });

  test('el cuerpo lleva el acuse solo cuando viene y no cambia la clave', () async {
    final seen = <Map<String, dynamic>>[];
    final keys = <String>[];
    final repo = HttpInventoryReceiptRepository(
      config: AppConfig(apiBaseUrl: 'https://api.cubip.app'),
      tokenProvider: () async => 'tok-1',
      client: MockClient((req) async {
        keys.add(req.headers['Idempotency-Key'] ?? '');
        seen.add(jsonDecode(req.body) as Map<String, dynamic>);
        return http.Response(
          jsonEncode({
            'receipt_id': 'rcpt-1',
            'movement_id': 'mov-1',
            'quantity': '1',
            'epcs_assigned': 1,
            'created_at': '2026-12-05T15:04:00Z',
          }),
          201,
        );
      }),
    );
    await repo.recordReceipt(
      warehouseId: 'wh-1',
      targetLocationId: 'loc-1',
      productId: 'prod-1',
      quantity: 1,
      epcs: const ['E1'],
      idempotencyKey: 'clave-1',
    );
    await repo.recordReceipt(
      warehouseId: 'wh-1',
      targetLocationId: 'loc-1',
      productId: 'prod-1',
      quantity: 1,
      epcs: const ['E1'],
      idempotencyKey: 'clave-1',
      overlapAck: const ['mov-a', 'mov-b'],
      overlapReason: '  es otra caja distinta  ',
    );
    expect(keys, ['clave-1', 'clave-1']);
    expect(seen.first.containsKey('overlap_ack'), isFalse);
    expect(seen.first.containsKey('overlap_reason'), isFalse);
    expect(seen.last['overlap_ack'], ['mov-a', 'mov-b']);
    expect(seen.last['overlap_reason'], 'es otra caja distinta');
  });

  test('409, confirmar y 201 reutilizan la clave y envían todos los movimientos', () async {
    final older = DateTime.utc(2026, 12, 4, 8);
    final newer = DateTime.utc(2026, 12, 5, 15, 4);
    final overlaps = [
      _row('mov-1', 'WEB-1', older),
      _row('mov-2', 'WEB-2', newer, name: ''),
      _row('mov-3', 'WEB-3', newer),
      _row('mov-4', 'WEB-4', newer),
      _row('mov-5', 'WEB-5', newer),
      _row('mov-6', 'WEB-6', newer),
    ];
    final repo = _QueueRepo([
      _overlapError(canAcknowledge: true, overlaps: overlaps),
    ]);
    final controller = await _controller(repo);
    addTearDown(controller.dispose);

    expect(await controller.registerScannedReceipt(), isFalse);
    expect(controller.pendingReceipts, isEmpty);
    expect(controller.store.entries, isNotEmpty);
    expect(controller.knownEpcs, isEmpty);
    expect(controller.receiptOverlap?.canAcknowledge, isTrue);
    expect(controller.receiptOverlap!.overlaps, hasLength(6));
    final key = controller.receiptOverlap!.pending.idempotencyKey;

    expect(await controller.confirmOverlap('corto'), isFalse);
    expect(repo.recorded, isEmpty);
    expect(controller.receiptError, rfidOverlapReasonInvalidMessage);

    expect(await controller.confirmOverlap('  es otra caja distinta  '), isTrue);
    expect(repo.recorded, hasLength(1));
    expect(repo.recorded.single['idempotency_key'], key);
    expect(repo.recorded.single['overlap_ack'], [
      'mov-1',
      'mov-2',
      'mov-3',
      'mov-4',
      'mov-5',
      'mov-6',
    ]);
    expect(repo.recorded.single['overlap_reason'], 'es otra caja distinta');
    expect(controller.receiptOverlap, isNull);
    expect(controller.pendingReceipts, isEmpty);
    expect(controller.knownEpcs, isNotEmpty);
  });

  test('un 409 nuevo sustituye la lista y no confirma solo', () async {
    final first = [_row('mov-1', 'WEB-1', DateTime.utc(2026, 12, 5, 10))];
    final second = [_row('mov-9', 'WEB-9', DateTime.utc(2026, 12, 5, 16))];
    final repo = _QueueRepo([
      _overlapError(canAcknowledge: true, overlaps: first),
      _overlapError(canAcknowledge: true, overlaps: second),
    ]);
    final controller = await _controller(repo);
    addTearDown(controller.dispose);

    await controller.registerScannedReceipt();
    final key = controller.receiptOverlap!.pending.idempotencyKey;
    expect(await controller.confirmOverlap('es otra caja distinta'), isFalse);
    expect(repo.recorded, isEmpty);
    expect(controller.receiptOverlap!.pending.idempotencyKey, key);
    expect(controller.receiptOverlap!.pending.overlapAck, isNull);
    expect(controller.receiptOverlap!.overlaps.single.movementId, 'mov-9');
    expect(controller.store.entries, isNotEmpty);
  });

  test('volver no registra y deja las etiquetas', () async {
    final repo = _QueueRepo([
      _overlapError(
        canAcknowledge: false,
        overlaps: [_row('mov-1', 'WEB-1', DateTime.utc(2026, 12, 5, 10))],
      ),
    ]);
    final controller = await _controller(repo);
    addTearDown(controller.dispose);

    await controller.registerScannedReceipt();
    expect(controller.receiptOverlap?.canAcknowledge, isFalse);
    expect(await controller.confirmOverlap('es otra caja distinta'), isFalse);
    controller.dismissOverlap();
    expect(controller.receiptOverlap, isNull);
    expect(controller.pendingReceipts, isEmpty);
    expect(repo.recorded, isEmpty);
    expect(controller.store.entries.single.epc, 'E280117000000001');
  });

  test('si la confirmación se cae, la cola no guarda el motivo y la pantalla lo pide otra vez', () async {
    final repo = _QueueRepo([
      _overlapError(
        canAcknowledge: true,
        overlaps: [_row('mov-1', 'WEB-1', DateTime.utc(2026, 12, 5, 10))],
      ),
      TimeoutException('request timed out'),
    ]);
    final controller = await _controller(repo);
    addTearDown(controller.dispose);

    await controller.registerScannedReceipt();
    final key = controller.receiptOverlap!.pending.idempotencyKey;
    expect(await controller.confirmOverlap('es otra caja distinta'), isFalse);
    expect(controller.receiptOverlap, isNotNull);
    expect(controller.receiptOverlap!.pending.overlapReason, isNull);
    expect(controller.pendingReceipts, hasLength(1));
    expect(controller.pendingReceipts.single.idempotencyKey, key);
    expect(controller.pendingReceipts.single.overlapAck, isNull);
    expect(controller.pendingReceipts.single.overlapReason, isNull);
    expect(await controller.retryPendingReceipt(key), isFalse);

    expect(await controller.confirmOverlap('es otra caja distinta'), isTrue);
    expect(repo.recorded.single['idempotency_key'], key);
    expect(repo.recorded.single['overlap_ack'], ['mov-1']);
    expect(repo.recorded.single['overlap_reason'], 'es otra caja distinta');
    expect(controller.pendingReceipts, isEmpty);
  });

  test('en demo el aviso no llama a la red al volver', () async {
    final repo = _QueueRepo([
      _overlapError(
        canAcknowledge: true,
        overlaps: [_row('mov-1', 'WEB-1', DateTime.utc(2026, 12, 5, 10))],
      ),
    ]);
    final controller = await _controller(repo, demo: true);
    addTearDown(controller.dispose);

    expect(await controller.registerScannedReceipt(), isFalse);
    expect(controller.pendingReceipts, isEmpty);
    expect(controller.receiptOverlap, isNotNull);
    controller.dismissOverlap();
    expect(repo.recorded, isEmpty);
    expect(controller.store.entries, isNotEmpty);
  });

  testWidgets('sin permiso no hay campo ni botón de confirmar', (tester) async {
    final notice = ReceiptOverlapNotice(
      pending: PendingReceipt(
        idempotencyKey: 'k1',
        userId: 'op-1',
        warehouseId: 'wh-1',
        locationId: 'loc-1',
        locationCode: 'A01',
        productId: 'prod-1',
        productSku: 'CAJA',
        productName: 'Caja',
        quantity: 1,
        epcs: const ['E1'],
        createdAt: DateTime.utc(2026, 12, 5),
      ),
      overlaps: [_row('mov-1', 'WEB-1', DateTime.utc(2026, 12, 5, 15, 4), name: '')],
      canAcknowledge: false,
    );
    var dismissed = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: CubipTheme.dark,
        home: Scaffold(
          body: ReceiptOverlapPanel(
            notice: notice,
            busy: false,
            onConfirm: (_) async => false,
            onDismiss: () => dismissed = true,
          ),
        ),
      ),
    );
    expect(find.text(rfidReceiptOverlapMessage), findsOneWidget);
    expect(find.textContaining('WEB-1'), findsOneWidget);
    expect(find.textContaining('Sin asignar'), findsOneWidget);
    expect(find.text('Llama a tu jefe de bodega'), findsOneWidget);
    expect(find.byKey(const Key('confirm-overlap')), findsNothing);
    expect(find.byKey(const Key('overlap-reason')), findsNothing);
    expect(find.textContaining('sub-'), findsNothing);
    await tester.tap(find.text('Volver'));
    expect(dismissed, isTrue);
  });

  testWidgets('con permiso el botón espera un motivo de 10 a 500', (tester) async {
    final overlaps = [
      for (var i = 0; i < 6; i++)
        _row('mov-$i', 'WEB-$i', DateTime.utc(2026, 12, 5, 15, i)),
    ];
    final notice = ReceiptOverlapNotice(
      pending: PendingReceipt(
        idempotencyKey: 'k1',
        userId: 'op-1',
        warehouseId: 'wh-1',
        locationId: 'loc-1',
        locationCode: 'A01',
        productId: 'prod-1',
        productSku: 'CAJA',
        productName: 'Caja',
        quantity: 1,
        epcs: const ['E1'],
        createdAt: DateTime.utc(2026, 12, 5),
      ),
      overlaps: overlaps,
      canAcknowledge: true,
    );
    String? sent;
    await tester.pumpWidget(
      MaterialApp(
        theme: CubipTheme.dark,
        home: Scaffold(
          body: ReceiptOverlapPanel(
            notice: notice,
            busy: false,
            onConfirm: (reason) async {
              sent = reason;
              return true;
            },
            onDismiss: () {},
          ),
        ),
      ),
    );
    expect(find.text('y 1 más'), findsOneWidget);
    expect(find.text('WEB-0'), findsNothing);
    final button = tester.widget<FilledButton>(find.byKey(const Key('confirm-overlap')));
    expect(button.onPressed, isNull);
    await tester.enterText(find.byKey(const Key('overlap-reason')), 'corto');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(find.byKey(const Key('confirm-overlap'))).onPressed,
      isNull,
    );
    await tester.enterText(find.byKey(const Key('overlap-reason')), 'es otra caja distinta');
    await tester.pump();
    await tester.tap(find.byKey(const Key('confirm-overlap')));
    await tester.pump();
    expect(sent, 'es otra caja distinta');
  });
}
