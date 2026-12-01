import 'dart:math';

import 'package:test/test.dart';

import 'live_test_database.dart';
import 'live_test_gate.dart';
import 'live_test_helpers.dart';

enum _Edit { insert, update, delete }

void main() {
  if (!beginLiveSuite()) return;
  const seed = 47821;

  test('mixed transactions match the committed order model (seed $seed)', () async {
    await waitForSqlServer();
    final database = await LiveTestDatabase.create();
    addTearDown(database.dispose);
    final writer = await database.open();
    addTearDown(writer.close);
    final observer = await database.open();
    addTearDown(observer.close);
    await observer.execute('SET LOCK_TIMEOUT 3000');
    await writer.execute('''
CREATE TABLE live_test.orders (id int PRIMARY KEY, units int NOT NULL);
INSERT INTO live_test.orders VALUES (1, 5), (2, 8), (3, 13);
''');
    final random = Random(seed);
    var committed = {1: 5, 2: 8, 3: 13};
    var nextId = 4;
    const readOrders = 'SELECT id, units FROM live_test.orders ORDER BY id';

    for (var round = 1; round <= 24; round++) {
      // Exercise all four combinations of savepoint rollback and outer outcome.
      final undoTail = round.isEven;
      final commit = round % 3 != 0;
      var working = Map.of(committed);
      final edits = [..._Edit.values, ..._Edit.values]..shuffle(random);
      final saveAt = 1 + random.nextInt(edits.length - 1);
      late Map<int, int> saved;
      printOnFailure(
        'Seed $seed, transaction $round: save before edit '
        '$saveAt, undoTail=$undoTail, commit=$commit',
      );

      await writer.beginTransaction();
      for (var step = 0; step < edits.length; step++) {
        if (step == saveAt) {
          await writer.savepoint('before_tail');
          saved = Map.of(working);
        }
        final edit = edits[step];
        var id = -1;
        if (edit == _Edit.insert) {
          id = nextId++;
        } else if (working.isNotEmpty) {
          id = working.keys.elementAt(random.nextInt(working.length));
        }
        final units = 1 + random.nextInt(20);
        printOnFailure('  edit $step: ${edit.name} id=$id units=$units');
        switch (edit) {
          case _Edit.insert:
            expect(
              await writer.execute(
                'INSERT INTO live_test.orders VALUES (@id, @units)',
                {'id': id, 'units': units},
              ),
              1,
            );
            working[id] = units;
          case _Edit.update:
            final previous = working[id];
            expect(
              await writer.execute(
                'UPDATE live_test.orders SET units = units + @units WHERE id = @id',
                {'id': id, 'units': units},
              ),
              previous == null ? 0 : 1,
            );
            if (previous != null) working[id] = previous + units;
          case _Edit.delete:
            expect(
              await writer.execute(
                'DELETE FROM live_test.orders WHERE id = @id',
                {'id': id},
              ),
              working.containsKey(id) ? 1 : 0,
            );
            working.remove(id);
        }
      }
      if (undoTail) {
        await writer.rollbackTo('before_tail');
        working = saved;
        final visible = await writer.query(readOrders);
        expect(
          {for (final row in visible.rows) row['id']: row['units']},
          working,
          reason: 'state inside transaction $round after savepoint rollback',
        );
      }
      if (commit) {
        await writer.commitTransaction();
        committed = working;
      } else {
        await writer.rollbackTransaction();
      }
      expect((await writer.query('SELECT @@TRANCOUNT')).single[0], 0);
      final actual = await observer.query(readOrders);
      expect(
        {for (final row in actual.rows) row['id']: row['units']},
        committed,
        reason: 'committed state after transaction $round',
      );
    }
  });
}
