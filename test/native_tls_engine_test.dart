import 'dart:io';
import 'dart:typed_data';

import 'package:mssql_driver_with_native_tls/src/native_tls/native_tls_engine.dart';
import 'package:test/test.dart';

void main() {
  final supported =
      Platform.isWindows ||
      Platform.isLinux ||
      Platform.isAndroid ||
      Platform.isMacOS ||
      Platform.isIOS;

  test(
    'retained TLS output survives later native reads and engine disposal',
    () {
      final engine = NativeTlsEngine(
        serverName: 'localhost',
        trustServerCertificate: true,
      );
      final chunks = <Uint8List>[];
      final snapshots = <Uint8List>[];
      try {
        engine.handshake();
        // Exercise ownership transfer for full reads and compact storage for a short tail.
        for (var i = 0; ; i++) {
          final bytes = engine
              .drainEncrypted(capacity: i < 3 ? 17 : 16384)
              .bytes;
          if (bytes.isEmpty) break;
          chunks.add(bytes);
          snapshots.add(Uint8List.fromList(bytes));
        }
      } finally {
        engine.dispose();
      }
      expect(chunks.length, 4);
      expect(chunks.first.length, 17);
      for (var i = 0; i < chunks.length; i++) {
        expect(chunks[i], snapshots[i]);
      }
      expect(chunks.first.first, 0x16);
    },
    skip: supported ? false : 'Native TLS is unsupported on this platform.',
  );

  test('native TLS engine emits a ClientHello', () {
    final engine = NativeTlsEngine(
      serverName: 'localhost',
      trustServerCertificate: true,
    );
    addTearDown(engine.dispose);

    final result = engine.handshake();
    expect(result, anyOf(1, 2, 3));
    final bytes = engine.drainEncrypted();
    expect(bytes.bytes, isNotEmpty);
    expect(bytes.bytes.first, 0x16);
  }, skip: supported ? false : 'Native TLS is unsupported on this platform.');
}
