import 'package:flutter/services.dart' show rootBundle;

import '../core/domain/provider.dart';
import '../core/domain/story.dart';
import '../core/domain/story_state.dart';
import '../core/domain/style.dart';
import '../core/domain/world.dart';
import '../core/services/app_runtime.dart';

/// Creates a small, playable demo world so the first launch is never an empty
/// screen with a settings button. Everything it writes is ordinary data the user
/// can edit or delete.
///
/// The demo ships with bundled art (`assets/brand/`), so the first launch has a
/// populated shelf instead of grey rectangles. Those paths are asset paths, not
/// files: the UI resolves both forms.
Future<void> seedIfEmpty(AppRuntime runtime) async {
  if (runtime.worlds.list(limit: 1).isNotEmpty) return;
  final DateTime now = runtime.clock.nowUtc();

  const String worldCover = 'assets/brand/world_fog_harbor.webp';
  const String storyCover = 'assets/brand/story_third_rainy_night.webp';
  const String linHePortrait = 'assets/brand/char_linhe.png';
  const String aYuanPortrait = 'assets/brand/char_ayuan.webp';

  final String worldId = runtime.newId();
  final World world = World(
    id: worldId,
    title: '雾港 1927',
    premise: '一座靠海的城市，雨下了三个月，港口每晚都少一个人。',
    setting: '蒸汽船时代的港口城市，尚无可能的技术，但也没有发达的电报网。',
    rules: '没有超自然力量。失踪者都留下一本书。城里禁止夜航。',
    tone: '克制、阴冷、带一点旧时代的礼貌',
    coverPath: worldCover,
    createdAt: now,
    updatedAt: now,
  );
  runtime.worlds.upsert(world);

  final String personaId = runtime.newId();
  runtime.worlds.upsertPersona(Persona(
    id: personaId,
    worldId: worldId,
    name: '沈默',
    description: '刚调任港口档案室的年轻记录员，习惯把看到的事写下来。',
    appearance: '总是带着一本黑皮本子',
    pronouns: '他',
  ));

  runtime.worlds.upsertCharacter(Character(
    id: runtime.newId(),
    worldId: worldId,
    name: '林合',
    role: '港务局夜班文书',
    persona: '说话慢，喜欢用反问回答提问；知道的事比愿意说的多。',
    speechStyle: '短句，常带“嗯”“也许吧”，从不直接否认。',
    background: '在港务局做了十一年夜班，见过每一艘夜里进港的船。',
    goals: <String>['保住自己的位置', '不让档案室的人查 1923 年的旧卷宗'],
    forbidden: <String>['不会承认自己见过失踪者'],
    avatarPath: linHePortrait,
    sortOrder: 1,
  ));

  runtime.worlds.upsertCharacter(Character(
    id: runtime.newId(),
    worldId: worldId,
    name: '阿鸢',
    role: '码头边摆渡的姑娘',
    persona: '直来直去，讨厌拐弯抹角的官话；护着码头上的人。',
    speechStyle: '语速快，爱用比喻，生气时会压低声音。',
    background: '父亲是最后一个失踪的船长。',
    goals: <String>['找到父亲', '让港务局给出说法'],
    forbidden: <String>[],
    avatarPath: aYuanPortrait,
    sortOrder: 2,
  ));

  // Two ready-made voices so the style block is never empty on a fresh install.
  // The demo story starts on the first one; both are editable and deletable.
  final StyleProfile noirStyle = StyleProfile(
    id: runtime.newId(),
    name: '硬冷黑白',
    narrativeStyle: '短句推进；句子以动作或物件收尾，不解释情绪；视角紧贴「你」的感官。',
    dialogueStyle: '角色说话短、带刺，少用书面语；可以用反问或沉默代替回答。',
    sceneStyle: '先写天气与声音，再写人；光线只挑一处细节写。',
    pov: StylePov.secondPerson,
    tense: StyleTense.present,
    sentenceRhythm: '平均句长 12–18 字，三句之内必有一句短句（4–6 字）。',
    bannedPhrases: <String>['不禁', '心中一颤', '空气仿佛凝固', '嘴角勾起'],
    samples: <StyleSample>[
      StyleSample(
        text: '雨水顺着灯罩往下滴，一滴，两滴。你没有抬头。'
            '「港务局的章，盖在哪一页？」——「你自己看。」',
        kinds: <SampleKind>[SampleKind.story, SampleKind.dialogue, SampleKind.scene],
        weight: 1.4,
        note: '复合样例',
      ),
      StyleSample(
        text: '档案室的灯管滋滋响。霉味，机油味，还有一点铁锈味。',
        kinds: <SampleKind>[SampleKind.scene],
      ),
    ],
  );
  runtime.styles.upsert(noirStyle, at: now);

  final StyleProfile humidStyle = StyleProfile(
    id: runtime.newId(),
    name: '潮湿抒情',
    narrativeStyle: '长句铺陈，多用通感与潮湿相关的比喻；允许留一点没有说完的情绪。',
    dialogueStyle: '对白绵软，句尾常带语气词；角色不把话说透。',
    sceneStyle: '用气味、温度、触感建立场景，时间流动比事件更重要。',
    pov: StylePov.thirdPerson,
    tense: StyleTense.past,
    sentenceRhythm: '长短交替，每段至少一个 30 字以上的长句。',
    bannedPhrases: <String>['突然', '猛地'],
    samples: <StyleSample>[
      StyleSample(
        text: '雨下了整整一天，直到把整条街泡成一块发亮的旧铁皮。'
            '阿鸢收伞的时候，水从伞骨上一路淌到她的袖口，像谁替她哭过一场。',
        kinds: <SampleKind>[SampleKind.story, SampleKind.scene],
        weight: 1.2,
        note: '复合样例',
      ),
    ],
  );
  runtime.styles.upsert(humidStyle, at: now);

  final String storyId = runtime.newId();
  final String branchId = runtime.newId();
  final Story story = Story(
    id: storyId,
    worldId: worldId,
    title: '第三个雨夜',
    personaId: personaId,
    synopsis: '你刚到任三天，第十二个失踪者出现在今天早上的潮线。',
    activeBranchId: branchId,
    coverPath: storyCover,
    settings: StorySettings(
      styleProfileId: noirStyle.id,
      chatBackgroundPath: storyCover,
      chatBackgroundOpacity: 0.16,
      // Two openings so the demo story shows the multi-greeting affordance the
      // tavern import also produces. They are picked before the first turn and
      // committed through `StorySession.appendOpening`, never sent to a model.
      greetings: const <String>[
        '潮线退下去的时候，第十二个失踪者的鞋还留在沙上。林合蹲下去，用铅笔挑起鞋带，'
            '抬头看你：「你来得比我预想的快。」',
        '雨把档案室的窗糊成一片毛玻璃。阿鸢把最后一页卷宗推到你面前，'
            '指尖在「雾港号」三个字上停了停：「这不是第十一个。」',
      ],
    ),
    createdAt: now,
    updatedAt: now,
  );
  runtime.stories.create(story, Branch(
    id: branchId,
    storyId: storyId,
    name: '主线',
    isMain: true,
    createdAt: now,
  ));

  runtime.states.insertSnapshot(
    id: runtime.newId(),
    storyId: storyId,
    branchId: branchId,
    version: 0,
    seq: 0,
    state: StoryState(<String, Object?>{
      'meta': <String, Object?>{'revision0': 0},
      'scene': <String, Object?>{
        'location': '港口档案室',
        'time': '第三个雨夜，接近午夜',
        'weather': '暴雨',
      },
      'player': <String, Object?>{'name': '沈默', 'hasNotebook': true},
      'flags': <String, Object?>{'metLinHe': false, 'metAYuan': false, 'bodyFound': true},
    }),
    reason: 'bootstrap',
    createdAt: now,
  );

  // A provider stub so Settings has one row to fill in, disabled until the user
  // supplies a key and flips it on.
  final ProviderProfile provider = ProviderProfile(
    id: runtime.newId(),
    name: 'OpenAI 兼容接口',
    kind: ProviderKind.openAiCompatible,
    baseUrl: 'https://api.openai.com/v1',
    secretRef: 'default-text',
    defaultModel: 'gpt-4o-mini',
    enabled: false,
    createdAt: now,
    updatedAt: now,
  );
  runtime.providers.upsert(provider, at: now);
  runtime.auth.setGrant(
    storyId: storyId,
    providerId: provider.id,
    category: DataCategory.chat,
    allowed: true,
    at: now,
  );

  // Illustration rides on the user's own ComfyUI instance. The workflow is
  // bundled so the feature works out of the box on a machine that already has
  // these models; the profile stays disabled until the user turns it on, and the
  // grant below covers only this demo story and only the image-prompt category.
  String workflow = '';
  try {
    workflow = await rootBundle.loadString('assets/comfy/anima_workflow.json');
  } on Object {
    workflow = '';
  }
  final ProviderProfile comfy = ProviderProfile(
    id: runtime.newId(),
    name: '本机 ComfyUI',
    kind: ProviderKind.comfyUi,
    baseUrl: const ComfyConfig().serverUrl,
    defaultModel: 'anima-base-v1.0',
    capabilities: const ProviderCapabilities(
      text: false,
      streaming: false,
      systemRole: false,
      imageGeneration: true,
    ),
    comfy: ComfyConfig(
      workflowJson: workflow,
      width: 1024,
      height: 1024,
      steps: 30,
      cfg: 4,
      samplerName: 'er_sde',
    ),
    enabled: false,
    createdAt: now,
    updatedAt: now,
  );
  runtime.providers.upsert(comfy, at: now);
  runtime.auth.setGrant(
    storyId: storyId,
    providerId: comfy.id,
    category: DataCategory.imagePrompt,
    allowed: true,
    at: now,
  );
}
