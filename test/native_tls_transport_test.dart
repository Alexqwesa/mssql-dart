import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:async/async.dart';
import 'package:mssql_driver_with_native_tls/src/native_tls/native_tls_engine.dart';
import 'package:mssql_driver_with_native_tls/src/native_tls/native_tls_transport.dart';
import 'package:test/test.dart';

import 'helpers/tds_socket.dart';

void main() {
  test(
    'paused TLS consumer bounds reads and resumes through 256 MiB',
    () async {
      const count = 8192;
      const size = 32 * 1024;
      var produced = 0;
      Stream<Uint8List> source() async* {
        final blocks = List.generate(
          2,
          (i) => Uint8List(size)..fillRange(0, size, i),
        );
        while (produced < count) {
          yield blocks[produced++ % blocks.length];
        }
      }

      final pair = await TdsSocketPair.open();
      final transport = NativeTlsTransport(
        socket: pair.client,
        reader: ChunkedStreamReader(source()),
        engine: _EchoTlsDriver(),
      );
      final rows = StreamIterator(transport.plaintext);
      addTearDown(() async {
        await rows.cancel();
        await transport.close();
        await pair.close();
      });
      transport.start();
      for (var i = 0; i < count; i++) {
        expect(await rows.moveNext(), isTrue);
        expect(rows.current.length, size);
        expect(rows.current.first, i % 2);
        if (i % 512 == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 3));
          expect(produced - (i + 1), lessThanOrEqualTo(3));
        }
      }
    },
  );

  test('consumer can close transport inside a plaintext callback', () async {
    final pair = await TdsSocketPair.open();
    addTearDown(pair.close);
    final engine = _CloseTrackingDriver();
    final transport = NativeTlsTransport(
      socket: pair.client,
      reader: ChunkedStreamReader(Stream.value(Uint8List(8))),
      engine: engine,
    );
    final closed = Completer<void>();
    final sub = transport.plaintext.listen((_) {
      closed.complete(transport.close());
    });
    transport.start();
    await Future.wait([closed.future, sub.asFuture<void>()])
        .timeout(const Duration(seconds: 2));
    expect(engine.disposed, isTrue);
    expect(engine.drainsAfterClose, 0);
  });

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

  test(
    'Attention follows the accepted write and precedes other queued writes',
    () async {
      final pair = await TdsSocketPair.open();
      addTearDown(pair.close);
      final transport = NativeTlsTransport(
        socket: pair.client,
        reader: ChunkedStreamReader(pair.client),
        engine: _ScriptedTlsDriver(),
      );
      addTearDown(transport.close);
      final reader = ChunkedStreamReader(pair.server);
      await Future.wait([
        transport.writePacket(Uint8List.fromList([1])),
        transport.writePacket(Uint8List.fromList([2])),
        transport.writePacket(Uint8List.fromList([3]), urgent: true),
      ]);
      expect(await reader.readChunk(3), [1, 3, 2]);
    },
  );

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

final class _EchoTlsDriver extends _ScriptedTlsDriver {
  Uint8List? pending;
  @override
  NativeTlsFeed feedEncrypted(Uint8List bytes) {
    pending = bytes;
    return NativeTlsFeed(0, bytes.length);
  }

  @override
  NativeTlsRead readPlaintext({int capacity = 16384}) {
    final data = pending;
    pending = null;
    return NativeTlsRead(data == null ? 1 : 0, data ?? Uint8List(0));
  }
}

final class _CloseTrackingDriver extends _EchoTlsDriver {
  var disposed = false;
  var drainsAfterClose = 0;
  @override
  NativeTlsRead drainEncrypted({int capacity = 16384}) {
    if (disposed) drainsAfterClose++;
    return super.drainEncrypted(capacity: capacity);
  }

  @override
  void dispose() => disposed = true;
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
