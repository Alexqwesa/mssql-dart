import 'dart:io';
import 'dart:math' as math;

import 'package:mssql_driver_with_native_tls/mssql_driver_with_native_tls.dart';

/// Payload throughput, excluding TDS framing, TLS overhead, and table creation.
Future<({Duration bulk, Duration stream, int bytes})> benchmarkTlsTransfer(
  MssqlConnection conn,
  int rows,
) async {
  if (rows <= 0) throw ArgumentError.value(rows, 'rows');
  const width = 2048;
  final payload = 'x' * width;
  await conn.execute(
    'CREATE TABLE #tls_benchmark (payload nvarchar(2048) NOT NULL)',
  );
  try {
    final clock = Stopwatch()..start();
    for (var i = 0; i < rows; i += 256) {
      final count = math.min(rows - i, 256);
      final sent = await conn.bulkInsert(
        '#tls_benchmark',
        ['payload'],
        List.generate(count, (_) => [payload]),
        columnTypes: const [
          BulkColumn(
            'payload',
            BulkColumnType.nVarChar,
            nVarCharLength: width,
            nullable: false,
          ),
        ],
      );
      if (sent != count) {
        throw StateError('Bulk Load reported $sent of $count rows');
      }
    }
    final bulk = clock.elapsed;
    clock.reset();
    var read = 0;
    await for (final row in conn.queryStream(
      'SELECT payload FROM #tls_benchmark',
    )) {
      if (row['payload'] != payload) throw StateError('Unexpected row payload');
      read++;
    }
    clock.stop();
    if (read != rows) throw StateError('Stream returned $read of $rows rows');
    return (bulk: bulk, stream: clock.elapsed, bytes: rows * width * 2);
  } finally {
    await conn.execute('DROP TABLE #tls_benchmark');
  }
}

Future<void> main(List<String> args) async {
  final rows = args.isEmpty ? 32768 : int.parse(args.single);
  final env = Platform.environment;
  final conn = await MssqlConnection.connect(
    host: env['MSSQL_HOST'] ?? '127.0.0.1',
    port: int.parse(env['MSSQL_PORT'] ?? '14334'),
    user: env['MSSQL_USER'] ?? 'sa',
    password: env['MSSQL_PASSWORD']!,
    database: env['MSSQL_DATABASE'] ?? 'tempdb',
    encrypt: true,
    trustServerCertificate: env['MSSQL_TRUST_SERVER_CERTIFICATE'] == '1',
  );
  try {
    final result = await benchmarkTlsTransfer(conn, rows);
    for (final entry in {
      'Bulk Load': result.bulk,
      'queryStream': result.stream,
    }.entries) {
      final mib = result.bytes / (1024 * 1024);
      final seconds = entry.value.inMicroseconds / 1e6;
      print(
        '${entry.key}: $rows rows, ${mib.toStringAsFixed(2)} MiB, '
        '${seconds.toStringAsFixed(3)} s, ${(mib / seconds).toStringAsFixed(2)} MiB/s',
      );
    }
  } finally {
    await conn.close();
  }
}
