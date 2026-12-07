import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:uuid/uuid.dart';

import '../auth/auth_session.dart';
import '../auth/permissions.dart';
import '../catalog/catalog_api.dart';
import '../config/app_config.dart';
import '../config/connection_probe.dart';
import '../inventory/pending_receipt.dart';
import '../inventory/receipt_api.dart';
import '../models/reader_device.dart';
import '../net/api_error.dart';
import '../models/tag_read.dart';
import '../rfid/csv_export.dart';
import '../rfid/demo_rfid_client.dart';
import '../rfid/inventory_store.dart';
import '../rfid/platform_rfid_client.dart';
import '../rfid/rfid_client.dart';
import '../sink/fake_reads_sink.dart';
import '../sink/http_reads_sink.dart';
import '../sink/reads_sink.dart';
import '../sink/rfid_reads_dto.dart';
import '../location/location.dart';
import '../warehouse/warehouse.dart';

enum ReceiptCountMode { uniquePerTag, multiple }

enum ScanScreenMode { readOnly, receive }

/// Aviso de solape web/RFID. La operación sigue en memoria, con su clave, y no está en la cola.
class ReceiptOverlapNotice {
  const ReceiptOverlapNotice({
    required this.pending,
    required this.overlaps,
    required this.canAcknowledge,
  });

  final PendingReceipt pending;
  final List<WebReceiptOverlap> overlaps;
  final bool canAcknowledge;
}

class AppController extends ChangeNotifier {
  AppController({
    RfidClient? platformClient,
    RfidClient? demoClient,
    AuthSession? auth,
    AppConfig? config,
    WarehouseRepository? warehouses,
    WarehouseRepository? demoWarehouses,
    LocationRepository? locations,
    LocationRepository? demoLocations,
    CatalogRepository? catalog,
    CatalogRepository? demoCatalog,
    InventoryReceiptRepository? receipts,
    InventoryReceiptRepository? demoReceipts,
    PendingReceiptStore? pendingReceiptsStore,
    TrackingReadsSink? httpSink,
    TrackingReadsSink? demoSink,
    PermissionsRepository? permissionsRepository,
    UserPermissions? initialPermissions,
    ConnectionProbe? connectionProbe,
  })  : _platformClient = platformClient ?? PlatformRfidClient(),
        _demoClient = demoClient ?? DemoRfidClient(),
        auth = auth ?? MemoryAuthSession(),
        config = config ?? AppConfig(),
        _prodWarehouses = warehouses ?? const FakeWarehouseRepository(),
        _demoWarehouses = demoWarehouses ?? const FakeWarehouseRepository(),
        _prodLocations = locations ?? const FakeLocationRepository(),
        _demoLocations = demoLocations ?? const FakeLocationRepository(),
        _prodCatalog = catalog ?? FakeCatalogRepository(),
        _demoCatalog = demoCatalog ?? FakeCatalogRepository(),
        _prodReceipts = receipts ?? FakeInventoryReceiptRepository(),
        _demoReceipts = demoReceipts ?? FakeInventoryReceiptRepository(),
        _pendingReceiptsStore = pendingReceiptsStore ?? MemoryPendingReceiptStore(),
        _httpSink = httpSink ?? FakeReadsSink(),
        _demoSink = demoSink ?? FakeReadsSink(),
        _permissionsRepo = permissionsRepository,
        permissions = initialPermissions ?? (permissionsRepository == null ? UserPermissions.allowAll() : null),
        _connectionProbe = connectionProbe ?? ConnectionProbe() {
    _bind(_client);
    _activeSink.listenable.addListener(_onSinkChanged);
    _sinkSub = _onSinkChanged;
  }

  final RfidClient _platformClient;
  final RfidClient _demoClient;
  final AuthSession auth;
  final AppConfig config;
  final WarehouseRepository _prodWarehouses;
  final WarehouseRepository _demoWarehouses;
  final LocationRepository _prodLocations;
  final LocationRepository _demoLocations;
  final CatalogRepository _prodCatalog;
  final CatalogRepository _demoCatalog;
  final InventoryReceiptRepository _prodReceipts;
  final InventoryReceiptRepository _demoReceipts;
  final PendingReceiptStore _pendingReceiptsStore;
  final TrackingReadsSink _httpSink;
  final TrackingReadsSink _demoSink;
  final PermissionsRepository? _permissionsRepo;
  final ConnectionProbe _connectionProbe;
  final InventoryStore store = InventoryStore();

  final List<ReaderDevice> devices = [];
  ReaderDevice? selected;
  ReaderConnectionState connection = ReaderConnectionState.disconnected;
  bool inventoryRunning = false;
  bool demoMode = false;
  int powerDbm = 26;
  String? statusMessage;
  String? tenantMismatchError;
  UserPermissions? permissions;
  bool permissionsLoading = false;
  bool permissionsFromCache = false;
  String? permissionsError;
  Warehouse? selectedWarehouse;
  List<Warehouse> warehouses = const [];
  bool warehousesLoading = false;
  bool warehousesFromCache = false;
  String? warehousesError;
  bool warehousesCanRetry = false;
  bool warehousesForbidden = false;
  bool warehousesLoaded = false;
  bool connectionChecking = false;
  bool? connectionCheckOk;
  String? connectionCheckMessage;
  Location? selectedLocation;
  List<Location> locations = const [];
  bool locationsLoading = false;
  bool locationsFromCache = false;
  DateTime? locationsFetchedAt;
  String locationPrefix = '';
  bool pinningLocation = false;
  bool _startedInventoryForPin = false;
  final List<TagRead> _pinReads = [];
  List<CatalogProduct> products = const [];
  CatalogProduct? selectedProduct;
  bool productsLoading = false;
  bool submittingReceipt = false;
  String? receiptMessage;
  String? receiptError;
  ReceiptOverlapNotice? receiptOverlap;
  ReceiptCountMode receiptCountMode = ReceiptCountMode.uniquePerTag;
  ScanScreenMode scanMode = ScanScreenMode.receive;
  int? _manualReceiptQuantity;
  final Map<String, EpcAssignment> knownEpcs = {};
  final Set<String> unregisteredEpcs = {};
  final Map<String, int> _pendingLookupCounts = {};
  Set<String> get pendingLookupEpcs => _pendingLookupCounts.keys.toSet();
  final Set<String> failedLookupEpcs = {};
  String? lookupError;
  List<PendingReceipt> pendingReceipts = const [];
  PendingReceipt? _receiptPersistenceRetry;
  String? _pendingMoveIdempotencyKey;
  EpcAssignment? lastKnownAssignment;
  String? lastUnregisteredEpc;
  EpcAssignment? pendingMovePrompt;
  bool movingTag = false;

