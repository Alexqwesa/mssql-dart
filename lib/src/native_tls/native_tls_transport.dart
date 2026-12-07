import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:async/async.dart';

import 'native_tls_engine.dart';

/// Post-handshake TLS transport backed by one serialized memory-BIO owner.
///
/// OpenSSL permits a write to need inbound TLS records. Consequently, reads and
/// writes must be progressed by one state machine: an Attention write cannot
/// await peer input while a separate task owns [NativeTlsDriver.feedEncrypted].
final class NativeTlsTransport {
  static const _ok = 0;
  static const _wantInput = 1;
  static const _wantOutput = 2;

  final Socket _socket;
  final ChunkedStreamReader<int> _reader;
  final NativeTlsDriver _engine;
  static const _window = 64 * 1024;
  late final StreamController<Uint8List> _plaintext = StreamController(
    sync: true,
    onListen: _resume,
    onResume: _resume,
    onCancel: close,
  );
  Completer<void>? _readReady;
  var _drainRequested = false;
  var _controlBytes = 0;
  bool get _hasDemand => _plaintext.hasListener && !_plaintext.isPaused;
  final Queue<Uint8List> _incoming = Queue();
  final Queue<_WriteRequest> _urgentWrites = Queue();
  final Queue<_WriteRequest> _writes = Queue();

  _WriteRequest? _activeWrite;
  Future<void>? _readerTask;
  Future<void>? _runner;
  Object? _failure;
  StackTrace? _failureStack;
  var _closed = false;
  var _ended = false;
  var _writeNeedsInput = false;

  NativeTlsTransport({
    required this._socket,
    required this._reader,
    required this._engine,
  });

  Stream<Uint8List> get plaintext => _plaintext.stream;

  /// DER-encoded leaf certificate from the completed TLS session.
  Uint8List peerCertificateDer() => _engine.peerCertificateDer();

  void start() {
    if (_readerTask != null) return;
    _readerTask = _readCiphertext();
    _socket.done.then(
      (_) => close(),
      onError: (Object error, StackTrace stack) {
        _fail(error, stack);
      },
    );
  }

  void _resume() {
    _drainRequested = true;
    _signalReader();
    _schedule();
  }

  void _signalReader() {
    _readReady?.complete();
    _readReady = null;
  }

  Future<void> _waitForDemand() async {
    // Admit at most one ciphertext slice at a time. A write waiting on TLS
    // control records can read one additional window while rows are paused.
    while (!_closed &&
        (_incoming.isNotEmpty ||
            _runner != null ||
            (!_hasDemand && !(_writeNeedsInput && _controlBytes < _window)))) {
      await (_readReady ??= Completer<void>()).future;
    }
  }

  Future<void> writePacket(Uint8List packet, {bool urgent = false}) {
    _checkOpen();
    final request = _WriteRequest(Uint8List.fromList(packet));
    // Reserve the first packet before yielding. Attention can overtake queued
    // work, but must never precede the BCP packet already accepted for writing.
    if (_activeWrite == null && _urgentWrites.isEmpty && _writes.isEmpty) {
      _activeWrite = request;
    } else {
      (urgent ? _urgentWrites : _writes).add(request);
    }
    _schedule();
    return request.done.future;
  }

  Future<void> _readCiphertext() async {
    try {
      await _waitForDemand();
      while (!_closed) {
        var received = 0;
        await for (final chunk in _reader.readStream(_window)) {
          if (_closed) return;
          received += chunk.length;
          if (!_hasDemand) _controlBytes += chunk.length;
          _incoming.add(Uint8List.fromList(chunk));
          _schedule();
          await _waitForDemand();
          if (_closed) return;
        }
        // readStream also completes at the requested length on an open socket.
        if (received < _window) break;
      }
      _ended = true;
      _schedule();
    } catch (error, stackTrace) {
      _fail(error, stackTrace);
    }
  }

  void _schedule() {
    if (_runner != null || _closed || _failure != null) return;
    if (_writeNeedsInput && _incoming.isEmpty && !_ended && !_drainRequested) {
      return;
    }
    _runner = Future.microtask(_run).whenComplete(() {
      _runner = null;
      _signalReader();
      // Input can arrive in the tiny gap while the previous runner is still
      // completing. Writes can be queued in the same gap after their previous
      // completer fires. Schedule either kind of work so neither is stranded.
      if (!_closed &&
          (_drainRequested ||
              _ended ||
              _incoming.isNotEmpty ||
              _activeWrite != null ||
              _urgentWrites.isNotEmpty ||
              _writes.isNotEmpty)) {
        _schedule();
      }
    });
  }

