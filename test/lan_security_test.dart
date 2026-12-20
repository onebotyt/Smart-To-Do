import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:synctask/data/database/app_database.dart';
import 'package:synctask/data/models/device.dart';
import 'package:synctask/data/repositories/device_repository.dart';
import 'package:synctask/data/repositories/task_repository.dart';
import 'package:synctask/features/media_transfer/media_storage_helper.dart';
import 'package:synctask/features/sync/models/sync_message.dart';
import 'package:synctask/features/sync/security/tls_identity.dart';
import 'package:synctask/features/sync/transport/sync_engine.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('LAN Security & mTLS Hardening Tests', () {
    late Directory tempDir;
    late Database dbServer;
    late Database dbClient;
    late Database dbAttacker;
    late DeviceRepository devRepoServer;
    late DeviceRepository devRepoClient;
    late DeviceRepository devRepoAttacker;
    late SyncEngine server;
    late SyncEngine client;
    late SyncEngine attacker;
    late String serverId;
    late String clientId;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('lan_sec_');
      dbServer = await AppDatabase.open(path: '${tempDir.path}/server.db');
      dbClient = await AppDatabase.open(path: '${tempDir.path}/client.db');
      dbAttacker = await AppDatabase.open(path: '${tempDir.path}/attacker.db');

      serverId = await AppDatabase.deviceId(dbServer);
      clientId = await AppDatabase.deviceId(dbClient);
      final attackerId = await AppDatabase.deviceId(dbAttacker);

      devRepoServer = DeviceRepository(dbServer);
      devRepoClient = DeviceRepository(dbClient);
      devRepoAttacker = DeviceRepository(dbAttacker);

      server = SyncEngine(
        taskRepo: TaskRepository(dbServer, serverId),
        deviceRepo: devRepoServer,
        listenPort: 0,
        tlsIdentity: TlsIdentity.generate(deviceId: serverId),
      );
      client = SyncEngine(
        taskRepo: TaskRepository(dbClient, clientId),
        deviceRepo: devRepoClient,
        listenPort: 0,
        tlsIdentity: TlsIdentity.generate(deviceId: clientId),
      );
      attacker = SyncEngine(
        taskRepo: TaskRepository(dbAttacker, attackerId),
        deviceRepo: devRepoAttacker,
        listenPort: 0,
        tlsIdentity: TlsIdentity.generate(deviceId: attackerId),
      );

      await server.start();
      await client.start();
      await attacker.start();
    });

    tearDown(() async {
      await server.stop();
      await client.stop();
      await attacker.stop();
      await dbServer.close();
      await dbClient.close();
      await dbAttacker.close();
      try {
        tempDir.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('Plaintext TCP attacker cannot talk to mTLS SyncEngine server', () async {
      final raw = await Socket.connect('127.0.0.1', server.actualPort!);
      raw.write(
        '${SyncMessage.hello(senderId: clientId, deviceName: "Spoof").toJson()}\n',
      );
      await raw.flush();
      final bytes = <int>[];
      try {
        await for (final chunk in raw.timeout(const Duration(seconds: 2))) {
          bytes.addAll(chunk);
        }
      } catch (_) {}
      await raw.close();
      final reply = utf8.decode(bytes, allowMalformed: true);
      expect(reply.contains('"type":"hello"'), isFalse);
    });

    test('Attacker spoofing paired sender_id with wrong TLS cert is rejected', () async {
      final pin = server.generatePairingPin();
      final paired = await client.pairWithPeer(
        host: '127.0.0.1',
        port: server.actualPort!,
        pin: pin,
      );
      expect(paired.success, isTrue, reason: paired.error);

      // Attacker connects over TLS with its own valid cert, but lies about sender_id
      final attackerId = TlsIdentity.generate(deviceId: 'attacker-spoof');
      final ctx = attackerId.createSecurityContext();
      final sock = await SecureSocket.connect(
        '127.0.0.1',
        server.actualPort!,
        context: ctx,
        onBadCertificate: (_) => true,
      );
      sock.write(
        '${SyncMessage.hello(senderId: clientId, deviceName: "Evil").toJson()}\n',
      );
      await sock.flush();

      final line = await utf8.decoder
          .bind(sock)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 3));
      final reply = SyncMessage.fromJson(line);
      expect(reply.type, SyncMessageType.error);
      expect(reply.payload['code'], 'AUTH_FAILED');
      await sock.close();
    });

    test('Pairing PIN locks out after 5 failed brute-force attempts', () async {
      final realPin = server.generatePairingPin();

      for (var i = 0; i < 5; i++) {
        final badPin = realPin == '00000$i' ? '99999$i' : '00000$i';
        final res = await attacker.pairWithPeer(
          host: '127.0.0.1',
          port: server.actualPort!,
          pin: badPin,
        );
        expect(res.success, isFalse);
      }

      // Even the real PIN must now fail because lockout invalidated it
      final afterLockout = await client.pairWithPeer(
        host: '127.0.0.1',
        port: server.actualPort!,
        pin: realPin,
      );
      expect(afterLockout.success, isFalse);
    });

    test('Client rejects rogue server with wrong pinned TLS fingerprint', () async {
      final pin = server.generatePairingPin();
      final paired = await client.pairWithPeer(
        host: '127.0.0.1',
        port: server.actualPort!,
        pin: pin,
      );
      expect(paired.success, isTrue, reason: paired.error);

      // Point the saved server entry at attacker's port (different cert!)
      final rogue = paired.device!.copyWith(
        ipAddress: '127.0.0.1',
        port: attacker.actualPort!,
      );
      final syncRes = await client.syncWithDevice(rogue);
      expect(syncRes.success, isFalse);
    });

    test('Quick Share token uses 32-hex CSPRNG format and can be revoked', () {
      final token = server.generateQuickShareToken();
      expect(RegExp(r'^qs_[0-9a-f]{32}$').hasMatch(token), isTrue);
      expect(server.validateQuickShareToken(token), isTrue);
      server.revokeQuickShareToken(token);
      expect(server.validateQuickShareToken(token), isFalse);
    });

    test('sanitizeFileName blocks path traversal, null bytes, and reserved names', () {
      expect(sanitizeFileName('../../evil.exe'), 'evil.exe');
      expect(sanitizeFileName('a/b/c/photo.png'), 'photo.png');
      expect(sanitizeFileName('bad\x00name.txt'), 'bad_name.txt');
      expect(sanitizeFileName('CON.txt'), '_CON.txt');
      expect(sanitizeFileName('NUL'), '_NUL');
      expect(sanitizeFileName('...'), 'file');
    });

    test('DeviceRepository.save does not evict paired device sharing same IP', () async {
      final d1 = Device(
        id: 'dev-1',
        name: 'Phone',
        fingerprint: 'fp1',
        ipAddress: '192.168.1.50',
        port: 43884,
        pairedAt: DateTime.now(),
        trusted: true,
      );
      final d2 = Device(
        id: 'dev-2',
        name: 'Laptop',
        fingerprint: 'fp2',
        ipAddress: '192.168.1.50',
        port: 43884,
        pairedAt: DateTime.now(),
        trusted: true,
      );
      await devRepoServer.save(d1);
      await devRepoServer.save(d2);

      final all = await devRepoServer.getAll();
      expect(all.map((d) => d.id).toSet(), {'dev-1', 'dev-2'});
    });
  });
}
