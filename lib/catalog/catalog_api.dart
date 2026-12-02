import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import '../sink/api_problem.dart';

typedef CatalogTokenProvider = Future<String?> Function();
typedef CatalogTokenRefresher = Future<String?> Function();

class CatalogProduct {
  const CatalogProduct({
    required this.id,
    required this.sku,
    required this.name,
    this.baseUomId = '',
  });

  final String id;
  final String sku;
  final String name;
  final String baseUomId;

  factory CatalogProduct.fromJson(Map<Object?, Object?> json) {
    return CatalogProduct(
      id: '${json['id'] ?? ''}',
      sku: '${json['sku'] ?? ''}',
      name: '${json['name'] ?? ''}',
      baseUomId: '${json['base_uom_id'] ?? ''}',
    );
  }
}

class CatalogException implements Exception {
  const CatalogException(this.message, {this.statusCode = 0});

  final String message;
  final int statusCode;

  @override
  String toString() => message;
}

abstract class CatalogRepository {
  Future<List<CatalogProduct>> listProducts();
  Future<CatalogProduct> createQuickProduct({
    required String sku,
    required String name,
  });
}

class FakeCatalogRepository implements CatalogRepository {
  FakeCatalogRepository([List<CatalogProduct>? seed]) {
    if (seed != null) {
      _items.addAll(seed);
    }
  }

  final List<CatalogProduct> _items = [
    const CatalogProduct(id: 'demo-caja', sku: 'CAJA', name: 'Caja estándar'),
  ];

  @override
  Future<List<CatalogProduct>> listProducts() async =>
      List<CatalogProduct>.unmodifiable(_items);

  @override
  Future<CatalogProduct> createQuickProduct({
    required String sku,
    required String name,
  }) async {
    final normalizedSku = normalizeQuickSku(sku, fallbackName: name);
    final created = CatalogProduct(
      id: 'fake-${normalizedSku.toLowerCase()}-${_items.length + 1}',
      sku: normalizedSku,
      name: name.trim(),
      baseUomId: 'fake-uom-und',
    );
    _items.insert(0, created);
    return created;
  }
}

