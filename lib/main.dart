import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Color(0xFF0B57D0),
      statusBarIconBrightness: Brightness.light,
    ),
  );
  runApp(const LectorWaterCadApp());
}

class LectorWaterCadApp extends StatelessWidget {
  const LectorWaterCadApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Lector para WaterCAD',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF0B57D0)),
        useMaterial3: true,
      ),
      home: const WebViewScreen(),
    );
  }
}

class WebViewScreen extends StatefulWidget {
  const WebViewScreen({super.key});

  @override
  State<WebViewScreen> createState() => _WebViewScreenState();
}

class _WebViewScreenState extends State<WebViewScreen> with WidgetsBindingObserver {
  static const MethodChannel _intentChannel =
      MethodChannel('com.watercad.lector/inp_intent');

  late final WebViewController _controller;
  bool _pageReady = false;
  Map<String, String>? _queuedInp;
  bool _pendingRescanAfterSettings = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _intentChannel.setMethodCallHandler((call) async {
      if (call.method == 'onInpReceived') {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        final fileName = (args['fileName'] ?? 'modelo.inp').toString();
        final content = (args['content'] ?? '').toString();
        await _saveToHistory(fileName, content, 'WhatsApp / Externo');
        _deliverInpToWebView(fileName, content);
      }
    });

    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFFF6F8FC))
      ..addJavaScriptChannel(
        'AndroidBridge',
        onMessageReceived: (JavaScriptMessage message) async {
          await _handleJsMessage(message.message);
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (String url) async {
            _pageReady = true;
            if (_queuedInp != null) {
              final item = _queuedInp!;
              _queuedInp = null;
              await _injectInp(item['fileName']!, item['content']!);
            }
            await _checkInitialIntentInp();
            await _pushHistoryToWebView();
          },
        ),
      )
      ..loadFlutterAsset('assets/web/index.html');
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _pendingRescanAfterSettings) {
      _pendingRescanAfterSettings = false;
      _runDeviceScan();
    }
  }

  Future<Directory> _getHistoryDir() async {
    final docDir = await getApplicationDocumentsDirectory();
    final histDir = Directory('${docDir.path}/recent_inp');
    if (!await histDir.exists()) {
      await histDir.create(recursive: true);
    }
    return histDir;
  }

  Future<File> _getHistoryIndexFile() async {
    final docDir = await getApplicationDocumentsDirectory();
    return File('${docDir.path}/recent_inp_index.json');
  }

  Future<List<Map<String, dynamic>>> _loadHistoryList() async {
    try {
      final indexFile = await _getHistoryIndexFile();
      if (!await indexFile.exists()) return [];
      final raw = await indexFile.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.map((e) => Map<String, dynamic>.from(e as Map)).toList();
      }
    } catch (_) {}
    return [];
  }

  Future<void> _saveHistoryList(List<Map<String, dynamic>> list) async {
    final indexFile = await _getHistoryIndexFile();
    await indexFile.writeAsString(jsonEncode(list), flush: true);
  }

  Future<void> _saveToHistory(String fileName, String content, String source) async {
    try {
      if (content.trim().isEmpty) return;
      final histDir = await _getHistoryDir();
      final list = await _loadHistoryList();

      // Remove existing entry with same fileName to avoid clutter and keep latest
      final existingIdx = list.indexWhere((e) => e['fileName'] == fileName);
      if (existingIdx >= 0) {
        final oldCached = list[existingIdx]['cachedName']?.toString();
        if (oldCached != null) {
          final oldFile = File('${histDir.path}/$oldCached');
          if (await oldFile.exists()) {
            await oldFile.delete();
          }
        }
        list.removeAt(existingIdx);
      }

      final now = DateTime.now();
      final id = now.millisecondsSinceEpoch.toString();
      final safeBase = fileName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      final cachedName = '${id}_$safeBase';
      final targetFile = File('${histDir.path}/$cachedName');
      await targetFile.writeAsString(content, flush: true);

      // Quick count of junctions & pipes for preview metadata
      int nodeCount = 0;
      int pipeCount = 0;
      String sec = '';
      for (final rawLine in content.split(RegExp(r'\r?\n'))) {
        final line = rawLine.split(';').first.trim();
        if (line.isEmpty) continue;
        if (line.startsWith('[') && line.endsWith(']')) {
          sec = line.substring(1, line.length - 1).trim().toUpperCase();
          continue;
        }
        if (sec == 'JUNCTIONS' || sec == 'RESERVOIRS' || sec == 'TANKS') nodeCount++;
        if (sec == 'PIPES') pipeCount++;
      }

      list.insert(0, {
        'id': id,
        'fileName': fileName,
        'cachedName': cachedName,
        'source': source,
        'openedAt': now.toIso8601String(),
        'size': utf8.encode(content).length,
        'nodes': nodeCount,
        'pipes': pipeCount,
      });

      // Keep max 30 recent files
      while (list.length > 30) {
        final removed = list.removeLast();
        final remCached = removed['cachedName']?.toString();
        if (remCached != null) {
          final f = File('${histDir.path}/$remCached');
          if (await f.exists()) await f.delete();
        }
      }

      await _saveHistoryList(list);
      await _pushHistoryToWebView();
    } catch (e) {
      debugPrint('Error guardando historial: $e');
    }
  }

  Future<void> _pushHistoryToWebView() async {
    if (!_pageReady) return;
    final list = await _loadHistoryList();
    final encoded = jsonEncode(list);
    await _controller.runJavaScript(
      'if (window.onHistoryLoaded) { window.onHistoryLoaded($encoded); }',
    );
  }

  Future<void> _runDeviceScan() async {
    try {
      final res = await _intentChannel.invokeMapMethod<String, dynamic>('scanDeviceInpFiles');
      if (res != null && _pageReady) {
        final encoded = jsonEncode(res);
        await _controller.runJavaScript(
          'if (window.onDeviceScanResult) { window.onDeviceScanResult($encoded); }',
        );
      }
    } catch (e) {
      debugPrint('Error escaneando celular: $e');
    }
  }

  Future<void> _checkInitialIntentInp() async {
    try {
      final result = await _intentChannel.invokeMapMethod<String, dynamic>(
        'getInitialInp',
      );
      if (result != null && result['content'] != null) {
        final fileName = (result['fileName'] ?? 'modelo.inp').toString();
        final content = result['content'].toString();
        await _saveToHistory(fileName, content, 'WhatsApp / Externo');
        _deliverInpToWebView(fileName, content);
      }
    } catch (_) {}
  }

  void _deliverInpToWebView(String fileName, String content) {
    if (_pageReady) {
      _injectInp(fileName, content);
    } else {
      _queuedInp = {'fileName': fileName, 'content': content};
    }
  }

  Future<void> _injectInp(String fileName, String content) async {
    final safeName = jsonEncode(fileName);
    final safeContent = jsonEncode(content);
    await _controller.runJavaScript(
      'if (window.loadExternalInp) { window.loadExternalInp($safeName, $safeContent); }',
    );
  }

  Future<void> _handleJsMessage(String raw) async {
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final action = data['action']?.toString();

      if (action == 'pickInp') {
        final result = await FilePicker.platform.pickFiles(
          type: FileType.any,
          withData: true,
        );
        if (result != null && result.files.isNotEmpty) {
          final file = result.files.first;
          String content;
          if (file.bytes != null) {
            content = utf8.decode(file.bytes!, allowMalformed: true);
          } else if (file.path != null) {
            content = await File(file.path!).readAsString();
          } else {
            return;
          }
          await _saveToHistory(file.name, content, 'Explorador');
          await _injectInp(file.name, content);
        }
      } else if (action == 'getHistory') {
        await _pushHistoryToWebView();
      } else if (action == 'openHistoryItem') {
        final id = data['id']?.toString();
        if (id == null) return;
        final list = await _loadHistoryList();
        final item = list.firstWhere((e) => e['id'] == id, orElse: () => {});
        if (item.isNotEmpty) {
          final histDir = await _getHistoryDir();
          final file = File('${histDir.path}/${item['cachedName']}');
          if (await file.exists()) {
            final content = await file.readAsString();
            final fileName = item['fileName'].toString();
            await _saveToHistory(fileName, content, item['source']?.toString() ?? 'Historial');
            await _injectInp(fileName, content);
          }
        }
      } else if (action == 'deleteHistoryItem') {
        final id = data['id']?.toString();
        if (id == null) return;
        final list = await _loadHistoryList();
        final idx = list.indexWhere((e) => e['id'] == id);
        if (idx >= 0) {
          final histDir = await _getHistoryDir();
          final cached = list[idx]['cachedName']?.toString();
          if (cached != null) {
            final f = File('${histDir.path}/$cached');
            if (await f.exists()) await f.delete();
          }
          list.removeAt(idx);
          await _saveHistoryList(list);
          await _pushHistoryToWebView();
        }
      } else if (action == 'clearHistory') {
        final histDir = await _getHistoryDir();
        if (await histDir.exists()) {
          await histDir.delete(recursive: true);
        }
        final indexFile = await _getHistoryIndexFile();
        if (await indexFile.exists()) {
          await indexFile.delete();
        }
        await _pushHistoryToWebView();
      } else if (action == 'scanDevice') {
        await _runDeviceScan();
      } else if (action == 'openScannedFile') {
        final path = data['path']?.toString() ?? '';
        final uri = data['uri']?.toString() ?? '';
        final name = data['name']?.toString() ?? 'modelo.inp';
        final folder = data['folder']?.toString() ?? 'Celular';
        final readRes = await _intentChannel.invokeMapMethod<String, dynamic>(
          'readScannedInp',
          {'path': path, 'uri': uri, 'name': name},
        );
        if (readRes != null && readRes['content'] != null) {
          final fName = (readRes['fileName'] ?? name).toString();
          final content = readRes['content'].toString();
          await _saveToHistory(fName, content, 'Carpeta: $folder');
          await _injectInp(fName, content);
        }
      } else if (action == 'requestAllFilesAccess') {
        _pendingRescanAfterSettings = true;
        await _intentChannel.invokeMethod('requestAllFilesAccess');
      } else if (action == 'exportCsv') {
        final fileName = (data['fileName'] ?? 'tabla_watercad.csv').toString();
        final csvContent = (data['content'] ?? '').toString();
        final tempDir = await getTemporaryDirectory();
        final outFile = File('${tempDir.path}/$fileName');
        await outFile.writeAsString(csvContent, encoding: utf8);
        await Share.shareXFiles(
          [XFile(outFile.path, mimeType: 'text/csv')],
          subject: fileName,
        );
      }
    } catch (e) {
      debugPrint('Error en AndroidBridge: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        await _controller.runJavaScript(
          'if (window.handleAndroidBack && window.handleAndroidBack()) {}',
        );
      },
      child: Scaffold(
        body: SafeArea(
          child: WebViewWidget(controller: _controller),
        ),
      ),
    );
  }
}
