import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

/// Holds a device's persistent X.509 TLS certificate + private key for
/// TLS transport encryption with pinned SHA-256 fingerprints and
/// channel-bound RSA-SHA256 mutual authentication.
class TlsIdentity {
  final String certPem;
  final String keyPem;
  final Uint8List certDer;
  final String fingerprint;
  final Directory? storageDir;

  RSAPrivateKey? _cachedPrivateKey;
  final Map<String, String> _peerCerts = {};
  final Map<String, RSAPublicKey> _peerPublicKeys = {};

  TlsIdentity._({
    required this.certPem,
    required this.keyPem,
    required this.certDer,
    required this.fingerprint,
    this.storageDir,
  });

  /// Compute lowercase hex SHA-256 fingerprint of a certificate's DER bytes.
  static String fingerprintOfDer(List<int> derBytes) {
    return sha256.convert(derBytes).toString();
  }

  /// Extract raw DER bytes from a standard PEM certificate block.
  static Uint8List pemToDer(String pem) {
    final cleaned = pem
        .replaceAll(RegExp(r'-----BEGIN [^-]+-----'), '')
        .replaceAll(RegExp(r'-----END [^-]+-----'), '')
        .replaceAll(RegExp(r'\s+'), '');
    return Uint8List.fromList(base64Decode(cleaned));
  }

  /// Parse and validate an RSA public key (>= 2048 bits) from an X.509 cert PEM.
  static RSAPublicKey rsaPublicKeyFromCertPem(String certPem) {
    final data = X509Utils.x509CertificateFromPem(certPem);
    final spkiHex = data.tbsCertificate?.subjectPublicKeyInfo.bytes;
    if (spkiHex == null || spkiHex.isEmpty) {
      throw const FormatException('X.509 certificate missing SubjectPublicKeyInfo');
    }
    final cleanHex = spkiHex.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    final spkiBytes = HexUtils.decode(cleanHex);
    final pubKey = CryptoUtils.rsaPublicKeyFromDERBytes(spkiBytes);
    final modulusBits = pubKey.modulus?.bitLength ?? 0;
    if (modulusBits < 2048) {
      throw FormatException('RSA key too weak ($modulusBits bits; minimum 2048)');
    }
    return pubKey;
  }

  /// Verify a base64-encoded RSA-SHA256 signature against an X.509 cert PEM.
  static bool verifyWithCertPem(
    String certPem,
    String canonicalData,
    String signatureBase64,
  ) {
    try {
      final pubKey = rsaPublicKeyFromCertPem(certPem);
      final sigBytes = base64Decode(signatureBase64);
      final dataBytes = Uint8List.fromList(utf8.encode(canonicalData));
      return CryptoUtils.rsaVerify(pubKey, dataBytes, sigBytes);
    } catch (_) {
      return false;
    }
  }

  RSAPrivateKey get privateKey =>
      _cachedPrivateKey ??= CryptoUtils.rsaPrivateKeyFromPem(keyPem);

  /// Sign canonical UTF-8 text with this device's RSA-2048 private key (SHA-256/RSA).
  String sign(String canonicalData) {
    final dataBytes = Uint8List.fromList(utf8.encode(canonicalData));
    final sig = CryptoUtils.rsaSign(privateKey, dataBytes);
    return base64Encode(sig);
  }

  /// Persist a paired peer's X.509 certificate PEM in memory and (if backed by disk)
  /// under `<storageDir>/peers/<safePeerId>.pem`.
  /// Callers MUST verify `fingerprintOfDer(pemToDer(certPem))` against the
  /// authoritative fingerprint stored in SQLite `devices.fingerprint` before trusting it.
  Future<void> savePeerCert(String peerId, String peerCertPem) async {
    final pubKey = rsaPublicKeyFromCertPem(peerCertPem);
    _peerCerts[peerId] = peerCertPem;
    _peerPublicKeys[peerId] = pubKey;

    if (storageDir != null) {
      final peersDir = Directory(path.join(storageDir!.path, 'peers'));
      if (!peersDir.existsSync()) {
        peersDir.createSync(recursive: true);
      }
      final safeId = peerId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
      final certFile = File(path.join(peersDir.path, '$safeId.pem'));
      await certFile.writeAsString(peerCertPem, flush: true);
    }
  }

  /// Load a paired peer's cached/persisted X.509 certificate PEM.
  Future<String?> loadPeerCert(String peerId) async {
    final cached = _peerCerts[peerId];
    if (cached != null) return cached;

    if (storageDir != null) {
      final safeId = peerId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
      final certFile = File(path.join(storageDir!.path, 'peers', '$safeId.pem'));
      if (certFile.existsSync()) {
        final pem = await certFile.readAsString();
        if (pem.contains('BEGIN CERTIFICATE')) {
          _peerCerts[peerId] = pem;
          return pem;
        }
      }
    }
    return null;
  }

