// ignore_for_file: prefer_initializing_formals
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../config/app_config.dart';
import '../net/api_error.dart';
import 'token_subject.dart';

/// Permisos efectivos del usuario obtenidos de `GET /api/v1/iam/me` (WMS-04 T-A3 / T-A7).
class UserPermissions {
  const UserPermissions({
    required this.userId,
    required this.isTenantAdmin,
    required this.allWarehouses,
    required this.globalPermissions,
    required this.warehousePermissions,
    this.unionPermissions = const {},
    required this.fetchedAt,
  });

  final String userId;
  final bool isTenantAdmin;
  final bool allWarehouses;
  final Set<String> globalPermissions;
  final Map<String, Set<String>> warehousePermissions;
  final Set<String> unionPermissions;
  final DateTime fetchedAt;

  /// Solo consulta (US-CS-02 CA5): cuando falla /iam/me y no hay caché del usuario.
  factory UserPermissions.readOnly(String userId) => UserPermissions(
        userId: userId,
        isTenantAdmin: false,
        allWarehouses: false,
        globalPermissions: const {},
        warehousePermissions: const {},
        unionPermissions: const {},
        fetchedAt: DateTime.now().toUtc(),
      );

  /// Permisos completos para modo demo o tests heredados sin repositorio IAM.
  factory UserPermissions.allowAll({String userId = 'demo-user'}) => UserPermissions(
        userId: userId,
        isTenantAdmin: true,
        allWarehouses: true,
        globalPermissions: const {
          'rfid:reads:write',
          'inbound:receive',
          'inventory:manage',
          'catalog:manage',
          'operations:move',
        },
        warehousePermissions: const {},
        unionPermissions: const {
          'rfid:reads:write',
          'inbound:receive',
          'inventory:manage',
          'catalog:manage',
          'operations:move',
        },
        fetchedAt: DateTime.now().toUtc(),
      );

  /// Regla de PLAN-WMS-04 §3.2: una acción se habilita en una bodega si
  /// `is_tenant_admin`, si está en `global_permissions` o si está en `warehouse_permissions[bodega]`.
  bool hasWarehousePermission(String permission, String? warehouseId) {
    if (isTenantAdmin) return true;
    if (globalPermissions.contains(permission)) return true;
    if (warehouseId == null || warehouseId.isEmpty) return false;
    return warehousePermissions[warehouseId]?.contains(permission) ?? false;
  }

  /// Permisos de alcance tenant (como `catalog:manage`): exigen admin o membresía global.
  bool hasTenantPermission(String permission) {
    if (isTenantAdmin) return true;
    return globalPermissions.contains(permission);
  }

  bool canReceiveIn(String? warehouseId) =>
      hasWarehousePermission('inbound:receive', warehouseId);

  /// Mover etiquetas sigue solo para ADMIN y WM (`inventory:manage`, P11).
  bool canMoveIn(String? warehouseId) =>
      hasWarehousePermission('inventory:manage', warehouseId);

  /// Crear artículos desde el móvil sigue solo para ADMIN y WM global (`catalog:manage`, US-CS-02 CA2).
  bool canCreateProduct() => hasTenantPermission('catalog:manage');

  /// El AUDITOR no encola lecturas (US-CS-02 CA3).
  bool canPublishReadsIn(String? warehouseId) =>
      hasWarehousePermission('rfid:reads:write', warehouseId);

