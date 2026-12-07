import 'dart:io';

import 'package:test/test.dart';

import '../../tool/benchmark_tls_transfer.dart';
import 'live_test_config.dart';
import 'live_test_gate.dart';

void main() {
  if (!beginLiveSuite()) return;
  test(
    'encrypted bulk benchmark streams and verifies a partial final batch',
    () async {
      final conn = await liveTestConfig.open(encrypt: true);
      addTearDown(conn.close);
      final result = await benchmarkTlsTransfer(conn, 257);
      expect(result.bytes, 257 * 4096);
      expect(result.bulk.inMicroseconds, greaterThan(0));
      expect(result.stream.inMicroseconds, greaterThan(0));
    },
  );

  test(
    'slow encrypted consumer streams 256 MiB with bounded read-ahead',
    () async {
      final conn = await liveTestConfig.open(encrypt: true);
      addTearDown(conn.close);
      const size = 32 * 1024;
      const rows = 8192;
      var count = 0;
      final start = ProcessInfo.currentRss;
      var peak = start;
      await for (final row in conn.queryStream('''
SELECT TOP ($rows) CONVERT(varbinary(max), REPLICATE(CAST('x' AS varchar(max)), $size)) AS payload
FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b''')) {
        final data = row['payload'] as List<int>;
        expect(data.length, size);
        expect(data.last, 120);
        if (count++ % 64 == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 15));
          final rss = ProcessInfo.currentRss;
          if (rss > peak) peak = rss;
        }
      }
      expect(count, rows);
      expect(peak - start, lessThan(192 * 1024 * 1024));
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