  int get effectiveReceiptQuantity =>
      receiptCountMode == ReceiptCountMode.uniquePerTag
          ? store.uniqueCount
          : (_manualReceiptQuantity ?? store.uniqueCount);

  final List<StreamSubscription<dynamic>> _subs = [];
  VoidCallback? _sinkSub;

  RfidClient get _client => demoMode ? _demoClient : _platformClient;

  TrackingReadsSink get _activeSink => demoMode ? _demoSink : _httpSink;

  LocationRepository get _locations => demoMode ? _demoLocations : _prodLocations;

  CatalogRepository get _activeCatalog => demoMode ? _demoCatalog : _prodCatalog;

  InventoryReceiptRepository get _activeReceipts =>
      demoMode ? _demoReceipts : _prodReceipts;

  WarehouseRepository get _activeWarehouses =>
      demoMode ? _demoWarehouses : _prodWarehouses;

  List<Location> get visibleLocations =>
      filterLocationsByCodePrefix(locations, locationPrefix);

  bool get isLoggedIn => auth.isLoggedIn;

  int get pendingCount => _activeSink.pendingCount;

  int get totalPendingCount => pendingCount + pendingReceipts.length;

  bool get hasPendingLookupEpcs => store.entries
      .any((e) => _pendingLookupCounts.containsKey(e.epc.toUpperCase()));

  bool get hasFailedLookupEpcs =>
      store.entries.any((e) => failedLookupEpcs.contains(e.epc.toUpperCase()));

  String? get loginNotice => statusMessage ?? auth.sessionMessage;

  bool get canReceiveInSelectedWarehouse {
    if (demoMode) return true;
    return permissions?.canReceiveIn(selectedWarehouse?.id) ?? false;
  }

  bool get canMoveInSelectedWarehouse {
    if (demoMode) return true;
    return permissions?.canMoveIn(selectedWarehouse?.id) ?? false;
  }

  bool get canCreateProduct {
    if (demoMode) return true;
    return permissions?.canCreateProduct() ?? false;
  }

  bool get canPublishReads {
    if (demoMode) return true;
    return permissions?.canPublishReadsIn(selectedWarehouse?.id) ?? false;
  }

  Future<void> loadPermissions() async {
    if (demoMode) {
      permissions = UserPermissions.allowAll();
      permissionsError = null;
      permissionsFromCache = false;
      notifyListeners();
      return;
    }
    final repo = _permissionsRepo;
    if (repo == null) return;
    permissionsLoading = true;
    permissionsError = null;
    notifyListeners();
    try {
      final result = await repo.load();
      permissions = result.permissions;
      permissionsFromCache = result.fromCache;
      permissionsError = null;
      if (!canReceiveInSelectedWarehouse) {
        scanMode = ScanScreenMode.readOnly;
      }
    } catch (e) {
      final err = ApiError.fromException(e, action: 'consultar tus permisos');
      permissions = UserPermissions.readOnly(auth.userId ?? '');
      permissionsFromCache = false;
      scanMode = ScanScreenMode.readOnly;
      if (err.isTenantMismatch) {
        tenantMismatchError = err.message;
      } else {
        permissionsError =
            'No se pudieron cargar tus permisos. Quedaste en modo solo consulta.';
      }
    } finally {
      permissionsLoading = false;
      notifyListeners();
    }
  }

  int get sentCount => _activeSink.sentCount;

  String? get syncError => _activeSink.lastError;

  Future<void> restore() async {
    await auth.restore();
    if (auth.isDemoSession && !demoMode) {
      demoMode = true;
      _rebindSink();
    }
    if (auth.isLoggedIn && !demoMode) {
      await loadPermissions();
      await _loadPendingReceipts();
      unawaited(loadProducts());
      if (selectedWarehouse != null) {
        unawaited(loadLocations());
      }
    }
    notifyListeners();
  }

  Future<void> login() async {
    statusMessage = null;
    auth.clearSessionMessage();
    notifyListeners();
    try {
      await auth.login();
      await loadPermissions();
      await _loadPendingReceipts();
      await loadWarehouses();
      unawaited(loadProducts());
      final sink = _httpSink;
      if (sink is HttpReadsSink) {
        await sink.resume();
      }
    } catch (_) {
      statusMessage = 'No se pudo iniciar sesión. Intenta de nuevo.';
    }
    notifyListeners();
  }

  Future<void> enterDemo() async {
    await auth.loginDemo();
    await setDemoMode(true);
    await loadWarehouses();
    notifyListeners();
  }

