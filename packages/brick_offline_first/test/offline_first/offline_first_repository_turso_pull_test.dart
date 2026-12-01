import 'dart:async';

import 'package:brick_offline_first/src/offline_first_policy.dart';
import 'package:brick_offline_first/src/offline_first_repository.dart';
import 'package:brick_sqlite/brick_sqlite.dart';
import 'package:brick_sqlite/turso.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';

import 'helpers/__mocks__.dart';
import 'helpers/test_domain.dart';

/// A real in-memory sqflite database that also reports itself as a Turso
/// embedded replica, so the repository's pull paths run against it.
class _FakeTursoDatabase implements Database, TursoSyncCapable {
  _FakeTursoDatabase(this._inner);

  final Database _inner;

  /// Number of times [pull] started.
  int pullCount = 0;

  /// When set, [pull] waits on it; otherwise it completes at once.
  Completer<void>? pullGate;

  @override
  Future<bool> pull() async {
    pullCount++;
    await pullGate?.future;
    return true;
  }

  @override
  Future<void> push() async {}

  @override
  String get path => _inner.path;

  @override
  bool get isOpen => _inner.isOpen;

  @override
  Database get database => this;

  @override
  Future<void> close() => _inner.close();

  @override
  Future<T> transaction<T>(
    Future<T> Function(Transaction txn) action, {
    bool? exclusive,
  }) =>
      _inner.transaction(action, exclusive: exclusive);

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) => _inner.execute(sql, arguments);

  @override
  Future<int> rawInsert(String sql, [List<Object?>? arguments]) => _inner.rawInsert(sql, arguments);

  @override
  Future<List<Map<String, Object?>>> rawQuery(String sql, [List<Object?>? arguments]) =>
      _inner.rawQuery(sql, arguments);

  @override
  Future<int> rawDelete(String sql, [List<Object?>? arguments]) => _inner.rawDelete(sql, arguments);

  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) =>
      _inner.delete(table, where: where, whereArgs: whereArgs);

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) =>
      _inner.query(
        table,
        distinct: distinct,
        columns: columns,
        where: where,
        whereArgs: whereArgs,
        groupBy: groupBy,
        having: having,
        orderBy: orderBy,
        limit: limit,
        offset: offset,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Hands the repository a [_FakeTursoDatabase] wrapping the usual in-memory database.
class _TursoTestSqliteProvider extends SqliteProvider {
  _TursoTestSqliteProvider()
      : super(
          '$inMemoryDatabasePath/turso_${DateTime.now().microsecondsSinceEpoch}',
          databaseFactory: databaseFactoryFfi,
          modelDictionary: sqliteModelDictionary,
        );

  Future<_FakeTursoDatabase>? _fake;

  Future<_FakeTursoDatabase> get fake => _fake ??= super.getDb().then(_FakeTursoDatabase.new);

  @override
  Future<Database> getDb() => fake;
}

/// Waits until [condition] holds, failing the test after [timeout].
Future<void> _until(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  sqfliteFfiInit();

  group('OfflineFirstRepository Turso pull', () {
    late TestProvider remote;
    late _TursoTestSqliteProvider sqlite;
    late TestRepository repository;
    late _FakeTursoDatabase db;
    late Duration originalInterval;

    int remoteGets() => remote.methodsCalled.where((m) => m == 'get').length;

    setUp(() async {
      originalInterval = OfflineFirstRepository.backgroundTursoPullInterval;
      remote = TestProvider(testModelDictionary);
      sqlite = _TursoTestSqliteProvider();
      repository = TestRepository.withProviders(remote, sqlite);
      db = await sqlite.fake;
      await repository.initialize();
      // initialize() pulls once.
      expect(db.pullCount, 1);
      db.pullCount = 0;
      remote.methodsCalled.clear();
    });

    tearDown(() async {
      OfflineFirstRepository.backgroundTursoPullInterval = originalInterval;
      final gate = db.pullGate;
      if (gate != null && !gate.isCompleted) gate.complete();
      // Let any background hydrate finish writing before the database closes.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await db.close();
    });

    test('concurrent callers share one in-flight pull', () async {
      db.pullGate = Completer<void>();

      final first = repository.sync();
      final second = repository.sync();
      // A read with nothing local pulls before going to the remote.
      final read = repository.get<Mounty>();

      await _until(() => db.pullCount == 1);
      // Give the read time to reach the pull while the first is still in flight.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(db.pullCount, 1);

      db.pullGate!.complete();
      await Future.wait([first, second, read]);

      expect(db.pullCount, 1);
    });

    test('a call after the shared pull completes starts a new pull', () async {
      db.pullGate = Completer<void>();
      final first = repository.sync();
      final second = repository.sync();
      await _until(() => db.pullCount == 1);
      db.pullGate!.complete();
      await Future.wait([first, second]);
      expect(db.pullCount, 1);

      db.pullGate = null;
      await repository.sync();

      expect(db.pullCount, 2);
    });

    test('alwaysHydrate skips the background pull within backgroundTursoPullInterval', () async {
      OfflineFirstRepository.backgroundTursoPullInterval = const Duration(hours: 1);
      await repository.sqliteProvider.upsert<Mounty>(Mounty(name: 'Local'));

      // initialize() just pulled, so these background refreshes only hydrate.
      await repository.get<Mounty>(policy: OfflineFirstGetPolicy.alwaysHydrate);
      await _until(() => remoteGets() == 1);
      await repository.get<Mounty>(policy: OfflineFirstGetPolicy.alwaysHydrate);
      await _until(() => remoteGets() == 2);

      expect(db.pullCount, 0);
    });

    test('alwaysHydrate pulls again once backgroundTursoPullInterval has passed', () async {
      const interval = Duration(milliseconds: 300);
      OfflineFirstRepository.backgroundTursoPullInterval = interval;
      await repository.sqliteProvider.upsert<Mounty>(Mounty(name: 'Local'));

      await Future<void>.delayed(interval + const Duration(milliseconds: 50));
      await repository.get<Mounty>(policy: OfflineFirstGetPolicy.alwaysHydrate);
      await _until(() => remoteGets() == 1);
      expect(db.pullCount, 1);

      // Straight after that pull: inside the interval, so no pull.
      await repository.get<Mounty>(policy: OfflineFirstGetPolicy.alwaysHydrate);
      await _until(() => remoteGets() == 2);
      expect(db.pullCount, 1);

      await Future<void>.delayed(interval + const Duration(milliseconds: 50));
      await repository.get<Mounty>(policy: OfflineFirstGetPolicy.alwaysHydrate);
      await _until(() => remoteGets() == 3);
      expect(db.pullCount, 2);
    });

    test('a read with no local row pulls even inside the background interval', () async {
      OfflineFirstRepository.backgroundTursoPullInterval = const Duration(hours: 1);

      await repository.get<Mounty>();

      expect(db.pullCount, 1);
    });
  });
}
