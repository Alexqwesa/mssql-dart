import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:async/async.dart';
import 'package:mssql_driver_with_native_tls/src/native_tls/native_tls_engine.dart';
import 'package:mssql_driver_with_native_tls/src/native_tls/native_tls_transport.dart';
import 'package:test/test.dart';

import 'helpers/tds_socket.dart';

void main() {
  for (final tail in [0, 17]) {
    test(
      'TLS input crosses full read windows with a $tail-byte tail',
      () async {
        final pair = await TdsSocketPair.open();
        addTearDown(pair.close);
        final bytes = Uint8List.fromList(
          List.generate(2 * 64 * 1024 + tail, (i) => i % 251),
        );
        final engine = _RecordingTlsDriver();
        final transport = NativeTlsTransport(
          socket: pair.client,
          reader: ChunkedStreamReader(Stream.value(bytes)),
          engine: engine,
        );
        final done = expectLater(
          transport.plaintext,
          emitsInOrder([
            emitsError(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains('peer closed'),
              ),
            ),
            emitsDone,
          ]),
        );
        transport.start();
        await done.timeout(const Duration(seconds: 2));
        expect(engine.feeds, greaterThan(1));
        expect(engine.received.takeBytes(), bytes);
      },
    );
  }

  for (final peerCloses in [false, true]) {
    test(
      'blocked TLS write waits for ${peerCloses ? "EOF" : "peer input"}',
      () async {
        final pair = await TdsSocketPair.open();
        final engine = _WaitingTlsDriver();
        final transport = NativeTlsTransport(
          socket: pair.client,
          reader: ChunkedStreamReader(pair.client),
          engine: engine,
        )..start();
        final subscription = transport.plaintext.listen(
          (_) {},
          onError: (_) {},
        );
        addTearDown(() async {
          await transport.close();
          await subscription.cancel();
          await pair.close();
        });
        final write = transport.writePacket(Uint8List.fromList([1]));
        final result = expectLater(
          write,
          peerCloses
              ? throwsA(
                  isA<StateError>().having(
                    (e) => e.message,
                    'message',
                    contains('peer closed'),
                  ),
                )
              : completes,
        );
        await engine.waiting.future;
        await Future<void>.delayed(Duration.zero);
        expect(engine.retriesBeforeInput, 1);
        if (peerCloses) {
          await pair.server.close();
        } else {
          pair.server.add([42]);
          await pair.server.flush();
        }
        await result.timeout(const Duration(seconds: 2));
      },
    );
  }

  test('write queued during runner completion is not stranded', () async {
    final pair = await TdsSocketPair.open();
    final engine = _ScriptedTlsDriver();
    final transport = NativeTlsTransport(
      socket: pair.client,
      reader: ChunkedStreamReader(pair.client),
      engine: engine,
    );
    final plaintextSubscription = transport.plaintext.listen((_) {});
    addTearDown(() async {
      await transport.close();
      await plaintextSubscription.cancel();
      await pair.close();
    });

    await transport
        .writePacket(Uint8List.fromList([1]))
        .timeout(const Duration(seconds: 1));
    await transport
        .writePacket(Uint8List.fromList([2]))
        .timeout(const Duration(seconds: 1));

    expect(engine.writes, 2);
    expect(engine.overlapped, isFalse);
  });
}

final class _RecordingTlsDriver extends _ScriptedTlsDriver {
  final received = BytesBuilder();
  var feeds = 0;

  @override
  NativeTlsFeed feedEncrypted(Uint8List bytes) {
    feeds++;
    received.add(bytes);
    return NativeTlsFeed(0, bytes.length);
  }
}

final class _WaitingTlsDriver extends _ScriptedTlsDriver {
  final waiting = Completer<void>();
  var retriesBeforeInput = 0;
  var receivedInput = false;

  @override
  bool get hasPendingWrite => waiting.isCompleted;

  @override
  int writePacket(Uint8List packet) {
    waiting.complete();
    return 1;
  }

  @override
  int retryWrite() {
    if (receivedInput) return 0;
    if (++retriesBeforeInput > 1) throw StateError('retried without input');
    return 1;
  }

  @override
  NativeTlsFeed feedEncrypted(Uint8List bytes) {
    receivedInput = true;
    return NativeTlsFeed(0, bytes.length);
  }
}

final class _ScriptedTlsDriver implements NativeTlsDriver {
  final Queue<Uint8List> _encrypted = Queue();
  var _insideCall = false;
  var overlapped = false;
  var writes = 0;

  T _call<T>(T Function() body) {
    if (_insideCall) overlapped = true;
    _insideCall = true;
    try {
      return body();
    } finally {
      _insideCall = false;
    }
  }

  @override
  NativeTlsRead drainEncrypted({int capacity = 16384}) => _call(() {
    if (_encrypted.isEmpty) return NativeTlsRead(0, Uint8List(0));
    return NativeTlsRead(0, _encrypted.removeFirst());
  });

  @override
  NativeTlsFeed feedEncrypted(Uint8List bytes) =>
      _call(() => NativeTlsFeed(0, bytes.length));

  @override
  int handshake() => 3;

  @override
  bool get hasPendingWrite => false;

  @override
  String lastError() => '';

  @override
  Uint8List peerCertificateDer() => Uint8List(0);

  @override
  NativeTlsRead readPlaintext({int capacity = 16384}) =>
      NativeTlsRead(1, Uint8List(0));

  @override
  int retryWrite() => -4;

  @override
  int writePacket(Uint8List packet) => _call(() {
    writes++;
    _encrypted.add(Uint8List.fromList(packet));
    return 0;
  });

  @override
  void dispose() {}
}
