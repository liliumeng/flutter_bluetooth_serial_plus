import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_bluetooth_serial_plus/flutter_bluetooth_serial_plus.dart';
import 'package:flutter_test/flutter_test.dart';

const _methods =
    MethodChannel('flutter_bluetooth_serial_plus/zebra_ble/methods');
const _events = 'flutter_bluetooth_serial_plus/zebra_ble/events';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  Future<Object?> Function(MethodCall)? handler;
  ZebraBleConnection? connection;

  Future<void> event(Map<String, Object?> value) async {
    messenger.handlePlatformMessage(
      _events,
      const StandardMethodCodec().encodeSuccessEnvelope(value),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
  }

  setUp(() {
    calls.clear();
    handler = null;
    connection = null;
    messenger.setMockMethodCallHandler(_methods, (call) async {
      calls.add(call);
      return handler == null ? null : handler!(call);
    });
    messenger.setMockMethodCallHandler(
      const MethodChannel(_events),
      (_) async => null,
    );
  });

  tearDown(() async {
    await connection?.close();
    await Future<void>.delayed(Duration.zero);
    messenger.setMockMethodCallHandler(_methods, null);
    messenger.setMockMethodCallHandler(const MethodChannel(_events), null);
  });

  test('scan emits peripherals and ends when native scan stops', () async {
    final found = <ZebraBleDevice>[];
    final done = Completer<void>();
    ZebraBle.instance.scan().listen(found.add, onDone: done.complete);
    await Future<void>.delayed(Duration.zero);
    await event({
      'type': 'device',
      'address': 'AA:BB:CC:DD:EE:FF',
      'name': 'ZD421',
      'rssi': -50,
    });
    await event({'type': 'scanStopped'});
    await done.future;
    expect(found.single.address, 'AA:BB:CC:DD:EE:FF');
    expect(found.single.name, 'ZD421');
    expect(found.single.rssi, -50);
    expect(calls.map((call) => call.method), ['startScan', 'stopScan']);
  });

  test('cancelling scan releases native scan', () async {
    final subscription = ZebraBle.instance.scan().listen((_) {});
    await Future<void>.delayed(Duration.zero);
    await subscription.cancel();
    expect(calls.last.method, 'stopScan');
  });

  test('scan startup failure propagates and a new scan can start', () async {
    handler = (call) async {
      if (call.method == 'startScan') {
        throw PlatformException(code: 'permission_denied');
      }
      return null;
    };
    await expectLater(
      ZebraBle.instance.scan().toList(),
      throwsA(isA<PlatformException>()),
    );
    handler = null;
    final subscription = ZebraBle.instance.scan().listen((_) {});
    await Future<void>.delayed(Duration.zero);
    await subscription.cancel();
    expect(calls.where((call) => call.method == 'startScan').length, 2);
  });

  test('asynchronous scan errors propagate', () async {
    final result = ZebraBle.instance.scan().toList();
    final expectation = expectLater(result, throwsA(isA<PlatformException>()));
    await Future<void>.delayed(Duration.zero);
    await event(
        {'type': 'error', 'code': 'scan_failed', 'message': 'radio off'});
    await expectation;
  });

  test('connect preserves platform identifier and sends ZPL bytes unchanged',
      () async {
    connection = await ZebraBle.instance.connect('ios-peripheral-identifier');
    const zpl = '^XA^FO20,20^FDTest^FS^XZ';
    await connection!.printZpl(zpl);
    expect(calls.first.arguments['address'], 'ios-peripheral-identifier');
    expect(calls.last.arguments['bytes'], utf8.encode(zpl));
    expect(connection!.isConnected, isTrue);
  });

  test('write snapshots bytes and serializes jobs', () async {
    connection = await ZebraBle.instance.connect('printer');
    final firstAck = Completer<Object?>();
    var writes = 0;
    handler = (call) async {
      if (call.method == 'write' && ++writes == 1) return firstAck.future;
      return null;
    };
    final bytes = Uint8List.fromList([1, 2, 3]);
    final first = connection!.write(bytes);
    bytes[0] = 99;
    final second = connection!.write(Uint8List.fromList([4]));
    await Future<void>.delayed(Duration.zero);
    expect(writes, 1);
    expect(calls.last.arguments['bytes'], [1, 2, 3]);
    firstAck.complete(null);
    await Future.wait([first, second]);
    expect(writes, 2);
    expect(calls.last.arguments['bytes'], [4]);
  });

  test('connection setup errors propagate without a print attempt', () async {
    handler = (call) async {
      if (call.method == 'connect') {
        throw PlatformException(code: 'service_not_found');
      }
      return null;
    };
    await expectLater(
      ZebraBle.instance.connect('printer'),
      throwsA(isA<PlatformException>().having(
        (error) => error.code,
        'code',
        'service_not_found',
      )),
    );
    expect(calls.where((call) => call.method == 'write'), isEmpty);
  });

  test('write timeout propagates once and does not retry', () async {
    connection = await ZebraBle.instance.connect('printer');
    handler = (call) async {
      if (call.method == 'write') {
        throw PlatformException(code: 'write_timeout');
      }
      return null;
    };
    await expectLater(
      connection!.printZpl('^XA^XZ'),
      throwsA(isA<PlatformException>()),
    );
    expect(calls.where((call) => call.method == 'write').length, 1);
  });

  test('remote disconnect closes input and rejects future writes', () async {
    connection = await ZebraBle.instance.connect('printer');
    final received = connection!.input.toList();
    await event({
      'type': 'data',
      'bytes': Uint8List.fromList([65])
    });
    await event({'type': 'disconnected'});
    expect((await received).single, [65]);
    expect(connection!.isConnected, isFalse);
    await expectLater(connection!.printZpl('test'), throwsStateError);
  });

  test('rejects concurrent connections', () async {
    connection = await ZebraBle.instance.connect('printer');
    await expectLater(ZebraBle.instance.connect('another'), throwsStateError);
  });

  test('close is idempotent and blocks further writes', () async {
    connection = await ZebraBle.instance.connect('printer');
    await connection!.close();
    await connection!.close();
    expect(calls.where((call) => call.method == 'disconnect').length, 1);
    await expectLater(connection!.printZpl('test'), throwsStateError);
  });

  test('rejects invalid operation timeouts', () async {
    await expectLater(
      ZebraBle.instance.connect('printer', timeout: Duration.zero),
      throwsArgumentError,
    );
    await expectLater(
      ZebraBle.instance.scan(timeout: Duration.zero).toList(),
      throwsArgumentError,
    );
    expect(calls, isEmpty);
  });

  test('a new connection cannot race an unfinished close', () async {
    connection = await ZebraBle.instance.connect('printer');
    final disconnected = Completer<Object?>();
    handler = (call) async {
      if (call.method == 'disconnect') return disconnected.future;
      return null;
    };
    final closing = connection!.close();
    await expectLater(ZebraBle.instance.connect('another'), throwsStateError);
    disconnected.complete(null);
    await closing;
    connection = await ZebraBle.instance.connect('another');
    expect(connection!.isConnected, isTrue);
  });

  test('paused input does not block closing the transport', () async {
    connection = await ZebraBle.instance.connect('printer');
    final input = connection!.input.listen((_) {})..pause();
    await connection!.close().timeout(const Duration(seconds: 1));
    expect(connection!.isConnected, isFalse);
    await input.cancel();
  });
}
