import 'dart:async';

import 'exception.dart';

/// One monotonic budget for sending a request and consuming its response.
class QueryDeadline {
  final Duration? duration;
  final void Function() abort;
  final Stopwatch? _clock;

  QueryDeadline(this.duration, this.abort)
    : _clock = duration == null ? null : (Stopwatch()..start());

  Duration? get remaining =>
      duration == null ? null : duration! - _clock!.elapsed;
  MssqlException get timeoutError =>
      MssqlException('Query timed out after ${duration!.inMilliseconds}ms');

  Future<T> send<T>(Future<T> Function() write) {
    final sent = write();
    final left = remaining;
    if (left == null) return sent;
    return sent.timeout(
      left,
      onTimeout: () {
        // Attention cannot safely interrupt a partially transmitted TDS message.
        abort();
        throw timeoutError;
      },
    );
  }

  Future<void> cancel(
    Future<void> Function() write,
    Future<void> ack,
    Duration grace,
  ) async {
    try {
      await Future.wait([
        ack,
        Future.sync(write),
      ], eagerError: true).timeout(grace);
    } catch (_) {
      abort();
      rethrow;
    }
  }
}