  Future<void> logout() async {
    final previousUserId = auth.userId;
    await stopInventory();
    await _client.disconnect();
    selectedWarehouse = null;
    warehouses = const [];
    warehousesFromCache = false;
    warehousesError = null;
    warehousesCanRetry = false;
    warehousesForbidden = false;
    warehousesLoaded = false;
    selectedLocation = null;
    locations = const [];
    locationsFromCache = false;
    locationsFetchedAt = null;
    locationPrefix = '';
    pinningLocation = false;
    _pinReads.clear();
    store.clear();
    products = const [];
    selectedProduct = null;
    productsLoading = false;
    submittingReceipt = false;
    receiptMessage = null;
    receiptError = null;
    _manualReceiptQuantity = null;
    knownEpcs.clear();
    unregisteredEpcs.clear();
    failedLookupEpcs.clear();
    lookupError = null;
    pendingReceipts = const [];
    _receiptPersistenceRetry = null;
    _pendingMoveIdempotencyKey = null;
    lastKnownAssignment = null;
    lastUnregisteredEpc = null;
    pendingMovePrompt = null;
    movingTag = false;
    statusMessage = null;
    tenantMismatchError = null;
    permissions = _permissionsRepo == null ? UserPermissions.allowAll() : null;
    permissionsLoading = false;
    permissionsFromCache = false;
    permissionsError = null;
    scanMode = ScanScreenMode.receive;
    if (previousUserId != null && previousUserId.isNotEmpty) {
      await _permissionsRepo?.clearCache(previousUserId);
    }
    await auth.logout();
    if (demoMode) {
      await setDemoMode(false);
    }
    notifyListeners();
  }

  Future<void> loadWarehouses({bool forceRefresh = false}) async {
    warehousesLoading = true;
    warehousesError = null;
    warehousesCanRetry = false;
    warehousesForbidden = false;
    notifyListeners();
    try {
      final result = await _activeWarehouses.list(forceRefresh: forceRefresh);
      warehouses = result.warehouses;
      warehousesFromCache = result.fromCache;
      if (result.fromCache) {
        warehousesCanRetry = true;
      }
      if (result.error != null && !result.fromCache) {
        warehousesError = result.error!.message;
        warehousesCanRetry = result.error!.canRetry;
        warehousesForbidden = result.error!.isForbidden;
      }
      final selected = selectedWarehouse;
      if (selected != null && warehouses.every((item) => item.id != selected.id)) {
        selectedWarehouse = null;
      }
    } on WarehouseListException catch (error) {
      warehousesFromCache = false;
      warehousesError = error.message;
      warehousesCanRetry = error.canRetry;
      warehousesForbidden = error.isForbidden;
      if (error.isForbidden || error.isSessionExpired || error.isTenantMismatch) {
        warehouses = const [];
      }
      if (error.isTenantMismatch) {
        tenantMismatchError = error.message;
      } else if (error.isSessionExpired) {
        statusMessage = error.message;
      }
    } catch (_) {
      warehousesFromCache = false;
      warehousesError = warehouseUnavailableMessage;
      warehousesCanRetry = true;
    } finally {
      warehousesLoading = false;
      warehousesLoaded = true;
      notifyListeners();
    }
  }

  Future<void> refreshWarehouses() => loadWarehouses(forceRefresh: true);

  void selectWarehouse(Warehouse warehouse) {
    selectedWarehouse = warehouse;
    selectedLocation = null;
    if (!canReceiveInSelectedWarehouse) {
      scanMode = ScanScreenMode.readOnly;
    }
    unawaited(loadLocations());
    notifyListeners();
  }

  void clearWarehouse() {
    selectedWarehouse = null;
    warehouses = const [];
    warehousesFromCache = false;
    warehousesError = null;
    warehousesCanRetry = false;
    warehousesForbidden = false;
    warehousesLoaded = false;
    selectedLocation = null;
    locations = const [];
    locationsFromCache = false;
    locationsFetchedAt = null;
    locationPrefix = '';
    notifyListeners();
  }

  Future<void> loadLocations({bool forceRefresh = false}) async {
    final warehouse = selectedWarehouse;
    if (warehouse == null) {
      locations = const [];
      locationsFromCache = false;
      locationsFetchedAt = null;
      notifyListeners();
      return;
    }
    locationsLoading = true;
    notifyListeners();
    try {
      final result = await _locations.listByWarehouse(
        warehouse.id,
        forceRefresh: forceRefresh,
      );
      locations = result.locations;
      locationsFromCache = result.fromCache;
      locationsFetchedAt = result.fetchedAt;
      if (result.fromCache) {
        statusMessage = 'Sin conexión: se muestran las ubicaciones guardadas.';
      }
    } catch (e) {
      final err = ApiError.fromException(e, action: 'consultar ubicaciones');
      if (err.isTenantMismatch) {
        tenantMismatchError = err.message;
      }
      statusMessage = err.message;
    } finally {
      locationsLoading = false;
      notifyListeners();
    }
  }

  Future<void> refreshLocations() => loadLocations(forceRefresh: true);

  void setLocationPrefix(String value) {
    locationPrefix = value;
    notifyListeners();
  }

  void selectLocation(Location location) {
    if (selectedLocation?.id != location.id) {
      unawaited(_flushOpenBatch());
      pendingMovePrompt = null;
    }
    selectedLocation = location;
    pinningLocation = false;
    _pinReads.clear();
    statusMessage = null;
    notifyListeners();
  }

  void clearLocation() {
    if (selectedLocation != null) {
      unawaited(_flushOpenBatch());
    }
    selectedLocation = null;
    pendingMovePrompt = null;
    notifyListeners();
  }

  Future<void> _flushOpenBatch() async {
    final sink = _activeSink;
    if (sink is HttpReadsSink) {
      await sink.flush();
    }
  }

  Future<void> retryBlockedReads() async {
    final sink = _activeSink;
    if (sink is HttpReadsSink) {
      await sink.retryBlocked();
    }
    notifyListeners();
  }

