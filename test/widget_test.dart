import 'package:cubip_scan/models/reader_device.dart';
import 'package:cubip_scan/rfid/demo_rfid_client.dart';
import 'package:cubip_scan/rfid/rfid_client.dart';
import 'package:cubip_scan/screens/connect_screen.dart';
import 'package:cubip_scan/state/app_controller.dart';
import 'package:cubip_scan/theme/cubip_theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_state_test.dart' show FakeClient;

void main() {
  testWidgets('la pantalla Conectar muestra el modo demo', (tester) async {
    final controller = AppController(
      demoClient: DemoRfidClient(),
      platformClient: DemoRfidClient(),
    );
    addTearDown(controller.dispose);
    await controller.setDemoMode(true);
    await tester.pumpWidget(
      MaterialApp(
        theme: CubipTheme.dark,
        home: ConnectScreen(controller: controller),
      ),
    );
    await tester.pump();
    expect(find.text('Cubip Scan'), findsOneWidget);
    expect(find.text('Modo demo'), findsOneWidget);
    expect(find.text('GEE-UR-A7 (demo)'), findsOneWidget);
  });

  testWidgets('la pantalla Conectar muestra lectores USB-OTG', (tester) async {
    final controller = AppController(
      demoClient: DemoRfidClient(),
      platformClient: DemoRfidClient(),
    );
    addTearDown(controller.dispose);
    controller.devices.add(
      const ReaderDevice(
        id: 'usb-serial:ch34x_1',
        name: 'Lector UHF (USB Serial)',
        rssi: 0,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: CubipTheme.dark,
        home: ConnectScreen(controller: controller),
      ),
    );
    await tester.pump();
    expect(find.text('Lector UHF (USB Serial)'), findsOneWidget);
    expect(find.text('Conexión USB-OTG'), findsOneWidget);
    expect(find.byIcon(Icons.usb), findsWidgets);
  });

  testWidgets('el botón directo conecta el lector USB en modo teclado', (tester) async {
    final fakeClient = FakeClient();
    final controller = AppController(
      demoClient: fakeClient,
      platformClient: fakeClient,
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: CubipTheme.dark,
        home: ConnectScreen(controller: controller),
      ),
    );
    await tester.pump();

    final buttonFinder = find.byKey(const Key('connect-usb-kbd-button'));
    expect(buttonFinder, findsOneWidget);
    await tester.tap(buttonFinder);
    await tester.pumpAndSettle();

    expect(controller.connection, ReaderConnectionState.connected);
    expect(find.text('Conectado'), findsWidgets);
  });
}
