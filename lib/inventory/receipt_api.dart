import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../config/app_config.dart';
import '../sink/api_problem.dart';

typedef ReceiptTokenProvider = Future<String?> Function();
typedef ReceiptTokenRefresher = Future<String?> Function();

class ReceiptException implements Exception {
  const ReceiptException(this.message, {this.statusCode = 0});

  final String message;
  final int statusCode;

  @override
  String toString() => message;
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
  Future<void> recordReceipt({
    required String warehouseId,
    required String targetLocationId,
    required String productId,
    required int quantity,
    required List<String> epcs,
  });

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
  });
}

class FakeInventoryReceiptRepository implements InventoryReceiptRepository {
  final List<Map<String, dynamic>> recorded = [];
  final List<Map<String, dynamic>> transferred = [];
  final Map<String, EpcAssignment> assignments = {};

  void seedAssignment(EpcAssignment assignment) {
    assignments[assignment.epc.toUpperCase()] = assignment;
  }

  @override
  Future<void> recordReceipt({
    required String warehouseId,
    required String targetLocationId,
    required String productId,
    required int quantity,
    required List<String> epcs,
  }) async {
    recorded.add({
      'warehouse_id': warehouseId,
      'target_location_id': targetLocationId,
      'product_id': productId,
      'quantity': quantity,
      'epcs': List<String>.from(epcs),
    });
  }

  @override
  Future<Map<String, EpcAssignment>> lookupEpcs(List<String> epcs) async {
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
  }) async {
    transferred.add({
      'warehouse_id': warehouseId,
      'target_warehouse_id': ?targetWarehouseId,
      'source_location_id': sourceLocationId,
      'target_location_id': targetLocationId,
      'product_id': productId,
      'quantity': quantity,
      'epcs': List<String>.from(epcs),
    });
  }
}

class HttpInventoryReceiptRepository implements InventoryReceiptRepository {
  HttpInventoryReceiptRepository({
    required this._config,
    required this._tokenProvider,
    this._tokenRefresher,
    http.Client? client,
  }) : _client = client ?? http.Client();

  final AppConfig _config;
  final ReceiptTokenProvider _tokenProvider;
  final ReceiptTokenRefresher? _tokenRefresher;
  final http.Client _client;

  Future<http.Response> _authorizedPost(
    Uri uri,
    String payload, {
    String? idempotencyKey,
  }) async {
    if (_config.trimmedApiBase.isEmpty) {
      throw const ReceiptException('Configura la URL base de la API en Ajustes.');
    }
    final token = await _tokenProvider();
    if (token == null || token.isEmpty) {
      throw const ReceiptException(
        'Tu sesión venció. Vuelve a iniciar sesión.',
        statusCode: 401,
      );
    }

    Future<http.Response> send(String bearer) {
      return _client.post(
        uri,
        headers: {
          'Authorization': 'Bearer $bearer',
          'Content-Type': 'application/json',
          'Accept': 'application/json, application/problem+json',
          'Idempotency-Key': ?idempotencyKey,
        },
        body: payload,
      );
    }

    try {
      var response = await send(token);
      if (response.statusCode == 401 && _tokenRefresher != null) {
        final refreshed = await _tokenRefresher();
        if (refreshed != null && refreshed.isNotEmpty) {
          response = await send(refreshed);
        }
      }
      return response;
    } on SocketException {
      throw const ReceiptException('Sin conexión con el servidor.');
    } on http.ClientException {
      throw const ReceiptException('Sin conexión con el servidor.');
    }
  }

  String _formatEpcNotes(String prefix, List<String> epcs) {
    final preview = epcs.take(5).join(', ');
    final suffix = epcs.length > 5 ? '… (+${epcs.length - 5})' : '';
    return '$prefix (${epcs.length} etiquetas: $preview$suffix)';
  }

  @override
  Future<void> recordReceipt({
    required String warehouseId,
    required String targetLocationId,
    required String productId,
    required int quantity,
    required List<String> epcs,
  }) async {
    final uri = Uri.parse('${_config.trimmedApiBase}/api/v1/inventory/movements');
    final payload = jsonEncode({
      'warehouse_id': warehouseId,
      'movement_type': 'RECEIPT',
      'target_location_id': targetLocationId,
      'product_id': productId,
      'quantity': '$quantity',
      'status': 'AVAILABLE',
      'reference_type': 'RFID_MOBILE_RECEIPT',
      'reference_id': 'cubip-scan',
      'notes': _formatEpcNotes('Ingreso móvil Cubip Scan', epcs),
    });

    final response = await _authorizedPost(
      uri,
      payload,
      idempotencyKey: const Uuid().v4(),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final problem = ApiProblem.tryParse(response.body, response.statusCode);
      final msg = problem?.detail?.isNotEmpty == true
          ? problem!.detail!
          : 'No se pudo registrar el ingreso (${response.statusCode}).';
      throw ReceiptException(msg, statusCode: response.statusCode);
    }
  }

  @override
  Future<Map<String, EpcAssignment>> lookupEpcs(List<String> epcs) async {
    if (epcs.isEmpty || _config.trimmedApiBase.isEmpty) {
      return {};
    }
    try {
      final uri = Uri.parse('${_config.trimmedApiBase}/api/v1/rfid/epcs/lookup');
      final response = await _authorizedPost(
        uri,
        jsonEncode({'epcs': epcs}),
      );
      if (response.statusCode == 404 || response.statusCode < 200 || response.statusCode >= 300) {
        return {};
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) return {};
      final rawItems = decoded['items'];
      if (rawItems is! List) return {};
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
    } on ReceiptException {
      return {};
    } catch (_) {
      return {};
    }
  }

  @override
  Future<void> assignEpcs({
    required String warehouseId,
    required String locationId,
    required String productId,
    required List<String> epcs,
  }) async {
    if (epcs.isEmpty || _config.trimmedApiBase.isEmpty) {
      return;
    }
    try {
      final uri = Uri.parse('${_config.trimmedApiBase}/api/v1/rfid/epcs/assign');
      final response = await _authorizedPost(
        uri,
        jsonEncode({
          'warehouse_id': warehouseId,
          'location_id': locationId,
          'product_id': productId,
          'epcs': epcs,
        }),
      );
      if (response.statusCode == 404) {
        return;
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final problem = ApiProblem.tryParse(response.body, response.statusCode);
        final msg = problem?.detail?.isNotEmpty == true
            ? problem!.detail!
            : 'No se pudieron vincular las etiquetas (${response.statusCode}).';
        throw ReceiptException(msg, statusCode: response.statusCode);
      }
    } on SocketException {
      return;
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
  }) async {
    final uri = Uri.parse('${_config.trimmedApiBase}/api/v1/inventory/movements');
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
      idempotencyKey: const Uuid().v4(),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final problem = ApiProblem.tryParse(response.body, response.statusCode);
      final msg = problem?.detail?.isNotEmpty == true
          ? problem!.detail!
          : 'No se pudo mover la etiqueta (${response.statusCode}).';
      throw ReceiptException(msg, statusCode: response.statusCode);
    }
  }
}
