// 不变式（DAO 拥有时钟）：
// 1. style_profiles / regex_rules 的 created_at 是 NOT NULL，DAO 必须在调用方没给 at 时自己补时钟，
//    不能把领域对象 toRow() 里根本不存在的 created_at 绑成 NULL（曾导致 seed 崩：SqliteException 1299）；
// 2. created_at 只在首次插入时写，重复 upsert（编辑文风/规则）不得改写它；
// 3. Character.copyWith(clearAvatar) 是「显式清空」，与「不传 = 不修改」必须可区分。
import 'package:aster_rp/core/domain/common.dart';
import 'package:aster_rp/core/domain/style.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/misc_dao.dart';
import 'package:aster_rp/core/text/regex_pipeline.dart';
import 'package:test/test.dart';

final DateTime _t0 = DateTime.utc(2026, 11, 24, 9);

void main() {
  late AppDatabase db;
  late StyleDao styles;
  late RegexDao regexes;

  setUp(() {
    db = AppDatabase.inMemory();
    styles = StyleDao(db);
    regexes = RegexDao(db);
  });

  tearDown(() => db.close());

  group('StyleDao.upsert 的 created_at', () {
    test('不传 at 时由 DAO 补时钟：插入成功且 created_at 非空', () {
      styles.upsert(const StyleProfile(id: 's1', name: '硬冷黑白'));

      final Map<String, Object?>? row =
          db.queryOne('SELECT created_at FROM style_profiles WHERE id = ?', <Object?>['s1']);
      expect(row, isNotNull, reason: '没有 created_at 的 StyleProfile 也必须能落库');
      final Object? createdAt = row!['created_at'];
      expect(createdAt, isNotNull, reason: 'created_at 是 NOT NULL 列，绝不能绑 NULL');
      expect(createdAt! as int, greaterThan(0), reason: '补出来的时钟必须是有效的 epoch-ms');
      expect(styles.byId('s1')!.name, '硬冷黑白', reason: '补时钟不能影响其它字段的写入');
    });

    test('传 at 时 created_at 精确等于它', () {
      styles.upsert(const StyleProfile(id: 's1', name: '潮湿抒情'), at: _t0);

      final int stored = db.scalarInt(
        'SELECT created_at FROM style_profiles WHERE id = ?',
        <Object?>['s1'],
      );
      expect(stored, msOf(_t0), reason: '调用方显式给的时间必须原样落库，不能被 DateTime.now() 覆盖');
    });

    test('重复 upsert 只更新内容，不改写 created_at', () {
      styles.upsert(const StyleProfile(id: 's1', name: '旧名'), at: _t0);
      final int first = db.scalarInt(
        'SELECT created_at FROM style_profiles WHERE id = ?',
        <Object?>['s1'],
      );

      styles.upsert(
        const StyleProfile(id: 's1', name: '新名', narrativeStyle: '短句'),
        at: _t0.add(const Duration(hours: 3)),
      );

      final int second = db.scalarInt(
        'SELECT created_at FROM style_profiles WHERE id = ?',
        <Object?>['s1'],
      );
      expect(second, first, reason: '编辑文风是 UPDATE 语义，创建时间属于不可变审计字段');
      expect(styles.byId('s1')!.name, '新名', reason: '内容本身必须被更新');
    });
  });

  group('RegexDao.upsert 的 created_at', () {
    const RegexRule rule = RegexRule(
      id: 'r1',
      name: '遮住真名',
      pattern: '沈默',
      replacement: '某人',
      stage: RegexStage.display,
    );

    test('不传 at 时同样由 DAO 补时钟', () {
      regexes.upsert(rule);

      final Map<String, Object?>? row =
          db.queryOne('SELECT created_at, name FROM regex_rules WHERE id = ?', <Object?>['r1']);
      expect(row, isNotNull, reason: '没有 created_at 的 RegexRule 也必须能落库');
      expect(row!['created_at'], isNotNull, reason: 'regex_rules.created_at 同样是 NOT NULL');
      expect(row['created_at']! as int, greaterThan(0), reason: '补出来的时钟必须是有效 epoch-ms');
      expect(row['name'], '遮住真名', reason: '补时钟不能影响规则本身');
    });

    test('传 at 时 created_at 精确等于它，重复 upsert 不改写', () {
      regexes.upsert(rule, at: _t0);
      final int first = db.scalarInt(
        'SELECT created_at FROM regex_rules WHERE id = ?',
        <Object?>['r1'],
      );
      expect(first, msOf(_t0), reason: '调用方显式给的时间必须原样落库');

      regexes.upsert(
        const RegexRule(
          id: 'r1',
          name: '遮住真名',
          pattern: '沈默',
          replacement: '无名者',
          stage: RegexStage.output,
        ),
        at: _t0.add(const Duration(hours: 2)),
      );
      final int second = db.scalarInt(
        'SELECT created_at FROM regex_rules WHERE id = ?',
        <Object?>['r1'],
      );
      expect(second, first, reason: '编辑规则不得改写创建时间');
      expect(regexes.forStory(null).single.replacement, '无名者',
          reason: '规则内容本身必须被更新');
    });
  });

  group('Character.copyWith(clearAvatar)', () {
    const Character base = Character(
      id: 'c1',
      worldId: 'w1',
      name: '林合',
      avatarPath: 'assets/a.png',
    );

    test('不传 avatarPath 时保留原值', () {
      expect(base.copyWith(role: '警探').avatarPath, 'assets/a.png',
          reason: '不传 = 不修改，头像不能被顺手清掉');
    });

    test('传 avatarPath 时替换', () {
      expect(base.copyWith(avatarPath: 'assets/b.png').avatarPath, 'assets/b.png',
          reason: '传值应替换头像路径');
    });

    test('clearAvatar=true 时清空，且优先级高于同时传入的 avatarPath', () {
      expect(base.copyWith(clearAvatar: true).avatarPath, isNull,
          reason: 'clearAvatar 是显式清空，必须和「不传」区分开');
      expect(base.copyWith(clearAvatar: true, avatarPath: 'assets/c.png').avatarPath, isNull,
          reason: '同时传 clear 与 path 时以 clear 为准，避免调用方误以为会设置成功');
      expect(base.copyWith(clearAvatar: true).name, '林合',
          reason: '清头像不能波及其它字段');
    });
  });
}
