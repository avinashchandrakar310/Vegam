// ignore_for_file: deprecated_member_use
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart' as launcher;
import 'dart:async';
import 'dart:io';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:fast_copy_app/src/rust/api/simple.dart';
import 'package:fast_copy_app/src/rust/frb_generated.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init();
  runApp(const VegamApp());
}

enum AppThemeOption { system, light, dark, amoled }

class QueuedItem {
  final String name;
  final String path;
  final int sizeBytes;
  final IconData icon;
  QueuedItem({required this.name, required this.path, required this.sizeBytes, required this.icon});
}

class HistoryEntry {
  final String title;
  final String folder;
  final String meta;
  final bool isSent;
  HistoryEntry({required this.title, required this.folder, required this.meta, required this.isSent});
}

class VegamApp extends StatefulWidget {
  const VegamApp({super.key});
  @override
  State<VegamApp> createState() => _VegamAppState();
}

class _VegamAppState extends State<VegamApp> {
  AppThemeOption _themeOption = AppThemeOption.system;

  ThemeMode get _themeMode {
    if (_themeOption == AppThemeOption.system) return ThemeMode.system;
    if (_themeOption == AppThemeOption.light) return ThemeMode.light;
    return ThemeMode.dark;
  }

  
  @override
  Widget build(BuildContext context) {
    final isAmoled = _themeOption == AppThemeOption.system;
    return MaterialApp(
      title: 'Vegam',
      debugShowCheckedModeBanner: false,
      themeMode: _themeMode,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal, brightness: Brightness.light)
            .copyWith(onSurface: Colors.black, onSurfaceVariant: Colors.black87),
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFFF6F8F9),
        textTheme: const TextTheme(
          bodyLarge: TextStyle(color: Colors.black, fontWeight: FontWeight.w500),
          bodyMedium: TextStyle(color: Colors.black, fontWeight: FontWeight.w500),
          bodySmall: TextStyle(color: Colors.black87, fontWeight: FontWeight.w500),
          titleMedium: TextStyle(color: Colors.black, fontWeight: FontWeight.w700),
          titleLarge: TextStyle(color: Colors.black, fontWeight: FontWeight.w800),
        ),
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal, brightness: Brightness.dark)
            .copyWith(surface: isAmoled ? Colors.black : const Color(0xFF14181B), onSurface: Colors.white),
        useMaterial3: true,
        scaffoldBackgroundColor: isAmoled ? Colors.black : const Color(0xFF0E1113),
        cardTheme: CardThemeData(
          color: isAmoled ? const Color(0xFF101316) : const Color(0xFF181D20),
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: isAmoled ? Colors.white12 : Colors.white10),
          ),
        ),
        textTheme: const TextTheme(
          bodyLarge: TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
          bodyMedium: TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
          bodySmall: TextStyle(color: Colors.white70, fontWeight: FontWeight.w500),
          titleMedium: TextStyle(color: Colors.white, fontWeight: FontWeight.w700),
          titleLarge: TextStyle(color: Colors.white, fontWeight: FontWeight.w800),
        ),
      ),
      home: VegamMainShell(
        themeOption: _themeOption,
        onThemeChanged: (opt) => setState(() => _themeOption = opt),
      ),
    );
  }
}

class VegamMainShell extends StatefulWidget {
  final AppThemeOption themeOption;
  final ValueChanged<AppThemeOption> onThemeChanged;
  const VegamMainShell({super.key, required this.themeOption, required this.onThemeChanged});
  @override
  State<VegamMainShell> createState() => _VegamMainShellState();
}

