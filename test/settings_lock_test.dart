import 'package:cubip_scan/auth/auth_session.dart';
import 'package:cubip_scan/config/server_env.dart';
import 'package:cubip_scan/rfid/demo_rfid_client.dart';
import 'package:cubip_scan/screens/login_screen.dart';
import 'package:cubip_scan/screens/settings_screen.dart';
import 'package:cubip_scan/state/app_controller.dart';
import 'package:cubip_scan/theme/cubip_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('con la política bloqueada no hay campos de servidor y sí los canales', (tester) async {
    final controller = AppController(
      auth: MemoryAuthSession(loggedIn: true, demo: true),
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: CubipTheme.dark,
        home: SettingsScreen(
          controller: controller,
          serverPolicy: const ServerConfigPolicy(locked: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('api-base-field')), findsNothing);
    expect(find.byKey(const Key('keycloak-field')), findsNothing);
    expect(find.byKey(const Key('realm-field')), findsNothing);
    expect(find.byKey(const Key('issuer-field')), findsNothing);
    expect(find.byKey(const Key('test-connection')), findsNothing);

    await tester.tap(find.byKey(const Key('advanced-section')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('api-base-field')), findsNothing);
    expect(find.textContaining('Canales activos'), findsOneWidget);
    expect(find.textContaining('FCC índice 3'), findsOneWidget);
  });

  testWidgets('el login bloqueado muestra el host de producción', (tester) async {
    final controller = AppController(
      auth: MemoryAuthSession(),
      platformClient: DemoRfidClient(),
      demoClient: DemoRfidClient(),
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: CubipTheme.dark,
        home: LoginScreen(
          controller: controller,
          serverPolicy: const ServerConfigPolicy(locked: true),
          environmentName: 'prod',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('login-server')), findsOneWidget);
    expect(find.text('Servidor: auth.cubip.app (Producción)'), findsOneWidget);
    expect(find.textContaining('otro servidor'), findsNothing);
  });
}
