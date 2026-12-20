// Diagnostic probe: why does a candidate state patch fail validation?
// Run: flutter test tool/patch_probe.dart

import 'package:aster_rp/core/domain/state_patch.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('probe parse + validate', () {
    final StoryState state = StoryState(<String, Object?>{
      'scene': <String, Object?>{'weather': '小雨', 'location': '码头'},
      'flags': <String, Object?>{'rainLevel': 1},
    });

    const String raw = '{"ops":['
        '{"kind":"set","path":"scene.weather","value":"大雨"},'
        '{"kind":"increment","path":"flags.rainLevel","value":1}'
        ']}';

    final StatePatch patch = StatePatch.parseModelBlock(raw, baseRevision: state.revision);
    // ignore: avoid_print
    print('baseRevision=${patch.baseRevision} stateRevision=${state.revision} ops=${patch.ops.length}');
    for (final PatchOp op in patch.ops) {
      // ignore: avoid_print
      print('op kind=${op.kind} path=${op.path} value=${op.value}');
    }

    const PatchEngine engine = PatchEngine();
    final PatchValidation v = engine.validate(state, patch, source: PatchSource.model);
    // ignore: avoid_print
    print('ok=${v.ok}');
    for (final PatchIssue i in v.errors) {
      // ignore: avoid_print
      print('ERROR ${i.code} ${i.path}: ${i.message}');
    }
    for (final PatchIssue i in v.warnings) {
      // ignore: avoid_print
      print('WARN ${i.code} ${i.path}: ${i.message}');
    }

    final StoryState applied = engine.apply(state, patch);
    // ignore: avoid_print
    print('after: weather=${applied.readString('scene.weather')} rain=${applied.readInt('flags.rainLevel')} rev=${applied.revision}');
  });
}