  /// Verify a signature using a paired peer's cached public key (avoids reparsing X.509).
  bool verifyPeerSignature({
    required String peerId,
    required String certPem,
    required String canonicalData,
    required String signatureBase64,
  }) {
    try {
      final pubKey =
          _peerPublicKeys[peerId] ??= rsaPublicKeyFromCertPem(certPem);
      final sigBytes = base64Decode(signatureBase64);
      final dataBytes = Uint8List.fromList(utf8.encode(canonicalData));
      return CryptoUtils.rsaVerify(pubKey, dataBytes, sigBytes);
    } catch (_) {
      return false;
    }
  }

  /// Remove a revoked peer's cached/persisted certificate PEM.
  Future<void> removePeerCert(String peerId) async {
    _peerCerts.remove(peerId);
    _peerPublicKeys.remove(peerId);
    if (storageDir != null) {
      final safeId = peerId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
      final certFile = File(path.join(storageDir!.path, 'peers', '$safeId.pem'));
      if (certFile.existsSync()) {
        await certFile.delete();
      }
    }
  }

  /// Generate a fresh RSA-2048 self-signed X.509 v3 certificate in memory.
  /// Uses RSA-2048 so BoringSSL accepts the AlgorithmIdentifier parameters
  /// produced by `basic_utils` (`X509Utils.generateSelfSignedCertificate`).
  static TlsIdentity generate({required String deviceId}) {
    final pair = CryptoUtils.generateRSAKeyPair(keySize: 2048);
    final privateKey = pair.privateKey as RSAPrivateKey;
    final publicKey = pair.publicKey as RSAPublicKey;

    final dn = {
      'CN': 'synctask-$deviceId',
      'O': 'SyncTask',
    };
    final csr = X509Utils.generateRsaCsrPem(dn, privateKey, publicKey);
    final certPem = X509Utils.generateSelfSignedCertificate(
      privateKey,
      csr,
      3650,
      notBefore: DateTime.now().toUtc().subtract(const Duration(days: 1)),
      // Note: omit `keyUsage` because basic_utils 5.8.2 double-wraps its
      // ASN1BitString, which BoringSSL rejects with CANNOT_PARSE_LEAF_CERT.
      extKeyUsage: [
        ExtendedKeyUsage.SERVER_AUTH,
        ExtendedKeyUsage.CLIENT_AUTH,
      ],
      sans: ['localhost'],
    );
    final keyPem = CryptoUtils.encodeRSAPrivateKeyToPem(privateKey);
    final certDer = pemToDer(certPem);
    return TlsIdentity._(
      certPem: certPem,
      keyPem: keyPem,
      certDer: certDer,
      fingerprint: fingerprintOfDer(certDer),
    );
  }

  /// Load an existing TLS identity from disk, or generate and persist one.
  static Future<TlsIdentity> loadOrCreate({
    required String deviceId,
    Directory? directory,
  }) async {
    final dir = directory ?? await _defaultIdentityDir(deviceId);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    final certFile = File(path.join(dir.path, 'tls_cert.pem'));
    final keyFile = File(path.join(dir.path, 'tls_key.pem'));

    if (certFile.existsSync() && keyFile.existsSync()) {
      try {
        final certPem = await certFile.readAsString();
        final keyPem = await keyFile.readAsString();
        final certDer = pemToDer(certPem);
        if (certDer.isNotEmpty && keyPem.contains('PRIVATE KEY')) {
          return TlsIdentity._(
            certPem: certPem,
            keyPem: keyPem,
            certDer: certDer,
            fingerprint: fingerprintOfDer(certDer),
            storageDir: dir,
          );
        }
      } catch (_) {
        // Regenerate corrupted identity below
      }
    }

    final created = generate(deviceId: deviceId);
    await certFile.writeAsString(created.certPem, flush: true);
    await keyFile.writeAsString(created.keyPem, flush: true);
    return TlsIdentity._(
      certPem: created.certPem,
      keyPem: created.keyPem,
      certDer: created.certDer,
      fingerprint: created.fingerprint,
      storageDir: dir,
    );
  }

  static Future<Directory> _defaultIdentityDir(String deviceId) async {
    final safeId = deviceId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    try {
      final base = await getApplicationSupportDirectory();
      return Directory(path.join(base.path, 'SyncTask', 'security', safeId));
    } catch (_) {
      return Directory(
        path.join(Directory.systemTemp.path, 'synctask_security', safeId),
      );
    }
  }

  /// Build a `SecurityContext` loaded with this device's certificate and key.
  SecurityContext createSecurityContext() {
    final ctx = SecurityContext(withTrustedRoots: false);
    ctx.useCertificateChainBytes(utf8.encode(certPem));
    ctx.usePrivateKeyBytes(utf8.encode(keyPem));
    return ctx;
  }
}
