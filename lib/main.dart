import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

const _serviceUuid = '0000ffe0-0000-1000-8000-00805f9b34fb';
const _characteristicUuid = '0000ffe1-0000-1000-8000-00805f9b34fb';

void main() => runApp(const MesaBleApp());

class MesaBleApp extends StatelessWidget {
  const MesaBleApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'Mesa BLE',
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFF9B8AFB),
        brightness: Brightness.dark,
      ),
      scaffoldBackgroundColor: const Color(0xFF07081C),
      useMaterial3: true,
    ),
    home: const MesaPage(),
  );
}

class MesaPage extends StatefulWidget {
  const MesaPage({super.key});

  @override
  State<MesaPage> createState() => _MesaPageState();
}

class _MesaPageState extends State<MesaPage> {
  final _service = Guid(_serviceUuid);
  final _characteristic = Guid(_characteristicUuid);
  final _games = const ['TRUCO', 'POKER', 'UNO', 'CUSTOM'];
  final _names = List.generate(
    6,
    (i) => TextEditingController(text: 'Jugador ${i + 1}'),
  );
  BluetoothDevice? _device;
  BluetoothCharacteristic? _channel;
  StreamSubscription<List<int>>? _notificationSub;
  StreamSubscription<BluetoothConnectionState>? _connectionSub;
  String _game = 'TRUCO',
      _phase = 'Esperando conexión',
      _log = 'La mesa está desconectada.';
  int _players = 4;
  int? _lastPlayer;
  bool _simulated = false, _busy = false, _tableReady = false;

  bool get _connected => _simulated || (_device?.isConnected ?? false);

