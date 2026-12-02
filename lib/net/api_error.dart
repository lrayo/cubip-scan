import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../sink/api_problem.dart';

/// Tiempo de espera estándar para llamadas HTTP a la API.
const Duration defaultApiTimeout = Duration(seconds: 20);

/// Mensaje fijo de US-CS-03 CA3 para 401 TENANT_GROUP_MISMATCH.
const String tenantGroupMismatchMessage =
    'Tu cuenta no está habilitada para esta empresa; contacta al administrador.';

/// Tipos de error normalizados de la API (US-CS-03 / PLAN-WMS-04 §3.5).
enum ApiErrorKind {
  sessionExpired,
  tenantMismatch,
  forbidden,
  conflict,
  network,
  rejected,
}

/// Clasificador único de errores HTTP/red con mensajes claros en español.
/// Nunca expone texto técnico en inglés, trazas ni nombres de excepción al usuario.
class ApiError implements Exception {
  const ApiError({
    required this.kind,
    required this.message,
    this.statusCode = 0,
    this.code,
    this.action,
    this.conflictingEpcs = const [],
  });

  final ApiErrorKind kind;
  final String message;
  final int statusCode;
  final String? code;
  final String? action;
  final List<String> conflictingEpcs;

  bool get isSessionExpired => kind == ApiErrorKind.sessionExpired;
  bool get isTenantMismatch => kind == ApiErrorKind.tenantMismatch;
  bool get isForbidden => kind == ApiErrorKind.forbidden;
  bool get isConflict => kind == ApiErrorKind.conflict;
  bool get isNetwork => kind == ApiErrorKind.network;
  bool get isRetryable =>
      kind == ApiErrorKind.network || statusCode >= 500 || statusCode == 429;

  factory ApiError.sessionExpired() => const ApiError(
        kind: ApiErrorKind.sessionExpired,
        message: 'Tu sesión venció. Vuelve a iniciar sesión.',
        statusCode: 401,
      );

  factory ApiError.tenantMismatch() => const ApiError(
        kind: ApiErrorKind.tenantMismatch,
        message: tenantGroupMismatchMessage,
        statusCode: 401,
        code: 'TENANT_GROUP_MISMATCH',
      );

  factory ApiError.network({bool timedOut = false}) => ApiError(
        kind: ApiErrorKind.network,
        message: timedOut
            ? 'El servidor tardó demasiado en responder. Verifica tu conexión e intenta de nuevo.'
            : 'Sin conexión con el servidor. Verifica tu red e intenta de nuevo.',
        statusCode: 0,
      );

  factory ApiError.invalidResponse() => const ApiError(
        kind: ApiErrorKind.rejected,
        message: 'La respuesta del servidor no es válida. Intenta de nuevo.',
        statusCode: 0,
      );

  factory ApiError.configMissing() => const ApiError(
        kind: ApiErrorKind.rejected,
        message: 'Configura la URL base de la API en Ajustes.',
        statusCode: 0,
      );

  /// Devuelve true si la respuesta HTTP 401 corresponde a TENANT_GROUP_MISMATCH
  /// (no se debe reintentar refresh ni volver al login en bucle).
  static bool isTenantGroupMismatchResponse(http.Response response) {
    if (response.statusCode != 401) return false;
    final problem = ApiProblem.tryParse(response.body, response.statusCode);
    final code = (problem?.code ?? '').trim().toUpperCase();
    return code == 'TENANT_GROUP_MISMATCH';
  }

