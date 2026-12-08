import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bluetooth_serial_plus/flutter_bluetooth_serial_plus.dart';

/// Zebra BLE example, independent of the Android Classic/SPP screens.
class ZebraBlePage extends StatefulWidget {
  const ZebraBlePage({Key? key}) : super(key: key);

  @override
  State<ZebraBlePage> createState() => _ZebraBlePageState();
}

class _ZebraBlePageState extends State<ZebraBlePage> {
  static const _testLabel = '^XA^FO30,30^A0N,30,30^FDPrueba Zebra BLE^FS^XZ';
  final _devices = <String, ZebraBleDevice>{};
  final _bonded = <BluetoothDevice>[];
  final _macController = TextEditingController();
  final _zpl = TextEditingController(text: _testLabel);
  StreamSubscription<ZebraBleDevice>? _scan;
  StreamSubscription<Uint8List>? _input;
  ZebraBleConnection? _connection;
  bool _scanning = false;
  bool _busy = false;
  bool get _isAndroid => Theme.of(context).platform == TargetPlatform.android;
  bool get _isIOS => Theme.of(context).platform == TargetPlatform.iOS;
  String? _selectedName;
  String _status = 'Activa Bluetooth y busca tu Zebra. '
      'No se modificará la impresora configurada.';

  void _statusMessage(String message) {
    if (mounted) setState(() => _status = message);
  }

  String _error(Object error) {
    if (error is PlatformException) {
      switch (error.code) {
        case 'service_not_found':
        case 'characteristic_not_found':
          return 'Esta conexión no ofrece el canal de impresión BLE Zebra. '
              'Revisa el modo LE, hardware y firmware de la impresora.';
        case 'permission_denied':
          return 'Autoriza Bluetooth en los ajustes del teléfono y vuelve a buscar.';
        case 'bluetooth_unavailable':
          return 'Activa Bluetooth en los ajustes del teléfono.';
        case 'connection_timeout':
          return 'La impresora no completó la conexión BLE a tiempo. '
              'Acércala y cierra otras aplicaciones conectadas a ella.';
        case 'write_timeout':
          return 'El envío agotó el tiempo de espera. Comprueba si salió la '
              'etiqueta antes de repetirlo: podría haberse recibido parcialmente.';
        default:
          return '${error.code}: ${error.message ?? 'Error Bluetooth'}';
      }
    }
    return error.toString();
  }

  Future<void> _ensureAndroidPermissions() async {
    if (!_isAndroid) return;
    if (await FlutterBluetoothSerial.instance.ensurePermissions()) return;
    throw PlatformException(code: 'permission_denied');
  }