  Future<void> _run() async {
    try {
      while (!_closed) {
        _drainRequested = false;
        var progressed = false;

        while (_incoming.isNotEmpty) {
          final input = _incoming.removeFirst();
          _writeNeedsInput = false;
          final feed = _engine.feedEncrypted(input);
          if (feed.consumed < 0 || feed.consumed > input.length) {
            throw StateError(
              'Native TLS reported an invalid input count: ${feed.consumed}.',
            );
          }
          _checkResult(feed.code, 'TLS input');
          progressed = true;
          await _flushCiphertext();
          if (_closed) return;
          _emitPlaintext();
          if (_closed) return;
          if (feed.consumed < input.length) {
            if (feed.consumed == 0) {
              throw StateError('Native TLS accepted no encrypted input bytes.');
            }
            _incoming.addFirst(Uint8List.sublistView(input, feed.consumed));
          }
        }

        final active = _activeWrite ??= _takeWrite();
        if (active != null && !_writeNeedsInput) {
          var code = _engine.hasPendingWrite
              ? _engine.retryWrite()
              : _engine.writePacket(active.packet);
          await _flushCiphertext();
          if (_closed) return;
          _emitPlaintext();
          if (_closed) return;
          // A memory-BIO write may report WANT_READ before the ciphertext it
          // produced is flushed. Retry once after that local progress; later
          // WANT_READ states wait for the reader to queue peer records.
          if (code == _wantInput || code == _wantOutput) {
            code = _engine.retryWrite();
            await _flushCiphertext();
            if (_closed) return;
            _emitPlaintext();
            if (_closed) return;
          }
          progressed = true;
          if (code == _ok) {
            _activeWrite = null;
            active.done.complete();
            continue;
          }
          if (code != _wantInput && code != _wantOutput) {
            _checkResult(code, 'TLS packet write');
          }
          _writeNeedsInput = code == _wantInput;
          break;
        }

        await _flushCiphertext();
        if (_closed) return;
        _emitPlaintext();
        if (!progressed) break;
      }
      if (!_closed && _ended && _incoming.isEmpty) {
        _fail(
          StateError('TLS peer closed while the connection was active.'),
          StackTrace.current,
        );
      }
    } catch (error, stackTrace) {
      _fail(error, stackTrace);
    }
  }

  _WriteRequest? _takeWrite() => _urgentWrites.isNotEmpty
      ? _urgentWrites.removeFirst()
      : (_writes.isNotEmpty ? _writes.removeFirst() : null);

  Future<void> _flushCiphertext() async {
    var wrote = false;
    while (true) {
      final read = _engine.drainEncrypted();
      _checkResult(read.code, 'TLS ciphertext drain', allowWant: true);
      if (read.bytes.isEmpty) break;
      _socket.add(read.bytes);
      wrote = true;
    }
    if (wrote) await _socket.flush();
  }

  void _emitPlaintext() {
    while (_hasDemand && !_closed) {
      final read = _engine.readPlaintext();
      _checkResult(read.code, 'TLS plaintext read', allowWant: true);
      if (read.bytes.isEmpty) {
        _controlBytes = 0;
        break;
      }
      _plaintext.add(read.bytes);
    }
  }

  void _checkResult(int code, String operation, {bool allowWant = false}) {
    if (code == _ok ||
        (allowWant && (code == _wantInput || code == _wantOutput))) {
      return;
    }
    throw StateError('$operation failed with native result $code.');
  }

  void _fail(Object error, StackTrace stackTrace) {
    if (_closed) return;
    _failure = error;
    _failureStack = stackTrace;
    _closed = true;
    _signalReader();
    unawaited(_reader.cancel());
    _activeWrite?.done.completeError(error, stackTrace);
    _activeWrite = null;
    for (final request in [..._urgentWrites, ..._writes]) {
      request.done.completeError(error, stackTrace);
    }
    _urgentWrites.clear();
    _writes.clear();
    _engine.dispose();
    _plaintext.addError(error, stackTrace);
    unawaited(_plaintext.close());
    unawaited(_socket.close());
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _signalReader();
    unawaited(_reader.cancel());
    final error = StateError('Native TLS transport is closed.');
    _activeWrite?.done.completeError(error);
    for (final request in [..._urgentWrites, ..._writes]) {
      request.done.completeError(error);
    }
    _engine.dispose();
    // A synchronous plaintext listener may close from inside its data event.
    scheduleMicrotask(_plaintext.close);
    _socket.destroy();
  }

  void _checkOpen() {
    if (_closed) {
      Error.throwWithStackTrace(
        _failure ?? StateError('Native TLS transport is closed.'),
        _failureStack ?? StackTrace.current,
      );
    }
  }
}

final class _WriteRequest {
  final Uint8List packet;
  final Completer<void> done = Completer<void>();

  _WriteRequest(this.packet);
}
