import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:synctask/data/database/app_database.dart';
import 'package:synctask/data/repositories/device_repository.dart';
import 'package:synctask/data/repositories/task_repository.dart';
import 'package:synctask/features/clipboard/clipboard_controller.dart';
import 'package:synctask/features/sync/models/sync_message.dart';
import 'package:synctask/features/sync/transport/sync_engine.dart';
import 'package:synctask/platform/clipboard_service.dart';

class MockClipboardService implements ClipboardService {
  final StreamController<String> _copyController =
      StreamController<String>.broadcast();
  final StreamController<ClipboardImagePayload> _imageCopyController =
      StreamController<ClipboardImagePayload>.broadcast();
  String? currentText;
  ClipboardImagePayload? currentImage;
  int writeCount = 0;
  int imageWriteCount = 0;
  int checkNowCount = 0;

  @override
  Stream<String> get onLocalCopy => _copyController.stream;

  @override
  Stream<ClipboardImagePayload> get onLocalImageCopy =>
      _imageCopyController.stream;

  @override
  Future<String?> readText() async => currentText;

  @override
  Future<void> writeText(String text) async {
    currentText = text;
    writeCount++;
  }

  @override
  Future<ClipboardImagePayload?> readImage() async => currentImage;

  @override
  Future<void> writeImage(
    Uint8List bytes, {
    String mimeType = 'image/png',
  }) async {
    currentImage = ClipboardImagePayload(bytes: bytes, mimeType: mimeType);
    imageWriteCount++;
  }

  @override
  Future<void> checkNow() async {
    checkNowCount++;
  }

  void simulateLocalCopy(String text) {
    currentText = text;
    _copyController.add(text);
  }

  void simulateLocalImageCopy(Uint8List bytes, {String mimeType = 'image/png'}) {
    final payload = ClipboardImagePayload(bytes: bytes, mimeType: mimeType);
    currentImage = payload;
    _imageCopyController.add(payload);
  }

  @override
  void startListening({Duration pollInterval = const Duration(seconds: 1)}) {}

  @override
  void stopListening() {}

