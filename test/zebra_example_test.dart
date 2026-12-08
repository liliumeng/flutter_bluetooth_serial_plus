import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../example/lib/zebra_ble_page.dart';

const _ble = MethodChannel('flutter_bluetooth_serial_plus/zebra_ble/methods');
const _classic = MethodChannel('flutter_bluetooth_serial_plus/methods');
const _events = MethodChannel('flutter_bluetooth_serial_plus/zebra_ble/events');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    messenger.setMockMethodCallHandler(_ble, (call) async {
      calls.add(call);
      return null;
    });
    messenger.setMockMethodCallHandler(_events, (_) async => null);
    messenger.setMockMethodCallHandler(_classic, (call) async {
      if (call.method == 'ensurePermissions') return true;
      if (call.method == 'getBondedDevices') {
        return [
          {
            'address': 'AA:BB:CC:DD:EE:FF',
            'name': 'Test Zebra',
            'type': 3,
            'bondState': 12,
            'isConnected': false,
          }
        ];
      }
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(_ble, null);
    messenger.setMockMethodCallHandler(_events, null);
    messenger.setMockMethodCallHandler(_classic, null);
  });

  Future<void> open(WidgetTester tester, TargetPlatform platform) async {
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: platform),
      home: const ZebraBlePage(),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final finder = find.text(label);
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    // Platform channel cancellation/re-subscription uses the real event loop.
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> dispose(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
  }

  Future<void> showStatus(WidgetTester tester) async {
    tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position
        .jumpTo(0);
    await tester.pump();
  }

  testWidgets('Android validates MAC before attempting a connection',
      (tester) async {
    await open(tester, TargetPlatform.android);
    await tap(tester, 'Conectar por MAC (BLE)');
    await showStatus(tester);
    expect(find.textContaining('Introduce una MAC válida'), findsOneWidget);
    expect(calls, isEmpty);
    await dispose(tester);
  });

  testWidgets(
      'manual MAC connects without scan and sends test label only on tap',
      (tester) async {
    await open(tester, TargetPlatform.android);
    await tester.enterText(find.byType(TextField).first, 'aa-bb-cc-dd-ee-ff');
    await tap(tester, 'Conectar por MAC (BLE)');
    expect(calls.single.method, 'connect');
    expect(calls.single.arguments['address'], 'AA:BB:CC:DD:EE:FF');
    await showStatus(tester);
    expect(find.textContaining('Canal de impresión BLE Zebra listo'),
        findsOneWidget);
    await tap(tester, 'Enviar etiqueta de prueba');
    final write = calls.singleWhere((call) => call.method == 'write');
    expect(utf8.decode(write.arguments['bytes'] as List<int>),
        contains('Prueba Zebra BLE'));
    expect(calls.where((call) => call.method == 'startScan'), isEmpty);
    await dispose(tester);
  });

  testWidgets('Android offers bonded devices independently of BLE scan',
      (tester) async {
    await open(tester, TargetPlatform.android);
    await tap(tester, 'Mostrar dispositivos vinculados');
    expect(find.text('Test Zebra'), findsOneWidget);
    expect(find.textContaining('compatibilidad BLE sin verificar'),
        findsOneWidget);
    expect(calls, isEmpty);
    await dispose(tester);
  });

  testWidgets('iOS shows UUID instructions instead of manual MAC controls',
      (tester) async {
    await open(tester, TargetPlatform.iOS);
    expect(find.text('Conectar por MAC (BLE)'), findsNothing);
    expect(find.textContaining('UUID'), findsOneWidget);
    expect(find.text('Buscar dispositivos BLE'), findsOneWidget);
    expect(calls, isEmpty);
    await dispose(tester);
  });
}
