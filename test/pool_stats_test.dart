import 'package:mssql_driver_with_native_tls/mssql_driver_with_native_tls.dart';
import 'package:test/test.dart';

import 'helpers/scripted_tds_server.dart';

/// Offline pool observability surface (stats snapshot + event wiring).
///
/// Pattern source: node-mssql / tarn `pool.size` / `available` / `pending` /
/// `borrowed` plus lifetime counters for LAN ops dashboards.

void main() {
  test('shutdown during release closes the connection after a successful reset',
      () async {
    late MssqlPool pool;
    late Future<void> closing;
    final server = await ScriptedTdsServer.bind(
      ScriptedFault.none,
      replyBuilder: (_) {
        closing = pool.close();
        return scriptedIntResult('ok');
      },
    );
    addTearDown(server.close);
    pool = MssqlPool(MssqlPoolConfig(
      host: '127.0.0.1',
      port: server.port,
      user: 'test',
      password: 'test',
      encrypt: false,
      max: 1,
    ));
    final conn = await pool.acquire();
    addTearDown(conn.close);
    final waiter = expectLater(pool.acquire(), throwsA(isA<MssqlException>()));
    await pool.release(conn);
    await closing;
    await waiter;
    expect(server.sqlTexts.single, contains('SELECT 1 AS ok'));
    expect(pool.stats.resetFailures, 0);
    expect(pool.stats.destroyed, 1);
    expect(pool.stats.idle, 0);
    expect(pool.stats.total, 0);
    expect(conn.isOpen, isFalse);
    await server.sessionDone.timeout(const Duration(seconds: 2));
  });

  for (final prefill in [true, false]) {
    test('shutdown during ${prefill ? "prefill" : "acquire"} closes late login', () async {
      final server = await ScriptedTdsServer.bind(ScriptedFault.none);
      addTearDown(server.close);
      final pool = MssqlPool(MssqlPoolConfig(
        host: '127.0.0.1', port: server.port, user: 'test', password: 'test',
        encrypt: false, min: prefill ? 1 : 0, max: 1,
      ));
      final pending = expectLater(prefill ? pool.open() : pool.acquire(),
          throwsA(isA<MssqlException>()));
      await pool.close();
      await pending;
      expect(pool.stats.total, 0);
      expect(pool.stats.idle, 0);
      expect(server.loginPackets, 1);
      await server.sessionDone.timeout(const Duration(seconds: 2));
    });
  }

  for (final validating in [false, true]) {
    test('shutdown during ${validating ? "idle validation" : "database reset"}', () async {
      late MssqlPool pool;
      late Future<void> closing;
      final server = await ScriptedTdsServer.bind(ScriptedFault.none, replyBuilder: (index) {
        if (!validating && index == 0) return scriptedIntResult('ok');
        closing = pool.close();
        return validating ? scriptedIntResult('ok') : scriptedDatabaseResult('tempdb');
      });
      addTearDown(server.close);
      pool = MssqlPool(MssqlPoolConfig(
        host: '127.0.0.1', port: server.port, user: 'test', password: 'test',
        database: 'tempdb', encrypt: false, max: 1,
        resetOnRelease: !validating, validateOnAcquire: validating,
      ));
      final conn = await pool.acquire();
      await pool.release(conn);
      if (validating) {
        await expectLater(pool.acquire(), throwsA(isA<MssqlException>()));
      } else {
        expect(server.sqlTexts.last, 'USE [tempdb]');
        expect(pool.stats.resetFailures, 0);
      }
      await closing;
      expect(conn.isOpen, isFalse);
      expect(pool.stats.total, 0);
      expect(pool.stats.idle, 0);
      await server.sessionDone.timeout(const Duration(seconds: 2));
    });
  }

  group('MssqlPoolStats', () {
    test('empty pool reports zeros', () {
      final pool = MssqlPool(const MssqlPoolConfig(
        host: '127.0.0.1',
        user: 'sa',
        password: 'x',
        max: 4,
      ));
      final s = pool.stats;
      expect(s.total, equals(0));
      expect(s.idle, equals(0));
      expect(s.inUse, equals(0));
      expect(s.pending, equals(0));
      expect(s.max, equals(4));
      expect(s.created, equals(0));
      expect(s.destroyed, equals(0));
      expect(s.acquired, equals(0));
      expect(s.released, equals(0));
      expect(s.acquireTimeouts, equals(0));
      expect(s.validationFailures, equals(0));
      expect(s.resetFailures, equals(0));
      expect(pool.size, equals(0));
      expect(pool.available, equals(0));
      expect(pool.borrowed, equals(0));
      expect(pool.pending, equals(0));
    });

    test('onPoolEvent seeds pool.onEvent', () {
      MssqlPoolEvent? seen;
      final pool = MssqlPool(MssqlPoolConfig(
        host: '127.0.0.1',
        user: 'sa',
        password: 'x',
        onPoolEvent: (e) => seen = e,
      ));
      expect(pool.onEvent, isNotNull);
      // Synthesize via public assignable hook path: call the seeded handler.
      pool.onEvent!(MssqlPoolEvent(
        kind: MssqlPoolEventKind.created,
        at: DateTime.utc(2024, 1, 1),
        stats: pool.stats,
      ));
      expect(seen?.kind, equals(MssqlPoolEventKind.created));
    });

    test('toString includes key counters', () {
      const s = MssqlPoolStats(
        total: 2,
        idle: 1,
        inUse: 1,
        pending: 0,
        max: 10,
        created: 3,
        destroyed: 1,
        acquired: 5,
        released: 4,
        acquireTimeouts: 0,
        validationFailures: 0,
        resetFailures: 0,
      );
      expect(s.toString(), contains('total=2'));
      expect(s.toString(), contains('created=3'));
    });
  });
}
