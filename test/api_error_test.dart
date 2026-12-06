import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cubip_scan/catalog/catalog_api.dart';
import 'package:cubip_scan/config/app_config.dart';
import 'package:cubip_scan/models/tag_read.dart';
import 'package:cubip_scan/net/api_error.dart';
import 'package:cubip_scan/sink/http_reads_sink.dart';
import 'package:cubip_scan/sink/offline_queue.dart';
import 'package:cubip_scan/sink/queued_read.dart';
import 'package:cubip_scan/sink/reads_api.dart';
import 'package:cubip_scan/warehouse/warehouse.dart';
import 'package:cubip_scan/warehouse/warehouse_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('clasifica 403 con el nombre de la acción en español y sin texto en inglés', () {
    final resp = http.Response(
      jsonEncode({
        'status': 403,
        'title': 'Forbidden',
        'detail': 'missing permission inbound:receive for warehouse',
      }),
      403,
    );
    final err = ApiError.fromResponse(
      resp,
      action: 'registrar ingresos en esta bodega',
    );
    expect(err.kind, ApiErrorKind.forbidden);
    expect(err.message, 'Tu rol no permite registrar ingresos en esta bodega.');
    expect(err.message.toLowerCase(), isNot(contains('forbidden')));
    expect(err.message.toLowerCase(), isNot(contains('missing permission')));
  });

  test('clasifica 401 TENANT_GROUP_MISMATCH sin bucle ni refresh', () async {
    var refreshCalls = 0;
    final client = MockClient((req) async {
      expect(req.headers[AppConfig.clientVersionHeader], AppConfig.clientVersion);
      return http.Response(
        jsonEncode({
          'status': 401,
          'code': 'TENANT_GROUP_MISMATCH',
          'detail': 'user not in tenant group',
        }),
        401,
      );
    });

    final catalog = HttpCatalogRepository(
      config: AppConfig(apiBaseUrl: 'https://api.cubip.app'),
      tokenProvider: () async => 'tok-1',
      tokenRefresher: () async {
        refreshCalls++;
        return 'tok-2';
      },
      client: client,
    );

    await expectLater(
      catalog.listProducts(),
      throwsA(
        isA<ApiError>()
            .having((e) => e.kind, 'kind', ApiErrorKind.tenantMismatch)
            .having((e) => e.message, 'message', tenantGroupMismatchMessage),
      ),
    );
    expect(refreshCalls, 0);

    final warehouses = HttpWarehouseRepository(
      config: AppConfig(apiBaseUrl: 'https://api.cubip.app'),
      tokenProvider: () async => 'tok-1',
      tokenRefresher: () async {
        refreshCalls++;
        return 'tok-2';
      },
      cache: MemoryWarehouseListCache(),
      client: client,
    );

    await expectLater(
      warehouses.list(),
      throwsA(
        isA<WarehouseListException>()
            .having((e) => e.isTenantMismatch, 'isTenantMismatch', isTrue)
            .having((e) => e.canRetry, 'canRetry', isFalse)
            .having((e) => e.message, 'message', tenantGroupMismatchMessage),
      ),
    );
    expect(refreshCalls, 0);
  });

  test('clasifica 401 ordinario como sessionExpired', () {
    final resp = http.Response(
      jsonEncode({'status': 401, 'detail': 'token expired'}),
      401,
    );
    final err = ApiError.fromResponse(resp, action: 'consultar el catálogo');
    expect(err.kind, ApiErrorKind.sessionExpired);
    expect(err.message, 'Tu sesión venció. Vuelve a iniciar sesión.');
  });

  test('clasifica 409 por código: EPC_OTHER_WAREHOUSE, EPC_ALREADY_ACTIVE, IDEMPOTENCY_CONFLICT', () {
    final other = ApiError.fromResponse(
      http.Response(jsonEncode({'status': 409, 'code': 'EPC_OTHER_WAREHOUSE'}), 409),
      action: 'registrar ingresos en esta bodega',
    );
    expect(other.kind, ApiErrorKind.conflict);
    expect(other.message, contains('otra bodega'));

    final active = ApiError.fromResponse(
      http.Response(
        jsonEncode({
          'status': 409,
          'code': 'EPC_ALREADY_ACTIVE',
          'epcs': ['E2800001', 'E2800002'],
        }),
        409,
      ),
      action: 'registrar ingresos en esta bodega',
    );
    expect(active.kind, ApiErrorKind.conflict);
    expect(active.conflictingEpcs, ['E2800001', 'E2800002']);
    expect(active.message, contains('E2800001'));

    final idem = ApiError.fromResponse(
      http.Response(jsonEncode({'status': 409, 'code': 'IDEMPOTENCY_CONFLICT'}), 409),
      action: 'registrar ingresos en esta bodega',
    );
    expect(idem.kind, ApiErrorKind.conflict);
    expect(idem.message, contains('otros datos'));
    expect(
      other.message,
      'Una o más etiquetas pertenecen a otra bodega. Retíralas del lote e intenta de nuevo.',
    );
    expect(
      idem.message,
      'Esta operación ya fue registrada con otros datos. Inicia un nuevo registro.',
    );
  });

  test('409 RFID_RECEIPT_OVERLAP lee la lista y falla cerrado sin can_acknowledge', () {
    final withPermission = ApiError.fromResponse(
      http.Response(
        jsonEncode({
          'code': 'RFID_RECEIPT_OVERLAP',
          'can_acknowledge': true,
          'overlaps': [
            {
              'movement_id': 'mov-1',
              'movement_number': 'WEB-1',
              'quantity': 4,
              'created_at': '2026-12-05T15:04:00Z',
              'performed_by_name': 'Ana Ruiz',
              'performed_by': 'sub-secreto',
            },
          ],
        }),
        409,
      ),
      action: 'registrar ingresos en esta bodega',
    );
    expect(withPermission.message, rfidReceiptOverlapMessage);
    expect(withPermission.message, isNot(contains('conflicto con el estado actual')));
    expect(withPermission.canAcknowledge, isTrue);
    expect(withPermission.overlaps, hasLength(1));
    expect(withPermission.overlaps.single.movementId, 'mov-1');
    expect(withPermission.overlaps.single.movementNumber, 'WEB-1');
    expect(withPermission.overlaps.single.quantity, '4');
    expect(withPermission.overlaps.single.performedByName, 'Ana Ruiz');
    expect(withPermission.toString(), isNot(contains('sub-secreto')));

    final closed = ApiError.fromResponse(
      http.Response(
        jsonEncode({
          'code': 'RFID_RECEIPT_OVERLAP',
          'overlaps': [],
        }),
        409,
      ),
      action: 'registrar ingresos en esta bodega',
    );
    expect(closed.canAcknowledge, isFalse);
    expect(closed.overlaps, isEmpty);

    final missingList = ApiError.fromResponse(
      http.Response(jsonEncode({'code': 'RFID_RECEIPT_OVERLAP'}), 409),
      action: 'registrar ingresos en esta bodega',
    );
    expect(missingList.canAcknowledge, isFalse);
    expect(missingList.overlaps, isEmpty);
    expect(missingList.message, rfidReceiptOverlapMessage);
  });

  test('los códigos de acuse tienen mensaje propio y el 403 genérico no cambia', () {
    final forbidden = ApiError.fromResponse(
      http.Response(jsonEncode({'code': 'RFID_OVERLAP_ACK_FORBIDDEN'}), 403),
      action: 'registrar ingresos en esta bodega',
    );
    expect(forbidden.message, rfidOverlapAckForbiddenMessage);
    expect(forbidden.message, isNot(contains('Tu rol no permite')));

    final otherForbidden = ApiError.fromResponse(
      http.Response(jsonEncode({'code': 'WAREHOUSE_FORBIDDEN'}), 403),
      action: 'registrar ingresos en esta bodega',
    );
    expect(otherForbidden.message, 'Tu rol no permite registrar ingresos en esta bodega.');

    expect(
      ApiError.fromResponse(
        http.Response(jsonEncode({'code': 'RFID_OVERLAP_REASON_REQUIRED'}), 400),
        action: 'registrar ingresos en esta bodega',
      ).message,
      rfidOverlapReasonRequiredMessage,
    );
    expect(
      ApiError.fromResponse(
        http.Response(jsonEncode({'code': 'RFID_OVERLAP_REASON_INVALID'}), 400),
        action: 'registrar ingresos en esta bodega',
      ).message,
      rfidOverlapReasonInvalidMessage,
    );
    expect(
      ApiError.fromResponse(
        http.Response(jsonEncode({'code': 'RFID_OVERLAP_ACK_INVALID'}), 400),
        action: 'registrar ingresos en esta bodega',
      ).message,
      rfidOverlapAckInvalidMessage,
    );
    expect(
      ApiError.fromResponse(
        http.Response(jsonEncode({'code': 'OTHER'}), 400),
        action: 'registrar ingresos en esta bodega',
      ).message,
      'El servidor rechazó la solicitud. Revisa los datos e intenta de nuevo.',
    );
  });

  test('clasifica 422 del contrato de recepción en español', () {
    for (final code in const [
      'LOCATION_NOT_IN_WAREHOUSE',
      'QUANTITY_RULE',
      'PRODUCT_INACTIVE',
      'PRODUCT_TRACKING_UNSUPPORTED',
    ]) {
      final err = ApiError.fromResponse(
        http.Response(jsonEncode({'status': 422, 'code': code}), 422),
        action: 'registrar ingresos en esta bodega',
      );
      expect(err.kind, ApiErrorKind.rejected);
      expect(err.message, isNotEmpty);
      expect(err.message, isNot(contains(code)));
    }
  });

  test('distingue red/timeout de rechazado y captura JSON inválido sin exponer FormatException', () async {
    final netErr = ApiError.fromException(const SocketException('Failed host lookup'));
    expect(netErr.kind, ApiErrorKind.network);
    expect(netErr.message, isNot(contains('SocketException')));

    final timeoutErr = ApiError.fromException(TimeoutException('timed out'));
    expect(timeoutErr.kind, ApiErrorKind.network);
    expect(timeoutErr.message, contains('tardó demasiado'));
    expect(timeoutErr.message, isNot(contains('TimeoutException')));

    final badJsonClient = MockClient((_) async => http.Response('<html>502</html>', 200));
    final catalog = HttpCatalogRepository(
      config: AppConfig(apiBaseUrl: 'https://api.cubip.app'),
      tokenProvider: () async => 'tok-1',
      client: badJsonClient,
    );
    await expectLater(
      catalog.listProducts(),
      throwsA(
        isA<ApiError>()
            .having((e) => e.kind, 'kind', ApiErrorKind.rejected)
            .having((e) => e.message, 'message', isNot(contains('FormatException'))),
      ),
    );
  });

  test('HttpReadsSink: 401 -> refresh OK -> reintento 401 TENANT_GROUP_MISMATCH pausa con mensaje de empresa', () async {
    var calls = 0;
    final client = MockClient((_) async {
      calls++;
      if (calls == 1) {
        return http.Response(jsonEncode({'status': 401, 'detail': 'expired'}), 401);
      }
      return http.Response(
        jsonEncode({'status': 401, 'code': 'TENANT_GROUP_MISMATCH'}),
        401,
      );
    });
    final queue = MemoryOfflineQueue();
    final sink = HttpReadsSink(
      api: HttpReadsApi(config: AppConfig(apiBaseUrl: 'https://api.cubip.app'), client: client),
      queue: queue,
      tokenProvider: () async => 'tok-old',
      tokenRefresher: () async => 'tok-new',
      warehouseIdProvider: () => 'wh-1',
      readerIdProvider: () => 'reader-1',
      userIdProvider: () => 'user-a',
    );
    await sink.publish(
      TagRead(epc: 'E2800001', rssi: -45, antenna: 1, timestamp: DateTime.utc(2026, 12, 2)),
    );
    expect(calls, 2);
    expect(sink.isPaused, isTrue);
    expect(sink.lastError, tenantGroupMismatchMessage);
  });

  test('HttpReadsSink rechaza encolar sin usuario y FileOfflineQueue purga lecturas huérfanas al cargar', () async {
    final dir = await Directory.systemTemp.createTemp('cubip_queue_orphan_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/queue.json');
    await file.writeAsString(
      jsonEncode([
        QueuedRead(
          clientReadId: 'orphan-1',
          epc: 'E2800001',
          rssi: -40,
          antenna: 1,
          readAt: DateTime.utc(2026, 12, 2),
          warehouseId: 'wh-1',
        ).toJson(),
        QueuedRead(
          clientReadId: 'owned-1',
          epc: 'E2800002',
          rssi: -40,
          antenna: 1,
          readAt: DateTime.utc(2026, 12, 2),
          warehouseId: 'wh-1',
          userId: 'user-a',
        ).toJson(),
      ]),
    );

    final queue = FileOfflineQueue(file);
    await queue.load();
    expect(queue.length, 1);
    expect((await queue.pending(userId: 'user-a')).single.clientReadId, 'owned-1');

    final sinkNoUser = HttpReadsSink(
      api: HttpReadsApi(config: AppConfig(apiBaseUrl: 'https://api.cubip.app')),
      queue: MemoryOfflineQueue(),
      tokenProvider: () async => 'tok',
      warehouseIdProvider: () => 'wh-1',
      readerIdProvider: () => 'reader-1',
      userIdProvider: () => null,
    );
    await expectLater(
      sinkNoUser.publish(
        TagRead(epc: 'E2800003', rssi: -40, antenna: 1, timestamp: DateTime.utc(2026, 12, 2)),
      ),
      throwsStateError,
    );
  });
}