String normalizeQuickSku(String rawSku, {String fallbackName = ''}) {
  final source = rawSku.trim().isNotEmpty ? rawSku : fallbackName;
  var cleaned = source
      .trim()
      .toUpperCase()
      .replaceAll(RegExp(r'[^A-Z0-9_\-.]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  if (cleaned.length < 3) {
    cleaned = cleaned.isEmpty ? 'SKU-ITEM' : 'SKU-$cleaned';
  }
  return cleaned.length > 100 ? cleaned.substring(0, 100) : cleaned;
}

class HttpCatalogRepository implements CatalogRepository {
  HttpCatalogRepository({
    required this._config,
    required this._tokenProvider,
    this._tokenRefresher,
    http.Client? client,
  }) : _client = client ?? http.Client();

  final AppConfig _config;
  final CatalogTokenProvider _tokenProvider;
  final CatalogTokenRefresher? _tokenRefresher;
  final http.Client _client;

  @override
  Future<List<CatalogProduct>> listProducts() async {
    final uri = Uri.parse('${_config.trimmedApiBase}/api/v1/catalog/products?limit=200');
    final resp = await _sendWithRefresh((token) => _client.get(
          uri,
          headers: {
            'Authorization': 'Bearer $token',
            'Accept': 'application/json, application/problem+json',
          },
        ));
    final body = jsonDecode(resp.body);
    if (body is! Map || body['data'] is! List) return const [];
    return [
      for (final item in body['data'] as List)
        if (item is Map) CatalogProduct.fromJson(item),
    ];
  }

  @override
  Future<CatalogProduct> createQuickProduct({
    required String sku,
    required String name,
  }) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty) {
      throw const CatalogException('Ingresa el nombre del artículo.');
    }
    final normalizedSku = normalizeQuickSku(sku, fallbackName: cleanName);
    final baseUomId = await _resolveOrCreateBaseUomId();
    final uri = Uri.parse('${_config.trimmedApiBase}/api/v1/catalog/products');
    final payload = jsonEncode({
      'sku': normalizedSku,
      'name': cleanName,
      'description': 'Creado desde Cubip Scan',
      'brand': '',
      'model': '',
      'base_uom_id': baseUomId,
      'width': 0.3,
      'height': 0.3,
      'depth': 0.3,
      'gross_weight_kg': 1.0,
      'net_weight_kg': 1.0,
      'is_perishable': false,
      'track_lots': false,
      'track_serials': false,
      'requires_qc': false,
      'temperature_zone': 'AMBIENT',
      'stacking_limit': 10,
    });
    final resp = await _sendWithRefresh((token) => _client.post(
          uri,
          headers: {
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/json',
            'Accept': 'application/json, application/problem+json',
          },
          body: payload,
        ));
    final decoded = jsonDecode(resp.body);
    if (decoded is! Map) {
      throw const CatalogException('Respuesta inválida al crear el artículo.');
    }
    return CatalogProduct.fromJson(decoded);
  }

  Future<String> _resolveOrCreateBaseUomId() async {
    final listUri = Uri.parse('${_config.trimmedApiBase}/api/v1/catalog/uoms');
    final listResp = await _sendWithRefresh((token) => _client.get(
          listUri,
          headers: {
            'Authorization': 'Bearer $token',
            'Accept': 'application/json, application/problem+json',
          },
        ));
    final decoded = jsonDecode(listResp.body);
    if (decoded is Map && decoded['data'] is List) {
      final uoms = [
        for (final item in decoded['data'] as List)
          if (item is Map) item,
      ];
      for (final preferred in const ['UND', 'UNIT', 'EA']) {
        for (final uom in uoms) {
          if ('${uom['code']}'.toUpperCase() == preferred) {
            return '${uom['id']}';
          }
        }
      }
      for (final uom in uoms) {
        if (uom['is_base'] == true) {
          return '${uom['id']}';
        }
      }
      if (uoms.isNotEmpty) {
        return '${uoms.first['id']}';
      }
    }

    final createResp = await _sendWithRefresh((token) => _client.post(
          listUri,
          headers: {
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/json',
            'Accept': 'application/json, application/problem+json',
          },
          body: jsonEncode({
            'code': 'UND',
            'name': 'Unidad',
            'uom_type': 'COUNT',
            'precision_decimals': 0,
            'is_base': true,
          }),
        ));
    final created = jsonDecode(createResp.body);
    if (created is! Map || '${created['id']}'.isEmpty) {
      throw const CatalogException('No se pudo crear la unidad base (UND).');
    }
    return '${created['id']}';
  }

  Future<http.Response> _sendWithRefresh(
    Future<http.Response> Function(String token) call,
  ) async {
    if (_config.trimmedApiBase.isEmpty) {
      throw const CatalogException('Configura la URL base de la API en Ajustes.');
    }
    final token = await _tokenProvider();
    if (token == null || token.isEmpty) {
      throw const CatalogException('Tu sesión venció. Vuelve a iniciar sesión.', statusCode: 401);
    }
    http.Response response;
    try {
      response = await call(token);
      if (response.statusCode == 401 && _tokenRefresher != null) {
        final refreshed = await _tokenRefresher();
        if (refreshed != null && refreshed.isNotEmpty) {
          response = await call(refreshed);
        }
      }
    } on SocketException {
      throw const CatalogException('Sin conexión con el servidor.');
    } on http.ClientException {
      throw const CatalogException('Sin conexión con el servidor.');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final problem = ApiProblem.tryParse(response.body, response.statusCode);
      final msg = problem?.detail?.isNotEmpty == true
          ? problem!.detail!
          : 'Error del catálogo (${response.statusCode}).';
      throw CatalogException(msg, statusCode: response.statusCode);
    }
    return response;
  }
}