  Future<void> clearPendingReads() async {
    final sink = _activeSink;
    if (sink is HttpReadsSink) {
      await sink.clearPending();
    } else if (sink is FakeReadsSink) {
      await sink.clearPending();
    }
    notifyListeners();
  }

  Future<void> loadProducts() async {
    productsLoading = true;
    notifyListeners();
    try {
      products = await _activeCatalog.listProducts();
      final current = selectedProduct;
      if (current != null && products.every((p) => p.id != current.id)) {
        selectedProduct = null;
      }
      receiptError = null;
    } catch (e) {
      final err = ApiError.fromException(e, action: 'consultar el catálogo');
      if (err.isTenantMismatch) {
        tenantMismatchError = err.message;
      }
      receiptError = err.message;
    } finally {
      productsLoading = false;
      notifyListeners();
    }
  }

  void selectProduct(CatalogProduct product) {
    selectedProduct = product;
    receiptError = null;
    receiptMessage = null;
    notifyListeners();
  }

  Future<CatalogProduct?> createQuickProduct({
    required String name,
    String? sku,
  }) async {
    receiptError = null;
    receiptMessage = null;
    notifyListeners();
    try {
      final created = await _activeCatalog.createQuickProduct(
        sku: sku ?? '',
        name: name,
      );
      products = [created, ...products.where((p) => p.id != created.id)];
      selectedProduct = created;
      notifyListeners();
      return created;
    } catch (e) {
      final err = ApiError.fromException(e, action: 'crear artículos');
      if (err.isTenantMismatch) {
        tenantMismatchError = err.message;
      }
      receiptError = err.message;
      notifyListeners();
      return null;
    }
  }

  void setScanMode(ScanScreenMode mode) {
    if (scanMode == mode) return;
    scanMode = mode;
    pendingMovePrompt = null;
    receiptError = null;
    receiptMessage = null;
    lastUnregisteredEpc = null;
    notifyListeners();
  }

  void setReceiptCountMode(ReceiptCountMode mode) {
    receiptCountMode = mode;
    _manualReceiptQuantity = null;
    receiptMessage = null;
    receiptError = null;
    notifyListeners();
  }

  void setManualReceiptQuantity(int qty) {
    receiptCountMode = ReceiptCountMode.multiple;
    _manualReceiptQuantity = qty.clamp(1, 999999);
    receiptMessage = null;
    receiptError = null;
    notifyListeners();
  }

  void adjustReceiptQuantity(int delta) {
    final current = effectiveReceiptQuantity > 0 ? effectiveReceiptQuantity : 1;
    setManualReceiptQuantity((current + delta).clamp(1, 999999));
  }

  Future<void> _loadPendingReceipts() async {
    final uid = auth.userId;
    if (demoMode || uid == null || uid.isEmpty) {
      pendingReceipts = const [];
      return;
    }
    pendingReceipts = await _pendingReceiptsStore.listForUser(uid);
  }

  String? get _currentReaderCode {
    final device = selected;
    if (device == null) return null;
    final raw = device.name.isNotEmpty ? device.name : device.id;
    return RfidReadsDto.normalizeReaderId(raw);
  }

  PendingReceipt? _findMatchingPendingReceipt({
    required String userId,
    required String warehouseId,
    required String locationId,
    required String productId,
    required int quantity,
    required List<String> epcs,
  }) {
    final targetEpcs = [for (final e in epcs) e.trim().toUpperCase()]..sort();
    final candidates = [
      ...pendingReceipts,
      ?_receiptPersistenceRetry,
    ];
    for (final item in candidates) {
      if (item.userId != userId ||
          item.warehouseId != warehouseId ||
          item.locationId != locationId ||
          item.productId != productId ||
          item.quantity != quantity) {
        continue;
      }
      final itemEpcs = [for (final e in item.epcs) e.trim().toUpperCase()]..sort();
      if (itemEpcs.length != targetEpcs.length) continue;
      var same = true;
      for (var i = 0; i < targetEpcs.length; i++) {
        if (itemEpcs[i] != targetEpcs[i]) {
          same = false;
          break;
        }
      }
      if (same) return item;
    }
    return null;
  }

  Future<bool> registerScannedReceipt({int? quantityOverride}) async {
    if (submittingReceipt || receiptOverlap != null) return false;
    final warehouse = selectedWarehouse;
    final location = selectedLocation;
    final product = selectedProduct;
    final qty = quantityOverride ?? effectiveReceiptQuantity;
    if (warehouse == null) {
      receiptError = 'Selecciona una bodega antes de registrar.';
      notifyListeners();
      return false;
    }
    if (location == null) {
      receiptError = 'Escanea o elige el cuadrante antes de registrar.';
      notifyListeners();
      return false;
    }
    if (product == null) {
      receiptError = 'Elige o crea un artículo (ej. Caja) antes de registrar.';
      notifyListeners();
      return false;
    }
    if (hasPendingLookupEpcs) {
      receiptError =
          'Verificando etiquetas en el servidor… espera un momento antes de registrar.';
      notifyListeners();
      return false;
    }
    if (hasFailedLookupEpcs) {
      receiptError =
          'No se pudo verificar una o más etiquetas. Reintenta la consulta antes de registrar.';
      notifyListeners();
      return false;
    }
    final epcs = [for (final entry in store.entries) entry.epc];
    if (qty <= 0 || epcs.isEmpty) {
      receiptError = 'Lee al menos una etiqueta RFID antes de registrar.';
      notifyListeners();
      return false;
    }
    if (receiptCountMode == ReceiptCountMode.uniquePerTag) {
      final allSameLocation = epcs.every((epc) {
        final known = knownEpcs[epc.toUpperCase()];
        return known != null && known.locationId == location.id;
      });
      if (allSameLocation) {
        receiptError =
            'Esta etiqueta ya está registrada en ${location.code}. Quítala o escanea una nueva.';
        notifyListeners();
        return false;
      }
    }

    submittingReceipt = true;
    receiptError = null;
    receiptMessage = null;
    notifyListeners();

    final currentUid = auth.userId ?? '';
    final existing = !demoMode && currentUid.isNotEmpty
        ? _findMatchingPendingReceipt(
            userId: currentUid,
            warehouseId: warehouse.id,
            locationId: location.id,
            productId: product.id,
            quantity: qty,
            epcs: epcs,
          )
        : null;
    final pending = existing ?? PendingReceipt(
      idempotencyKey: const Uuid().v4(),
      userId: currentUid,
      warehouseId: warehouse.id,
      locationId: location.id,
      locationCode: location.code,
      productId: product.id,
      productSku: product.sku,
      productName: product.name,
      quantity: qty,
      epcs: epcs,
      readerCode: _currentReaderCode,
      createdAt: DateTime.now().toUtc(),
    );
    return _submitPendingReceipt(pending, alreadyLocked: true);
  }