  factory UserPermissions.fromIamMeJson(
    Map<Object?, Object?> json, {
    String? fallbackUserId,
    DateTime? fetchedAt,
  }) {
    final userMap = json['user'];
    var resolvedUserId = fallbackUserId ?? '';
    if (userMap is Map) {
      final sub = userMap['sub'] as String?;
      final id = userMap['id'] as String?;
      if (sub != null && sub.trim().isNotEmpty) {
        resolvedUserId = sub.trim();
      } else if (id != null && id.trim().isNotEmpty && resolvedUserId.isEmpty) {
        resolvedUserId = id.trim();
      }
    }

    final global = <String>{};
    final rawGlobal = json['global_permissions'];
    if (rawGlobal is List) {
      for (final item in rawGlobal) {
        if (item is String && item.trim().isNotEmpty) {
          global.add(item.trim());
        }
      }
    }

    final byWarehouse = <String, Set<String>>{};
    final rawByWh = json['warehouse_permissions'];
    if (rawByWh is Map) {
      for (final entry in rawByWh.entries) {
        final whId = '${entry.key}'.trim();
        if (whId.isEmpty || entry.value is! List) continue;
        final perms = <String>{};
        for (final item in entry.value as List) {
          if (item is String && item.trim().isNotEmpty) {
            perms.add(item.trim());
          }
        }
        byWarehouse[whId] = perms;
      }
    }

    final union = <String>{};
    final rawUnion = json['permissions'];
    if (rawUnion is List) {
      for (final item in rawUnion) {
        if (item is String && item.trim().isNotEmpty) {
          union.add(item.trim());
        }
      }
    }

    return UserPermissions(
      userId: resolvedUserId,
      isTenantAdmin: json['is_tenant_admin'] == true,
      allWarehouses: json['all_warehouses'] == true,
      globalPermissions: Set<String>.unmodifiable(global),
      warehousePermissions: Map<String, Set<String>>.unmodifiable({
        for (final e in byWarehouse.entries)
          e.key: Set<String>.unmodifiable(e.value),
      }),
      unionPermissions: Set<String>.unmodifiable(union),
      fetchedAt: (fetchedAt ?? DateTime.now()).toUtc(),
    );
  }

  Map<String, dynamic> toCacheJson() => {
        'user_id': userId,
        'is_tenant_admin': isTenantAdmin,
        'all_warehouses': allWarehouses,
        'global_permissions': globalPermissions.toList(),
        'warehouse_permissions': {
          for (final e in warehousePermissions.entries) e.key: e.value.toList(),
        },
        'permissions': unionPermissions.toList(),
        'fetched_at': fetchedAt.toUtc().toIso8601String(),
      };

  factory UserPermissions.fromCacheJson(Map<Object?, Object?> json) {
    return UserPermissions.fromIamMeJson(
      json,
      fallbackUserId: '${json['user_id'] ?? ''}',
      fetchedAt: DateTime.tryParse('${json['fetched_at']}'),
    );
  }
}

class PermissionsLoadResult {
  const PermissionsLoadResult({
    required this.permissions,
    this.fromCache = false,
  });

  final UserPermissions permissions;
  final bool fromCache;
}

abstract class PermissionsCache {
  Future<UserPermissions?> read(String userId);
  Future<void> write(String userId, UserPermissions permissions);
  Future<void> delete(String userId);
}

class MemoryPermissionsCache implements PermissionsCache {
  final Map<String, UserPermissions> _store = {};

  @override
  Future<UserPermissions?> read(String userId) async =>
      _store[cacheKeyForUser(userId)];

  @override
  Future<void> write(String userId, UserPermissions permissions) async {
    _store[cacheKeyForUser(userId)] = permissions;
  }

  @override
  Future<void> delete(String userId) async {
    _store.remove(cacheKeyForUser(userId));
  }
}

class FilePermissionsCache implements PermissionsCache {
  FilePermissionsCache(this.directory);

  final Directory directory;

  File _file(String userId) =>
      File('${directory.path}/${cacheKeyForUser(userId)}.json');

  @override
  Future<UserPermissions?> read(String userId) async {
    final file = _file(userId);
    if (!await file.exists()) return null;
    try {
      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map) return null;
      final parsed = UserPermissions.fromCacheJson(raw);
      if (cacheKeyForUser(parsed.userId) != cacheKeyForUser(userId)) {
        return null;
      }
      return parsed;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String userId, UserPermissions permissions) async {
    await directory.create(recursive: true);
    await _file(userId).writeAsString(jsonEncode(permissions.toCacheJson()));
  }

  @override
  Future<void> delete(String userId) async {
    final file = _file(userId);
    if (await file.exists()) {
      await file.delete();
    }
  }
}

abstract class PermissionsRepository {
  Future<PermissionsLoadResult> load();
  Future<void> clearCache(String userId) async {}
}