  Future<void> _loadBonded() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _ensureAndroidPermissions();
      final devices = await FlutterBluetoothSerial.instance.getBondedDevices();
      if (!mounted) return;
      setState(() {
        _bonded
          ..clear()
          ..addAll(devices);
      });
      _statusMessage(devices.isEmpty
          ? 'Android no devolvió dispositivos vinculados. Puedes introducir la MAC.'
          : 'Selecciona la impresora vinculada. Se comprobará si admite BLE.');
    } catch (error) {
      _statusMessage(_error(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _connectMac() async {
    final address =
        _macController.text.trim().replaceAll('-', ':').toUpperCase();
    if (!RegExp(r'^[0-9A-F]{2}(:[0-9A-F]{2}){5}$').hasMatch(address)) {
      _statusMessage(
          'Introduce una MAC válida, por ejemplo AA:BB:CC:DD:EE:FF.');
      return;
    }
    await _connect(ZebraBleDevice(address: address, name: address, rssi: 0));
  }

  Future<void> _search() async {
    if (_busy || _scanning) return;
    setState(() {
      _scanning = true;
      _devices.clear();
    });
    try {
      if (_isAndroid &&
          !await FlutterBluetoothSerial.instance.ensurePermissions()) {
        throw PlatformException(code: 'permission_denied');
      }
      if (!mounted) return;
      _statusMessage('Buscando BLE durante 10 segundos…');
      _scan = ZebraBle.instance.scan().listen((device) {
        if (mounted) setState(() => _devices[device.address] = device);
      }, onError: (Object error) {
        _statusMessage(_error(error));
      }, onDone: () {
        if (!mounted) return;
        setState(() {
          _scanning = false;
          if (_status == 'Buscando BLE durante 10 segundos…') {
            _status = _devices.isEmpty
                ? 'No se encontraron dispositivos. En Android 6–11 activa '
                    'también ubicación. Usa un teléfono físico.'
                : 'Selecciona la Zebra para comprobar su canal de impresión.';
          }
        });
      });
    } catch (error) {
      _statusMessage(_error(error));
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _connect(ZebraBleDevice device) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _ensureAndroidPermissions();
      _statusMessage('Abriendo canal BLE de ${device.address}…');
      await _scan?.cancel();
      if (mounted) setState(() => _scanning = false);
      await _input?.cancel();
      await _connection?.close();
      _connection = await ZebraBle.instance.connect(device.address);
      if (!mounted) {
        await _connection?.close();
        return;
      }
      _selectedName =
          device.name?.isNotEmpty == true ? device.name : device.address;
      _input = _connection!.input.listen((data) {
        _statusMessage('Respuesta de la impresora: ${data.length} bytes.');
      }, onError: (Object error) {
        _statusMessage(_error(error));
      }, onDone: () => _statusMessage('Conexión BLE cerrada.'));
      _statusMessage('Canal de impresión BLE Zebra listo: $_selectedName');
    } catch (error) {
      _statusMessage(_error(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _send(String zpl) async {
    if (_busy) return;
    if (zpl.trim().isEmpty) {
      _statusMessage('Introduce una etiqueta ZPL antes de enviar.');
      return;
    }
    setState(() => _busy = true);
    try {
      final connection = _connection;
      if (connection == null || !connection.isConnected) {
        throw StateError('Selecciona y conecta la impresora primero.');
      }
      _statusMessage('Enviando ZPL por BLE… No cierres esta pantalla.');
      await connection.printZpl(zpl, timeout: const Duration(minutes: 2));
      _statusMessage('Datos enviados y confirmados por BLE. '
          'Comprueba que la etiqueta salió físicamente.');
    } catch (error) {
      _statusMessage('${_error(error)} No se reintentará automáticamente.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final connected = _connection?.isConnected ?? false;
    return Scaffold(
      appBar: AppBar(title: const Text('Impresora Zebra (BLE)')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(_status),
          const SizedBox(height: 12),
          const Text('1. Busca tu Zebra o conecta por MAC en Android.\n'
              '2. Envía primero la etiqueta de prueba.\n'
              '3. Si imprime, envía tu ZPL personalizado.\n\n'
              'No hay cambio automático a IP ni reintentos de impresión.'),
          if (_isAndroid) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _macController,
              enabled: !_busy,
              autocorrect: false,
              textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(
                labelText: 'MAC Bluetooth de la impresora',
                hintText: 'AA:BB:CC:DD:EE:FF',
                helperText: 'No necesita aparecer en la búsqueda BLE.',
                border: OutlineInputBorder(),
              ),
            ),
            ElevatedButton.icon(
              onPressed: _busy ? null : _connectMac,
              icon: const Icon(Icons.link),
              label: const Text('Conectar por MAC (BLE)'),
            ),
            TextButton.icon(
              onPressed: _busy ? null : _loadBonded,
              icon: const Icon(Icons.devices),
              label: const Text('Mostrar dispositivos vinculados'),
            ),
            ..._bonded.map((device) => ListTile(
                  leading: const Icon(Icons.link),
                  title: Text(device.name ?? 'Dispositivo vinculado'),
                  subtitle: Text('${device.address}\n'
                      'Vinculado en Android; compatibilidad BLE sin verificar'),
                  isThreeLine: true,
                  enabled: !_busy,
                  onTap: () {
                    _macController.text = device.address;
                    _connect(ZebraBleDevice(
                      address: device.address,
                      name: device.name,
                      rssi: 0,
                    ));
                  },
                )),
          ] else if (_isIOS) ...[
            const SizedBox(height: 12),
            const Text('iOS no muestra ni permite conectar por MAC. '
                'Busca la impresora por su nombre: aparecerá con un UUID. '
                'Se incluyen periféricos BLE ya conectados que iOS pueda recuperar. '
                'Estar vinculada por Bluetooth clásico no garantiza que aparezca por BLE.'),
          ],
          const SizedBox(height: 12),
          ElevatedButton.icon(
            onPressed: _busy || _scanning ? null : _search,
            icon: const Icon(Icons.bluetooth_searching),
            label: Text(_scanning ? 'Buscando…' : 'Buscar dispositivos BLE'),
          ),
          if (_scanning)
            TextButton(
              onPressed: () async {
                try {
                  await ZebraBle.instance.stopScan();
                } catch (error) {
                  _statusMessage(_error(error));
                }
              },
              child: const Text('Detener búsqueda'),
            ),
          ..._devices.values.map((device) => ListTile(
                leading: const Icon(Icons.bluetooth),
                title: Text(device.name?.isNotEmpty == true
                    ? device.name!
                    : 'Sin nombre'),
                subtitle: Text('${device.address}\n'
                    '${device.rssi == 0 ? 'Ya conectado en iOS; sin RSSI' : '${device.rssi} dBm'}'),
                isThreeLine: true,
                enabled: !_busy,
                onTap: () => _connect(device),
              )),
          const Divider(),
          Text('Impresora: ${connected ? _selectedName : 'Sin conexión'}'),
          ElevatedButton.icon(
            onPressed: _busy || !connected ? null : () => _send(_testLabel),
            icon: const Icon(Icons.print_outlined),
            label: const Text('Enviar etiqueta de prueba'),
          ),
          TextField(
            controller: _zpl,
            enabled: !_busy,
            maxLines: 5,
            decoration: const InputDecoration(
              labelText: 'Etiqueta ZPL personalizada',
              border: OutlineInputBorder(),
            ),
          ),
          ElevatedButton.icon(
            onPressed: _busy || !connected ? null : () => _send(_zpl.text),
            icon: const Icon(Icons.print),
            label: const Text('Enviar ZPL personalizado'),
          ),
          TextButton(
            onPressed: _busy || !connected
                ? null
                : () async {
                    try {
                      await _connection?.close();
                      _statusMessage('Conexión BLE cerrada.');
                    } catch (error) {
                      _statusMessage(_error(error));
                    }
                  },
            child: const Text('Desconectar'),
          ),
          if (_busy) const LinearProgressIndicator(),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _scan?.cancel();
    _input?.cancel();
    _connection?.close();
    _macController.dispose();
    _zpl.dispose();
    super.dispose();
  }
}