  Future<bool> retryPendingReceipt(String idempotencyKey) async {
    if (submittingReceipt) return false;
    if (receiptOverlap?.pending.idempotencyKey == idempotencyKey) return false;
    final match = pendingReceipts.where((p) => p.idempotencyKey == idempotencyKey);
    if (match.isEmpty) return false;
    return _submitPendingReceipt(match.first);
  }

  Future<void> discardPendingReceipt(String idempotencyKey) async {
    await _pendingReceiptsStore.remove(idempotencyKey);
    await _loadPendingReceipts();
    notifyListeners();
  }

  /// Reenvía la misma operación. No envía el motivo si, ya recortado, no tiene de 10 a 500 caracteres.
  Future<bool> confirmOverlap(String reason) async {
    final notice = receiptOverlap;
    if (notice == null || submittingReceipt || !notice.canAcknowledge) {
      return false;
    }
    final trimmed = reason.trim();
    final length = trimmed.runes.length;
    if (length < overlapReasonMinChars || length > overlapReasonMaxChars) {
      receiptError = rfidOverlapReasonInvalidMessage;
      notifyListeners();
      return false;
    }
    final ids = [
      for (final row in notice.overlaps)
        if (row.movementId.isNotEmpty) row.movementId,
    ];
    return _submitPendingReceipt(
      notice.pending.withOverlap(overlapAck: ids, overlapReason: trimmed),
    );
  }

  /// Cierra el aviso sin registrar. Las etiquetas leídas se quedan.
  void dismissOverlap() {
    if (receiptOverlap == null) return;
    receiptOverlap = null;
    receiptError = null;
    notifyListeners();
  }

  Future<bool> _submitPendingReceipt(
    PendingReceipt pending, {
    bool alreadyLocked = false,
  }) async {
    if (!alreadyLocked) {
      if (submittingReceipt) return false;
      submittingReceipt = true;
    }
    receiptError = null;
    receiptMessage = null;
    notifyListeners();
    if (!demoMode && pending.userId.isEmpty) {
      receiptError =
          'No se pudo identificar la sesión. Inicia sesión de nuevo antes de registrar.';
      submittingReceipt = false;
      notifyListeners();
      return false;
    }
    if (!demoMode) {
      try {
        await _pendingReceiptsStore.save(pending.withoutOverlapAck());
        final saved = await _pendingReceiptsStore.listForUser(pending.userId);
        if (!saved.any((item) => item.idempotencyKey == pending.idempotencyKey)) {
          throw StateError('El ingreso pendiente no quedó guardado.');
        }
        await _loadPendingReceipts();
        if (_receiptPersistenceRetry?.idempotencyKey == pending.idempotencyKey) {
          _receiptPersistenceRetry = null;
        }
      } catch (_) {
        _receiptPersistenceRetry = pending;
        try {
          await _loadPendingReceipts();
        } catch (_) {
          // The next attempt will write the retained operation before sending.
        }
        receiptError =
            'No se pudo guardar el ingreso pendiente en este dispositivo. No se envió; inténtalo de nuevo.';
        submittingReceipt = false;
        notifyListeners();
        return false;
      }
    }
    try {
      final result = await _activeReceipts.recordReceipt(
        warehouseId: pending.warehouseId,
        targetLocationId: pending.locationId,
        productId: pending.productId,
        quantity: pending.quantity,
        epcs: pending.epcs,
        idempotencyKey: pending.idempotencyKey,
        readerCode: pending.readerCode,
        notes: pending.notes,
        overlapAck: pending.overlapAck,
        overlapReason: pending.overlapReason,
      );
      if (!demoMode) {
        await _pendingReceiptsStore.remove(pending.idempotencyKey);
        await _loadPendingReceipts();
      }
      for (final epc in pending.epcs) {
        final norm = epc.toUpperCase();
        knownEpcs[norm] = EpcAssignment(
          epc: norm,
          productId: pending.productId,
          productSku: pending.productSku,
          productName: pending.productName,
          locationId: pending.locationId,
          locationCode: pending.locationCode,
          warehouseId: pending.warehouseId,
          status: 'ACTIVE',
        );
        unregisteredEpcs.remove(norm);
        failedLookupEpcs.remove(norm);
      }
      receiptOverlap = null;
      receiptMessage = result.replayed
          ? 'Ingreso confirmado (ya estaba registrado): ${pending.quantity} unid. de ${pending.productSku} en ${pending.locationCode}.'
          : 'Ingreso registrado: ${pending.quantity} unid. de ${pending.productSku} en ${pending.locationCode}. Ya visible en el 3D.';
      return true;
    } catch (e) {
      final err = ApiError.fromException(e, action: 'registrar ingresos en esta bodega');
      if (err.isTenantMismatch) {
        tenantMismatchError = err.message;
      }
      if (err.code == 'RFID_RECEIPT_OVERLAP') {
        if (!demoMode && pending.userId.isNotEmpty) {
          await _pendingReceiptsStore.remove(pending.idempotencyKey);
          await _loadPendingReceipts();
        }
        receiptOverlap = ReceiptOverlapNotice(
          pending: pending.withoutOverlapAck(),
          overlaps: err.overlaps,
          canAcknowledge: err.canAcknowledge,
        );
        receiptError = null;
        return false;
      }
      if (!demoMode && pending.userId.isNotEmpty) {
        if (err.isRetryable) {
          await _pendingReceiptsStore.save(
            pending.withoutOverlapAck().withError(err.message),
          );
        } else {
          await _pendingReceiptsStore.remove(pending.idempotencyKey);
        }
        await _loadPendingReceipts();
      }
      if (err.isRetryable && pending.overlapReason != null) {
        receiptOverlap = ReceiptOverlapNotice(
          pending: pending.withoutOverlapAck(),
          overlaps: receiptOverlap?.overlaps ?? const [],
          canAcknowledge: receiptOverlap?.canAcknowledge ?? false,
        );
      }
      receiptError = err.message;
      return false;
    } finally {
      submittingReceipt = false;
      notifyListeners();
    }
  }

