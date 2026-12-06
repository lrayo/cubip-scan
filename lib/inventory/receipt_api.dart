import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../config/app_config.dart';
import '../net/api_error.dart';

typedef ReceiptTokenProvider = Future<String?> Function();
typedef ReceiptTokenRefresher = Future<String?> Function();

class ReceiptException extends ApiError {
  const ReceiptException(
    String message, {
    super.statusCode = 0,
    super.kind = ApiErrorKind.rejected,
    super.code,
    super.action,
    super.conflictingEpcs = const [],
  }) : super(message: message);
}

class ReceiptResult {
  const ReceiptResult({
    required this.receiptId,
    required this.movementId,
    required this.quantity,
    required this.epcsAssigned,
    required this.createdAt,
    this.replayed = false,
  });

  final String receiptId;
  final String movementId;
  final String quantity;
  final int epcsAssigned;
  final DateTime createdAt;
  final bool replayed;

  factory ReceiptResult.fromJson(
    Map<Object?, Object?> json, {
    bool replayed = false,
  }) {
    return ReceiptResult(
      receiptId: '${json['receipt_id'] ?? ''}',
      movementId: '${json['movement_id'] ?? ''}',
      quantity: '${json['quantity'] ?? ''}',
      epcsAssigned: (json['epcs_assigned'] as num?)?.toInt() ?? 0,
      createdAt:
          DateTime.tryParse('${json['created_at']}') ?? DateTime.now().toUtc(),
      replayed: replayed,
    );
  }
}

class EpcAssignment {
  const EpcAssignment({
    required this.epc,
    this.productId,
    this.productSku = '',
    this.productName = '',
    this.locationId,
    this.locationCode = '',
    this.locationName = '',
    this.warehouseId,
    this.status = 'ACTIVE',
  });

  final String epc;
  final String? productId;
  final String productSku;
  final String productName;
  final String? locationId;
  final String locationCode;
  final String locationName;
  final String? warehouseId;
  final String status;

  factory EpcAssignment.fromJson(Map<String, dynamic> json) {
    return EpcAssignment(
      epc: (json['epc'] as String? ?? '').trim().toUpperCase(),
      productId: json['product_id'] as String?,
      productSku: json['product_sku'] as String? ?? '',
      productName: json['product_name'] as String? ?? '',
      locationId: json['location_id'] as String?,
      locationCode: json['location_code'] as String? ?? '',
      locationName: json['location_name'] as String? ?? '',
      warehouseId: json['warehouse_id'] as String?,
      status: json['status'] as String? ?? 'ACTIVE',
    );
  }
}

abstract class InventoryReceiptRepository {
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
  });

  /// Consulta EPCs en el servidor. Si la consulta falla (red, timeout, 4xx/5xx),
  /// DEBE lanzar [ApiError] para que la UI distinga error de «desconocido» (US-CS-05 CA5).
  Future<Map<String, EpcAssignment>> lookupEpcs(List<String> epcs);

  Future<void> assignEpcs({
    required String warehouseId,
    required String locationId,
    required String productId,
    required List<String> epcs,
  });

  Future<void> recordTransfer({
    required String warehouseId,
    String? targetWarehouseId,
    required String sourceLocationId,
    required String targetLocationId,
    required String productId,
    required int quantity,
    required List<String> epcs,
    String? idempotencyKey,
  });
}

class FakeInventoryReceiptRepository implements InventoryReceiptRepository {
  final List<Map<String, dynamic>> recorded = [];
  final List<Map<String, dynamic>> transferred = [];
  final Map<String, EpcAssignment> assignments = {};
  Object? nextLookupError;
  Object? nextReceiptError;
  Object? nextAssignError;