class FakePermissionsRepository implements PermissionsRepository {
  FakePermissionsRepository(this.permissions, {this.error});

  UserPermissions permissions;
  Object? error;

  @override
  Future<PermissionsLoadResult> load() async {
    if (error != null) throw error!;
    return PermissionsLoadResult(permissions: permissions, fromCache: false);
  }

  @override
  Future<void> clearCache(String userId) async {}
}

typedef PermissionsTokenProvider = Future<String?> Function();
typedef PermissionsTokenRefresher = Future<String?> Function();
typedef PermissionsUserIdProvider = Future<String?> Function();

class HttpPermissionsRepository implements PermissionsRepository {
  HttpPermissionsRepository({
    required AppConfig config,
    required PermissionsTokenProvider tokenProvider,
    required PermissionsCache cache,
    PermissionsTokenRefresher? tokenRefresher,
    PermissionsUserIdProvider? userIdProvider,
    http.Client? client,
    this.timeout = defaultApiTimeout,
  })  : _config = config,
        _tokenProvider = tokenProvider,
        _cache = cache,
        _tokenRefresher = tokenRefresher,
        _userIdProvider = userIdProvider,
        _client = client ?? http.Client();

  static const String path = '/api/v1/iam/me';

  final AppConfig _config;
  final PermissionsTokenProvider _tokenProvider;
  final PermissionsCache _cache;
  final PermissionsTokenRefresher? _tokenRefresher;
  final PermissionsUserIdProvider? _userIdProvider;
  final http.Client _client;
  final Duration timeout;

  @override
  Future<void> clearCache(String userId) => _cache.delete(userId);

  Future<String?> _resolveUserId(String? token) async {
    final provided = await _userIdProvider?.call();
    if (provided != null && provided.isNotEmpty) return provided;
    return subjectFromAccessToken(token);
  }

  @override
  Future<PermissionsLoadResult> load() async {
    if (_config.trimmedApiBase.isEmpty) {
      throw ApiError.configMissing();
    }
    final initialToken = await _tokenProvider();
    if (initialToken == null || initialToken.isEmpty) {
      throw ApiError.sessionExpired();
    }
    final userId = await _resolveUserId(initialToken);
    final uri = Uri.parse('${_config.trimmedApiBase}$path');

    Future<http.Response> fetch(String bearer) {
      return _client
          .get(
            uri,
            headers: {
              'Authorization': 'Bearer $bearer',
              'Accept': 'application/json, application/problem+json',
              'X-Correlation-ID': const Uuid().v4(),
              AppConfig.clientVersionHeader: AppConfig.clientVersion,
            },
          )
          .timeout(timeout);
    }

    try {
      var response = await fetch(initialToken);
      if (response.statusCode == 401 &&
          !ApiError.isTenantGroupMismatchResponse(response) &&
          _tokenRefresher != null) {
        final refreshed = await _tokenRefresher();
        if (refreshed != null && refreshed.isNotEmpty) {
          response = await fetch(refreshed);
        }
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw ApiError.fromResponse(response, action: 'consultar tus permisos');
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! Map) {
        throw ApiError.invalidResponse();
      }
      final perms = UserPermissions.fromIamMeJson(
        decoded,
        fallbackUserId: userId,
      );
      final cacheKey = userId ?? perms.userId;
      if (cacheKey.isNotEmpty) {
        await _cache.write(cacheKey, perms);
      }
      return PermissionsLoadResult(permissions: perms, fromCache: false);
    } on ApiError catch (error) {
      if (error.isTenantMismatch || error.isSessionExpired || error.isForbidden) {
        rethrow;
      }
      return _fallbackToCache(userId, error);
    } catch (error) {
      return _fallbackToCache(
        userId,
        ApiError.fromException(error, action: 'consultar tus permisos'),
      );
    }
  }

  Future<PermissionsLoadResult> _fallbackToCache(
    String? userId,
    ApiError error,
  ) async {
    if (userId != null && userId.isNotEmpty) {
      final cached = await _cache.read(userId);
      if (cached != null) {
        return PermissionsLoadResult(permissions: cached, fromCache: true);
      }
    }
    throw error;
  }
}