  Future<void> retryFailedLookups() async {
    final epcs = List<String>.from(failedLookupEpcs);
    for (final epc in epcs) {
      await _inspectScannedEpc(epc);
    }
  }

  Future<void> _inspectScannedEpc(String rawEpc) async {
    final epc = rawEpc.trim().toUpperCase();
    if (epc.isEmpty) return;
    _pendingLookupCounts.update(epc, (count) => count + 1, ifAbsent: () => 1);
    notifyListeners();
    final Map<String, EpcAssignment> found;
    try {
      found = await _activeReceipts.lookupEpcs([epc]);
    } catch (e) {
      final err = ApiError.fromException(e, action: 'consultar etiquetas');
      if (err.isTenantMismatch) {
        tenantMismatchError = err.message;
      }
      _finishEpcLookup(epc);
      failedLookupEpcs.add(epc);
      unregisteredEpcs.remove(epc);
      lookupError = err.message;
      notifyListeners();
      return;
    }
    _finishEpcLookup(epc);
    failedLookupEpcs.remove(epc);
    if (failedLookupEpcs.isEmpty) {
      lookupError = null;
    }
    final assignment = found[epc];
    if (assignment == null) {
      unregisteredEpcs.add(epc);
      if (scanMode == ScanScreenMode.readOnly) {
        lastKnownAssignment = null;
        lastUnregisteredEpc = epc;
      }
      notifyListeners();
      return;
    }
    unregisteredEpcs.remove(epc);
    lastUnregisteredEpc = null;
    knownEpcs[epc] = assignment;
    lastKnownAssignment = assignment;
    if (scanMode == ScanScreenMode.readOnly) {
      notifyListeners();
      return;
    }
    final assignedProductId = assignment.productId;
    if (assignedProductId != null &&
        assignedProductId.isNotEmpty &&
        (selectedProduct == null ||
            receiptCountMode == ReceiptCountMode.uniquePerTag)) {
      selectedProduct = products.firstWhere(
        (p) => p.id == assignedProductId,
        orElse: () => CatalogProduct(
          id: assignedProductId,
          sku: assignment.productSku,
          name: assignment.productName.isNotEmpty
              ? assignment.productName
              : assignment.productSku,
        ),
      );
    }
    final location = selectedLocation;
    if (location != null && assignment.locationId == location.id) {
      final sku = assignment.productSku.isNotEmpty
          ? assignment.productSku
          : 'producto asignado';
      receiptError =
          'La etiqueta $epc ya está registrada en ${location.code} ($sku). No se duplicará el ingreso.';
    } else if (canMoveInSelectedWarehouse &&
        location != null &&
        assignment.locationId != null &&
        assignment.locationId != location.id &&
        assignment.productId != null) {
      pendingMovePrompt = assignment;
      _pendingMoveIdempotencyKey = const Uuid().v4();
    }
    notifyListeners();
  }

  void _finishEpcLookup(String epc) {
    final count = _pendingLookupCounts[epc];
    if (count == null || count <= 1) {
      _pendingLookupCounts.remove(epc);
    } else {
      _pendingLookupCounts[epc] = count - 1;
    }
  }

  void useKnownTagLocation() {
    final assignment = lastKnownAssignment;
    if (assignment == null || assignment.locationId == null) return;
    final loc = locations.firstWhere(
      (item) => item.id == assignment.locationId,
      orElse: () => Location(
        id: assignment.locationId!,
        warehouseId: assignment.warehouseId ?? selectedWarehouse?.id ?? '',
        code: assignment.locationCode,
        name: assignment.locationName,
      ),
    );
    selectLocation(loc);
  }

