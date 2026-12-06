import '../auth/app_auth_session.dart';
import '../auth/permissions.dart';
import '../auth/token_subject.dart';
import 'app_config.dart';
import 'server_env.dart';

/// Aplica la política de servidor antes de cualquier petición.
///
/// Si las preferencias de una release no coinciden con la build, borra los
/// tokens y la caché de `/iam/me` y deja la configuración de la build.
/// No toca las colas de ingresos ni de lecturas.
Future<AppConfig> loadAppConfig({
  required StoredServerPrefs stored,
  required Future<void> Function(AppConfig config) writePrefs,
  ServerConfigPolicy policy = ServerConfigPolicy.releaseDefault,
  ServerEnvironment? environment,
  SecureTokenStore? tokenStore,
  PermissionsCache? permissionsCache,
}) async {
  final env = environment ?? ServerEnvironment.current();
  final resolution = resolveServerConfig(
    policy: policy,
    environment: env,
    stored: stored,
  );
  if (resolution.clearSession) {
    final store = tokenStore ?? const FlutterSecureTokenStore();
    final access = await store.read(AppAuthSession.tokenAccessKey);
    final userId = subjectFromAccessToken(access);
    await AppAuthSession.wipeStore(store);
    if (userId != null && userId.isNotEmpty && permissionsCache != null) {
      await permissionsCache.delete(userId);
    }
  }
  if (resolution.rewritePrefs) {
    await writePrefs(resolution.config);
  }
  return resolution.config;
}