  @override
  void dispose() {
    _copyController.close();
    _imageCopyController.close();
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  // Minimal valid-looking PNG header + payload bytes for testing
  final samplePng = Uint8List.fromList([
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    1, 2, 3, 4, 5, 6, 7, 8, 9, 10,
  ]);

  Future<void> waitUntil(bool Function() cond, {Duration timeout = const Duration(seconds: 3)}) async {
    final end = DateTime.now().add(timeout);
    while (!cond() && DateTime.now().isBefore(end)) {
      await Future.delayed(const Duration(milliseconds: 15));
    }
  }

  group('ClipboardController unit tests', () {
    late Directory tempDir;
    late Database db;
    late TaskRepository taskRepo;
    late DeviceRepository deviceRepo;
    late SyncEngine engine;
    late MockClipboardService mockClipboard;
    late ClipboardController controller;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = Directory.systemTemp.createTempSync('clip_test_');
      db = await AppDatabase.open(path: '${tempDir.path}/clip.db');
      final deviceId = await AppDatabase.deviceId(db);
      taskRepo = TaskRepository(db, deviceId);
      deviceRepo = DeviceRepository(db);

      engine = SyncEngine(
        taskRepo: taskRepo,
        deviceRepo: deviceRepo,
        listenPort: 0,
      );
      mockClipboard = MockClipboardService();
      controller = ClipboardController(
        syncEngine: engine,
        clipboardService: mockClipboard,
      );
      await controller.init();
    });

    tearDown(() async {
      controller.dispose();
      await engine.stop();
      await db.close();
      try {
        tempDir.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('Opt-in requirement: text and image copies ignored until enabled', () async {
      expect(controller.isEnabled, isFalse);

      mockClipboard.simulateLocalCopy('Secret text');
      mockClipboard.simulateLocalImageCopy(samplePng);
      await Future.delayed(const Duration(milliseconds: 20));

      expect(controller.syncCount, 0);
      expect(controller.lastSyncedAt, isNull);
    });

    test('Failed delivery sets error and does not poison hash cache', () async {
      await controller.setEnabled(true);
      expect(controller.isEnabled, isTrue);

      mockClipboard.simulateLocalCopy('Retryable text');
      await waitUntil(() => controller.lastError != null);
      expect(controller.syncCount, 0);
      expect(controller.lastError, isNotNull);

      await controller.setPaused(true);
      expect(controller.isPaused, isTrue);
      mockClipboard.simulateLocalCopy('Paused text');
      await Future.delayed(const Duration(milliseconds: 40));
      expect(controller.syncCount, 0);

      await controller.setPaused(false);
      expect(controller.isPaused, isFalse);
    });

    test('Deduplication & loop prevention ignores echo texts and images', () async {
      await controller.setEnabled(true);

      // Remote text
      engine.onClipboardReceived?.call('Remote copied text', 'peer-1');
      await Future.delayed(const Duration(milliseconds: 20));
      expect(mockClipboard.currentText, 'Remote copied text');
      expect(mockClipboard.writeCount, 1);

      final countAfterText = controller.syncCount;
      mockClipboard.simulateLocalCopy('Remote copied text');
      await Future.delayed(const Duration(milliseconds: 20));
      expect(controller.syncCount, countAfterText);

      // Remote image
      final imgHash = sha256.convert(samplePng).toString();
      engine.onClipboardImageReceived?.call(samplePng, 'image/png', imgHash, 'peer-1');
      await Future.delayed(const Duration(milliseconds: 20));
      expect(mockClipboard.currentImage?.bytes, samplePng);
      expect(mockClipboard.imageWriteCount, 1);

      final countAfterImage = controller.syncCount;
      mockClipboard.simulateLocalImageCopy(samplePng);
      await Future.delayed(const Duration(milliseconds: 20));
      expect(controller.syncCount, countAfterImage);
    });

    test('Disabling image sync ignores images while keeping text active', () async {
      await controller.setEnabled(true);
      await controller.setImagesEnabled(false);

      final imgHash = sha256.convert(samplePng).toString();
      engine.onClipboardImageReceived?.call(samplePng, 'image/png', imgHash, 'peer-1');
      await Future.delayed(const Duration(milliseconds: 20));
      expect(mockClipboard.imageWriteCount, 0);

      engine.onClipboardReceived?.call('Still works', 'peer-1');
      await Future.delayed(const Duration(milliseconds: 20));
      expect(mockClipboard.currentText, 'Still works');
      expect(mockClipboard.writeCount, 1);
    });

    test('checkClipboardOnResume triggers service check when active only', () async {
      await controller.checkClipboardOnResume();
      expect(mockClipboard.checkNowCount, 0);

      await controller.setEnabled(true);
      await controller.checkClipboardOnResume();
      expect(mockClipboard.checkNowCount, 1);

      await controller.setPaused(true);
      await controller.checkClipboardOnResume();
      expect(mockClipboard.checkNowCount, 1);
    });

    test('SyncMessage.clipboardImage round-trips JSON cleanly', () {
      final hash = sha256.convert(samplePng).toString();
      final msg = SyncMessage.clipboardImage(
        senderId: 'dev-1',
        dataBase64: 'AQID',
        mimeType: 'image/png',
        hash: hash,
        byteSize: 3,
      );
      final parsed = SyncMessage.fromJson(msg.toJson());
      expect(parsed.type, SyncMessageType.clipboardImage);
      expect(parsed.payload['mime_type'], 'image/png');
      expect(parsed.payload['hash'], hash);
      expect(parsed.payload['byte_size'], 3);
      expect(parsed.payload['data'], 'AQID');
    });
  });

  group('P2P Direct Socket Clipboard Sync Integration', () {
    late Directory tempDirA;
    late Directory tempDirB;
    late Database dbA;
    late Database dbB;
    late SyncEngine engineA;
    late SyncEngine engineB;
    late MockClipboardService mockClipboardA;
    late MockClipboardService mockClipboardB;
    late ClipboardController controllerA;
    late ClipboardController controllerB;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDirA = Directory.systemTemp.createTempSync('clip_p2p_a_');
      tempDirB = Directory.systemTemp.createTempSync('clip_p2p_b_');

      dbA = await AppDatabase.open(path: '${tempDirA.path}/a.db');
      dbB = await AppDatabase.open(path: '${tempDirB.path}/b.db');

      final deviceIdA = await AppDatabase.deviceId(dbA);
      final deviceIdB = await AppDatabase.deviceId(dbB);

      final taskRepoA = TaskRepository(dbA, deviceIdA);
      final taskRepoB = TaskRepository(dbB, deviceIdB);

      final deviceRepoA = DeviceRepository(dbA);
      final deviceRepoB = DeviceRepository(dbB);

      await deviceRepoA.setLocalDeviceName('Desktop A');
      await deviceRepoB.setLocalDeviceName('Phone B');

      engineA = SyncEngine(taskRepo: taskRepoA, deviceRepo: deviceRepoA, listenPort: 0);
      engineB = SyncEngine(taskRepo: taskRepoB, deviceRepo: deviceRepoB, listenPort: 0);

      await engineA.start();
      await engineB.start();

      mockClipboardA = MockClipboardService();
      mockClipboardB = MockClipboardService();

      controllerA = ClipboardController(syncEngine: engineA, clipboardService: mockClipboardA);
      controllerB = ClipboardController(syncEngine: engineB, clipboardService: mockClipboardB);

      await controllerA.init();
      await controllerB.init();
      await controllerA.setEnabled(true);
      await controllerB.setEnabled(true);

      // Pair B with A
      final pin = engineA.generatePairingPin();
      final pairRes = await engineB.pairWithPeer(
        host: '127.0.0.1',
        port: engineA.actualPort!,
        pin: pin,
      );
      expect(pairRes.success, isTrue);

      await deviceRepoA.updateLastSeen(
        deviceIdB,
        ipAddress: '127.0.0.1',
        port: engineB.actualPort!,
      );
      await deviceRepoB.updateLastSeen(
        deviceIdA,
        ipAddress: '127.0.0.1',
        port: engineA.actualPort!,
      );
    });

    tearDown(() async {
      controllerA.dispose();
      controllerB.dispose();
      await engineA.stop();
      await engineB.stop();
      await dbA.close();
      await dbB.close();
      try {
        tempDirA.deleteSync(recursive: true);
      } catch (_) {}
      try {
        tempDirB.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('Device A copies text and Device B receives it over P2P socket with ACK', () async {
      expect(mockClipboardB.currentText, isNull);

      mockClipboardA.simulateLocalCopy('Copied on Device A');
      await waitUntil(() => mockClipboardB.writeCount == 1 && controllerA.syncCount == 1);

      expect(mockClipboardB.currentText, 'Copied on Device A');
      expect(mockClipboardB.writeCount, 1);
      expect(controllerA.syncCount, 1);
      expect(controllerA.lastContentType, 'text');
      expect(controllerA.lastError, isNull);
    });

    test('Device A copies image and Device B receives exact bytes over P2P socket', () async {
      expect(mockClipboardB.currentImage, isNull);

      mockClipboardA.simulateLocalImageCopy(samplePng, mimeType: 'image/png');
      await waitUntil(() => mockClipboardB.imageWriteCount == 1 && controllerA.syncCount == 1);

      expect(mockClipboardB.currentImage?.bytes, samplePng);
      expect(mockClipboardB.currentImage?.mimeType, 'image/png');
      expect(mockClipboardB.imageWriteCount, 1);
      expect(controllerA.syncCount, 1);
      expect(controllerA.lastContentType, 'image');
      expect(controllerB.lastContentType, 'image');
    });

    test('sendCurrentClipboardNow pushes current image manually', () async {
      mockClipboardA.currentImage =
          ClipboardImagePayload(bytes: samplePng, mimeType: 'image/png');
      final ok = await controllerA.sendCurrentClipboardNow();
      expect(ok, isTrue);
      await waitUntil(() => mockClipboardB.imageWriteCount == 1);

      expect(mockClipboardB.currentImage?.bytes, samplePng);
      expect(mockClipboardB.imageWriteCount, 1);
    });

    test('Corrupted clipboard image hash is rejected by receiver', () async {
      final hash = 'deadbeef' * 8;
      final delivered = await engineA.broadcastClipboardImage(
        samplePng,
        'image/png',
        hash,
      );
      expect(delivered, 0);
      expect(mockClipboardB.imageWriteCount, 0);
    });

    test('Disabled receiver returns CLIPBOARD_DISABLED instead of fake ACK', () async {
      await controllerB.setEnabled(false);

      mockClipboardA.simulateLocalCopy('Should be rejected');
      await waitUntil(() => controllerA.lastError != null);

      expect(mockClipboardB.writeCount, 0);
      expect(controllerA.syncCount, 0);
      expect(engineA.lastClipboardErrorCode, 'CLIPBOARD_DISABLED');
      expect(controllerA.lastError, contains('Enable Universal Clipboard'));
    });

    test('Pending clipboard text retries successfully once peer is ready', () async {
      await controllerB.setPaused(true);

      mockClipboardA.simulateLocalCopy('Deliver after resume');
      await waitUntil(() => controllerA.lastError != null);
      expect(mockClipboardB.writeCount, 0);
      expect(controllerA.syncCount, 0);

      await controllerB.setPaused(false);
      final retried = await controllerA.retryPendingClipboard();
      expect(retried, isTrue);
      await waitUntil(() => mockClipboardB.writeCount == 1);

      expect(mockClipboardB.currentText, 'Deliver after resume');
      expect(controllerA.lastError, isNull);
    });
  });
}
