import 'package:mssql_driver_with_native_tls/mssql_driver_with_native_tls.dart';
import 'package:test/test.dart';

import 'live_test_database.dart';
import 'live_test_gate.dart';
import 'live_test_helpers.dart';

void main() {
  if (!beginLiveSuite()) return;

  late LiveTestDatabase database;
  late MssqlConnection writer;
  late MssqlConnection reader;

  setUpAll(() async {
    await waitForSqlServer();
    database = await LiveTestDatabase.create();
    addTearDown(database.dispose);
  });
  setUp(() async {
    writer = await database.open();
    addTearDown(writer.close);
    reader = await database.open();
    addTearDown(reader.close);
  });

  test(
    'committed tables, index, view and procedure work from another session',
    () async {
      await writer.transaction((tx) async {
        await tx.execute('''
CREATE TABLE live_test.customer (id int PRIMARY KEY);
CREATE TABLE live_test.invoice (
  id int PRIMARY KEY, customer_id int NOT NULL REFERENCES live_test.customer(id)
);
CREATE UNIQUE INDEX ux_invoice_customer ON live_test.invoice(customer_id);
ALTER TABLE live_test.invoice ADD amount int NOT NULL DEFAULT 10;
''');
        // SQL Server requires each CREATE VIEW / PROCEDURE to start its own batch.
        await tx.execute('''
CREATE VIEW live_test.invoice_summary AS
SELECT c.id AS customer_id, i.amount FROM live_test.customer AS c
JOIN live_test.invoice AS i ON c.id = i.customer_id
''');
        await tx.execute('''
CREATE PROCEDURE live_test.read_invoice @id int AS
SELECT amount FROM live_test.invoice_summary WHERE customer_id = @id
''');
        await tx.execute(
          'INSERT INTO live_test.customer VALUES (7); '
          'INSERT INTO live_test.invoice (id, customer_id) VALUES (1, 7)',
        );
      });

      final invoice = await reader.call('live_test.read_invoice', {'id': 7});
      expect(invoice.first.single['amount'], 10);
      final indexes = await reader.query('''
SELECT is_unique FROM sys.indexes WHERE object_id = OBJECT_ID('live_test.invoice')
  AND name = 'ux_invoice_customer'
''');
      expect(indexes.single['is_unique'], isTrue);
      await expectLater(
        reader.execute(
          'INSERT INTO live_test.invoice (id, customer_id) VALUES (2, 99)',
        ),
        throwsA(
          isA<MssqlException>().having((e) => e.errorCode, 'SQL error', 547),
        ),
      );
      expect(
        (await reader.query('SELECT COUNT(*) FROM live_test.invoice'))
            .single[0],
        1,
      );
    },
  );

  test(
    'a migration blocked by a writer times out and succeeds on retry',
    () async {
      await writer.execute('''
CREATE TABLE live_test.shipment (id int PRIMARY KEY, units int NOT NULL);
INSERT INTO live_test.shipment VALUES (1, 5), (2, 8);
''');
      const migrate =
          'ALTER TABLE live_test.shipment '
          'ADD dispatched bit NOT NULL DEFAULT 0';
      await reader.execute('SET LOCK_TIMEOUT 500');

      await writer.transaction((tx) async {
        expect(
          await tx.execute(
            'UPDATE live_test.shipment SET units = 6 WHERE id = 1',
          ),
          1,
        );
        await expectLater(
          reader.execute(migrate),
          throwsA(
            isA<MssqlException>().having((e) => e.errorCode, 'SQL error', 1222),
          ),
        );
        final state = await tx.query('''
SELECT COL_LENGTH('live_test.shipment', 'dispatched'), units
FROM live_test.shipment WHERE id = 1
''');
        expect(state.single.values, [null, 6]);
      });

      await reader.execute(migrate);
      final shipped = await writer.query(
        'SELECT id, units, dispatched FROM live_test.shipment ORDER BY id',
      );
      expect(shipped.rows.map((row) => row.values), [
        [1, 6, false],
        [2, 8, false],
      ]);
    },
  );

  test(
    'failed migration rolls back schema and data and can be retried',
    () async {
      await writer.execute(
        'CREATE TABLE live_test.item (id int PRIMARY KEY); '
        'INSERT INTO live_test.item VALUES (1)',
      );
      Future<void> migrate(MssqlConnection tx) async {
        await tx.execute(
          'ALTER TABLE live_test.item ADD label nvarchar(30); '
          'CREATE TABLE live_test.item_audit (item_id int)',
        );
        await tx.execute(
          'UPDATE live_test.item SET label = @label; '
          'INSERT INTO live_test.item_audit VALUES (1)',
          {'label': 'migrated'},
        );
      }

      await expectLater(
        writer.transaction((tx) async {
          await migrate(tx);
          await tx.execute('CREATE TABLE live_test.item (id int)');
        }),
        throwsA(
          isA<MssqlException>().having((e) => e.errorCode, 'SQL error', 2714),
        ),
      );
      final state = (await reader.query('''
SELECT COL_LENGTH('live_test.item', 'label') AS label_size,
       OBJECT_ID('live_test.item_audit', 'U') AS audit_id,
       (SELECT id FROM live_test.item) AS original_id
''')).single;
      expect(state.values, [null, null, 1]);
      expect((await writer.query('SELECT @@TRANCOUNT')).single[0], 0);

      await writer.transaction(migrate);
      final migrated = await reader.query('''
SELECT i.label, a.item_id FROM live_test.item AS i
JOIN live_test.item_audit AS a ON i.id = a.item_id
''');
      expect(migrated.single.values, ['migrated', 1]);
    },
  );

  test(
    'outer rollback undoes DDL and writes committed inside a procedure',
    () async {
      await writer.execute('CREATE TABLE live_test.import_log (batch_id int)');
      await writer.execute('''
CREATE PROCEDURE live_test.stage_import @batch int AS
BEGIN
  BEGIN TRANSACTION;
  CREATE TABLE live_test.staged_import (batch_id int);
  INSERT INTO live_test.staged_import VALUES (@batch);
  INSERT INTO live_test.import_log VALUES (@batch);
  COMMIT TRANSACTION;
END
''');
      await writer.beginTransaction();
      await writer.call('live_test.stage_import', {'batch': 42});
      expect(
        (await writer.query(
          'SELECT @@TRANCOUNT, batch_id FROM live_test.staged_import',
        )).single.values,
        [1, 42],
      );
      await writer.rollbackTransaction();
      final state = await reader.query('''
SELECT OBJECT_ID('live_test.staged_import', 'U'), COUNT(*) FROM live_test.import_log
''');
      expect(state.single.values, [null, 0]);
      expect((await writer.query('SELECT @@TRANCOUNT')).single[0], 0);
    },
  );
}