  Future<bool> confirmMovePendingTag() async {
    final assignment = pendingMovePrompt;
    final warehouse = selectedWarehouse;
    final location = selectedLocation;
    if (assignment == null ||
        warehouse == null ||
        location == null ||
        assignment.locationId == null ||
        assignment.productId == null) {
      return false;
    }
    movingTag = true;
    receiptError = null;
    receiptMessage = null;
    notifyListeners();
    try {
      final sourceWarehouseId = assignment.warehouseId?.isNotEmpty == true
          ? assignment.warehouseId!
          : warehouse.id;
      _pendingMoveIdempotencyKey ??= const Uuid().v4();
      await _activeReceipts.recordTransfer(
        warehouseId: sourceWarehouseId,
        targetWarehouseId: warehouse.id,
        sourceLocationId: assignment.locationId!,
        targetLocationId: location.id,
        productId: assignment.productId!,
        quantity: 1,
        epcs: [assignment.epc],
        idempotencyKey: _pendingMoveIdempotencyKey,
      );
      await _activeReceipts.assignEpcs(
        warehouseId: warehouse.id,
        locationId: location.id,
        productId: assignment.productId!,
        epcs: [assignment.epc],
      );
      _pendingMoveIdempotencyKey = null;
      knownEpcs[assignment.epc.toUpperCase()] = EpcAssignment(
        epc: assignment.epc.toUpperCase(),
        productId: assignment.productId,
        productSku: assignment.productSku,
        productName: assignment.productName,
        locationId: location.id,
        locationCode: location.code,
        locationName: location.name,
        warehouseId: warehouse.id,
        status: 'ACTIVE',
      );
      store.remove(assignment.epc);
      if (_manualReceiptQuantity != null && store.uniqueCount == 0) {
        _manualReceiptQuantity = null;
      }
      pendingMovePrompt = null;
      lastKnownAssignment = null;
      final fromLabel = assignment.locationCode.isNotEmpty
          ? assignment.locationCode
          : 'otro cuadrante';
      receiptMessage =
          'Etiqueta movida de $fromLabel a ${location.code}. Ya visible en el 3D.';
      return true;
    } catch (e) {
      final err = ApiError.fromException(e, action: 'mover etiquetas');
      if (err.isTenantMismatch) {
        tenantMismatchError = err.message;
      }
      receiptError = err.message;
      return false;
    } finally {
      movingTag = false;
      notifyListeners();
    }
  }

  void dismissMovePendingTag() {
    final assignment = pendingMovePrompt;
    if (assignment != null) {
      store.remove(assignment.epc);
      if (_manualReceiptQuantity != null && store.uniqueCount == 0) {
        _manualReceiptQuantity = null;
      }
      if (lastKnownAssignment?.epc.toUpperCase() ==
          assignment.epc.toUpperCase()) {
        lastKnownAssignment = null;
      }
      pendingMovePrompt = null;
      _pendingMoveIdempotencyKey = null;
      notifyListeners();
    }
  }

  Future<void> startPinLocation() async {
    _pinReads.clear();
    pinningLocation = true;
    statusMessage = 'Acerca la etiqueta del bin…';
    notifyListeners();
    if (!inventoryRunning) {
      _startedInventoryForPin = true;
      await startInventory();
    } else {
      _startedInventoryForPin = false;
    }
  }

  Future<void> cancelPinLocation() async {
    pinningLocation = false;
    _pinReads.clear();
    statusMessage = null;
    notifyListeners();
    if (_startedInventoryForPin) {
      _startedInventoryForPin = false;
      await stopInventory();
    }
  }

  /// Expone la resolución para tests: la lectura con más señal contra la lista.
  Location? resolvePinnedLocation(List<TagRead> reads) {
    return resolveLocationFromReads(reads: reads, locations: locations);
  }

  Future<void> setIssuer(String value) async {
    final next = config.issuerOverrideFor(value);
    if (next == config.issuer) return;
    await _retargetServer(() => config.setIssuer(value));
  }

  Future<void> setApiBaseUrl(String value) async {
    final next = value.trim();
    if (next == config.apiBaseUrl.trim()) return;
    await _retargetServer(() => config.setApiBaseUrl(next));
  }

  Future<void> setKeycloakUrl(String value) async {
    final next = value.trim();
    if (next == config.keycloakUrl.trim()) return;
    await _retargetServer(() => config.setKeycloakUrl(next));
  }

  Future<void> setRealm(String value) async {
    final next = value.trim();
    if (next == config.realm.trim()) return;
    await _retargetServer(() => config.setRealm(next));
  }

  /// Borra los tokens del servidor actual y solo después aplica el cambio.
  Future<void> _retargetServer(void Function() apply) async {
    if (auth.isLoggedIn) {
      await logout();
    } else {
      await auth.discardStoredSession();
    }
    apply();
    notifyListeners();
  }

  Future<void> testConnection() async {
    connectionChecking = true;
    connectionCheckOk = null;
    connectionCheckMessage = 'Comprobando…';
    notifyListeners();
    final result = await _connectionProbe.check(config);
    connectionCheckOk = result.ok;
    connectionCheckMessage = result.message;
    connectionChecking = false;
    notifyListeners();
  }

  Future<void> setDemoMode(bool enabled) async {
    if (demoMode == enabled) return;
    await stopInventory();
    await _client.disconnect();
    _unbind();
    devices.clear();
    selected = null;
    connection = ReaderConnectionState.disconnected;
    demoMode = enabled;
    _bind(_client);
    _rebindSink();
    notifyListeners();
    if (enabled) {
      await _client.startScan();
    }
  }

  Future<void> startScan() async {
    devices.clear();
    notifyListeners();
    try {
      await _client.requestPermissions();
      await _client.startScan();
    } catch (e) {
      statusMessage = 'No se pudo iniciar el escaneo: $e';
      notifyListeners();
    }
  }

  Future<void> stopScan() => _client.stopScan();

  static const usbKeyboardDevice = ReaderDevice(
    id: 'usb-kbd:geenfc-hid',
    name: 'Lector RFID USB (Teclado)',
    rssi: 0,
  );

  Future<void> connectUsbKeyboard() async {
    if (devices.every((d) => d.id != usbKeyboardDevice.id)) {
      devices.add(usbKeyboardDevice);
      notifyListeners();
    }
    await connect(usbKeyboardDevice);
  }

