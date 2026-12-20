import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:synctask/core/control/local_control_server.dart';
import 'package:synctask/data/database/app_database.dart';
import 'package:synctask/data/repositories/device_repository.dart';
import 'package:synctask/data/repositories/task_repository.dart';
import 'package:synctask/features/clipboard/clipboard_controller.dart';
import 'package:synctask/features/settings/settings_controller.dart';
import 'package:synctask/features/sync/sync_controller.dart';
import 'package:synctask/features/sync/transport/sync_engine.dart';
import 'package:synctask/features/tasks/task_controller.dart';
import 'package:synctask/platform/clipboard_service.dart';

class _FakeClipboardService implements ClipboardService {
  final _textCtrl = StreamController<String>.broadcast();
  final _imgCtrl = StreamController<ClipboardImagePayload>.broadcast();
  String? text;
  ClipboardImagePayload? image;

  @override
  Stream<String> get onLocalCopy => _textCtrl.stream;

  @override
  Stream<ClipboardImagePayload> get onLocalImageCopy => _imgCtrl.stream;

  @override
  Future<String?> readText() async => text;

  @override
  Future<void> writeText(String value) async {
    text = value;
  }

  @override
  Future<ClipboardImagePayload?> readImage() async => image;

  @override
  Future<void> writeImage(
    Uint8List bytes, {
    String mimeType = 'image/png',
  }) async {
    image = ClipboardImagePayload(bytes: bytes, mimeType: mimeType);
  }

  @override
  Future<void> checkNow() async {}

  @override
  void startListening({Duration pollInterval = const Duration(seconds: 1)}) {}

  @override
  void stopListening() {}

  @override
  void dispose() {
    _textCtrl.close();
    _imgCtrl.close();
  }
}

