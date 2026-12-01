import 'package:mssql_driver_with_native_tls/mssql_driver_with_native_tls.dart';
import 'package:test/test.dart';

import 'live_test_database.dart';
import 'live_test_gate.dart';
import 'live_test_helpers.dart';

void main() {
  if (!beginLiveSuite()) return;

  late LiveTestDatabase database;
  late MssqlConnection first;
  late MssqlConnection second;
  setUpAll(() async {
    await waitForSqlServer();
    database = await LiveTestDatabase.create();
    addTearDown(database.dispose);
  });
  setUp(() async {
    first = await database.open();
    addTearDown(first.close);
    second = await database.open();
    addTearDown(second.close);
    for (final conn in [first, second]) {
      await conn.execute('SET LOCK_TIMEOUT 15000');
    }
  });

  test(
    'only one checkout reserves the last unit and records its order',
    () async {
      await first.execute('''
CREATE TABLE live_test.stock (id int PRIMARY KEY, remaining int NOT NULL CHECK (remaining >= 0));
CREATE TABLE live_test.orders (order_id int PRIMARY KEY);
INSERT INTO live_test.stock VALUES (1, 1);
''');
      Future<bool> reserve(MssqlConnection conn, int orderId) =>
          conn.transaction((tx) async {
            final changed = await tx.execute(
              'UPDATE live_test.stock '
              'SET remaining = remaining - 1 WHERE id = 1 AND remaining > 0',
            );
            if (changed == 0) return false;
            expect(changed, 1);
            await tx.execute('INSERT INTO live_test.orders VALUES (@id)', {
              'id': orderId,
            });
            return true;
          });

      final reserved = await Future.wait([
        reserve(first, 101),
        reserve(second, 102),
      ]);
      expect(reserved.where((success) => success), hasLength(1));
      final stock = await second.query(
        'SELECT remaining FROM live_test.stock WHERE id = 1',
      );
      expect(stock.single[0], 0);
      final order = await first.query('SELECT order_id FROM live_test.orders');
      expect(order.single[0], reserved.first ? 101 : 102);
    },
  );

  test(
    'a stale rowversion cannot overwrite or delete the winning edit',
    () async {
      await first.execute('''
CREATE TABLE live_test.draft (id int PRIMARY KEY, editor int NOT NULL, version rowversion);
INSERT INTO live_test.draft (id, editor) VALUES (1, 0);
''');
      const read = 'SELECT editor, version FROM live_test.draft WHERE id = 1';
      final originals = await Future.wait([
        first.query(read),
        second.query(read),
      ]);
      final versions = originals
          .map((r) => r.single['version'] as List<int>)
          .toList();
      expect(versions[0], versions[1]);
      const update =
          'UPDATE live_test.draft SET editor = @editor '
          'WHERE id = 1 AND version = @version';
      final counts = await Future.wait([
        first.execute(update, {
          'editor': 1,
          'version': MssqlRowVersion(versions[0]),
        }),
        second.execute(update, {
          'editor': 2,
          'version': MssqlRowVersion(versions[1]),
        }),
      ]);
      expect(counts, unorderedEquals([1, 0]));
      final loser = counts.first == 0 ? first : second;
      const remove =
          'DELETE FROM live_test.draft WHERE id = 1 AND version = @version';
      expect(
        await loser.execute(remove, {
          'version': MssqlRowVersion(versions.first),
        }),
        0,
      );
      final current = (await loser.query(read)).single;
      expect(current['editor'], counts.first == 1 ? 1 : 2);
      final freshVersion = current['version'] as List<int>;
      expect(freshVersion, isNot(equals(versions.first)));
      expect(
        await loser.execute(remove, {'version': MssqlRowVersion(freshVersion)}),
        1,
      );
      expect((await first.query(read)).isEmpty, isTrue);
    },
  );

  test(
    'duplicate business keys return the unique-index error to one writer',
    () async {
      await first.execute('''
CREATE TABLE live_test.payment (request_id int NOT NULL, receipt int NOT NULL);
CREATE UNIQUE INDEX ux_payment_request ON live_test.payment(request_id);
''');
      Future<int> insert(MssqlConnection conn, int receipt) async {
        try {
          return await conn.execute(
            'INSERT INTO live_test.payment VALUES (@key, @receipt)',
            {'key': 7, 'receipt': receipt},
          );
        } on MssqlException catch (e) {
          expect(e.errorCode, 2601);
          return 0;
        }
      }

      final counts = await Future.wait([insert(first, 21), insert(second, 22)]);
      expect(counts, unorderedEquals([1, 0]));
      final loser = counts.first == 0 ? first : second;
      final persisted = await loser.query(
        'SELECT receipt FROM live_test.payment WHERE request_id = 7',
      );
      expect(persisted.single[0], counts.first == 1 ? 21 : 22);
      expect(
        await loser.execute('INSERT INTO live_test.payment VALUES (8, 23)'),
        1,
      );
    },
  );

  test(
    'lock timeout preserves the owner transaction and the waiter can retry',
    () async {
      await first.execute(
        'CREATE TABLE live_test.counter (id int PRIMARY KEY, n int); '
        'INSERT INTO live_test.counter VALUES (1, 0)',
      );
      await second.execute('SET LOCK_TIMEOUT 250');
      await first.beginTransaction();
      const increment = 'UPDATE live_test.counter SET n = n + 1 WHERE id = 1';
      expect(await first.execute(increment), 1);
      await expectLater(
        second.execute(increment),
        throwsA(
          isA<MssqlException>().having((e) => e.errorCode, 'SQL error', 1222),
        ),
      );
      expect(
        (await first.query('SELECT @@TRANCOUNT, n FROM live_test.counter'))
            .single
            .values,
        [1, 1],
      );
      await first.rollbackTransaction();
      expect(await second.execute(increment), 1);
      expect(
        (await first.query('SELECT n FROM live_test.counter')).single[0],
        1,
      );
    },
  );

  test('a snapshot stays stable and rejects a conflicting write', () async {
    await first.execute(
      'ALTER DATABASE CURRENT SET ALLOW_SNAPSHOT_ISOLATION ON',
    );
    await first.execute(
      'CREATE TABLE live_test.quote (price int NOT NULL); '
      'INSERT INTO live_test.quote VALUES (10)',
    );
    const read = 'SELECT price FROM live_test.quote';

    await expectLater(
      first.transaction((tx) async {
        expect((await tx.query(read)).single[0], 10);
        expect(
          await second.execute('UPDATE live_test.quote SET price = 12'),
          1,
        );
        expect((await tx.query(read)).single[0], 10);
        await tx.execute('UPDATE live_test.quote SET price = 11');
      }, isolation: MssqlIsolationLevel.snapshot),
      throwsA(
        isA<MssqlException>().having((e) => e.errorCode, 'SQL error', 3960),
      ),
    );
    final current = await first.query(
      'SELECT @@TRANCOUNT, price FROM live_test.quote',
    );
    expect(current.single.values, [0, 12]);
  });

  test('deadlock victim rolls back its first write and can retry the whole transaction', () async {
    await first.execute('''
CREATE TABLE live_test.account_a (balance int NOT NULL);
CREATE TABLE live_test.account_b (balance int NOT NULL);
INSERT INTO live_test.account_a VALUES (0);
INSERT INTO live_test.account_b VALUES (0);
''');
    await first.execute('SET DEADLOCK_PRIORITY LOW');
    const addA = 'UPDATE live_test.account_a SET balance = balance + @n';
    const addB = 'UPDATE live_test.account_b SET balance = balance + @n';
    const balances =
        'SELECT a.balance, b.balance FROM live_test.account_a AS a '
        'CROSS JOIN live_test.account_b AS b';

    // Each transaction holds its first write lock before either asks for the other.
    await first.beginTransaction();
    await second.beginTransaction();
    await first.execute(addA, {'n': 10});
    await second.execute(addB, {'n': 1});
    await Future.wait([
      expectLater(
        first.execute(addB, {'n': 10}),
        throwsA(
          isA<MssqlException>().having((e) => e.errorCode, 'SQL error', 1205),
        ),
      ),
      second.execute(addA, {'n': 1}).then((_) => second.commitTransaction()),
    ]);
    expect((await first.query('SELECT @@TRANCOUNT')).single[0], 0);
    expect((await first.query(balances)).single.values, [1, 1]);
    await first.transaction((tx) async {
      await tx.execute(addA, {'n': 10});
      await tx.execute(addB, {'n': 10});
    });
    expect((await second.query(balances)).single.values, [11, 11]);
  });
}
