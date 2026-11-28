import 'package:flutter_test/flutter_test.dart';
import 'package:mesa_ble/main.dart';

void main() {
  testWidgets('muestra el panel de la mesa', (tester) async {
    await tester.pumpWidget(const MesaBleApp());

    expect(find.text('Mesa BLE'), findsOneWidget);
    expect(find.text('Conectar ESP32'), findsOneWidget);
  });
}