Future<({int status, Map<String, dynamic> body})> _req(
  String method,
  String url, {
  String? token,
  Map<String, dynamic>? jsonBody,
}) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(method, Uri.parse(url));
    if (token != null) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }
    if (jsonBody != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(jsonBody));
    }
    final response = await request.close();
    final text = await utf8.decodeStream(response);
    return (
      status: response.statusCode,
      body: jsonDecode(text) as Map<String, dynamic>,
    );
  } finally {
    client.close(force: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('LocalControlServer HTTP API tests', () {
    late Directory tempDir;
    late Database db;
    late TaskRepository taskRepo;
    late DeviceRepository deviceRepo;
    late SettingsController settings;
    late TaskController taskController;
    late SyncEngine engine;
    late SyncController syncController;
    late _FakeClipboardService fakeClip;
    late ClipboardController clipboardController;
    late LocalControlServer server;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = Directory.systemTemp.createTempSync('control_api_test_');
      db = await AppDatabase.open(path: '${tempDir.path}/api.db');
      final deviceId = await AppDatabase.deviceId(db);
      taskRepo = TaskRepository(db, deviceId);
      deviceRepo = DeviceRepository(db);
      settings = await SettingsController.load();
      taskController = TaskController(taskRepo, settings);
      engine = SyncEngine(
        taskRepo: taskRepo,
        deviceRepo: deviceRepo,
        listenPort: 0,
      );
      await engine.start();
      syncController = SyncController(
        taskRepo: taskRepo,
        deviceRepo: deviceRepo,
        engine: engine,
      );
      fakeClip = _FakeClipboardService();
      clipboardController = ClipboardController(
        syncEngine: engine,
        clipboardService: fakeClip,
      );
      await clipboardController.init();

      server = LocalControlServer(
        taskRepo: taskRepo,
        taskController: taskController,
        syncController: syncController,
        clipboardController: clipboardController,
        port: 0,
        metadataDir: tempDir,
      );
      await server.init();
    });

    tearDown(() async {
      await server.stop();
      clipboardController.dispose();
      taskController.dispose();
      syncController.dispose();
      await db.close();
      try {
        tempDir.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('Health endpoint is public and writes control_api.json metadata', () async {
      final res = await _req('GET', '${server.baseUrl}/v1/health');
      expect(res.status, 200);
      expect(res.body['ok'], isTrue);
      expect(res.body['service'], 'synctask');

      final metaFile = File('${tempDir.path}/control_api.json');
      expect(metaFile.existsSync(), isTrue);
      final meta = jsonDecode(metaFile.readAsStringSync()) as Map<String, dynamic>;
      expect(meta['host'], '127.0.0.1');
      expect(meta['port'], server.activePort);
      expect(meta['token'], server.token);
    });

    test('Protected endpoints reject missing or wrong Bearer token with 401', () async {
      final missing = await _req('GET', '${server.baseUrl}/v1/tasks');
      expect(missing.status, 401);

      final wrong = await _req(
        'GET',
        '${server.baseUrl}/v1/tasks',
        token: 'wrong-token',
      );
      expect(wrong.status, 401);
    });

    test('Full task CRUD, search, filter, complete, and delete', () async {
      final t = server.token;

      // Create
      final createRes = await _req(
        'POST',
        '${server.baseUrl}/v1/tasks',
        token: t,
        jsonBody: {
          'title': 'Ship micro-app API',
          'notes': 'Connect local AI agent',
          'priority': 2,
          'category': 'Work',
          'recurrence': 'none',
        },
      );
      expect(createRes.status, 201);
      final taskId = (createRes.body['data'] as Map<String, dynamic>)['id'] as String;

      // Read + Search
      final listRes = await _req(
        'GET',
        '${server.baseUrl}/v1/tasks?q=micro-app&priority=2',
        token: t,
      );
      expect(listRes.status, 200);
      final items = listRes.body['data'] as List<dynamic>;
      expect(items.length, 1);

      // Update
      final patchRes = await _req(
        'PATCH',
        '${server.baseUrl}/v1/tasks/$taskId',
        token: t,
        jsonBody: {'title': 'Ship v1 control API', 'category': 'AI'},
      );
      expect(patchRes.status, 200);
      expect((patchRes.body['data'] as Map<String, dynamic>)['title'],
          'Ship v1 control API');

      // Complete
      final completeRes = await _req(
        'POST',
        '${server.baseUrl}/v1/tasks/$taskId/complete',
        token: t,
        jsonBody: {'completed': true},
      );
      expect(completeRes.status, 200);
      expect((completeRes.body['data'] as Map<String, dynamic>)['completed'], isTrue);

      // Delete
      final delRes = await _req(
        'DELETE',
        '${server.baseUrl}/v1/tasks/$taskId',
        token: t,
      );
      expect(delRes.status, 200);

      // Verify 404 after delete
      final getAfter = await _req(
        'GET',
        '${server.baseUrl}/v1/tasks/$taskId',
        token: t,
      );
      expect(getAfter.status, 404);
    });

    test('Status, devices, sync trigger, and conflicts endpoints', () async {
      final t = server.token;
      final statusRes = await _req('GET', '${server.baseUrl}/v1/status', token: t);
      expect(statusRes.status, 200);
      expect(statusRes.body['ok'], isTrue);

      final devicesRes = await _req('GET', '${server.baseUrl}/v1/devices', token: t);
      expect(devicesRes.status, 200);
      expect(devicesRes.body['data'], isA<List<dynamic>>());

      final syncRes = await _req('POST', '${server.baseUrl}/v1/sync', token: t);
      expect(syncRes.status, 200);

      final conflictsRes = await _req('GET', '${server.baseUrl}/v1/conflicts', token: t);
      expect(conflictsRes.status, 200);
      expect(conflictsRes.body['data'], isA<List<dynamic>>());
    });

    test('Clipboard text, image, settings, and read endpoints', () async {
      final t = server.token;

      // Enable clipboard
      final settingsRes = await _req(
        'PATCH',
        '${server.baseUrl}/v1/clipboard/settings',
        token: t,
        jsonBody: {'enabled': true, 'paused': false, 'imagesEnabled': true},
      );
      expect(settingsRes.status, 200);
      expect(clipboardController.isEnabled, isTrue);

      // Write text
      final textRes = await _req(
        'POST',
        '${server.baseUrl}/v1/clipboard/text',
        token: t,
        jsonBody: {'text': 'Hello from local AI', 'broadcast': false},
      );
      expect(textRes.status, 200);
      expect(fakeClip.text, 'Hello from local AI');

      // Read text
      final readTextRes = await _req(
        'GET',
        '${server.baseUrl}/v1/clipboard',
        token: t,
      );
      expect(readTextRes.status, 200);
      expect((readTextRes.body['data'] as Map<String, dynamic>)['type'], 'text');
      expect((readTextRes.body['data'] as Map<String, dynamic>)['text'],
          'Hello from local AI');

      // Write image
      final pngBytes = [137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3];
      final b64 = base64Encode(pngBytes);
      final imgRes = await _req(
        'POST',
        '${server.baseUrl}/v1/clipboard/image',
        token: t,
        jsonBody: {
          'dataBase64': b64,
          'mimeType': 'image/png',
          'broadcast': false,
        },
      );
      expect(imgRes.status, 200);
      expect(fakeClip.image?.bytes, pngBytes);

      // Read image back
      final readImgRes = await _req(
        'GET',
        '${server.baseUrl}/v1/clipboard',
        token: t,
      );
      expect(readImgRes.status, 200);
      final data = readImgRes.body['data'] as Map<String, dynamic>;
      expect(data['type'], 'image');
      expect(data['dataBase64'], b64);
    });

    test('Token rotation immediately invalidates old token', () async {
      final oldToken = server.token;
      final newToken = await server.regenerateToken();
      expect(newToken, isNot(oldToken));

      final oldRes = await _req(
        'GET',
        '${server.baseUrl}/v1/status',
        token: oldToken,
      );
      expect(oldRes.status, 401);

      final newRes = await _req(
        'GET',
        '${server.baseUrl}/v1/status',
        token: newToken,
      );
      expect(newRes.status, 200);
    });
  });
}