class _VegamMainShellState extends State<VegamMainShell> {
  int _tabIndex = 0;
  String _myIp = '...';
  String _baseSaveFolder = '';
  String _deviceName = Platform.isMacOS ? Platform.localHostname.replaceAll('.local', '').replaceAll('-', ' ') : 'Android Device';
  static const _native = MethodChannel('vegam/native');
  Process? _caff;
  bool _smartAutoSort = true;
  bool _isDragging = false;
  String _toastMessage = '';
  bool _isError = false;
  bool _isReceivingNow = false;
  String _liveFileName = '';
  double _livePercent = 0.0;
  String _liveBytesText = '';
  String _liveSpeedText = '';
  bool _isTransferring = false;
  bool _isPaused = false;
  bool _isScanning = false;

  List<DiscoveredDevice> _devices = [];
  final List<QueuedItem> _queue = [];
  final List<HistoryEntry> _history = [];
  Timer? _radarTimer;
  Timer? _progressTimer;

  String get _deviceType => Platform.isMacOS ? 'macOS' : 'Android';

  @override
  void initState() {
    super.initState();
    _initSystem();
  }

  @override
  void dispose() {
    _radarTimer?.cancel();
    _progressTimer?.cancel();
    WakelockPlus.disable();
    super.dispose();
  }

  String _cleanError(Object e) {
    final raw = e.toString().split('\n').first.replaceAll('AnyhowException(', '').replaceAll(')', '').trim();
    if (raw.contains('Broken pipe') || raw.contains('os error 32') || raw.contains('Connection reset') || raw.contains('early eof')) {
      return 'Connection lost mid-transfer — keep both devices on same Wi-Fi/Hotspot';
    }
    return raw;
  }

  Future<void> _setKeepAlive(bool active) async {
    try {
      if (Platform.isAndroid) {
        await _native.invokeMethod(active ? 'startKeepAlive' : 'stopKeepAlive');
      } else if (Platform.isMacOS) {
        if (active) {
          _caff ??= await Process.start('caffeinate', ['-i', '-s']);
        } else {
          _caff?.kill();
          _caff = null;
        }
      }
    } catch (_) {}
  }

  Future<void> _initSystem() async {
    final dir = Platform.isAndroid ? Directory('/storage/emulated/0/Download') : await getDownloadsDirectory();
    final resolved = (dir != null && await dir.exists()) ? dir.path : (await getApplicationDocumentsDirectory()).path;
    if (mounted) setState(() => _baseSaveFolder = resolved);

    try {
      if (Platform.isAndroid) {
      try {
        final realName = await _native.invokeMethod<String>('getDeviceName');
        if (realName != null && realName.trim().isNotEmpty && mounted) {
          setState(() => _deviceName = realName.trim());
        }
      } catch (_) {}
    }
    final ip = await startPresenceBeacon(deviceName: _deviceName, deviceType: _deviceType);
      if (mounted) setState(() => _myIp = ip);
    } catch (_) {
      if (mounted) setState(() => _myIp = 'Offline');
    }

    _listenIncomingLoop();
    _scanOnce();

    _radarTimer = Timer.periodic(const Duration(seconds: 5), (_) { if (_isTransferring) return; if (_devices.isNotEmpty && DateTime.now().second % 30 >= 5) return;
      if (!_isTransferring && !_isReceivingNow && !_isScanning) _scanOnce();
    });

    _progressTimer = Timer.periodic(const Duration(milliseconds: 200), (_) async {
      final p = await getLiveProgress();
      if (mounted && p.totalBytes > BigInt.zero) {
        final doneMb = (p.bytesDone.toDouble() / (1024 * 1024)).toStringAsFixed(1);
        final totMb = (p.totalBytes.toDouble() / (1024 * 1024)).toStringAsFixed(1);
        final pctText = (p.percent * 100).toStringAsFixed(0);
        final spdText = '${p.speedMbps.toStringAsFixed(1)} MB/s';
        setState(() {
          _isReceivingNow = p.isReceiving;
          _liveFileName = p.fileName;
          _livePercent = p.percent;
          _liveBytesText = '$doneMb / $totMb MB ($pctText%)';
          _liveSpeedText = spdText;
        });
      } else if (mounted && _isReceivingNow && !p.isReceiving) {
        setState(() => _isReceivingNow = false);
      }
    });
  }
  Future<String> _routeReceivedFile(String fileName) async {
    final srcFile = File('$_baseSaveFolder/$fileName');
    if (!_smartAutoSort || !await srcFile.exists()) return _baseSaveFolder;
    final lower = fileName.toLowerCase();
    String sub = '';
    if (lower.endsWith('.mp4') || lower.endsWith('.mkv') || lower.endsWith('.mov') || lower.endsWith('.jpg') || lower.endsWith('.png')) {
      sub = 'Vegam_Media';
    } else if (lower.endsWith('.pdf') || lower.endsWith('.doc') || lower.endsWith('.docx') || lower.endsWith('.txt')) {
      sub = 'Vegam_Docs';
    }
    if (sub.isEmpty) return _baseSaveFolder;
    final targetDir = Directory('$_baseSaveFolder/$sub');
    if (!await targetDir.exists()) await targetDir.create(recursive: true);
    try {
      await srcFile.rename('${targetDir.path}/$fileName');
      return targetDir.path;
    } catch (_) {
      return _baseSaveFolder;
    }
  }

