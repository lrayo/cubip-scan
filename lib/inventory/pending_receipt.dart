import 'dart:convert';
import 'dart:io';

/// Operación de ingreso pendiente de confirmación, persistida con su Idempotency-Key (US-CS-05 CA1, CA3, P8).
class PendingReceipt {
  const PendingReceipt({
    required this.idempotencyKey,
    required this.userId,
    required this.warehouseId,
    required this.locationId,
    required this.locationCode,
    required this.productId,
    required this.productSku,
    required this.productName,
    required this.quantity,
    required this.epcs,
    this.readerCode,
    this.notes,
    required this.createdAt,
    this.lastError,
    this.overlapAck,
    this.overlapReason,
  });

  final String idempotencyKey;
  final String userId;
  final String warehouseId;
  final String locationId;
  final String locationCode;
  final String productId;
  final String productSku;
  final String productName;
  final int quantity;
  final List<String> epcs;
  final String? readerCode;
  final String? notes;
  final DateTime createdAt;
  final String? lastError;

  /// Ids de las recepciones web confirmadas. Fuera del cuerpo si es null.
  final List<String>? overlapAck;

  /// Motivo recortado del acuse. Fuera del cuerpo si es null.
  final String? overlapReason;

  PendingReceipt withError(String? error) => PendingReceipt(
        idempotencyKey: idempotencyKey,
        userId: userId,
        warehouseId: warehouseId,
        locationId: locationId,
        locationCode: locationCode,
        productId: productId,
        productSku: productSku,
        productName: productName,
        quantity: quantity,
        epcs: epcs,
        readerCode: readerCode,
        notes: notes,
        createdAt: createdAt,
        lastError: error,
        overlapAck: overlapAck,
        overlapReason: overlapReason,
      );

  PendingReceipt withOverlap({
    List<String>? overlapAck,
    String? overlapReason,
  }) =>
      PendingReceipt(
        idempotencyKey: idempotencyKey,
        userId: userId,
        warehouseId: warehouseId,
        locationId: locationId,
        locationCode: locationCode,
        productId: productId,
        productSku: productSku,
        productName: productName,
        quantity: quantity,
        epcs: epcs,
        readerCode: readerCode,
        notes: notes,
        createdAt: createdAt,
        lastError: lastError,
        overlapAck: overlapAck,
        overlapReason: overlapReason,
      );

  /// El aviso en memoria no conserva un acuse anterior: un 409 nuevo no se confirma solo.
  PendingReceipt withoutOverlapAck() => withOverlap();

  Map<String, dynamic> toJson() => {
        'idempotency_key': idempotencyKey,
        'user_id': userId,
        'warehouse_id': warehouseId,
        'location_id': locationId,
        'location_code': locationCode,
        'product_id': productId,
        'product_sku': productSku,
        'product_name': productName,
        'quantity': quantity,
        'epcs': epcs,
        if (readerCode != null) 'reader_code': readerCode,
        if (notes != null) 'notes': notes,
        'created_at': createdAt.toUtc().toIso8601String(),
        if (lastError != null) 'last_error': lastError,
        if (overlapAck != null) 'overlap_ack': overlapAck,
        if (overlapReason != null) 'overlap_reason': overlapReason,
      };

  factory PendingReceipt.fromJson(Map<Object?, Object?> json) {
    final rawEpcs = json['epcs'];
    return PendingReceipt(
      idempotencyKey: '${json['idempotency_key'] ?? ''}',
      userId: '${json['user_id'] ?? ''}',
      warehouseId: '${json['warehouse_id'] ?? ''}',
      locationId: '${json['location_id'] ?? ''}',
      locationCode: '${json['location_code'] ?? ''}',
      productId: '${json['product_id'] ?? ''}',
      productSku: '${json['product_sku'] ?? ''}',
      productName: '${json['product_name'] ?? ''}',
      quantity: (json['quantity'] as num?)?.toInt() ?? 0,
      epcs: [
        if (rawEpcs is List)
          for (final item in rawEpcs) '$item',
      ],
      readerCode: json['reader_code'] as String?,
      notes: json['notes'] as String?,
      createdAt: DateTime.tryParse('${json['created_at']}') ?? DateTime.now().toUtc(),
      lastError: json['last_error'] as String?,
      overlapAck: json['overlap_ack'] is List
          ? [for (final item in json['overlap_ack'] as List) '$item']
          : null,
      overlapReason: json['overlap_reason'] as String?,
    );
  }
}

abstract class PendingReceiptStore {
  Future<List<PendingReceipt>> listForUser(String userId);
  Future<void> save(PendingReceipt receipt);
  Future<void> remove(String idempotencyKey);
}

class MemoryPendingReceiptStore implements PendingReceiptStore {
  final Map<String, PendingReceipt> _items = {};

  @override
  Future<List<PendingReceipt>> listForUser(String userId) async {
    if (userId.isEmpty) return const [];
    return _items.values
        .where((item) => item.userId == userId)
        .toList(growable: false);
  }

  @override
  Future<void> save(PendingReceipt receipt) async {
    _items[receipt.idempotencyKey] = receipt;
  }

  @override
  Future<void> remove(String idempotencyKey) async {
    _items.remove(idempotencyKey);
  }
}

class FilePendingReceiptStore implements PendingReceiptStore {
  FilePendingReceiptStore(this.file);

  final File file;
  final Map<String, PendingReceipt> _items = {};
  bool _loaded = false;

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    if (!await file.exists()) return;
    try {
      final raw = jsonDecode(await file.readAsString());
      if (raw is! List) return;
      for (final item in raw) {
        if (item is Map) {
          final parsed = PendingReceipt.fromJson(item);
          if (parsed.idempotencyKey.isNotEmpty) {
            _items[parsed.idempotencyKey] = parsed;
          }
        }
      }
    } catch (_) {
      // Archivo corrupto: ignorar para no bloquear el arranque.
    }
  }

  Future<void> _persist(Map<String, PendingReceipt> items) async {
    await file.parent.create(recursive: true);
    await file.writeAsString(
      jsonEncode([for (final item in items.values) item.toJson()]),
      flush: true,
    );
  }

  @override
  Future<List<PendingReceipt>> listForUser(String userId) async {
    await _ensureLoaded();
    if (userId.isEmpty) return const [];
    return _items.values
        .where((item) => item.userId == userId)
        .toList(growable: false);
  }

  @override
  Future<void> save(PendingReceipt receipt) async {
    await _ensureLoaded();
    final nextItems = Map<String, PendingReceipt>.of(_items)
      ..[receipt.idempotencyKey] = receipt;
    await _persist(nextItems);
    _items[receipt.idempotencyKey] = receipt;
  }

  @override
  Future<void> remove(String idempotencyKey) async {
    await _ensureLoaded();
    if (!_items.containsKey(idempotencyKey)) return;
    final nextItems = Map<String, PendingReceipt>.of(_items)
      ..remove(idempotencyKey);
    await _persist(nextItems);
    _items.remove(idempotencyKey);
  }
}
