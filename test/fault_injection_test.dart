import 'dart:async';

import 'package:mssql_driver_with_native_tls/mssql_driver_with_native_tls.dart';
import 'package:mssql_driver_with_native_tls/src/query_deadline.dart';
import 'package:mssql_driver_with_native_tls/src/tds/constants.dart';
import 'package:test/test.dart';

import 'helpers/scripted_tds_server.dart';

Future<MssqlConnection> _connect(
  ScriptedTdsServer server, {
  Duration timeout = const Duration(seconds: 2),
  Duration? queryTimeout = const Duration(milliseconds: 400),
}) {
  return MssqlConnection.connect(
    host: '127.0.0.1',
    port: server.port,
    user: 'sa',
    password: 'Secret1',
    database: 'master',
    encrypt: false,
    connectRetries: 0,
    timeout: timeout,
    queryTimeout: queryTimeout,
    keepAlive: Duration.zero,
  );
}

void main() {
  group('offline network faults', () {
    for (final stream in [true, false]) {
      test('blocked query write is bounded (stream=$stream)', () async {
        final server = await ScriptedTdsServer.bind(ScriptedFault.requestWriteStall);
        addTearDown(server.close);
        final conn = await _connect(server, queryTimeout: const Duration(milliseconds: 50));
        addTearDown(conn.close);
        final sql = 'x' * (8 * 1024 * 1024);
        final result = stream ? conn.queryStream(sql).drain<void>() : conn.query(sql);
        await expectLater(result, throwsA(isA<MssqlException>().having(
          (e) => e.message, 'timeout', contains('Query timed out'),
        ))).timeout(const Duration(seconds: 4));
        expect(conn.isOpen, isFalse);
      });
    }

    for (final rpc in [false, true]) {
      test('explicit cancel closes a partially written ${rpc ? "RPC" : "SQL batch"}', () async {
        final server = await ScriptedTdsServer.bind(ScriptedFault.partialRequest);
        addTearDown(server.close);
        final conn = await _connect(server, queryTimeout: null);
        addTearDown(conn.close);
        final payload = 'x' * (8 * 1024 * 1024);
        final operation = rpc ? conn.call('proc', {'p': payload}) : conn.query(payload);
        final cancelled = expectLater(operation, throwsA(isA<MssqlOperationCancelledException>()));
        expect(await server.firstFragment.future, rpc ? packRPCRequest : packSQLBatch);
        await conn.cancel();
        expect(conn.isOpen, isFalse);
        await cancelled.timeout(const Duration(seconds: 5));
        await expectLater(conn.query('SELECT 2'), throwsStateError);
        server.resumeReads.complete();
        await server.sessionDone;
        expect(server.attentionPackets, 0);
      });
    }

    for (final timedOut in [false, true]) {
      test('normal DONE before Attention ACK keeps the session busy (timeout=$timedOut)', () async {
        final server = await ScriptedTdsServer.bind(ScriptedFault.normalDoneBeforeAck);
        addTearDown(server.close);
        final conn = await _connect(server, queryTimeout: null);
        addTearDown(conn.close);
        final reading = Completer<void>();
        conn.onInfoMessage = (_) => reading.complete();
        final result = conn.query('SELECT 1', const {},
            timedOut ? const Duration(milliseconds: 200) : null);
        final finished = expectLater(result, timedOut
            ? throwsA(isA<MssqlException>().having((e) => e.message, 'message', contains('timed out')))
            : completes);
        await reading.future;
        if (!timedOut) await conn.cancel();
        await server.normalDoneSent.future;
        await expectLater(conn.query('SELECT 2'), throwsStateError);
        server.resumeReads.complete();
        await finished;
        await conn.query('SELECT 3');
        expect(server.sqlTexts, ['SELECT 1', 'SELECT 3']);
        expect(server.attentionPackets, 1);
      });
    }

    test('SQL error ending a response without DONE_ATTN closes the session', () async {
      final server = await ScriptedTdsServer.bind(ScriptedFault.errorDoneWithoutAck);
      addTearDown(server.close);
      final conn = await _connect(server, queryTimeout: null);
      addTearDown(conn.close);
      final reading = Completer<void>();
      conn.onInfoMessage = (_) => reading.complete();
      final finished = expectLater(conn.queryMultiple('SELECT 1'),
          throwsA(isA<MssqlException>().having((e) => e.errorCode, 'error code', 50000)));
      await reading.future;
      await conn.cancel();
      await finished;
      expect(conn.isOpen, isFalse);
      await expectLater(conn.query('SELECT 2'), throwsStateError);
      expect(server.attentionPackets, 1);
    });

    for (final blockWrite in [true, false]) {
      test('cancellation deadline includes ${blockWrite ? "write" : "ACK"}', () async {
        final stalled = Completer<void>();
        var aborted = false;
        final budget = QueryDeadline(null, () => aborted = true);
        await expectLater(budget.cancel(
          () => blockWrite ? stalled.future : Future<void>.value(),
          blockWrite ? Future<void>.value() : stalled.future,
          const Duration(milliseconds: 20),
        ), throwsA(isA<TimeoutException>()));
        expect(aborted, isTrue);
        stalled.complete();
      });
    }

    test('stream deadline reports a timeout after a row and reuses the session',
        () async {
      final server =
          await ScriptedTdsServer.bind(ScriptedFault.afterFirstRowAck);
      addTearDown(server.close);
      final conn = await _connect(server);
      addTearDown(conn.close);
      final values = <Object?>[];
      await expectLater(
        conn.queryStream('SELECT 1').forEach((row) => values.add(row['n'])),
        throwsA(isA<MssqlException>().having(
          (e) => e.message, 'message', contains('Query timed out'),
        )),
      );
      expect(values, [1]);
      expect(server.attentionPackets, 1);
      await conn.query('SELECT 2');
      expect(server.sqlTexts.last, 'SELECT 2');
    });

    test('stream deadline closes the session when Attention has no ACK',
        () async {
      final server = await ScriptedTdsServer.bind(ScriptedFault.attentionStall);
      addTearDown(server.close);
      final conn = await _connect(server, queryTimeout: null);
      addTearDown(conn.close);
      await expectLater(
        conn.queryStream(
          'SELECT 1', const {}, const Duration(milliseconds: 200),
        ).drain<void>(),
        throwsA(isA<MssqlException>().having(
          (e) => e.message, 'message', contains('Query timed out'),
        )),
      ).timeout(const Duration(seconds: 15));
      expect(server.attentionPackets, 1);
      expect(conn.isOpen, isFalse);
    });

    test('login drop fails before a session exists', () async {
      final server = await ScriptedTdsServer.bind(ScriptedFault.loginDrop);
      addTearDown(server.close);
      await expectLater(
        _connect(server),
        throwsA(isA<MssqlException>()),
      );
      expect(server.sqlTexts, isEmpty);
    });

    test('login stall completes within the connect deadline', () async {
      final server = await ScriptedTdsServer.bind(ScriptedFault.loginStall);
      addTearDown(server.close);
      await expectLater(
        _connect(server, timeout: const Duration(milliseconds: 400)),
        throwsA(
          isA<MssqlException>().having(
            (error) => error.message,
            'message',
            contains('Login timed out'),
          ),
        ),
      ).timeout(const Duration(seconds: 3));
    });

    test('dropping after the first row closes the connection', () async {
      final server =
          await ScriptedTdsServer.bind(ScriptedFault.afterFirstRowDrop);
      addTearDown(server.close);
      final conn = await _connect(server);
      addTearDown(conn.close);
      await expectLater(
        conn.query('SELECT 1'),
        throwsA(anyOf(isA<MssqlException>(), isA<StateError>())),
      );
      expect(conn.isOpen, isFalse);
      expect(
        () => conn.execute('SELECT 1'),
        throwsA(isA<StateError>()),
      );
      expect(server.sqlTexts.where((sql) => sql.contains('SELECT 1')).length,
          1);
    });

    test('stalling after the first row closes the connection', () async {
      final server =
          await ScriptedTdsServer.bind(ScriptedFault.afterFirstRowStall);
      addTearDown(server.close);
      final conn = await _connect(server);
      addTearDown(conn.close);
      await expectLater(
        conn.query('SELECT 1'),
        throwsA(anyOf(isA<MssqlException>(), isA<StateError>())),
      ).timeout(const Duration(seconds: 15));
      expect(conn.isOpen, isFalse);
      expect(
        () => conn.execute('SELECT 1'),
        throwsA(isA<StateError>()),
      );
      expect(server.sqlTexts, ['SELECT 1']);
    });

    test('dropping a bulk packet does not replay the load', () async {
      final server = await ScriptedTdsServer.bind(ScriptedFault.bulkDrop);
      addTearDown(server.close);
      final conn = await _connect(server);
      addTearDown(conn.close);
      await expectLater(
        conn.bulkInsert(
          'dbo.Items',
          ['Id'],
          [
            [1],
          ],
          columnTypes: const [BulkColumn('Id', BulkColumnType.bigInt, nullable: true)],
        ),
        throwsA(anyOf(isA<MssqlException>(), isA<StateError>())),
      );
      expect(conn.isOpen, isFalse);
      expect(server.bulkPackets, 1);
      expect(
        server.sqlTexts.where((sql) => sql.startsWith('INSERT BULK')).length,
        1,
      );
    });

    test('stalling a bulk packet closes the connection without replay',
        () async {
      final server = await ScriptedTdsServer.bind(ScriptedFault.bulkStall);
      addTearDown(server.close);
      final conn = await _connect(server);
      addTearDown(conn.close);
      await expectLater(
        conn.bulkInsert(
          'dbo.Items',
          ['Id'],
          [
            [1],
          ],
          columnTypes: const [
            BulkColumn('Id', BulkColumnType.bigInt, nullable: true),
          ],
        ),
        throwsA(isA<MssqlException>()),
      ).timeout(const Duration(seconds: 15));
      expect(conn.isOpen, isFalse);
      expect(server.bulkPackets, 1);
      expect(
        server.sqlTexts.where((sql) => sql.startsWith('INSERT BULK')).length,
        1,
      );
    });

    test('dropping during attention closes the connection', () async {
      final server = await ScriptedTdsServer.bind(ScriptedFault.attentionDrop);
      addTearDown(server.close);
      final conn = await _connect(
        server,
        queryTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(conn.close);
      await expectLater(
        conn.query('WAITFOR DELAY'),
        throwsA(anyOf(isA<MssqlException>(), isA<StateError>())),
      ).timeout(const Duration(seconds: 15));
      expect(conn.isOpen, isFalse);
      expect(server.attentionPackets, 1);
      expect(server.sqlTexts, ['WAITFOR DELAY']);
    });

    test('stalling during attention closes the connection', () async {
      final server = await ScriptedTdsServer.bind(ScriptedFault.attentionStall);
      addTearDown(server.close);
      final conn = await _connect(
        server,
        queryTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(conn.close);
      await expectLater(
        conn.query('WAITFOR DELAY'),
        throwsA(isA<MssqlException>()),
      ).timeout(const Duration(seconds: 15));
      expect(conn.isOpen, isFalse);
      expect(
        () => conn.execute('SELECT 1'),
        throwsA(isA<StateError>()),
      );
      expect(server.attentionPackets, 1);
      expect(server.sqlTexts, ['WAITFOR DELAY']);
    });

    test('dropping during COMMIT does not replay the commit', () async {
      final server = await ScriptedTdsServer.bind(ScriptedFault.commitDrop);
      addTearDown(server.close);
      final conn = await _connect(server);
      addTearDown(conn.close);
      await expectLater(
        conn.transaction((_) async {}),
        throwsA(anyOf(isA<MssqlException>(), isA<StateError>())),
      );
      expect(conn.isOpen, isFalse);
      expect(server.commitPackets, 1);
    });

    test('stalling during COMMIT closes the connection without replay',
        () async {
      final server = await ScriptedTdsServer.bind(ScriptedFault.commitStall);
      addTearDown(server.close);
      final conn = await _connect(server);
      addTearDown(conn.close);
      await conn.beginTransaction();
      await expectLater(
        conn.commitTransaction(),
        throwsA(isA<MssqlException>()),
      ).timeout(const Duration(seconds: 15));
      expect(conn.isOpen, isFalse);
      expect(
        () => conn.execute('SELECT 1'),
        throwsA(isA<StateError>()),
      );
      expect(server.commitPackets, 1);
    });
  });
}