  Future<void> connect(ReaderDevice device) async {
    selected = device;
    notifyListeners();
    try {
      await _client.connect(device.id);
      final power = await _client.getPower();
      if (power != null) {
        powerDbm = power;
      }
      await _client.applyColombiaBand();
    } catch (e) {
      statusMessage = 'No se pudo conectar: $e';
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    await stopInventory();
    await _client.disconnect();
  }

  Future<void> startInventory() async {
    inventoryRunning = true;
    notifyListeners();
    try {
      await _client.startInventory();
    } catch (e) {
      inventoryRunning = false;
      statusMessage = 'No se pudo iniciar la lectura: $e';
      notifyListeners();
    }
  }

  Future<void> stopInventory() async {
    final wasPinning = pinningLocation;
    inventoryRunning = false;
    if (wasPinning) {
      pinningLocation = false;
      _startedInventoryForPin = false;
      if (selectedLocation == null) {
        statusMessage = locationNotFoundMessage;
      }
      _pinReads.clear();
    }
    notifyListeners();
    await _client.stopInventory();
  }

  void _onPinRead(TagRead read) {
    _pinReads.add(read);
    final resolved = resolveLocationFromReads(reads: _pinReads, locations: locations);
    if (resolved != null) {
      selectedLocation = resolved;
      pinningLocation = false;
      _pinReads.clear();
      statusMessage = 'Ubicación fijada: ${resolved.name}';
      notifyListeners();
      if (_startedInventoryForPin) {
        _startedInventoryForPin = false;
        unawaited(stopInventory());
      }
      return;
    }
    notifyListeners();
  }

  void clearInventory() {
    store.clear();
    _manualReceiptQuantity = null;
    pendingMovePrompt = null;
    lastKnownAssignment = null;
    lastUnregisteredEpc = null;
    unregisteredEpcs.clear();
    // Keep active lookups until their requests finish, even if inventory clears.
    failedLookupEpcs.clear();
    lookupError = null;
    receiptMessage = null;
    receiptError = null;
    notifyListeners();
  }

  void removeTag(String epc) {
    final upper = epc.toUpperCase();
    unregisteredEpcs.remove(upper);
    failedLookupEpcs.remove(upper);
    if (failedLookupEpcs.isEmpty) {
      lookupError = null;
    }
    if (pendingMovePrompt?.epc.toUpperCase() == upper) {
      pendingMovePrompt = null;
    }
    if (lastKnownAssignment?.epc.toUpperCase() == upper) {
      lastKnownAssignment = null;
    }
    if (store.remove(epc)) {
      if (_manualReceiptQuantity != null && store.uniqueCount == 0) {
        _manualReceiptQuantity = null;
      }
      receiptMessage = null;
      receiptError = null;
      notifyListeners();
    }
  }

  Future<void> setPower(int dBm) async {
    powerDbm = dBm.clamp(5, 33);
    notifyListeners();
    try {
      await _client.setPower(powerDbm);
    } catch (e) {
      statusMessage = 'No se pudo aplicar la potencia: $e';
      notifyListeners();
    }
  }

  Future<void> applyColombiaBand() async {
    try {
      await _client.applyColombiaBand();
      statusMessage = 'Banda Colombia aplicada (915–928 MHz).';
    } catch (e) {
      statusMessage = 'No se pudo aplicar la banda: $e';
    }
    notifyListeners();
  }

  Future<void> exportCsv() async {
    final csv = inventoryToCsv(store.entries);
    final dir = await getTemporaryDirectory();
    final file = File(
      '${dir.path}/cubip-scan-${DateTime.now().millisecondsSinceEpoch}.csv',
    );
    await file.writeAsString(csv);
    await SharePlus.instance.share(
      ShareParams(files: [XFile(file.path, mimeType: 'text/csv')]),
    );
  }

  void _bind(RfidClient client) {
    _subs.add(client.devices.listen((device) {
      final index = devices.indexWhere((d) => d.id == device.id);
      if (index >= 0) {
        devices[index] = device;
      } else {
        devices.add(device);
      }
      notifyListeners();
    }));
    _subs.add(client.reads.listen((TagRead read) {
      if (pinningLocation) {
        _onPinRead(read);
        return;
      }
      if (!inventoryRunning) return;
      if (scanMode == ScanScreenMode.readOnly) {
        if (store[read.epc] != null ||
            store[read.epc.trim().toUpperCase()] != null) {
          return;
        }
        store.add(read);
        if (canPublishReads) {
          unawaited(_activeSink.publish(read));
        }
        if (receiptCountMode == ReceiptCountMode.uniquePerTag) {
          inventoryRunning = false;
          unawaited(_client.stopInventory());
        }
        if (!demoMode) {
          unawaited(_inspectScannedEpc(read.epc));
        }
        notifyListeners();
        return;
      }
      store.add(read);
      if (canPublishReads) {
        unawaited(_activeSink.publish(read));
      }
      if (receiptCountMode == ReceiptCountMode.uniquePerTag) {
        inventoryRunning = false;
        unawaited(_client.stopInventory());
      }
      if (!demoMode) {
        unawaited(_inspectScannedEpc(read.epc));
      }
      notifyListeners();
    }));
    _subs.add(client.connection.listen((state) {
      connection = state;
      notifyListeners();
    }));
    _subs.add(client.errors.listen((message) {
      statusMessage = message;
      notifyListeners();
    }));
  }

  void _unbind() {
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
  }

  void _rebindSink() {
    if (_sinkSub != null) {
      _httpSink.listenable.removeListener(_onSinkChanged);
      _demoSink.listenable.removeListener(_onSinkChanged);
    }
    _sinkSub = _onSinkChanged;
    _activeSink.listenable.addListener(_onSinkChanged);
  }

  void _onSinkChanged() => notifyListeners();

  @override
  void dispose() {
    _unbind();
    _httpSink.listenable.removeListener(_onSinkChanged);
    _demoSink.listenable.removeListener(_onSinkChanged);
    _platformClient.dispose();
    _demoClient.dispose();
    super.dispose();
  }
}