  /// Clasifica cualquier respuesta HTTP no exitosa (>= 400).
  factory ApiError.fromResponse(
    http.Response response, {
    required String action,
  }) {
    final status = response.statusCode;
    final problem = ApiProblem.tryParse(response.body, status);
    final code = (problem?.code ?? '').trim().toUpperCase();

    if (status == 401) {
      if (code == 'TENANT_GROUP_MISMATCH') {
        return ApiError.tenantMismatch();
      }
      return ApiError.sessionExpired();
    }

    if (status == 403) {
      return ApiError(
        kind: ApiErrorKind.forbidden,
        message: 'Tu rol no permite $action.',
        statusCode: 403,
        code: code.isEmpty ? null : code,
        action: action,
      );
    }

    if (status == 409) {
      final epcs = _extractConflictingEpcs(response.body);
      return ApiError(
        kind: ApiErrorKind.conflict,
        message: _conflictMessage(code, epcs),
        statusCode: 409,
        code: code.isEmpty ? null : code,
        action: action,
        conflictingEpcs: epcs,
      );
    }

    if (status == 422) {
      return ApiError(
        kind: ApiErrorKind.rejected,
        message: _unprocessableMessage(code),
        statusCode: 422,
        code: code.isEmpty ? null : code,
        action: action,
      );
    }

    if (status == 404) {
      final message = code == 'PRODUCT_NOT_FOUND'
          ? 'El artículo seleccionado no existe. Actualiza el catálogo e intenta de nuevo.'
          : 'El recurso solicitado no existe o no está habilitado en el servidor.';
      return ApiError(
        kind: ApiErrorKind.rejected,
        message: message,
        statusCode: 404,
        code: code.isEmpty ? null : code,
        action: action,
      );
    }

    if (status == 429) {
      return ApiError(
        kind: ApiErrorKind.rejected,
        message: 'Demasiadas solicitudes. Espera unos segundos e intenta de nuevo.',
        statusCode: 429,
        code: code.isEmpty ? null : code,
        action: action,
      );
    }

    if (status >= 500) {
      return ApiError(
        kind: ApiErrorKind.rejected,
        message: 'El servidor no está disponible en este momento. Intenta de nuevo más tarde.',
        statusCode: status,
        code: code.isEmpty ? null : code,
        action: action,
      );
    }

    return ApiError(
      kind: ApiErrorKind.rejected,
      message: 'El servidor rechazó la solicitud. Revisa los datos e intenta de nuevo.',
      statusCode: status,
      code: code.isEmpty ? null : code,
      action: action,
    );
  }

  /// Clasifica una excepción de Dart/HTTP en un ApiError en español.
  factory ApiError.fromException(Object error, {String action = 'completar la operación'}) {
    if (error is ApiError) return error;
    if (error is TimeoutException) {
      return ApiError.network(timedOut: true);
    }
    if (error is SocketException ||
        error is HandshakeException ||
        error is http.ClientException) {
      return ApiError.network();
    }
    if (error is FormatException) {
      return ApiError.invalidResponse();
    }
    return ApiError(
      kind: ApiErrorKind.rejected,
      message: 'No se pudo $action. Intenta de nuevo.',
      action: action,
    );
  }

  static String _conflictMessage(String code, List<String> epcs) {
    switch (code) {
      case 'EPC_OTHER_WAREHOUSE':
        return 'Una o más etiquetas pertenecen a otra bodega. Retíralas del lote e intenta de nuevo.';
      case 'EPC_ALREADY_ACTIVE':
        if (epcs.isNotEmpty) {
          final preview = epcs.take(5).join(', ');
          final extra = epcs.length > 5 ? ' y ${epcs.length - 5} más' : '';
          return 'Etiquetas ya activas en esta bodega: $preview$extra. Retíralas para continuar.';
        }
        return 'Una o más etiquetas ya están activas en esta bodega. Retíralas para continuar.';
      case 'IDEMPOTENCY_CONFLICT':
        return 'Esta operación ya fue registrada con otros datos. Inicia un nuevo registro.';
      case 'INSUFFICIENT_STOCK':
        return 'No hay stock suficiente para completar la operación. Verifica el inventario e intenta de nuevo.';
      default:
        return 'La operación entra en conflicto con el estado actual. Actualiza e intenta de nuevo.';
    }
  }

  static String _unprocessableMessage(String code) {
    switch (code) {
      case 'LOCATION_NOT_IN_WAREHOUSE':
        return 'La ubicación seleccionada no pertenece a esta bodega. Elige otro cuadrante.';
      case 'QUANTITY_RULE':
        return 'La cantidad debe ser un número entero mayor o igual a las etiquetas leídas.';
      case 'PRODUCT_INACTIVE':
        return 'El artículo seleccionado está inactivo. Elige otro artículo.';
      case 'PRODUCT_TRACKING_UNSUPPORTED':
        return 'Este artículo requiere lote o serie y no se puede recibir desde el móvil.';
      case 'READER_NOT_REGISTERED':
        return 'Este lector no está registrado en la bodega.';
      case 'READER_INACTIVE':
        return 'Este lector no está activo.';
      case 'READER_WAREHOUSE_MISMATCH':
        return 'Este lector está asignado a otra bodega.';
      default:
        return 'Los datos enviados no son válidos. Revisa la selección e intenta de nuevo.';
    }
  }

  static List<String> _extractConflictingEpcs(String body) {
    if (body.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return const [];
      for (final key in const ['epcs', 'active_epcs', 'conflicting_epcs']) {
        final raw = decoded[key];
        if (raw is List) {
          return [
            for (final item in raw)
              if ('$item'.trim().isNotEmpty) '$item'.trim().toUpperCase(),
          ];
        }
      }
    } catch (_) {
      return const [];
    }
    return const [];
  }

  @override
  String toString() => message;
}