  Future<void> _listenIncomingLoop() async {
    while (mounted) {
      if (_baseSaveFolder.isEmpty) {
        await Future.delayed(const Duration(milliseconds: 300));
        continue;
      }
      try {
        await _setKeepAlive(true);
        final res = await receiveSingleFile(saveDir: _baseSaveFolder);
        await _setKeepAlive(false);
        if (!mounted) break;
        final savedIn = await _routeReceivedFile(res.fileName);
        final mb = (res.bytesTransferred.toDouble() / (1024 * 1024)).toStringAsFixed(2);
        final spd = res.speedMbps.toStringAsFixed(1);
        setState(() {
          _isReceivingNow = false;
          _isError = false;
          _toastMessage = 'Received "${res.fileName}" ($mb MB) • $spd MB/s';
          _livePercent = 1.0;
          _history.insert(0, HistoryEntry(title: res.fileName, folder: savedIn, meta: '$mb MB • $spd MB/s', isSent: false));
        });
      } catch (_) {
        await _setKeepAlive(false);
        if (mounted) setState(() => _isReceivingNow = false);
        await Future.delayed(const Duration(milliseconds: 400));
      }
    }
  }

  Future<void> _scanOnce() async {
    if (_isScanning || _isTransferring) return;
    setState(() => _isScanning = true);
    try {
      final found = await scanDevices(timeoutSecs: BigInt.from(1));
      if (mounted) setState(() => _devices = found.where((d) => d.ip != _myIp && !d.ip.startsWith('192.0.0.')).toList());
    } catch (_) {
    } finally {
      if (mounted) setState(() => _isScanning = false);
    }
  }

  Future<void> _changeSaveFolder() async {
    final chosen = await FilePicker.getDirectoryPath();
    if (chosen != null) setState(() => _baseSaveFolder = chosen);
  }

  Future<void> _handleDroppedPaths(List<String> paths) async {
    int count = 0;
    for (final p in paths) {
      final type = FileSystemEntity.typeSync(p);
      if (type == FileSystemEntityType.file) {
        final name = p.split(Platform.pathSeparator).last;
        if (!name.startsWith('.')) {
          _queue.add(QueuedItem(name: name, path: p, sizeBytes: File(p).lengthSync(), icon: Icons.insert_drive_file_rounded));
          count++;
        }
      } else if (type == FileSystemEntityType.directory) {
        await for (final entity in Directory(p).list(recursive: true, followLinks: false)) {
          if (entity is File) {
            final name = entity.path.split(Platform.pathSeparator).last;
            if (!name.startsWith('.')) {
              _queue.add(QueuedItem(name: name, path: entity.path, sizeBytes: entity.lengthSync(), icon: Icons.folder_rounded));
              count++;
            }
          }
        }
      }
    }
    if (count > 0 && mounted) setState(() { _tabIndex = 1; _isError = false; _toastMessage = ''; });
  }