  void seedAssignment(EpcAssignment assignment) {
    assignments[assignment.epc.toUpperCase()] = assignment;
  }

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
    if (nextReceiptError != null) {
      final err = nextReceiptError!;
      nextReceiptError = null;
      throw err;
    }
    recorded.add({
      'warehouse_id': warehouseId,
      'target_location_id': targetLocationId,
      'product_id': productId,
      'quantity': quantity,
      'epcs': List<String>.from(epcs),
      'idempotency_key': idempotencyKey,
      'reader_code': ?readerCode,
      'notes': ?notes,
      'overlap_ack': ?overlapAck,
      'overlap_reason': ?overlapReason,
    });
    for (final raw in epcs) {
      final key = raw.trim().toUpperCase();
      assignments[key] = EpcAssignment(
        epc: key,
        productId: productId,
        locationId: targetLocationId,
        warehouseId: warehouseId,
        status: 'ACTIVE',
      );
    }
    return ReceiptResult(
      receiptId: 'fake-receipt-${recorded.length}',
      movementId: 'fake-mov-${recorded.length}',
      quantity: '$quantity',
      epcsAssigned: epcs.length,
      createdAt: DateTime.now().toUtc(),
    );
  }

  @override
  Future<Map<String, EpcAssignment>> lookupEpcs(List<String> epcs) async {
    if (nextLookupError != null) {
      final err = nextLookupError!;
      nextLookupError = null;
      throw err;
    }
    final result = <String, EpcAssignment>{};
    for (final raw in epcs) {
      final key = raw.trim().toUpperCase();
      final match = assignments[key];
      if (match != null) {
        result[key] = match;
      }
    }
    return result;
  }

  @override
  Future<void> assignEpcs({
    required String warehouseId,
    required String locationId,
    required String productId,
    required List<String> epcs,
  }) async {
    if (nextAssignError != null) {
      final err = nextAssignError!;
      nextAssignError = null;
      throw err;
    }
    for (final raw in epcs) {
      final key = raw.trim().toUpperCase();
      final prev = assignments[key];
      assignments[key] = EpcAssignment(
        epc: key,
        productId: productId,
        productSku: prev?.productSku ?? '',
        productName: prev?.productName ?? '',
        locationId: locationId,
        locationCode: prev?.locationCode ?? '',
        locationName: prev?.locationName ?? '',
        warehouseId: warehouseId,
        status: 'ACTIVE',
      );
    }
  }

  @override
  Future<void> recordTransfer({
    required String warehouseId,
    String? targetWarehouseId,
    required String sourceLocationId,
    required String targetLocationId,
    required String productId,
    required int quantity,
    required List<String> epcs,
    String? idempotencyKey,
  }) async {
    transferred.add({
      'warehouse_id': warehouseId,
      'target_warehouse_id': ?targetWarehouseId,
      'source_location_id': sourceLocationId,
      'target_location_id': targetLocationId,
      'product_id': productId,
      'quantity': quantity,
      'epcs': List<String>.from(epcs),
      'idempotency_key': idempotencyKey,
    });
  }
}

class HttpInventoryReceiptRepository implements InventoryReceiptRepository {
  HttpInventoryReceiptRepository({
    required this._config,
    required this._tokenProvider,
    this._tokenRefresher,
    http.Client? client,
    this.timeout = defaultApiTimeout,
  }) : _client = client ?? http.Client();

  static const String receiptsPath = '/api/v1/rfid/receipts';
  static const String epcLookupPath = '/api/v1/rfid/epcs/lookup';
  static const String epcAssignPath = '/api/v1/rfid/epcs/assign';
  static const String movementsPath = '/api/v1/inventory/movements';

  final AppConfig _config;
  final ReceiptTokenProvider _tokenProvider;
  final ReceiptTokenRefresher? _tokenRefresher;
  final http.Client _client;
  final Duration timeout;

  Future<http.Response> _authorizedPost(
    Uri uri,
    String payload, {
    String? idempotencyKey,
  }) async {
    if (_config.trimmedApiBase.isEmpty) {
      throw ApiError.configMissing();
    }
    final token = await _tokenProvider();
    if (token == null || token.isEmpty) {
      throw ApiError.sessionExpired();
    }

    Future<http.Response> send(String bearer) {
      return _client
          .post(
            uri,
            headers: {
              'Authorization': 'Bearer $bearer',
              'Content-Type': 'application/json',
              'Accept': 'application/json, application/problem+json',
              AppConfig.clientVersionHeader: AppConfig.clientVersion,
              'Idempotency-Key': ?idempotencyKey,
            },
            body: payload,
          )
          .timeout(timeout);
    }

    try {
      var response = await send(token);
      if (response.statusCode == 401 &&
          !ApiError.isTenantGroupMismatchResponse(response) &&
          _tokenRefresher != null) {
        final refreshed = await _tokenRefresher();
        if (refreshed != null && refreshed.isNotEmpty) {
          response = await send(refreshed);
        }
      }
      return response;
    } on TimeoutException {
      throw ApiError.network(timedOut: true);
    } on SocketException {
      throw ApiError.network();
    } on HandshakeException {
      throw ApiError.network();
    } on http.ClientException {
      throw ApiError.network();
    }
  }

  Object? _decodeJson(String body) {
    try {
      return jsonDecode(body);
    } on FormatException {
      throw ApiError.invalidResponse();
    }
  }

  String _formatEpcNotes(String prefix, List<String> epcs) {
    final preview = epcs.take(5).join(', ');
    final suffix = epcs.length > 5 ? '… (+${epcs.length - 5})' : '';
    return '$prefix (${epcs.length} etiquetas: $preview$suffix)';
  }