  @override
  void dispose() {
    _notificationSub?.cancel();
    _connectionSub?.cancel();
    for (final c in _names) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _connect() async {
    if (_simulated) return;
    setState(() {
      _busy = true;
      _log = 'Buscando ESP32 por Bluetooth LE…';
    });
    StreamSubscription<List<ScanResult>>? scanSub;
    try {
      if (!await FlutterBluePlus.isSupported) {
        throw Exception('Este dispositivo no soporta Bluetooth LE.');
      }
      if (FlutterBluePlus.isScanningNow) {
        await FlutterBluePlus.stopScan();
      }
      final found = Completer<BluetoothDevice>();
      scanSub = FlutterBluePlus.onScanResults.listen((results) {
        for (final result in results) {
          final name = result.advertisementData.advName.toUpperCase();
          final hasService = result.advertisementData.serviceUuids.contains(
            _service,
          );
          if (!found.isCompleted && (name.startsWith('ESP32') || hasService)) {
            found.complete(result.device);
          }
        }
      });
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));
      final device = await found.future.timeout(const Duration(seconds: 11));
      await FlutterBluePlus.stopScan();
      await _attach(device);
    } catch (error) {
      if (mounted) {
        setState(() => _log = 'No se pudo conectar: $error');
        _notice(
          'No encontré el ESP32. Revisa que esté encendido y anuncie BLE.',
          error: true,
        );
      }
    } finally {
      await scanSub?.cancel();
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _attach(BluetoothDevice device) async {
    await device.connect(
      license: License.nonprofit,
      timeout: const Duration(seconds: 20),
    );
    final services = await device.discoverServices();
    BluetoothCharacteristic? channel;
    for (final service in services) {
      if (service.uuid != _service) continue;
      for (final characteristic in service.characteristics) {
        if (characteristic.uuid == _characteristic) {
          channel = characteristic;
          break;
        }
      }
    }
    if (channel == null) {
      await device.disconnect();
      throw Exception('No existe el canal BLE FFE0/FFE1.');
    }
    await _notificationSub?.cancel();
    _notificationSub = channel.onValueReceived.listen(_handleData);
    await channel.setNotifyValue(true);
    await _connectionSub?.cancel();
    _connectionSub = device.connectionState.listen((state) {
      if (state == BluetoothConnectionState.disconnected && mounted) {
        setState(() {
          _device = null;
          _channel = null;
          _tableReady = false;
          _phase = 'Desconectada';
          _log = 'El ESP32 se desconectó.';
        });
      }
    });
    if (mounted) {
      setState(() {
        _device = device;
        _channel = channel;
        _phase = 'Conectada · configura la partida';
        _log = 'Conectado a ${device.remoteId}.';
      });
      _notice('ESP32 conectado. Todo bajo control, por ahora.');
    }
  }

  Future<void> _disconnect() async {
    if (_simulated) {
      setState(() {
        _simulated = false;
        _tableReady = false;
        _phase = 'Esperando conexión';
        _log = 'Modo simulado apagado.';
      });
    } else {
      await _device?.disconnect();
    }
  }

  Future<void> _send(String command) async {
    setState(() => _log = 'TX › $command');
    if (_simulated) {
      _simulate(command);
      return;
    }
    final channel = _channel;
    if (channel == null || !_connected) {
      _notice('Conecta el ESP32 antes de enviar comandos.', error: true);
      return;
    }
    try {
      await channel.write(utf8.encode('$command\n'));
    } catch (error) {
      if (mounted) {
        setState(() => _log = 'Error TX: $error');
        _notice('El comando no llegó al ESP32.', error: true);
      }
    }
  }

  void _handleData(List<int> value) {
    final message = utf8.decode(value, allowMalformed: true).trim();
    if (message.isEmpty || !mounted) return;
    setState(() => _log = 'RX ‹ $message');
    if (message.startsWith('CONFIRM_START_')) {
      setState(() => _phase = 'Mezclando y repartiendo…');
    } else if (message == 'CONFIRM_DEAL_COMPLETE') {
      setState(() {
        _phase = 'Mesa lista · pedir carta';
        _tableReady = true;
      });
      _notice('Reparto completo. Ya pueden pedir cartas.');
    } else if (message == 'SINGLE_CARD_DELIVERED') {
      setState(() => _phase = 'Mesa lista · carta entregada');
    } else if (message == 'CONFIRM_STOP') {
      setState(() {
        _phase = 'Partida detenida';
        _tableReady = false;
      });
    }
  }

  void _simulate(String command) {
    if (command.startsWith('START_')) {
      Future<void>.delayed(
        const Duration(milliseconds: 300),
        () => _handleData(utf8.encode('CONFIRM_START_$_game')),
      );
      Future<void>.delayed(
        const Duration(seconds: 3),
        () => _handleData(utf8.encode('CONFIRM_DEAL_COMPLETE')),
      );
    } else if (command == 'STOP') {
      Future<void>.delayed(
        const Duration(milliseconds: 250),
        () => _handleData(utf8.encode('CONFIRM_STOP')),
      );
    } else if (command.endsWith('_CARTA')) {
      Future<void>.delayed(
        const Duration(milliseconds: 700),
        () => _handleData(utf8.encode('SINGLE_CARD_DELIVERED')),
      );
    }
  }

  void _startGame() {
    _tableReady = false;
    _send('START_${_game}_$_players');
    setState(() => _phase = 'Esperando confirmación…');
  }

  void _askCard(int index) {
    if (!_tableReady) {
      _notice('Espera la confirmación de reparto del ESP32.', error: true);
      return;
    }
    final raw = _names[index].text.trim();
    final name = raw.isEmpty
        ? 'JUGADOR_${index + 1}'
        : raw.replaceAll(RegExp(r'\s+'), '_').toUpperCase();
    setState(() => _lastPlayer = index);
    _send('${_game}_${name}_CARTA');
  }

  void _notice(String message, {bool error = false}) =>
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: error
              ? Colors.red.shade800
              : const Color(0xFF312E81),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(11),
                  decoration: BoxDecoration(
                    color: scheme.primary,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: const Icon(Icons.style_outlined, color: Colors.white),
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Mesa BLE',
                        style: TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      Text(
                        'Repartidor ESP32',
                        style: TextStyle(color: Color(0xFFC4B5FD)),
                      ),
                    ],
                  ),
                ),
                Switch(
                  value: _simulated,
                  onChanged: _busy
                      ? null
                      : (value) => setState(() {
                          _simulated = value;
                          _tableReady = false;
                          _phase = value
                              ? 'Simulador activo'
                              : 'Esperando conexión';
                          _log = value
                              ? 'Simulando ESP32.'
                              : 'Modo simulado apagado.';
                        }),
                ),
              ],
            ),
            const SizedBox(height: 24),
            _panel(
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        _connected
                            ? Icons.bluetooth_connected
                            : Icons.bluetooth_disabled,
                        color: _connected
                            ? Colors.greenAccent
                            : Colors.blueAccent,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _connected ? 'Conectado' : 'Desconectado',
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _phase,
                    style: const TextStyle(color: Color(0xFFCBD5E1)),
                  ),
                  const SizedBox(height: 14),
                  FilledButton.icon(
                    onPressed: _busy
                        ? null
                        : (_connected ? _disconnect : _connect),
                    icon: Icon(
                      _connected ? Icons.link_off : Icons.bluetooth_searching,
                    ),
                    label: Text(
                      _busy
                          ? 'Buscando…'
                          : (_connected ? 'Desconectar' : 'Conectar ESP32'),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            _panel(
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Configurar partida',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: _games
                        .map(
                          (game) => ChoiceChip(
                            label: Text(game),
                            selected: _game == game,
                            onSelected: (_) => setState(() => _game = game),
                          ),
                        )
                        .toList(),
                  ),
                  const SizedBox(height: 16),
                  const Text('Jugadores'),
                  Slider(
                    value: _players.toDouble(),
                    min: 1,
                    max: 6,
                    divisions: 5,
                    label: '$_players',
                    onChanged: (value) =>
                        setState(() => _players = value.toInt()),
                  ),
                  ...List.generate(
                    _players,
                    (index) => Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: TextField(
                        controller: _names[index],
                        decoration: InputDecoration(
                          labelText: 'Jugador ${index + 1}',
                          filled: true,
                          fillColor: Colors.white.withValues(alpha: 0.05),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  FilledButton.icon(
                    onPressed: _connected ? _startGame : null,
                    icon: const Icon(Icons.play_arrow),
                    label: Text(
                      'Iniciar $_game · $_players jugador${_players == 1 ? '' : 'es'}',
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            if (_tableReady)
              _panel(
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Pedir carta',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: List.generate(
                        _players,
                        (index) => OutlinedButton.icon(
                          onPressed: () => _askCard(index),
                          icon: Icon(
                            _lastPlayer == index
                                ? Icons.auto_awesome
                                : Icons.add_card,
                          ),
                          label: Text(
                            _names[index].text.trim().isEmpty
                                ? 'Jugador ${index + 1}'
                                : _names[index].text.trim(),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextButton.icon(
                      onPressed: () => _send('STOP'),
                      icon: const Icon(Icons.stop_circle_outlined),
                      label: const Text('Finalizar partida'),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 16),
            _panel(
              Text(
                _log,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  color: Color(0xFF94A3B8),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _panel(Widget child) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: Colors.white.withValues(alpha: 0.055),
      borderRadius: BorderRadius.circular(18),
      border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
    ),
    child: child,
  );
}