  Future<void> _addFiles() async {
    final picked = await FilePicker.pickFiles();
    if (picked.isEmpty) return;
    setState(() {
      _tabIndex = 1; _isError = false; _toastMessage = '';
      for (final f in picked) {
        if (f.path != null) _queue.add(QueuedItem(name: f.name, path: f.path!, sizeBytes: File(f.path!).lengthSync(), icon: Icons.insert_drive_file_rounded));
      }
    });
  }

  Future<void> _addMedia() async {
    final picked = await FilePicker.pickFiles(type: FileType.media);
    if (picked.isEmpty) return;
    setState(() {
      _tabIndex = 1; _isError = false; _toastMessage = '';
      for (final f in picked) {
        if (f.path != null) _queue.add(QueuedItem(name: f.name, path: f.path!, sizeBytes: File(f.path!).lengthSync(), icon: Icons.perm_media_rounded));
      }
    });
  }

  Future<void> _addFolder() async {
    final dirPath = await FilePicker.getDirectoryPath();
    if (dirPath != null) await _handleDroppedPaths([dirPath]);
  }

  Future<void> _addTextNote() async {
    final ctrl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Send Text or Link'),
        content: TextField(controller: ctrl, maxLines: 4, autofocus: true, decoration: const InputDecoration(hintText: 'Paste link or message...', border: OutlineInputBorder())),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('Add')),
        ],
      ),
    );
    if (text != null && text.isNotEmpty) {
      final tmp = await getTemporaryDirectory();
      final ts = DateTime.now().millisecondsSinceEpoch;
      final file = File('${tmp.path}/Note_$ts.txt');
      await file.writeAsString(text);
      setState(() {
        _tabIndex = 1; _isError = false; _toastMessage = '';
        _queue.add(QueuedItem(name: 'Note_$ts.txt', path: file.path, sizeBytes: text.length, icon: Icons.text_snippet_rounded));
      });
    }
  }

  Future<void> _showManualIpDialog() async {
    final ctrl = TextEditingController();
    final ip = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Send via IP'),
        content: TextField(controller: ctrl, autofocus: true, decoration: const InputDecoration(hintText: 'e.g. 10.124.163.176', border: OutlineInputBorder())),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('Send')),
        ],
      ),
    );
    if (ip != null && ip.isNotEmpty) await _sendQueueTo(ip, ip);
  }

  Future<void> _sendQueueTo(String targetIp, String targetName) async {
    if (_queue.isEmpty) {
      await _addFiles();
      if (_queue.isEmpty) return;
    }
    await WakelockPlus.enable();
    await _setKeepAlive(true);
    setState(() { _isTransferring = true; _isPaused = false; _isError = false; _livePercent = 0.0; });
    final items = List<QueuedItem>.from(_queue);
    try {
      for (int i = 0; i < items.length; i++) {
        final item = items[i];
        setState(() => _toastMessage = 'Sending (${i + 1}/${items.length}) "${item.name}" to $targetName...');
        TransferResult? res;
        for (int attempt = 1; attempt <= 2; attempt++) {
          try {
            res = await sendFile(targetIp: targetIp, filePath: item.path);
            break;
          } catch (err) {
            if (attempt == 2) rethrow;
            setState(() => _toastMessage = 'Reconnecting (${i + 1}/${items.length}) "${item.name}"...');
            await Future.delayed(const Duration(seconds: 2));
          }
        }
        res!;
        final mb = (res.bytesTransferred.toDouble() / (1024 * 1024)).toStringAsFixed(2);
        final spd = res.speedMbps.toStringAsFixed(1);
        setState(() {
          _isError = false;
          _toastMessage = 'Sent "${res!.fileName}" ($mb MB) • $spd MB/s';
          _history.insert(0, HistoryEntry(title: res.fileName, folder: 'Sent to $targetName', meta: '$mb MB • $spd MB/s', isSent: true));
        });
      }
      setState(() => _queue.clear());
    } catch (e) {
      setState(() { _isError = true; _toastMessage = _cleanError(e); });
    } finally {
      await _setKeepAlive(false);
      await WakelockPlus.disable();
      if (mounted) setState(() { _isTransferring = false; _isPaused = false; });
    }
  }

  Future<void> _togglePause() async {
    final next = !_isPaused;
    await setTransferPaused(paused: next);
    setState(() => _isPaused = next);
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  
  Future<void> _checkForUpdates({bool silent = false}) async {
    try {
      final apiUrl = Uri.https('api.github.com', '/repos/avinashchandrakar310/Vegam/releases/latest');
      final res = await http.get(apiUrl, headers: {'Accept': 'application/vnd.github+json', 'User-Agent': 'Vegam-App', 'User-Agent': 'Vegam-App'}).timeout(const Duration(seconds: 6));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final latestTag = (data['tag_name'] ?? '').toString();
        if (latestTag.isNotEmpty && latestTag != 'v1.4.2') {
          if (!mounted) return;
          final fileName = Platform.isAndroid ? 'app-arm64-v8a-release.apk' : 'Vegam.dmg';
          final dlUrl = Uri.https('api.github.com', '/avinashchandrakar310/Vegam/releases/download/$latestTag/$fileName');
          showDialog(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text('⚡ Update Available ($latestTag)'),
              content: Text('A newer version of Vegam ($latestTag) is ready. You are on v1.4.2.'),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Later')),
                FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    launcher.launchUrl(dlUrl, mode: launcher.LaunchMode.externalApplication);
                  },
                  icon: const Icon(Icons.download_rounded),
                  label: const Text('Update Now'),
                ),
              ],
            ),
          );
        } else if (!silent && mounted) {
          showDialog(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('✅ Up to Date'),
              content: const Text('You are running the latest version of Vegam (v1.4.2).'),
              actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
            ),
          );
        }
      }
    } catch (_) {
      if (!silent && mounted) {
        setState(() => _toastMessage = 'Offline — could not check updates');
      }
    }
  }

  Future<void> _openBugReport() async {
    final issueUrl = Uri.https('api.github.com', '/avinashchandrakar310/Vegam/issues/new', {'title': 'Bug Report (v1.4.2)'});
    await launcher.launchUrl(issueUrl, mode: launcher.LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    final isWide = MediaQuery.of(context).size.width >= 640;
    final pages = [_buildReceivePage(), _buildSendPage(), _buildHistoryPage(), _buildSettingsPage()];

    return DropTarget(
      onDragEntered: (_) => setState(() => _isDragging = true),
      onDragExited: (_) => setState(() => _isDragging = false),
      onDragDone: (details) async {
        setState(() => _isDragging = false);
        await _handleDroppedPaths(details.files.map((e) => e.path).toList());
      },
      child: Stack(
        children: [
          Scaffold(
            bottomNavigationBar: isWide ? null : NavigationBar(
              selectedIndex: _tabIndex,
              onDestinationSelected: (i) => setState(() => _tabIndex = i),
              destinations: const [
                NavigationDestination(icon: Icon(Icons.wifi_tethering_rounded), label: 'Receive'),
                NavigationDestination(icon: Icon(Icons.send_rounded), label: 'Send'),
                NavigationDestination(icon: Icon(Icons.history_rounded), label: 'History'),
                NavigationDestination(icon: Icon(Icons.settings_rounded), label: 'Settings'),
              ],
            ),
            body: SafeArea(
              child: Row(
                children: [
                  if (isWide)
                    NavigationRail(
                      selectedIndex: _tabIndex,
                      onDestinationSelected: (i) => setState(() => _tabIndex = i),
                      extended: MediaQuery.of(context).size.width >= 860,
                      leading: const Padding(
                        padding: EdgeInsets.symmetric(vertical: 16),
                        child: CircleAvatar(radius: 18, backgroundColor: Colors.teal, child: Icon(Icons.bolt_rounded, color: Colors.white, size: 20)),
                      ),
                      destinations: const [
                        NavigationRailDestination(icon: Icon(Icons.wifi_tethering_rounded), label: Text('Receive')),
                        NavigationRailDestination(icon: Icon(Icons.send_rounded), label: Text('Send')),
                        NavigationRailDestination(icon: Icon(Icons.history_rounded), label: Text('History')),
                        NavigationRailDestination(icon: Icon(Icons.settings_rounded), label: Text('Settings')),
                      ],
                    ),
                  if (isWide) const VerticalDivider(width: 1, thickness: 1),
                  Expanded(child: pages[_tabIndex]),
                ],
              ),
            ),
          ),
          if (_isDragging)
            Positioned.fill(
              child: IgnorePointer(
                child: Container(
                  margin: const EdgeInsets.all(20),
                  decoration: BoxDecoration(color: Colors.teal.withValues(alpha: 0.22), borderRadius: BorderRadius.circular(24), border: Border.all(color: Colors.teal, width: 3)),
                  child: const Center(child: Text('Drop Files or Folders Here', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800))),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildReceivePage() {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              CircleAvatar(radius: 48, backgroundColor: Colors.teal, child: Icon(Platform.isMacOS ? Icons.laptop_mac : Icons.smartphone, size: 46, color: Colors.white)),
              const SizedBox(height: 18),
              Text(_deviceName, style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
              const SizedBox(height: 6),
              Text('IP: $_myIp  •  8x Turbo Engine', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: Colors.teal)),
              const SizedBox(height: 24),
              if (_isReceivingNow) ...[
                Card(
                  color: Colors.teal.withValues(alpha: 0.14),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.downloading_rounded, color: Colors.teal),
                            const SizedBox(width: 8),
                            Expanded(child: Text(_liveFileName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800))),
                            Text(_liveSpeedText, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: Colors.teal)),
                          ],
                        ),
                        const SizedBox(height: 10),
                        LinearProgressIndicator(value: _livePercent > 0 ? _livePercent : null),
                        const SizedBox(height: 6),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text('Received: $_liveBytesText', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                            TextButton.icon(
                              onPressed: () async {
                                await cancelActiveTransfer();
                                setState(() { _isReceivingNow = false; _toastMessage = 'Transfer cancelled'; });
                              },
                              icon: const Icon(Icons.cancel_rounded, size: 18, color: Colors.redAccent),
                              label: const Text('Cancel', style: TextStyle(color: Colors.redAccent)),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
              ] else if (_toastMessage.isNotEmpty) ...[
                Card(color: _isError ? Colors.red.withValues(alpha: 0.15) : null, child: ListTile(leading: Icon(_isError ? Icons.error_outline_rounded : Icons.check_circle_rounded, color: _isError ? Colors.redAccent : Colors.teal), title: Text(_toastMessage, style: TextStyle(fontSize: 13, color: _isError ? Colors.redAccent : null)))),
                const SizedBox(height: 16),
              ],
              Card(
                child: ListTile(
                  leading: const Icon(Icons.folder_rounded, color: Colors.teal),
                  title: Text(_smartAutoSort ? 'Smart Auto-Sort (Media / Docs / Downloads)' : 'Save Destination'),
                  subtitle: Text(_baseSaveFolder, maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: TextButton(onPressed: _changeSaveFolder, child: const Text('Change')),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSendPage() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Selection', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(child: _MinimalTile(icon: Icons.insert_drive_file_rounded, label: 'Files', onTap: _isTransferring ? null : _addFiles)),
              const SizedBox(width: 12),
              Expanded(child: _MinimalTile(icon: Icons.perm_media_rounded, label: 'Media', onTap: _isTransferring ? null : _addMedia)),
              const SizedBox(width: 12),
              Expanded(child: _MinimalTile(icon: Icons.folder_rounded, label: 'Folder', onTap: _isTransferring ? null : _addFolder)),
              const SizedBox(width: 12),
              Expanded(child: _MinimalTile(icon: Icons.text_fields_rounded, label: 'Text', onTap: _isTransferring ? null : _addTextNote)),
            ],
          ),
          if (_queue.isNotEmpty) ...[
            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text('Selected (${_queue.length})', style: const TextStyle(fontWeight: FontWeight.w700)),
                        TextButton(onPressed: _isTransferring ? null : () => setState(() => _queue.clear()), child: const Text('Clear')),
                      ],
                    ),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 120),
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: _queue.length,
                        itemBuilder: (ctx, idx) {
                          final item = _queue[idx];
                          return ListTile(
                            dense: true, contentPadding: EdgeInsets.zero,
                            leading: Icon(item.icon, size: 18, color: Colors.teal),
                            title: Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: Text(_formatSize(item.sizeBytes)),
                            trailing: IconButton(icon: const Icon(Icons.close, size: 16), onPressed: _isTransferring ? null : () => setState(() => _queue.removeAt(idx))),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          if (_isTransferring || _toastMessage.isNotEmpty) ...[
            const SizedBox(height: 12),
            Card(
              color: _isError ? Colors.red.withValues(alpha: 0.15) : null,
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(child: Text(_toastMessage, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: _isError ? Colors.redAccent : null))),
                        if (_isTransferring) Text(_liveSpeedText, style: const TextStyle(fontWeight: FontWeight.w800, color: Colors.teal)),
                      ],
                    ),
                    if (_isTransferring) ...[
                      const SizedBox(height: 10),
                      LinearProgressIndicator(value: _livePercent > 0 ? _livePercent : null),
                      const SizedBox(height: 6),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(_liveBytesText, style: const TextStyle(fontSize: 12)),
                          Row(
                            children: [
                              TextButton.icon(onPressed: _togglePause, icon: Icon(_isPaused ? Icons.play_arrow : Icons.pause, size: 18), label: Text(_isPaused ? 'Resume' : 'Pause')),
                              TextButton.icon(
                                onPressed: () async { await cancelActiveTransfer(); },
                                icon: const Icon(Icons.cancel_rounded, size: 18, color: Colors.redAccent),
                                label: const Text('Cancel', style: TextStyle(color: Colors.redAccent)),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ]
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 20),
          Row(
            children: [
              const Text('Nearby Devices', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
              const SizedBox(width: 8),
              if (_isScanning) const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
              const Spacer(),
              IconButton(onPressed: _isTransferring ? null : _showManualIpDialog, icon: const Icon(Icons.tag_rounded), tooltip: 'Manual IP'),
              IconButton(onPressed: _isScanning ? null : _scanOnce, icon: const Icon(Icons.refresh_rounded), tooltip: 'Scan'),
            ],
          ),
          const SizedBox(height: 8),
          Expanded(
            child: _devices.isEmpty
                ? Center(child: Text(Platform.isMacOS ? 'Drag & drop files anywhere or tap above' : 'Looking for nearby devices...', style: const TextStyle(fontWeight: FontWeight.w600)))
                : ListView.builder(
                    itemCount: _devices.length,
                    itemBuilder: (context, index) {
                      final d = _devices[index];
                      return Card(
                        margin: const EdgeInsets.only(bottom: 12),
                        child: ListTile(
                          contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                          leading: CircleAvatar(radius: 25, backgroundColor: Colors.teal, child: Icon(d.deviceType == 'macOS' ? Icons.laptop_mac : Icons.smartphone, color: Colors.white)),
                          title: Text(d.name, style: const TextStyle(fontSize: 16)),
                          subtitle: Text('${d.deviceType} • ${d.ip}'),
                          trailing: const Icon(Icons.send_rounded, color: Colors.teal),
                          onTap: _isTransferring ? null : () => _sendQueueTo(d.ip, d.name),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildHistoryPage() {
    return Padding(
      padding: const EdgeInsets.all(28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text('Transfer History', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
              if (_history.isNotEmpty) TextButton.icon(onPressed: () => setState(() => _history.clear()), icon: const Icon(Icons.delete_outline_rounded), label: const Text('Clear')),
            ],
          ),
          const SizedBox(height: 16),
          Expanded(
            child: _history.isEmpty
                ? const Center(child: Text('No files sent or received yet.', style: TextStyle(fontWeight: FontWeight.w600)))
                : ListView.builder(
                    itemCount: _history.length,
                    itemBuilder: (ctx, i) {
                      final h = _history[i];
                      return Card(
                        margin: const EdgeInsets.only(bottom: 10),
                        child: ListTile(
                          leading: CircleAvatar(backgroundColor: Colors.teal.withValues(alpha: 0.15), child: Icon(h.isSent ? Icons.north_east : Icons.south_west, color: Colors.teal)),
                          title: Text(h.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text('${h.folder}\n${h.meta}'),
                          isThreeLine: true,
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildSettingsPage() {
    final nameCtrl = TextEditingController(text: _deviceName);
    return ListView(
      padding: const EdgeInsets.all(28),
      children: [
        const Text('Settings', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
        const SizedBox(height: 18),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Theme Mode', style: TextStyle(fontWeight: FontWeight.w700)),
                const SizedBox(height: 12),
                SegmentedButton<AppThemeOption>(
                  segments: const [
                    ButtonSegment(value: AppThemeOption.system, label: Text('System')),
                    ButtonSegment(value: AppThemeOption.light, label: Text('Light')),
                    ButtonSegment(value: AppThemeOption.dark, label: Text('Dark')),
                    ButtonSegment(value: AppThemeOption.amoled, label: Text('AMOLED')),
                  ],
                  selected: {widget.themeOption},
                  onSelectionChanged: (s) => widget.onThemeChanged(s.first),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.badge_rounded, color: Colors.teal),
                title: const Text('Device Alias'),
                subtitle: Text(_deviceName),
                onTap: () async {
                  final updated = await showDialog<String>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      title: const Text('Device Name'),
                      content: TextField(controller: nameCtrl, autofocus: true),
                      actions: [
                        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                        FilledButton(onPressed: () => Navigator.pop(ctx, nameCtrl.text.trim()), child: const Text('Save')),
                      ],
                    ),
                  );
                  if (updated != null && updated.isNotEmpty) setState(() => _deviceName = updated);
                },
              ),
              const Divider(height: 1),
              ListTile(leading: const Icon(Icons.folder_rounded, color: Colors.teal), title: const Text('Save Destination'), subtitle: Text(_baseSaveFolder), onTap: _changeSaveFolder),
              const Divider(height: 1),
              ListTile(
            leading: const Icon(Icons.system_update_rounded, color: Colors.teal),
            title: const Text('Check for Updates'),
            subtitle: const Text('Current version: v1.4.2'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _checkForUpdates(silent: false),
          ),
          ListTile(
            leading: const Icon(Icons.bug_report_rounded, color: Colors.orangeAccent),
            title: const Text('Report a Bug / Request Feature'),
            subtitle: const Text('Send feedback directly to developer'),
            trailing: const Icon(Icons.open_in_new, size: 18),
            onTap: _openBugReport,
          ),
          const Divider(),
          SwitchListTile(secondary: const Icon(Icons.auto_awesome_mosaic_rounded, color: Colors.teal), title: const Text('Smart Auto-Sort Folders'), value: _smartAutoSort, onChanged: (v) => setState(() => _smartAutoSort = v)),
            ],
          ),
        ),
      ],
    );
  }
}

class _MinimalTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  const _MinimalTile({required this.icon, required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 16),
        decoration: BoxDecoration(color: Colors.teal.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(16)),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [Icon(icon, size: 24, color: Colors.teal), const SizedBox(height: 6), Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700))],
        ),
      ),
    );
  }
}