  /// Recepción atómica móvil (US-CS-06 / PLAN-WMS-04 §3.1): `POST /api/v1/rfid/receipts`.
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
    final key = (idempotencyKey != null && idempotencyKey.trim().isNotEmpty)
        ? idempotencyKey.trim()
        : const Uuid().v4();
    final uri = Uri.parse('${_config.trimmedApiBase}$receiptsPath');
    final trimmedReason = overlapReason?.trim();
    final body = <String, dynamic>{
      'warehouse_id': warehouseId,
      'location_id': targetLocationId,
      'product_id': productId,
      'quantity': '$quantity',
      'epcs': epcs,
      if (readerCode != null && readerCode.trim().isNotEmpty)
        'reader_code': readerCode.trim(),
      if (notes != null && notes.trim().isNotEmpty) 'notes': notes.trim(),
      'overlap_ack': ?overlapAck,
      if (trimmedReason != null && trimmedReason.isNotEmpty)
        'overlap_reason': trimmedReason,
    };

    final response = await _authorizedPost(
      uri,
      jsonEncode(body),
      idempotencyKey: key,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiError.fromResponse(
        response,
        action: 'registrar ingresos en esta bodega',
      );
    }
    final decoded = _decodeJson(response.body);
    if (decoded is! Map) {
      throw ApiError.invalidResponse();
    }
    final replayHeader = (response.headers['idempotent-replay'] ??
            response.headers['Idempotent-Replay'] ??
            '')
        .toLowerCase();
    return ReceiptResult.fromJson(
      decoded,
      replayed: response.statusCode == 200 || replayHeader == 'true',
    );
  }

  /// Consulta de EPCs en tres estados: nunca silencia errores como «desconocido» (US-CS-05 CA5).
  @override
  Future<Map<String, EpcAssignment>> lookupEpcs(List<String> epcs) async {
    if (epcs.isEmpty) {
      return const {};
    }
    final uri = Uri.parse('${_config.trimmedApiBase}$epcLookupPath');
    final response = await _authorizedPost(
      uri,
      jsonEncode({'epcs': epcs}),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiError.fromResponse(
        response,
        action: 'consultar etiquetas',
      );
    }
    final decoded = _decodeJson(response.body);
    if (decoded is! Map) {
      throw ApiError.invalidResponse();
    }
    final rawItems = decoded['items'];
    if (rawItems is! List) {
      return const {};
    }
    final out = <String, EpcAssignment>{};
    for (final raw in rawItems) {
      if (raw is Map) {
        final item = EpcAssignment.fromJson(Map<String, dynamic>.from(raw));
        if (item.epc.isNotEmpty) {
          out[item.epc] = item;
        }
      }
    }
    return out;
  }

  /// Asigna EPCs (usado en Traslado). Nunca silencia 404 ni errores de red (US-CS-05 CA4).
  @override
  Future<void> assignEpcs({
    required String warehouseId,
    required String locationId,
    required String productId,
    required List<String> epcs,
  }) async {
    if (epcs.isEmpty) return;
    final uri = Uri.parse('${_config.trimmedApiBase}$epcAssignPath');
    final response = await _authorizedPost(
      uri,
      jsonEncode({
        'warehouse_id': warehouseId,
        'location_id': locationId,
        'product_id': productId,
        'epcs': epcs,
      }),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiError.fromResponse(
        response,
        action: 'vincular etiquetas en esta bodega',
      );
    }
  }

  @override
  Future<void> recordTransfer({
    required String warehouseId,
    String? targetWarehouseId,
    required String sourceLocationId,
    required String targetLocationId,
    required String productId,
    required int quantity,
    required List<String> epcs,
    String? idempotencyKey,
  }) async {
    final key = (idempotencyKey != null && idempotencyKey.trim().isNotEmpty)
        ? idempotencyKey.trim()
        : const Uuid().v4();
    final uri = Uri.parse('${_config.trimmedApiBase}$movementsPath');
    final body = <String, dynamic>{
      'warehouse_id': warehouseId,
      'movement_type': 'TRANSFER',
      'source_location_id': sourceLocationId,
      'target_location_id': targetLocationId,
      'product_id': productId,
      'quantity': '$quantity',
      'status': 'AVAILABLE',
      'reference_type': 'RFID_MOBILE_TRANSFER',
      'reference_id': 'cubip-scan',
      'notes': _formatEpcNotes('Traslado móvil Cubip Scan', epcs),
    };
    if (targetWarehouseId != null &&
        targetWarehouseId.isNotEmpty &&
        targetWarehouseId != warehouseId) {
      body['target_warehouse_id'] = targetWarehouseId;
    }

    final response = await _authorizedPost(
      uri,
      jsonEncode(body),
      idempotencyKey: key,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiError.fromResponse(
        response,
        action: 'mover etiquetas en esta bodega',
      );
    }
  }
}