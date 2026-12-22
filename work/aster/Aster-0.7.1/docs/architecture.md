# Aster 架构说明

> 适用范围：本仓库当前实现（0.2.0，`lib/` 下 102 个 Dart 文件，约 3.31 万行）。
> 阅读顺序建议：先看第 2 节模块图与目录职责，再按第 3–6 节的四条「承重线」深入；
> 数据模型（第 7 节）与补丁协议（第 8 节）可以作为查阅表使用；
> 0.2.0 新增的机制集中在第 14–22 节（schema v2、结构化叙述、swipe、编译器 v2、
> lorebook v2、多协议、酒馆导入、免门槛授权、AVG 阅读面）。
> 文中所有行号均为写作时实际读取的行号；代码演进后请以文件内容为准。

## 1. 产品定位与约束

Aster 是**世界与故事为中心**的 AI 角色扮演应用（Android，Flutter/Dart），形态接近 SillyTavern，
但把「世界设定、角色卡、故事状态、记忆」作为一等公民持久化，而不是把上下文拼装逻辑塞进 UI。

硬约束：

| 约束 | 取值 | 落点 |
| --- | --- | --- |
| 最低系统 | Android 12 / API 31 | `android/app/build.gradle.kts`（`minSdk 31`） |
| 应用 ID | `com.aster.aster` | 同上 |
| Dart SDK | `>=3.6.0 <4.0.0` | `pubspec.yaml:9` |
| 运行形态 | 单机、单用户、离线优先 | 无服务端代码；数据只落本机 SQLite |
| 数据出口 | 仅用户显式授权的接口 | 第 5 节外发授权 |

设计取向：**本地优先**。除了显式发起的模型请求，应用不产生任何网络流量；模型输出不直接写状态，
必须经过补丁校验与提交事务（第 4 节）。

0.2.0 在此之上加了四层东西，都围绕同一个判断——「角色扮演的上下文不是一段字符串」：

| 机制 | 解决什么 | 详述 |
| --- | --- | --- |
| 四种接口类型（OpenAI 兼容 / ComfyUI / Anthropic / Gemini）共用一套请求抽象 | 换模型厂商不需要换业务代码 | 第 19 节 |
| 正文被解析为 `narration` / `dialogue` 段落，而不是一整块文本 | UI 能按段落排版、按段落编辑 | 第 15 节 |
| 一条消息可以有多个候选（swipe），切换候选时世界状态跟着原子切换 | 「这句我不喜欢，换一版」不会让状态错位 | 第 16 节 |
| 酒馆角色卡 / 世界书 / 预设可直接导入 | 不要求用户从头抄卡 | 第 20 节 |

同时把「新手第一次打开就想说句话」当成硬需求：授权从「默认全拒」改成「默认允许聊天，
其余类别默认拒绝」，专家模式（strict）仍可回到全拒（第 21 节）。

## 2. 模块图

```
┌──────────────────────────────────────────────────────────────────────┐
│ 表现层 lib/features/{home,play,settings,art,style,experts,import}     │
│   PlayPage/PlayController + widgets/（AVG 阅读面、swipe、在场栏、    │
│   快捷符号、按块编辑）  StyleEditorPage  ExpertsHome  ImportWizard    │
│   面板：state / memory / lore / search / image / background / avatar  │
│   路由：'/'  '/story/:id'  '/settings'  （lib/app/app.dart:17-28）   │
└───────────────┬──────────────────────────────────────────────────────┘
                │ Riverpod providers（runtime / strings / backup / suggestions）
┌───────────────▼──────────────────────────────────────────────────────┐
│ 服务层 lib/core/services/                                            │
│   AppRuntime（装配根）  StorySession（回合事务 + swipe + 开场白）     │
│   GroupChatRunner  MemoryService  SuggestionService  BackupService    │
│   AuthorizationService（外发闸门 + 免门槛判定）                      │
│   StyleExtractor（范文→文风）  ArtDirection（画风常量）              │
└──────┬─────────────────────────────────────────┬─────────────────────┘
       │                                         │
┌──────▼──────────────────┐            ┌─────────▼────────────────────┐
│ 领域层 lib/core/domain/ │            │ 上下文 lib/core/context/       │
│  world story message    │◄───────────┤  ContextCompiler(v2) + Trace   │
│  narrative_segments     │            │  lorebook（槽位/掷点）          │
│  message_swipe          │            │  state_view（状态分组）         │
│  story_state state_patch│            │  macros（{{char}} 等）          │
│  turn memory narrative  │            │  TokenEstimator（core/text）    │
│  provider style         │            └─────────┬────────────────────┘
│  （皆 immutable + 行映射）│                      │
└──────┬──────────────────┘                      │
       │                                          │
┌──────▼──────────────────┐                       │
│ 酒馆解析 lib/core/tavern│                       │
│  png_chunks（tEXt/iTXt）│                       │
│  character_card / world_info / preset            │
└──────┬──────────────────┘                       │
       │                                          │
┌──────▼──────────────────────────────────────────▼────────────────────┐
│ 持久层 lib/core/persistence/                                         │
│   schema.dart（手写迁移，v1→v2 只加列/加表）                          │
│   database.dart（连接 / PRAGMA / 事务 / FTS）                         │
│   *_dao.dart（每聚合一个；swipes_dao / presets_dao 为 0.2.0 新增）    │
└──────┬───────────────────────────────────────────────────────────────┘
       │
┌──────▼───────────────────────────────────────────────────────────────┐
│ 存储  package:sqlite3 原生 API  →  单文件 aster.db（WAL 模式）         │
└──────────────────────────────────────────────────────────────────────┘

外发方向（按类别独立授权；0.2.0 起默认允许 chat）：
  lib/data/adapters/openai_compatible.dart ── chat / memory ──► OpenAI 兼容（SSE）
  lib/data/adapters/anthropic.dart         ── chat / memory ──► Anthropic Messages（SSE）
  lib/data/adapters/gemini.dart            ── chat / memory ──► Gemini generateContent（SSE）
  lib/data/adapters/comfyui.dart           ── imagePrompt ──► 用户自建 ComfyUI（workflow + 轮询）
  lib/data/secrets.dart                    ── API key ──────► keychain（flutter_secure_storage）
```

要点：

- **`AppRuntime` 是装配根**（`lib/core/services/app_runtime.dart:35-195`）。它持有全部 DAO、领域服务与
  适配器工厂，并且是一个**普通类而非 Riverpod 集合**——注释（`app_runtime.dart:30-34`）明确说明这是为了
  让 `dart test` 能在没有 widget 树的情况下直接构造运行时。`AppRuntime.open()`（`:89-107`）与
  `AppRuntime.fromDatabase()`（`:110-151`）是唯一的两个入口，测试用 `AppDatabase.inMemory()` 走后者。
- **领域层无框架依赖**：`lib/core/domain/*` 只依赖 `common.dart` 的行映射工具与 `story_state.dart` 的
  JSON 规范化，不含 Flutter import。这让「纯逻辑」测试可以完全脱离 UI。
- **DAO 不做业务判断**：所有校验（版本、补丁、授权）都在领域/服务层完成，DAO 只负责 SQL 与行映射；
  唯一的例外是 CAS 断言（`lib/core/persistence/turns_dao.dart:127-137`），因为它必须与 UPDATE 在同一
  语句里原子完成。
- **一套画风 = 一份提示词常量**：所有出图（内置美术、应用内插图、封面）都从
  `lib/core/services/art_direction.dart` 取提示词，避免「同一个角色在不同页面画风漂移」。
  详见 2.3。
- **正文只有一个权威表示**：流式过程中的清洗（`StreamSanitizer`，`lib/core/domain/narrative_segments.dart:451-479`）
  与落库后的解析（`SegmentParser`，同文件 `:194-387`）是同一套规则的两个入口，UI 不各自切字符串。详见第 15 节。
- **候选（swipe）不写「当前状态」，只写「这一版隐含的状态」**：候选快照的 `version` 固定为 0
  （`lib/core/services/story_session.dart:876-891`），而 `states.latest()` 按 `version DESC` 取
  （`lib/core/persistence/state_dao.dart:21`），所以候选天然不会被当成当前状态；只有 `swipeTo` 显式切换时才落成正式版本。
- **接口分派只在一处**：`AppRuntime.textAdapter()`（`lib/core/services/app_runtime.dart:192-201`）
  按 `ProviderKind` 返回适配器，服务层只认 `TextAdapter` 接口。详见第 19 节。
- **酒馆格式解析是纯 Dart**：`lib/core/tavern/*` 不 import Flutter，PNG 字节解析、Base64 卡解包、
  世界书位置映射都能在没有 widget 树的环境里测（第 20 节）。

### 2.1 目录职责

| 路径 | 职责 | 规模（行，含空行） |
| --- | --- | --- |
| `lib/main.dart` | 进程入口：装 sqlite、定库路径、seed、注入 ProviderScope | 39 |
| `lib/app/` | `app.dart` 路由与主题、`providers.dart` 依赖注入、`seed.dart` 示例世界与 2 套内置文风 | 402 |
| `lib/core/domain/` | 14 个不可变模型（含 `narrative_segments`、`message_swipe`）+ 补丁引擎 + 行映射 | 4 385 |
| `lib/core/persistence/` | 迁移、连接、FTS、14 个 DAO/写接口（`swipes_dao`、`presets_dao` 为新增） | 3 013 |
| `lib/core/services/` | 运行时装配、回合事务（含 swipe/开场白/副模型）、记忆、群聊、建议、备份、授权、画风、范文提取（10 文件） | 3 291 |
| `lib/core/context/` | 编译器 v2（`context_compiler.dart`）、`lorebook.dart`、`state_view.dart`、`macros.dart`（4 文件） | 1 566 |
| `lib/core/tavern/` | PNG 文本块、角色卡、世界书、预设的纯 Dart 解析与导出（4 文件） | 1 050 |
| `lib/core/text/` | SSE 解码、token 估算、正则管道 | 352 |
| `lib/core/` 其余 | `ids`/`clock`/`json_x`/`failures`/`logger` 等基础设施（5 文件） | 388 |
| `lib/data/` | `secrets.dart`（keychain 抽象）+ 四类适配器（共 6 文件） | 1 876 |
| `lib/features/` | 7 个目录 37 文件：play 5 312 / experts 2 665 / style 2 047 / import 1 560 / home 1 427 / settings 1 344 / art 1 050 | 15 405 |
| `lib/l10n/strings.dart` | 手写中英双语文案表（zh/en 各 629 个键） | 1 328 |

> `lib/` 合计 102 个 Dart 文件、33 095 行（`Get-ChildItem -Recurse -Filter *.dart` 逐文件数行，含空行与注释）。
> 0.1.0 的最后一版是 71 文件 / 20 900 行；0.2.0 新增 `tavern/`、`experts/`、`import/`、`play/widgets/`
> 与 Anthropic、Gemini 两个适配器。`features/play` 的 14 个文件里有 6 个是 `widgets/` 下的 AVG 部件。

### 2.2 播放页的面板

播放页本身只负责「消息流 + 输入框 + 一个菜单」，其余能力都下沉为独立面板，便于单独改、单独测：

| 面板 | 文件 | 入口 |
| --- | --- | --- |
| 预览（发送前看 prompt） | `lib/features/play/play_page.dart:514` `_showPreview` | 菜单「预览」 |
| 状态浏览（含锁定事实） | `lib/features/play/state_browser_sheet.dart` | `play_page.dart:375` |
| 记忆浏览（四层 + 线索） | `lib/features/play/memory_browser_sheet.dart:19` | `play_page.dart:377` |
| 出图 | `lib/features/play/image_gen_sheet.dart` | `play_page.dart:382` |
| 世界书编辑 | `lib/features/play/lore_editor.dart` | `play_page.dart:389` |
| 聊天背景 | `lib/features/play/background_sheet.dart:17` `openBackgroundSheet` | `play_page.dart:391` |
| 文风编辑 | `lib/features/style/style_editor_page.dart:15` `openStyleEditor` | `play_page.dart:393` |
| 角色形象（换头像） | `lib/features/art/avatar_sheet.dart:14` `openAvatarSheet` | `play_page.dart:397`（`_showCast:452`）与气泡头像长按 `:320` |
| 消息搜索 | `lib/features/play/search_sheet.dart:21` | 应用栏搜索按钮 `play_page.dart:203` |
| 专家面板（记忆/线程/Persona/正则） | `lib/features/experts/experts_home_page.dart:20` `openExpertsHome` | `play_page.dart:514` |
| 酒馆导入向导 | `lib/features/import/import_wizard_page.dart:35` `openImportWizard` | `play_page.dart:520` |
| 预设列表（只读） | `lib/features/import/preset_editor_page.dart:22` `openPresetEditor` | 菜单「预设」`play_page.dart:265` |

菜单项定义在 `play_page.dart:244-275`（`PopupMenuButton`，18 项，按「阅读 / 外观 / 工具 / 记录」四组分隔），
实际分发在 `_onMenu`（`:369-449`）。AVG 与气泡两种阅读模式由同一个按钮切换
（应用栏 `:311-315`、菜单「模式」`:249-252`），开关落在 `StorySettings.scrollAvg`（`lib/core/domain/story.dart:40`）。
长按单条消息弹出的是另一套操作（编辑 / 此处分叉 / 复制，`play_page.dart:524` `_showMessageMenu`），
0.2.0 起每段旁白/台词还可以单独「按块编辑」（`play_page.dart:665` → `showSegmentEditor`）。

### 2.3 画风：一份常量，三处复用

`lib/core/services/art_direction.dart` 把「画风」收敛为三个常量与三个构造函数：

- `kArtStyle`：1927 南方雾港雨夜、油画厚涂、青绿+赭黄+暗红、体积雾、胶片颗粒；
- `kArtNegative`：反向提示词，其中一项是**画面禁止出现任何文字**（避免模型在图上写错字）；
- `ArtFrame`：`banner` 832×480、`poster` 832×1216、`portrait` 1024×1024，同时决定请求的像素尺寸；
- `buildIllustrationPrompt` / `buildCharacterPrompt` / `buildCoverPrompt`：分别给插图、角色卡、封面拼
  「画风 + 主体 + 画幅」三段式提示词。

复用方式：**离线生成**（内置 4 张图在 ComfyUI 里用同一组常量拼提示词，清单与字节数见
`docs/release-report.md` §7）与**在线生成**（`image_gen_sheet.dart:280-286`
调 `buildIllustrationPrompt` 并把 `kArtNegative` 作为反向提示词）走同一套文本。好处是改画风只需改一处，
且生成参数（seed、negativePrompt、尺寸）能原样记进 `assets/brand/manifest.json` 供复现。

美术缺位时的降级也值得一提：`lib/features/art/art.dart` 的 `kBrandAssets`（`:38-48`）声明了 8 个角色
（覆盖未来可能补的图），`ArtAssets.prime()`（`:59`）读一次 `AssetManifest` 判断文件是否真的打包进来，
缺失则 `resolveArt`（`:78`）返回 `null`，由 `ArtBox`（`:139`）画确定性渐变 + 首字母占位（`:199-220`）。
当前交付 4 张、缺 4 个角色（见 §12），应用照常运行，不会出现红色错误块。

**图片来源只有一个入口**：`pickArtSource()`（`art.dart:234-288`）弹一个三选一底部面板——内置图集 /
从相册导入（`art_import.dart`）/ 本故事已生成的插图，返回空列表表示取消。封面（
`world_editor_page.dart:112`）、角色头像（`:279`）、聊天背景、气泡头像全部走它，所以「相册导入」只需
实现一次。导入链路是 `pickAndImportFromGallery`（`art_import.dart:78`）→ `ImagePicker().pickMultiImage
(imageQuality: 92)`（`:85`）→ 按文件头魔数判 png/jpeg（`_extensionFromBytes:17`）→ 写进
`runtime.imageDir()`（`:46`，目录不存在则 `createSync(recursive: true)`）→ `ImageDao.insert`（`:58`）。
插图库里的「从相册导入」按钮（`art_gallery_page.dart:144-150`）会把图片归属到当前（或最近）的故事。

### 2.4 文风：一份渲染实现，一条回退链

文风（`StyleProfile`）是本轮新增的「可编辑的写作约束层」，和世界观、角色卡并列为上下文注入源。

- **唯一渲染实现**：`lib/core/context/context_compiler.dart:976` 的顶层函数 `buildStyleGuide(style)`
  把结构化字段拼成文本——标题「写作风格：名」→ 视角/时态（`_povLabel:1003`、`_tenseLabel:1009`）→
  叙述/对白/场景/句式节奏四个可选行 → `禁止出现：「…」` → 范例段（过滤 `weight > 0`、composite 优先、
  再按 weight 降序、最多 3 条，`:981-993`）→ 收尾「与世界观冲突时以世界观设定为准」（`:994`）。
  编译器里的 `_fixedBlocks`（`:708-787`）直接调用它，编辑器预览与真实发送调用同一个函数，
  **逐字节一致**，不存在「预览看着是这样、发出去是那样」。
- **回退链**（`lib/core/services/story_session.dart:1291-1307` `_resolveStyle`）：故事显式绑定的
  `styleProfileId` → 任一 `isDefault` → 该故事专属的第一条 → 「库里只剩一条时就是它」；都没有则返回
  `null`，风格段整块不注入。`_prepare`（`:1057`）与 `get style`（`:109`）都用它，保证预览与实际一致。
- **从范文提取**：`lib/core/services/style_extractor.dart:33` `StyleExtractor.extract()` 让模型读一段
  范文，产出结构化字段；解析结果被两道长度约束夹住——`maxSampleChars = 4000`（`:25`，输入范文上限）
  与 `maxExtractedSampleChars = 400`（`:28`，回填到样例库的每条上限），调用参数 temperature 0.3、
  maxTokens 1200（`:77-78`）。它同样过外发闸门（`assertAllowed` `:47`、`record` `:59`，类别 `chat`）。
- **UI**：清单/绑定/复制/删除/提取在 `lib/features/style/style_editor_page.dart`（`:15` 入口，
  `_setCurrent:72`、`_duplicate:85`、`_extract:180`），字段编辑 + 实时效果预览在
  `style_edit_sheet.dart`（`:17` 入口、`_save:150`、`_copyPreview:167`），完整文本预览在
  `style_preview_sheet.dart`（`:14`）。内置两套样板（`lib/app/seed.dart:80` 「硬冷黑白」第二人称现在时、
  `:106` 「潮湿抒情」第三人称过去时），示例故事默认绑定前者（`:139`）。

## 3. 承重线一：上下文编译

**问题**：角色扮演的质量几乎完全由「这一轮到底给模型看了什么」决定；预算有限时必须能解释「为什么某段被丢了」。

**实现**：0.2.0 起拆成四个文件——`lib/core/context/context_compiler.dart`（分块、预算、渲染、追踪）、
`lorebook.dart`（世界书候选与掷点）、`state_view.dart`（状态分组渲染）、`macros.dart`（宏替换）。
四者都不 import Flutter，可以在纯 `dart test` 里跑。

### 3.1 分节、槽位与单一 system 前缀

`enum ContextSection`（`context_compiler.dart:25-44`）共 10 个取值，`priority` 0..9：

| priority | section | 是否 system | 来源 | 预算策略 |
| --- | --- | --- | --- | --- |
| 0 | `playerInput` | 否 | 玩家本轮输入 | 循环前一次性计入，**永不裁剪** |
| 1 | `guardrails` | 是 | 规则、视角、禁用短语 | `required` |
| 2 | `outputContract` | 是 | 状态补丁协议说明 | `required`（仅当允许模型写状态） |
| 3 | `styleGuide` | 是 | 风格档 + 样本 | 可丢 |
| 4 | `worldFacts` | 是 | 世界/角色/玩家/叙述者 | 可丢 |
| 5 | `stateSnapshot` | 是 | 当前状态分组快照 | 可丢 |
| 6 | `narrative` | 是 | 记忆摘要 + 线索摘要 | 可截断（保留尾部） |
| 7 | `lorebook` | 是 | 命中的世界书条目 | 可丢 |
| 8 | `transcript` | 否 | 最近若干条消息 | 从新到旧填充，断点后全丢 |
| 9 | `ooc` | 是 | 本轮导演纸条（仅当轮） | 循环前计入，**永不裁剪**，渲染在最后 |

三处刻意的反直觉设计，注释都写在枚举上方（`:18-24`）：

- `playerInput` 的 priority 是 0：它不走「排序后抢预算」的路径，而是在循环前直接计入
  （`:334-345`）。用户的最新发言被截一半，比上下文短更糟。
- `ooc` 的 priority 是 9（最低），但它在 `playerInput` 之后**立刻**计入预算（`:347-365`），
  渲染时又排在最后（`:541-543`，`【OOC】` 前缀的 system 消息）。也就是「先占钱、后出场」：
  导演纸条优先级高于普通上下文，但不能把玩家自己的那句话挤出视野。
- `transcript` 不是「压成一条 system 长文本」，而是**逐条还原成 user / assistant**（`_Piece.of` `:952-963`），
  再交给 `_mergePieces`（`:631-649`）把相邻同角色合并。

v2 最关键的改动是渲染模型：**所有静态块先按槽位拼成一个 system 前缀**（`_renderPrefix` `:570-585`），
再接逐条转录。槽位是独立的整数常量（`_Slot`，`:52-64`）：

| slot | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 内容 | guardrails | outputContract | styleGuide | worldFacts | lore(before_char) | stateSnapshot | lore(after_char) | narrative | lore(before_authors_note) | authorNote | lore(after_authors_note) |

用扁平整数而非「按 section 排序」的原因写在 `_Slot` 注释里（`:46-51`）：世界书条目自带
`position`（`before_char` / `after_char` / `before_authors_note` / `after_authors_note`），
必须能落在两个 section **之间**，但 trace 里仍要归到 `lorebook` 这个 section。

前缀存在的目的是 **Prompt Caching**：`prefixCtx` 用 `withTime: false` 构造（`:324-327`），
`{{time}}` / `{{date}}` 在前缀里保持字面量，只在转录与玩家输入里展开；`{{char}}` / `{{user}}` /
`{{world}}` / `{{persona}}` 这些当轮不变的宏才进前缀。这样同一故事连续对话时，前缀字节完全一致，
provider 端可以命中缓存（`context_compiler_v2_test.dart:266`「换一个时钟不会改变前缀」钉住这条）。

### 3.2 预算算法

`ContextCompiler.compile()`（`:317-556`）的顺序：

1. `budget = settings.maxContextTokens`（`:317`）、`reserved = settings.reservedOutputTokens`（`:318`）、
   `limit = math.max(200, budget - reserved)`（`:319`）。
2. 先计入玩家输入（`:334-345`）；`inputTokens > limit * 0.6` 时只加 warning（`:343-345`），不截断。
3. 再计入导演纸条（`:347-365`）；两者之和超过 `limit` 时写 warning（`:360-364`）。
4. 收集静态候选块 `_fixedBlocks + _loreBlocks + _memoryBlocks`（`:368-372`）并排序
   （`_compare` `:557-561`，先 `section.priority` 再 `order`）。
5. 贪心填充（`:377-442`）：放得下 → `kept`；放不下且 `required` → `overflow`（照留并 warning，
   `:392-404`）；放不下但 section 是 `narrative` 且剩余 > 120 token → `TokenEstimator.truncateTail`
   （`lib/core/text/token_estimator.dart:71`）后标 `trimmed`（`:406-430`）；其余 `dropped`。
6. 转录**从新到旧**填充（`:452-514`）：第一条放不下的消息若剩余 > 120 token 就截尾保留，
   否则整条丢弃；**一旦出现这种情况，比它更旧的全部丢弃**（`:497-512`），注释给的理由是
   「历史中间挖个洞会让模型以为两场戏紧挨着发生」。
7. 渲染（`:517-543`）：`_renderPrefix` 出单个 system（`:519-520`）→ `_mergePieces` +
   `_insertAtDepth`（`:522`，按 `atDepth` 把世界书插到转录的第 N 条之后）→ 玩家输入
   （若转录结尾已是 user 就合并成同一条，`:527-537`）→ 最后追加 OOC（`:541-543`）。

### 3.3 GenerationTrace

`TraceEntry`（`:110-...`）记录每个块的 section / source / tokens / decision / messageId / seq；
`GenerationTrace`（`:163-...`）持有 `budgetTokens`、`reservedOutputTokens`、entries 与 warnings，
并提供 `summarize()` 与 `toJson()`（随 `Turn.traceId` 持久化，重启后仍可查）。

- 决策枚举只有四种：`kept` / `trimmed` / `dropped` / `overflow`——「保留但超支」必须是独立状态，
  否则事后无法解释「预算明明不够，为什么这段还在」。
- UI 侧：`lib/features/play/play_page.dart:1580` 的 `_PreviewSheet` 打印
  `上下文 ${trace.usedTokens} / ${trace.budgetTokens} tokens`（`:1604`），并逐条列出块与决策。

### 3.4 发送前预览

`StorySession.preview()`（`lib/core/services/story_session.dart:260-263`）与正式发送共用同一条路径：

```
preview(input, speaker?, directorNote?) → _prepare(persistUser: false, audit: false) → CompiledPrompt.preview()
```

- `_prepare`（`:1057-1198`）唯一负责「取 provider → 查授权 → 输入正则 → 召回记忆 → 编译 →
  预算检查 → 落库 → 写审计 → 组请求」；预览把落库与审计都关掉。
- `CompiledPrompt.preview()`（`context_compiler.dart:288`）把 `messages` 渲染成
  `──── ROLE ────` 分节纯文本；UI 入口 `_showPreview`（`play_page.dart:649`）。
- 因为宏替换也在编译路径里，预览看到的是**展开后的**文本——这正是排查「模型为什么老说错角色名」的地方。

### 3.5 块的具体内容

| 块 | 构造函数 | 关键点 |
| --- | --- | --- |
| guardrails | `_guardrails` `:857` | 三条硬规则；`NarratorVoice` 决定第二/第三人称；角色 `forbidden` 逐条列出 |
| outputContract | `_outputContract` `:878` | 给出 `state` 围栏块示例与允许的六种 `op`；把当前 `revision` 写进 `baseRevision` |
| styleGuide | `buildStyleGuide` `:976`（顶层纯函数） | 标题 → 视角/时态 → 四段风格 → 禁用词 → 范例（≤3 条），编辑器预览与真实发送同源 |
| worldFacts | `_worldFacts` `:894` | 世界观/前提/设定/基调/规则/叙述者/玩家角色/登场角色/本回合视角人物 |
| stateSnapshot | `_stateSnapshot` `:929` | `lib/core/context/state_view.dart:130-153` 的 `groupState` 把扁平状态分到 `scene` / `characters` / `items` / `other` 四组再渲染 |
| narrative | `_threadsDigest` | 来自 `NarrativeDao.digest(storyId, seq)`（`lib/core/persistence/narrative_dao.dart:126`） |
| lorebook | `_loreBlocks` `:793` | 候选与命中判定在 `lorebook.dart`（第 18 节）：`position` 决定槽位，`at_depth` 决定插入深度 |
| memory | `_memoryBlocks` `:841` | 每条召回记忆一个块；确定性掷点的 `seedSeq` 来自 `_seedSeq` `:835-839` |
| transcript | `_Piece.of` `:952` | user 用 persona 名，narrator 用 assistant，character 用角色名 |

## 4. 承重线二：提交事务

**问题**：模型一次回复要同时落「正文消息 + 状态快照 + 补丁记录 + 幂等账本 + 分支版本」，其中任何一步
都可能因为并发、重放或非法补丁而必须整体回滚或整体拒绝。

**实现**：三段式——`precheckCommit`（纯函数判定）→ `TurnDao.commit`（单事务 CAS 落库）→ `CommitOutcome`。

### 4.1 precheckCommit 判定顺序

`precheckCommit(CommitRequest req, PrecheckInputs inputs, {PatchEngine engine})` 定义在
`lib/core/domain/turn.dart:291-381`。它是一个**纯函数**：不碰数据库、不抛异常，只返回
`PrecheckPass` / `PrecheckReplay` / `PrecheckBlock` 三种结果。判定顺序即下表，**顺序本身是契约**：

| # | 判定 | 结果 | 代码 |
| --- | --- | --- | --- |
| 1 | `story == null` | `storyNotFound` | `turn.dart:296-299` |
| 2 | `branch == null` | `branchNotFound` | `:300-303` |
| 3 | `branch.storyId != req.storyId`（分支归属错） | `branchStoryMismatch` | `:304-309` |
| 4 | `inputs.turnAlreadyCommitted` | `turnAlreadyCommitted` | `:310-316` |
| 5 | `req.expectedVersion != branch.headVersion` | `versionMismatch`（消息 `branch head moved to N while this turn was being generated`） | `:317-323` |
| 6 | `existingRequestHash != null` 且等于 `payloadHash` | `PrecheckReplay`（幂等重放，返回真实版本） | `:324-327` |
| 6' | 同上但哈希不同 | `requestConflict`（同 id 不同内容） | `:328-332` |
| 7 | `messages.isEmpty && patch.ops.isEmpty` | `nothingToCommit` | `:333-335` |
| 8 | `engine.validate(...)` 有 error | `patchInvalid`（携带 `issues`） | `:337-350` |
| 9 | 模型写了状态但 `!allowModelStateWrites` | `PrecheckPass(applyPatch:false)` + warning `writes_disabled` | `:352-367` |
| 10 | 模型写了状态、`stateWriteMode == confirm`、`!userConfirmed` | `patchNeedsConfirmation` | `:368-374` |
| 11 | 通过 | `PrecheckPass(nextVersion: head+1, applyPatch: ops.isNotEmpty)` | `:376-380` |

顺序的理由（读代码可验证）：

- **1–3 先于 5**：分支不存在时谈版本没有意义，否则会把「故事被删」误报成「版本冲突」，UI 的恢复动作会错。
- **4 先于 5**：`turnAlreadyCommitted` 说明这一轮已经成功过（典型场景是重试），应当直接幂等返回，
  而不是先报版本冲突。
- **5 先于 6**：版本是**严格相等**的。即使 `requestId` 相同，只要 `headVersion` 已经变了，本轮就必须重来，
  否则会把旧上下文算出的补丁写进新版本。真正允许重放的是版本仍然匹配的情况。
- **8 先于 9/10**：非法补丁在「是否允许写」「是否需确认」之前就该被拒绝——这两个开关只影响合法补丁的落地方式。
- 9 返回的是 `Pass` 而不是 `Block`：正文照常提交，只是补丁不应用（`applyPatch:false`），并给出 warning。

### 4.2 CAS 与单事务写入

`TurnDao.commit()`（`lib/core/persistence/turns_dao.dart:104-185`）整体包在 `AppDatabase.write()` 内，
即一个 `BEGIN IMMEDIATE` 事务（`lib/core/persistence/database.dart:186` 起；嵌套调用降级为
`SAVEPOINT sp_N`，`:169-184`）。事务内顺序：

1. **复检 head_version**（`turns_dao.dart:114-124`）：`precheck` 与 `commit` 之间有真实的时间窗，必须再查一次。
2. **CAS**（`:127-131`）：

   ```sql
   UPDATE branches
      SET head_version = head_version + 1,
          head_message_id = ?
    WHERE id = ? AND head_version = ?
   ```

   随后断言 `db.db.updatedRows == 1`（`:132-137`），否则抛 `versionConflict`
   （`commit lost the compare-and-swap for branch ...`）。**读取-比较-写入在一条语句里完成**，
   是这条线唯一的并发保护点；SQLite 的写锁让步进事务的第二个写者直接失败而不是覆盖。
3. **写消息**：`_messages.writeMessages(request.messages)`（`:140`），实际实现是
   `MessageDao.insertAll`（`lib/core/persistence/messages_dao.dart:120-124`）。
4. **写快照**：仅当 `pass.applyPatch`（`:143-154`），版本为 `pass.nextVersion`，`reason` 默认 `turn`。
5. **写补丁记录**：**无论是否应用都写**（`:157-168`）——未应用的补丁保留为「提案」，用户之后仍可手动应用，
   这也是「模型想改但我不让」可审计的原因。
6. **写 request_ledger**（`:171-175`）：`request_id` 为主键 + `payload_hash` + `turn_id`，是幂等与冲突检测的唯一依据。
7. 返回 `CommitOutcome`（`:11-25`）：`version` / `appliedPatch` / `state` / `messageIds` / `warnings`。

### 4.3 payloadHash 与幂等

`StorySession._commitReply` 在提交前计算（`lib/core/services/story_session.dart:339-344`）：

```dart
payloadHash = sha256(jsonEncode([turn.id, rendered, ops, turn.baseVersion]))
```

它覆盖了「哪一轮 + 最终正文 + 补丁操作 + 基准版本」四项。于是：

- 同一 `requestId` + 同一 payload → `PrecheckReplay`，直接返回历史版本，不重复写消息；
- 同一 `requestId` + 不同 payload → `requestConflict`，因为「重发一次请求」和「改了内容再发」必须能区分，
  否则会静默覆盖别人的编辑。

### 4.4 状态机与失败

`TurnStatus`（`lib/core/domain/turn.dart:15-24`）：`drafting → validating → committing → committed`，
异常分支 `awaitingConfirmation` / `rejected` / `failed` / `cancelled`。

- 失败不是「什么都没有」：`_fail`（`story_session.dart:442`）把 `failureKind` 与 `failureMessage`
  写进 turn 行，UI 因此可以在重启后仍然显示「上次这一轮为什么失败」。
- `TurnAwaitingConfirmation`（`story_session.dart:60-62`）是唯一需要用户二次确认的终态前状态；
  正文已经落库（`messagesOnly` 先写，`:532-552`），只有补丁悬置，用户点确认后走
  `confirmPatch()`（`:418`）复用同一条消息、置 `userConfirmed:true` 重新提交。
- 失败分类来自 `FailureKind`（`lib/core/failures.dart:7-55`）：`versionConflict` 与 `requestConflict`
  刻意分开，因为前者要「重载后重试」，后者要「换 requestId」，UI 动作不同。

## 5. 承重线三：外发授权

**问题**：角色扮演的数据天然敏感（私密设定、角色内心、可能包含真实个人信息）。默认信任任何一个已配置
接口会直接毁掉产品承诺。

**原则**：**故事 × 接口 × 类别** 三元授权；**显式授权优先于隐式允许**；`memory` / `vision` /
`imagePrompt` 三类**缺省拒绝**，`chat` 在 0.2.0 起**缺省允许**——但只在「该接口已启用且支持文字生成」时成立，
且用户可以打开 strict 模式回到「全部缺省拒绝」。

### 5.1 授权矩阵与判定链

类别定义在 `lib/core/domain/provider.dart:261-274`：

| 类别 | 内容 | 典型接收方 | 缺省 |
| --- | --- | --- | --- |
| `chat` | 对话正文与提示 | OpenAI 兼容 / Anthropic / Gemini | **允许**（接口已启用时） |
| `memory` | 记忆摘要 / 世界书摘要 | 同上 | 拒绝 |
| `vision` | 送入视觉模型的图片 | 视觉接口 | 拒绝（UI 已隐藏，见第 21 节） |
| `imagePrompt` | 出图提示词 | ComfyUI | 拒绝 |

`memory` 单独成一类，是因为注释（`provider.dart:265-267`）说得很直接：用户常常接受「把当前场景发出去」，
但不接受「把我的私人笔记发出去」。

- 存储：`provider_grants` 表，主键 `(story_id, provider_id, category)`，`allowed` 为 0/1
  （`lib/core/persistence/schema.dart:351`）。
- 判定：`ProviderDao.isAllowed()`（`lib/core/persistence/providers_dao.dart:92-99`）——`row != null && allowed != 0`；
  **没有行 = 没有显式决定**，是否放行要由下一层判定（不再是「没有行 = 拒绝」）。
- 判定链：`AuthorizationService._granted()`（`lib/core/services/authorization.dart:26-32`）按顺序
  1. 有显式 grant → 用 grant 的值（`true` 放行、`false` 拦截）；
  2. 没有显式 grant 且处于 strict 模式 → 拒绝；
  3. 没有显式 grant、非 strict、类别是 `chat` 且该 provider `enabled` → 允许（新手免门槛）；
  4. 其余一律拒绝。
- strict 开关存在 `app_meta`（key `privacy.strict`），设置页在「高级隐私（专家）」折叠区里
  （`lib/features/settings/settings_page.dart:115-123`）；`AuthorizationService` 构造时可以注入
  `strictByDefault`（`:15-17`），测试用它把默认行为固定成「全拒」。
- 内存侧：`AuthorizationMatrix.allows()`（`provider.dart:318-329`）只反映**显式** grants，
  `snapshot()`（`:332-336`）给 UI 生成类别开关的当前值——“隐式允许”不在 UI 上伪装成“已授权”，
  否则用户会以为自己开过一个从没点过的开关。

### 5.2 闸门位置

`AuthorizationService.assertAllowed()`（`lib/core/services/authorization.dart:35-53`）是唯一闸门，抛
`AuthorizationException`（`lib/core/failures.dart:100-107`），消息按类别区分。调用点：

| 场景 | 调用 | 位置 |
| --- | --- | --- |
| 对话生成前 | `auth.assertAllowed(storyId, providerId, DataCategory.chat)` | `story_session.dart:1070` |
| 记忆摘要前 | `auth.assertAllowed(category: DataCategory.memory)` | `memory_service.dart:188-192` |
| 出图提示词 | `DataCategory.imagePrompt` | `image_gen_sheet.dart` 出图前 |

关键点：**闸门在取 provider 之后、构造请求之前**（`_prepare` 的顺序是 `requireTextProvider` → `assertAllowed`），
所以「没配置接口」和「没授权」是两种不同错误，用户能被告知该去修哪一处。

### 5.3 审计

`outbound_audit` 表（`schema.dart:361`）记录每一次外发：`story_id` / `provider_id` / `category` /
`turn_id` / `estimated_tokens` / `model` / `destination` / `created_at`。

- 写法：`AuthorizationService.record()`（`authorization.dart:60-82`），在**请求发出之前**写。
  这意味着失败的请求同样留痕——隐私页要回答的是「什么数据被发到了哪里」，而不是「什么请求成功了」。
- `destination` 不是原样的 `baseUrl`，而是 `sanitizeDestination(baseUrl)`（`authorization.dart:106-125`）：
  只保留 `scheme://host[:port]`，丢掉查询串与 userinfo；默认端口（443/80）也省略，
  因此 `https://api.openai.com/v1` 记成 `https://api.openai.com`。用户把 `?key=...` 或 `user:pass@` 写进
  baseUrl 时，这条记录会**直接落进普通 SQLite 表**，脱敏后 key 不会跟着进库。
- 调用：对话在 `story_session.dart:1168-1176`，记忆摘要与选项建议分别在
  `memory_service.dart:204-216` 与 `suggestions.dart:63-74`，三处都用 `sanitizeDestination`。
- 读取：`ProviderDao.audits()` / `auditSummary()`（`providers_dao.dart:139-157`）。

### 5.4 密钥

- 表里**没有** key 列：`providers.secret_ref` 只是一个指针（注释 `providers_dao.dart:8-11`）。
- 真实值在 keychain：`FlutterSecretStore`（`lib/data/secrets.dart:19-47`）用 `flutter_secure_storage`
  读写，前缀 `prefix`；测试用 `MemorySecretStore`（`:49-68`）注入，因此纯逻辑测试不需要平台通道。
- 解析时机：适配器构造时只拿到 `SecretResolver`（`lib/data/adapters/text_generation.dart:154`），
  真正读 key 发生在发请求前（`openai_compatible.dart:42` 的 `_key()`），避免 key 长期驻留内存。
- UI 侧：Settings 里填 key 后立即 `runtime.secrets.write(secretRef, key)`（`settings_page.dart:262-264`），
  且输入框 `obscureText: true`（`:236`）。

### 5.5 权限矩阵怎么开（对应 UI）

`settings_page.dart:132-159`：对「当前选中的故事 × 每个启用的接口 × 类别」渲染 `SwitchListTile`，
开关直接调 `runtime.auth.setGrant(...)`（`:115` 附近）。整个矩阵被折叠在
**「高级隐私（专家）」**区（`:115`）里，避免新手一进设置就被四个开关劝退；strict 开关在同一区
（`:118-123`，写 `app_meta` 的 `privacy.strict`）。

- 默认状态下 `chat` 走隐式允许（只要接口启用），所以装好接口就能直接说话；
  `memory` / `imagePrompt` 仍然需要用户显式打开。
- `vision` 的开关**不在 UI 出现**（`:143` 的 `if (category != DataCategory.vision)` 把它过滤掉），
  因为没有任何功能会发送图片——留一个永远不生效的开关比没有更糟（见第 12 节）。

> 注意：`imagePrompt` 已有完整通路（出图面板 `image_gen_sheet.dart` → 授权 → 审计 → ComfyUI 轮询 → `images` 表）；
> `vision` 目前仍**只有授权与审计通路，没有任何功能会发送图片**。

## 6. 承重线四：派生失效

**问题**：编辑或撤销一条旧消息后，基于旧文本生成的记忆摘要、场景摘要、派生图片仍然「看起来有效」。
如果不显式标脏，模型下一轮会带着已经不存在的事实继续演。

**实现**：`invalidateRange` 一处标脏 + 滚动摘要自然重算 + 快照回写。

### 6.1 编辑消息

`StorySession.editMessage()`（`story_session.dart:914-934`）在**同一个写事务**内做两件事：

1. `messages.editContent(original, newText, revision: MessageRevision(...'user edit'))`
   （`messages_dao.dart:130-136`）——**先写 revision 快照，再 UPDATE 正文并置 `edited=1`**。
   顺序不能反：revision 是「原文」的证据，先改正文就会丢掉可回滚的内容。
2. `memory.invalidateRange(_story.id, original.seq, 1<<30)`（`story_session.dart:931`）——从这条消息开始
   到无穷远全部标脏。

### 6.2 标脏的 SQL

`MemoryDao.invalidateRange()`（`lib/core/persistence/memory_dao.dart:84-97`）：

```sql
UPDATE memory_records SET stale = 1
 WHERE story_id = ? AND stale = 0
   AND to_seq IS NOT NULL AND to_seq >= ? AND from_seq <= ?
```

区间重叠判定为 `to_seq >= fromSeq AND from_seq <= toSeq`——**任何与失效区间有交集的摘要都失效**，
而不是只失效完全包含的。同一函数顺手把 `derived_artifacts` 标 stale（`:91-95`），返回受影响行数。
`derived_artifacts` 的语义由 `schema.dart:430` 定义：`kind` / `from_seq` / `to_seq` / `stale`，
即任何「由某段消息派生出来的东西」（图片、摘要、导出缓存）都登记在这里。

### 6.3 摘要是怎么被重算的

`MemoryService.maybeRoll()`（`memory_service.dart:96-173`）不删除旧摘要，而是：

1. 每轮最多滚一次，且**永不抛异常**（`catch AppException` 只 `log.warn`，`:169-172`）——
   摘要失败不能毁掉一轮对话。
2. `immediate` 层非 stale 记录 ≥ 24 条才滚成一条 `scene`（`:109-111`，窗口常量 `_sceneWindow = 24` 在 `:23`），
   成功后把这 24 条 `setStale(true)`（`:136-138`）。
3. `scene` 层非 stale ≥ 4 条再滚成 `arc`（`:140-168`）。
4. 由于失效的摘要 `stale=1`，它既不会被当作滚动源，也不会被 `recall` 选中（默认 `includeStale:false`），
   于是「重新摘要」= 下次攒够条数时自然发生，不需要显式重建任务。

`recall` 的评分（`memory_dao.dart:138-145`）也把 stale 作为负项（`-0.5`），即使误传 `includeStale:true`
也不会排到前面。

### 6.4 撤销

`StorySession.undoLastMessage()`（`story_session.dart:939-1031`）撤销的是**一整个回合**，不是一条消息：

1. 取最后 8 条可见消息（`messages.visibleTail(branchId:, limit: 8)`，`:940-941`），以最后一条为起点；
   若它不是 `user` 角色、且前一条是 `user` 且属于同一 `turnId`（`turnId` 为 null 时视为同回合，`:951-953`），
   则把这条玩家输入一起删除（`:947-955`）。理由写在 `:944-946`：只删回复会让玩家留下一条「没有回答的输入」。
2. `firstSeq = min(被删消息的 seq)`、`target = firstSeq - 1`（`:957-958`）；
   `previous = states.atSeq(branchId, target)`（`:959`，`state_dao.dart:49` 按 `seq` 取最近的快照）。
3. **先算「哪些回合可以删」**（`:968-976`）：只有当一个 `turnId` 不再有任何 `seq < firstSeq` 的存活消息时，
   才把它的 `turns` / `state_patches` 记录列入删除名单。插图消息会借用文本回合的 `turnId`，
   盲目按 `turnId` 删会把「还在屏幕上那条回复」的审计留档一起抹掉（注释 `:965-967`）。
4. **新的 head 版本号取「被删消息里最小的 version」**（`:981`），不是 `state.revision`、也不是
   `head_version - 1`：`head_version` 计的是提交次数，`revision` 计的是补丁应用次数，一回合写过多次状态时两者不等（注释 `:978-980`）。
5. 单个 `db.write` 事务内按顺序（`:984-1029`）：
   - 对每个可删 `turnId`：`DELETE FROM state_patches WHERE branch_id=? AND turn_id=?`（`:986-989`）与
     `DELETE FROM turns WHERE id=?`（`:990`）；
   - `DELETE FROM state_snapshots WHERE branch_id=? AND seq>?`（`:992-995`）——把撤销点之后的快照全部清掉，
     否则下一次 `atSeq` 会捡到一份「比对话更超前」的状态；
   - 若 `previous != null`，再 `insertSnapshot(reason: 'undo', version: previous.revision, seq: target)`（`:996-1007`），
     让当前指向显式落在撤销点上；
   - `DELETE FROM messages WHERE branch_id=? AND seq>=?`（`:1008-1011`）；
   - 重算 `head_message_id`（`ORDER BY seq DESC LIMIT 1`，`:1012-1015`）；
   - `UPDATE branches SET head_version=?, head_message_id=? WHERE id=? AND head_version=?`（`:1016-1020`）——
     带 CAS 条件，`updatedRows != 1` 就抛 `versionConflict` 并整体回滚（`:1021-1028`），不会写出一个与对话不符的版本号。
6. 最后 `load()` 重读内存态（`:1030`）。

要点：撤销不是打软标记，而是真删（状态与对话必须一致，否则下一次生成会同时相信两个版本）。
`head_version` 回退意味着撤销后仍会与「基于撤销前版本的并发提交」冲突，这是刻意的。

插图也走提交路径：`Message StorySession.appendImage()`（`story_session.dart:166-214`）在一个事务里插入
`kind: image` 的消息并 `UPDATE branches SET head_version = head_version + 1 ... WHERE head_version = ?`（`:193-197`），
所以插图会推进版本、也就能被撤销看到——早期它是由 UI 直接 `INSERT INTO messages` 的，绕过了版本方案。

分叉 `forkAt()`（`:1034`）走 `TurnDao.fork`（`turns_dao.dart:189-268`）：复制 `seq <= fromSeq` 的消息、
**seq 从 1 重排**（`:217-247`）、写一条 `fork` 快照（`:249-261`）、更新新分支的 `head_version` 与
`head_message_id`。分叉之后两条分支各自独立演进，互不影响。

## 7. 数据模型

迁移是**手写 SQL**：`kSchemaVersion = 2`（`lib/core/persistence/schema.dart:13`），
`kMigrations`（`:23-508`）现在有两条——`Migration(1, 'initial')` 建全部表，
`Migration(2, 'segments_swipes_presets')`（`:458-508`）只做加法（详见第 14 节）。文件头约定（`:1-9`）：
时间戳一律 `INTEGER` epoch-millis UTC、布尔用 0/1、id 为 ULID 风格 TEXT、结构化字段存 JSON TEXT、
子表都带 `story_id` 以便级联删除。

### 7.1 表清单

行号是 v1 建表语句的位置；标 **v2** 的列/表来自 `Migration(2, ...)`。

| 表 | 行号 | 说明 |
| --- | --- | --- |
| `worlds` | `:27` | 世界：标题/前提/设定/规则/基调 |
| `characters` | `:43` | 角色卡：persona、speech_style、goals、forbidden、sort_order；**v2** 加 `speech_examples`、`theme_color`（`:464-465`） |
| `personas` | `:63` | 玩家身份 |
| `stories` | `:78` | 故事：world_id、persona_id、settings JSON、active_branch_id |
| `branches` | `:96` | 分支：`head_version`（CAS token，`:102`）、`head_message_id`、`is_main`（唯一索引 `:109`） |
| `messages` | `:114` | 消息：`seq`、role、kind、content、image_paths、version、turn_id、edited、deleted、include_in_prompt；唯一 `(branch_id, seq)`（`:134`）；**v2** 加 `segments`、`active_swipe_index`、`reasoning`（`:460-462`） |
| `message_revisions` | `:138` | 编辑历史（正文与按块编辑都写这里） |
| `message_swipes` | **v2** `:474-487` | 候选：`message_id` / `swipe_index` / `content` / `segments` / `reasoning` / `state_patch_id` / `state_snapshot_id`；唯一 `(message_id, swipe_index)`（`:488`） |
| `presets` | **v2** `:492-505` | 酒馆预设：`blocks` / `prefill` / `authors_note(_depth)` / `enabled` / `is_default`；索引 `(story_id, is_default DESC)`（`:507`） |
| `turns` | `:151` | 回合：status、base_version、request_id、tokens、trace_id、patch；`request_id` 部分唯一索引（`:174`） |
| `request_ledger` | `:176` | 幂等账本：`request_id` 主键 + `payload_hash` + `turn_id` |
| `state_snapshots` | `:187` | 状态快照：version / seq / revision / state_json / reason / turn_id |
| `state_patches` | `:203` | 补丁记录（含未应用的提案）与 issues |
| `locked_facts` | `:220` | 锁定事实，主键 `(story_id, path)` |
| `memory_records` | `:231` | 四层记忆 + 三层认知（用列而非表） |
| `lore_entries` | `:252` | 世界书条目：keys、priority、constant、case_sensitive；**v2** 加 `secondary_keys`、`probability`、`position`、`depth`、`recursive`（`:467-471`） |
| `knowledge_entries` | `:267` | 角色知识：certainty、secret |
| `narrative_threads` / `narrative_beats` / `offscreen_events` | `:283` / `:301` / `:314` | 线索、节拍、场外事件 |
| `providers` | `:329` | 接口配置：`kind`、secret_ref、capabilities JSON、comfy JSON、context_window（默认 8000） |
| `provider_grants` | `:351` | 授权矩阵，主键 `(story_id, provider_id, category)` |
| `outbound_audit` | `:361` | 外发审计 |
| `style_profiles` | `:377` | 风格档 |
| `regex_rules` | `:395` | 正则管道规则（input/output/display 三阶段） |
| `images` | `:412` | 生成图片元数据 |
| `derived_artifacts` | `:430` | 派生件登记（kind/from_seq/to_seq/stale） |
| `app_meta` | `:446` | 键值元数据（schema 版本、FTS 分词器、`privacy.strict` 等） |

### 7.2 关系概览

```
worlds 1─┬─< characters        worlds 1─< personas
         ├─< lore_entries      worlds 1─< stories
         └─< stories ──1─< branches ──1─< messages ──1─< message_revisions
                              │                  ├──< message_swipes ──?── state_snapshots
                              │                  └──< turns（按 turn_id 关联）
                              ├─< state_snapshots（branch_id + version）
                              ├─< state_patches
                              └─< memory_records（branch_id 可空 = 故事级）
stories 1─< knowledge_entries / narrative_threads / offscreen_events
stories 1─< presets（story_id 可空 = 全局预设）
stories 1─< provider_grants >─ providers（多对多，按 category 细分）
providers 1─< outbound_audit
```

`message_swipes → state_snapshots` 的连线是「候选指向它隐含的状态」：候选快照的 `version` 恒为 0
（第 16 节），所以这条边**不会被 `states.latest()` 顺着走**，只由 `SwipesDao.forMessage` 按槽位取用。

不可变模型都在 `lib/core/domain/`，每个都有 `fromRow` / `toRow`（例如 `message.dart:166-168` / `:189-191`、
`provider.dart:214` / `:238`），DAO 之外没有任何地方拼 SQL。

## 8. 状态补丁协议

模型不能直接改状态，只能提交补丁；补丁由一个纯函数引擎校验并应用。

### 8.1 PatchOp

`enum PatchKind { set, merge, remove, increment, append, appendUnique }`
（`lib/core/domain/state_patch.dart:11`）。`_kindFrom`（`:13-21`）接受同义词
（`replace/update` → set，`delete/unset` → remove，`inc/add` → increment，`push/append_unique`），
对手写或小模型输出的容错是刻意的。

`PatchOp`（`:25-70`）字段：`kind` / `path` / `value` / `reason` / `evidence` / `source`；
`fromJson`（`:56-66`）兼容 `op`、`quote` 别名。

路径规则在 `lib/core/domain/story_state.dart:172-204`：

- **规范分隔符是 `.`**：`kPathSeparator = '.'`（`:175`）。理由是提示词与 UI 都按点号展示
  （`context_compiler.dart:519-531` 的 `state` 代码块示例、`:585-615` 的快照压平），
  若内部只认 `/`，模型照提示词写出的 `scene.weather` 会被判 `invalid_path` 而整批丢弃。
- **入站同时容忍 `/`**：`_pathSplit = RegExp(r'[./]')`（`:180`），`splitPath`（`:182-185`）两种都切，
  `normalizePath`（`:187`）统一 `join('.')`。手写补丁与分析脚本可以继续用 `/`。
- 段必须匹配 `[A-Za-z0-9_-]+`（`kPathSegment`，`:178`），禁止空段、首尾分隔符、`..`（`validatePath`，`:189-204`）。
  错误文案是稳定的（`path is empty`、`path must not start or end with a separator`、
  `segment "$seg" must match [A-Za-z0-9_-]+`），便于测试断言。
- `StoryState.leafPaths()`（`:92-107`）也用点号拼接前缀（`:100`、`:106`），因此 `PatchEngine.diff`
  （`:577-601`）与快照压平（`_flatten`）输出的路径与提示词里的写法完全一致。
- 所有入口都先 `normalizePath` 再比较：`PatchOp.fromJson`（`state_patch.dart:58`）、`parseModelBlock` 的
  简写分支（`:169`、`:187`）、`LockedFacts`（`:234`、`:243`、`:250`）、`StateDao.lock/lockedFacts`
  （`state_dao.dart:152`、`:159`）。因此「锁 `a/b` 用 `/` 写、模型用 `.` 写」不会互相错过。

### 8.2 解析

`StatePatch.parseModelBlock(block, {baseRevision, turnId})`（`:141-199`）支持三种形态：

1. 标准 `{"ops": [{"kind": "...", "path": "scene.weather", "value": ...}]}`；
2. 简写 `{"set": {"scene.weather": 1}, "remove": ["npc.aria.mood"]}`；
3. 裸 `{"scene.weather": 1}`（隐式 set）。

上面三处示例都用规范的点号；写成 `scene/weather` 也会被 `normalizePath` 接受（见 8.1）。

`_tryDecode`（`:203-220`）会修补尾逗号——小模型最常见的一种 JSON 瑕疵。

### 8.3 锁定事实

`LockedFacts`（`:223-271`）是「不许模型改」的路径集合，来自 `locked_facts` 表，由用户 pin 或系统写入
（`MemoryService.pinFact` → `states.lock`，`memory_service.dart:176-178`）。

- `covers(path)`（`:233-239`）：精确覆盖（两侧都先 `normalizePath`）；
- `conflicts(path)`（`:242-247`）：**包含祖先/后代冲突**——如果锁了 `npc.aria`，那么写 `npc.aria.mood` 或 `npc`
  都算冲突（`locked.startsWith('$p.')`，拼接用规范分隔符）。这一条是「锁一层就锁住整棵子树」的实现。

### 8.4 校验与问题码

`PatchEngine.validate()`（`:322-482`）产出的问题码表（`severity` + `code` + `message` + `path` + `opIndex`）：

| code | 严重级 | 触发条件 | 行号 |
| --- | --- | --- | --- |
| `too_many_ops` | error | 操作数 > 40（默认 `maxOps`） | `:335` |
| `invalid_path` | error | 路径不合法 | `:348` |
| `locked_fact` | error | 命中锁定事实（含祖先/后代） | `:360` |
| `duplicate_path` | warning | 同一路径多次出现（`increment` 除外） | `:371` |
| `type_conflict` | error | merge 目标非 object / append 目标非 list / increment 目标非 number | `:387` `:396` `:406` `:416` `:425` |
| `large_value` | warning | 值序列化 > 8192 字节 | `:439` |
| `missing_evidence` | error（可配置） | `requireEvidence` 为真时缺 `evidence` | `:451` |
| `evidence_unverified` | warning | `evidence` 文本不在正文里（`_squash` 归一后比对） | `:459` |
| `stale_base_revision` | warning | `baseRevision` 落后于当前 revision | `:471` |

默认参数 `maxOps = 40`、`maxValueBytes = 8192`、`requireEvidence = false`（`:310-314`）。

**空补丁不算问题**：没有任何 ops 时直接返回通过，且不产生 warning——注释（`:476-478`）说明原因是
「模型认为没有值得记录的事实」是合法结果，UI 上反复警告只会训练用户忽略警告。
**error 会阻断提交**（`precheckCommit` 第 8 步），warning 只记录（随 `PrecheckPass.warnings` 进 `CommitOutcome`，
最终展示在 UI 的 trace 面板里）。

### 8.5 应用

`apply(state, patch)`（`:484-495`）：ops 为空直接返回原 state（不产生新版本）；否则逐 `_applyOp`
（`:496-575`，自动创建中间 map、list 越界抛 `StateError`），最后 `StoryState(normalizeTree(root),
revision: state.revision + 1)`。`normalizeTree`（`story_state.dart:228`）递归排序 map key，保证**同一逻辑状态
序列化后字节一致**——这是快照去重与「状态未变」判断的前提。

`diff(before, after)`（`:577-601`）做叶子级 diff 并按 path 排序，用于「模型没给补丁但状态确实需要改」的场景，
以及 UI 展示变更。

## 9. 全文检索

- 虚拟表 `messages_fts(content, message_id UNINDEXED, story_id UNINDEXED, tokenize='...')`
  （`lib/core/persistence/database.dart:103-105`），三个触发器 `messages_fts_ai/ad/au`（`:106-123`）
  跟随 `messages` 的增删改。
- 分词器**按可用性降级**（`:94-147`）：先试 `trigram`，失败再试 `unicode61`，都失败则
  `log.warn('db', 'full text search disabled: no usable tokenizer')`（`:146`）并放弃 FTS。
  选 `trigram` 的原因写在 `:90-93`：CJK 没有空格，只有 trigram 才能做子串匹配。选定的分词器存进
  `app_meta.fts_tokenizer`（`:124`），便于诊断。
- 查询：`MessageDao.search(storyId, text, {limit=60})`（`lib/core/persistence/messages_dao.dart:178-204`）
  有两条路径，由「最短词的长度」决定：**所有词都 ≥ 3 个 rune 才进 FTS**（`MATCH` JOIN
  `messages`/`branches`，`ORDER BY seq ASC`，`:187-201`），否则整体退到 `LIKE`（`:206-216`）。
  这样做的原因是 trigram 只索引 ≥ 3 字符的 gram，两字中文词进 FTS 会**静默返回 0 行**（见 §13.6）。
  切词在 `_terms`（`:223-228`）：按空白切分、去双引号、最多 8 个词；FTS 路径逐词加双引号做 AND，
  既防注入，也避免用户输入 `*` 之类的 FTS 语法导致整条查询报错；`LIKE` 路径用
  `ESCAPE '\'` 与 `_likePattern`（`:219-220`）把 `%`/`_` 当字面量。
- 结果顺序：两条路径都是 `ORDER BY seq ASC`——搜索是为了「跳到那条消息」，位置稳定比相关度排序更有用。
- SQLite 本体来自 `sqlite3_flutter_libs`，`main.dart:16` 的 `ensureSqlite3Loaded()` 在移动端调用
  `applyWorkaroundToOpenSqlite3OnOldAndroidVersions()`（`:38`），注释 `:31-35` 说明原因：
  APK 内置的 SQLite 才有可用的新版 FTS5 分词器，系统自带的那份太旧。

## 10. 性能设计

没有实测基准数据的产品是靠设计而不是靠运气，这里记录的是**已经落到代码里的取舍**。

### 10.1 分页一律 keyset

`MessageDao.pageBefore()`（`messages_dao.dart:33-49`）用 `seq < ?` + `ORDER BY seq DESC LIMIT limit+1`
判断是否还有下一页；注释 `:13-17` 说明为什么不用 `OFFSET`：消息表按分支单调增长，`OFFSET n` 的代价随 n
线性上升，而 keyset 的代价只与索引定位有关。所有列表接口（`tail`/`visibleTail`/`between`/`around`）同此策略。
导出一条故事时也是循环 `pageBefore(limit: 400)`（`backup_service.dart:224-239`），不会一次性把 10 万条消息读进内存。

### 10.2 连接参数

`AppDatabase._configure()`（`database.dart:56-63`）：

| PRAGMA | 值 | 目的 |
| --- | --- | --- |
| `journal_mode` | `WAL` | 读写并发，读不阻塞写 |
| `synchronous` | `NORMAL` | WAL 下兼顾耐久与速度（掉电最坏丢最后一个事务） |
| `busy_timeout` | `5000` | 写冲突时等待而非立刻失败 |
| `foreign_keys` | `ON` | 级联删除正确性 |
| `temp_store` | `MEMORY` | 排序/临时表走内存 |
| `cache_size` | `-16000` | 约 16 MiB 页缓存 |

写事务统一 `BEGIN IMMEDIATE`（`:186`），**先拿写锁再读**，避免「先读后升级锁」导致的
`SQLITE_BUSY` 死锁窗口；嵌套调用降级为 `SAVEPOINT`（`:169-184`），所以 DAO 可以在外层事务里再开事务。

### 10.3 5 万条消息的基准做法与实测

基准脚本在 `tool/bench_50k.dart`，跑法：

```
dart run tool/bench_50k.dart
```

它在**内存 sqlite3** 上建一个 world + story + 单分支，写入 50 000 条消息（`seq` 连续），
然后测六条路径。一次冷测结果：

| 路径 | 耗时 | 说明 |
| --- | --- | --- |
| 批量插入 50k | 8.81 s（0.176 ms/msg） | 每 1000 条一个事务 |
| `tail(limit: 30)` | 1.46 ms | 取最近窗口 |
| `count` | 3.04 ms | 分支消息总数 |
| keyset 翻页 20 页 × 40 条 | 16.08 ms（0.80 ms/页） | `pageBefore` |
| FTS 搜索（上限 60 命中） | 19.20 ms | `MessageDao.search` |
| 记忆 recall（400 候选打分） | 6.09 ms | `MemoryDao.recall` |
| 上下文编译（60 条窗口） | 2.21 ms | 产出 5078 tokens / 预算 6000 |

**这些数字是内存库、单机、冷测的参考值，用于回归对比，不是对设备性能的承诺。** 换设备、换文件库、
换分词器都会变。要做可比测量，按下面的方式：

1. 用 `AppDatabase.inMemory()`（`database.dart:48-54`）保证可重复；要测真实设备再换临时文件库；
2. 插入放在单个 `db.write()` 里分批 commit（脚本里是每 1000 条一次），避免 5 万次 fsync 掩盖吞吐；
3. 每条路径跑 ≥ 20 次取中位数，并记录宿主环境（设备型号 / 模拟器 / 桌面 dart 宿主）。

设计上的预期与实测一致：`tail`、`pageBefore` 都在毫秒级；`search` 取决于分词器（`trigram` 索引体积明显
大于 `unicode61`）；`recall` 有 `LIMIT 400` 的上限（`memory_dao.dart:120-133`），所以记忆条数增长不会
线性拖慢单轮。

### 10.4 上下文侧的「性能」

上下文编译的成本主要在 `TokenEstimator`（`lib/core/text/token_estimator.dart:36-52`）：
按 CJK 字符数 × `tokensPerCjkChar` + 拉丁字符数 / `charsPerLatinToken` 估算，加每消息与每个名字的开销。
它是**估算器**不是分词器——精确分词需要模型词表，而词表会让离线包体积和启动时间都变差；
代价是预算判断有偏差，因此 `limit` 留了 200 token 下限并在超限时直接抛 `BudgetExceededException`
（`story_session.dart:610-617`），宁可提前失败也不让接口侧 400。

## 11. 关键设计偏离

原始指导文档给出的技术栈在两处被替换。以下是**偏离内容 + 理由 + 代价**，不是「实现差异」的辩解。

### 11.1 放弃 `drift`，改用原生 `package:sqlite3` + 手写 DAO / 迁移

**原推荐**：`drift` + `build_runner` 生成类型安全查询。

**实际实现**：`AppDatabase`（`lib/core/persistence/database.dart:18`）直接包裹 `package:sqlite3` 的
`Database`，DAO 手写 SQL（14 个 DAO/写接口，约 2700 行），迁移是手写 SQL 列表（`schema.dart:23-508`）。

理由：

1. **不需要 codegen**。`build_runner` 在离线/受限环境的沙箱构建里是额外的失败点（生成物缺失、版本漂移、
   生成目录被忽略），而这个项目要求「clone 下来 `flutter pub get` 就能跑」。
2. **CAS 需要精确控制**。`UPDATE branches SET head_version = head_version + 1 ... WHERE id = ? AND head_version = ?`
   加 `updatedRows == 1` 断言（`turns_dao.dart:127-137`）是并发正确性的核心。用 drift 写等价语句虽然可行，
   但「这条 UPDATE 必须是一条语句、必须能拿到 affected rows」这件事在 ORM 抽象下更容易被无意改坏。
3. **FTS5 需要完全掌控**。分词器降级链（`trigram` → `unicode61` → 关闭 FTS，`database.dart:94-147`）、
   触发器、`rebuild`（`:239-268`）都是原生 SQL 层面的操作。
4. **依赖面更小**。省掉 drift + drift_dev + build_runner 三个包及其传递依赖，APK 与构建时间都受益。

代价：没有编译期列类型检查，SQL 写错只会在运行时暴露（靠测试覆盖兜底，见 `docs/testing.md`）；
新增表要同时改迁移、DAO、`fromRow/toRow` 三处。

### 11.2 放弃 `flutter gen-l10n` / ARB codegen，改用手写 `AppStrings` 双语表

**原推荐**：ARB 文件 + `flutter gen-l10n` 生成 `AppLocalizations`。

**实际实现**：`lib/l10n/strings.dart`（1 316 行）手写 `AppStrings`，两张 const map（zh 在 `:14` 起，
en 在 `:652` 起，各 **629 个键**），通过 `AppStrings.of(context)` / Riverpod 的 `stringsProvider` 取用。
仓库里还留着 `l10n.yaml`，但**没有 ARB 文件，也没有生成目录**，它是未被使用的残留配置。

理由：

1. **codegen 是额外失败点**。`gen-l10n` 依赖 SDK 内的生成器；在没有完整 SDK 或离线环境下它会直接失败，
   而这个项目的构建链刻意保持「无代码生成」。
2. **回退语义简单**。`AppStrings` 的 `[]` 运算符在缺 key 时返回 key 本身（类注释 `:1-7` 写明），
   于是漏翻译是「界面上看见一个英文键名」而不是崩溃或空字符串。
3. **只有两种语言**。zh/en 两张表的规模（各 629 键）仍远小于为多语言引入工具链的成本；新增语言就是再加一张 map。

代价：没有编译期 key 校验（拼错 key 只在视觉上暴露）；复数/性别等 ICU 能力需要自己写（当前只是
`{n}` 之类的占位替换，见 `settings.backupDone` 的用法 `settings_page.dart:435`）。

## 12. 已知限制

如实记录当前实现的边界，避免文档承诺超出代码能力：

- **单机单用户**：没有账号、没有多设备、没有云同步。SQLite 文件即全部数据。
- **无云同步/无协作**：备份是手动导出（AES-256-GCM + PBKDF2），不是持续同步。
- **图像生成依赖用户自建 ComfyUI，且模型文件需自备**：`ComfyUiAdapter`（`lib/data/adapters/comfyui.dart:18`）
  实现了 workflow 注入（`:50`）与轮询（`:149`），`AppRuntime.imageAdapter()`（`app_runtime.dart:160-163`）
  已装配，出图面板（`lib/features/play/image_gen_sheet.dart`）与插图库
  （`lib/features/art/art_gallery_page.dart`）也已接入。内置工作流 JSON 是随包发布的
  （`assets/comfy/anima_workflow.json`，`seed.dart:146` 写入示例接口），但它引用的
  `anima-base-v1.0.safetensors`、`qwen_3_06b_base.safetensors`、`qwen_image_vae.safetensors`
  **不在仓库里**——用户必须在自己的 ComfyUI 实例中装好同名模型，否则任务会在服务端报节点缺失。
  未在打包设备上做端到端验证。
- **美术 8 个角色只交付了 4 个**：`world_fog_harbor` / `story_third_rainy_night` / `char_linhe` /
  `char_ayuan` 已入包（数字见 `docs/release-report.md` §7）；`persona_shenmo` / `ambience_dock_rain` /
  `keyvisual_aster` / `emblem_aster` 按用户要求不再新增，对应位置由 `ArtBox` 的渐变 + 首字母占位
  （`lib/features/art/art.dart:139`、`:199-220`）兜底，功能不受影响，只是观感不完整。
- **美术资源可以扩张，但不会随故事迁移**：相册导入的图片被复制进应用私有目录并登记在 `images` 表
  （`art_import.dart:46-71`），故事导出（Markdown/明文/JSON）只包含消息与状态，**不打包图片**；
  备份 `.astb` 也不含图片二进制。换设备时图片需要自己再导入一遍。
- **聊天背景没有裁剪与适配**：只存路径与透明度（`story.dart:30-31`），渲染时 `ArtBox` 用
  `BoxFit.cover` 铺满（`play_page.dart:765`），竖图/横图都以中心裁切，用户不能选构图。
- **文风提取会把范文发给文字接口**：`StyleExtractor.extract()`（`style_extractor.dart:33`）受
  `chat` 类别授权约束（`:47`），并在请求前写审计（`:59`）；但范文内容本身会离开设备——这与普通对话
  同等对待，没有额外的「仅本地处理」路径。
- **`vision` 类别在 UI 上被隐藏**：授权链路与审计仍然支持 `vision`，但设置页把这一列过滤掉了
  （`settings_page.dart:143`），因为当前没有「读图/看图续写」的功能入口——留一个永远不生效的开关比没有更糟。
  等真的有功能发送图片时再放出来，届时闸门与审计已经就位。
- **备份恢复只导入为新故事**：`BackupService.decryptBackup()`（`backup_service.dart:335`）与恢复面板
  （`lib/features/settings/restore_backup_sheet.dart`，`_restore` `:234`）已可用，但语义刻意保守——
  **只新建故事，不覆盖、不合并**；重复导入会产生同名故事，需要用户自己清理。
- **测试覆盖以 core 纯逻辑为主**：31 个测试文件 / 296 条用例里，widget 级只有 3 个文件 8 条
  （首页冒烟 1、文风页 4、聊天背景 sheet 3），其余集中在纯逻辑、内存 SQLite 与一条端到端冒烟
  （`test/e2e_smoke_test.dart` 4 条）；适配器的真实网络行为仍靠离线样例与手工验证（见 `docs/testing.md`）。
- **群聊为启发式调度，非模型决策**：`GroupChatScheduler.plan()`（`group_chat.dart:48-108`）用权重打分
  （沉默加成 `silenceWeight * silence`、刚说过话扣分 `recencyPenalty`、被点名加分 `mentionWeight = 3.2`、
  目标/禁忌命中加分扣分），**没有**让模型决定谁说话；注释 `:9-11` 明确这是纯函数，同一输入总得同一顺序。
- **FTS 可能被关闭**：设备上的 SQLite 若两个分词器都不可用，搜索会退化为 `LIKE` 或不可用
  （`database.dart:94-147`）。
- **token 数是估算**：`TokenEstimator` 不接真实词表，预算判断存在偏差；`TokenUsage.cachedTokens`
  （`text_generation.dart:136`）只有支持 prompt caching 的接口（Anthropic）才会回填，其余接口恒为 0。
- **仅 Android**：`minSdk 31`；桌面/iOS 未适配（`main.dart:31-38` 的非移动分支只跳过 SQLite workaround）。
- **0.2.0 没有在真机上验证过**：本轮新增的多协议、结构化段落与 AVG 阅读面、swipe、酒馆导入
  只在自动化测试（296 条，含一条把 DoD 主链路串起来的端到端冒烟）与代码路径上验证；设备上最后一次确认
  仍是 0.1.0 的「干净安装 + 启动不崩 + 首屏渲染」。因此没有 0.2.0 的真机截图，`docs/images/` 里的三张图
  明确标注为 0.1.0 实拍（见 `README.md`）。
- **0.2.0 的安装包已构建，但只做过抽样校验**：`app-debug.apk` = 177 004 934 B（≈168.8 MiB，
  2026-11-24 22:13:29）、`app-release.apk` = 70 034 174 B（≈66.8 MiB，22:16:09），两次
  `flutter build apk --{debug,release} --no-pub` 退出码均为 0；`aapt` 显示 `versionCode 2` /
  `versionName 0.2.0` / `minSdk 31` / `compileSdk 36` / 三 ABI。release 包内 `lib/arm64-v8a/libapp.so`
  抽样可见 0.2.0 新字面量，确认不是旧包；但**没有在设备上安装运行过**（见上一条）。

- **`presets` 编辑器是只读版**：酒馆预设可以导入、启停、删除、导出（`lib/features/import/preset_editor_page.dart:22`），
  但没有块级可视化编辑——页面按 `preset.readOnly` 给提示（`:66`），只提供启停/删除（`:120`）。
  先把「把别人的预设搬进来并跑通」做对，再谈可视化编排。
- **`greetings` 只由开篇卡消费**：`StorySettings.greetings`（`story.dart:39`）存多条开场白，目前唯一的消费者
  是播放页开篇卡（`play_page.dart:884-905` → `startWithGreeting` `play_controller.dart:554`
  → `appendOpening` `story_session.dart:216`）；还没有「故事中途插入开场白」或「开场白参与编译」的能力。
- **release APK 用 debug key 签名，不能上架**：`android/app/build.gradle.kts:33-36` 的 `release` 块仍是模板写法——
  `signingConfig = signingConfigs.getByName("debug")`，并留着 `TODO: Add your own signing config`。
  因此 release 产物只能用于安装试用与体积评估；上架前必须补 `signingConfigs.release` 与密钥托管。
- **审计只留出口主机名**：`sanitizeDestination`（`authorization.dart:106-125`）把目标压成
  `scheme://host[:port]`，丢掉路径、查询串与 userinfo，默认端口省略；因此审计行不足以还原完整端点，
  这是刻意的取舍（见 §13.9）。
- **`flutter analyze` 只剩 info**：最近一次 `flutter analyze --no-pub` 为 **42 issues、0 error、0 warning**，
  **全部是 `deprecated_member_use`**（`package:flutter/material.dart`、`GlobalMaterialLocalizations`、
  `GlobalCupertinoLocalizations`；官方建议的 `material_ui` / `cupertino_ui` 未随 SDK 发布，`pubspec.yaml`
  也没有这些依赖）。0.2.0 期间出现过的 4 条 `unintended_html_in_doc_comment` 已修掉（`<seg …>` 示例改为
  文本围栏）。该命令只要发现 issue 就返回退出码 1，不代表有 error；UI 文件保留旧导入，等 SDK 提供新包后统一迁移。

## 13. 实现过程中发现并修复的问题

这一节记录开发期被测试与冒烟抓出的**设计缺陷**（不是笔误），它们的共同点是：单看每个模块都「自洽」，
拼在一起才暴露。保留在此，是因为它们解释了现有代码里几处看起来多余的写法。

### 13.1 路径分隔符两套标准 → 所有模型补丁被判非法

- 现象：模型按提示词写 `scene.weather`，而 `StoryState.splitPath` 只认 `/`，于是
  `PatchEngine.validate` 对**每一个**模型产物都报 `invalid_path`，自动写状态形同虚设。
- 根因：提示词示例用点号（更接近 JSON path 的直觉），解析器用斜杠（更接近文件路径），两处各自演化。
- 修正：引入 `const String kPathSeparator = '.'`（`story_state.dart:175`），解析用 `RegExp(r'[./]')`
  双分隔符（`_pathSplit` `:180`），`normalizePath`（`:187`）统一输出点号；`leafPaths()` 也因此输出点号，
  与提示词、UI 展示、锁定事实三处一致。
- 教训：**格式只有一个真相源**，提示词里出现的示例必须由解析器常量生成，而不是手写。

### 13.2 撤销只删消息、不回滚状态

- 现象：撤销后消息没了，但世界状态还停在撤销前的 revision；固定时钟下 `ORDER BY created_at` 打平，
  `latest()` 会取回「旧快照」，表现为状态随机跳变。
- 根因：`undoLastMessage()` 最初只做两件事——删消息、`head_version - 1`，没有动 `state_snapshots`。
- 修正（`story_session.dart:552-644`）：改为**整轮撤销**（回复 + 触发它的玩家输入，仅当 `turnId` 相同才带走），
  取 `states.atSeq(branch, firstSeq - 1)` 作为目标状态，单事务内删该回合的 `state_patches`/`turns`、
  删 `seq > target` 的快照、插入 `reason:'undo'` 快照、回写 `head_version` 与真实的 `head_message_id`。
  两种版本号的区别见 §13.7：`head_version` 计提交次数、`revision` 计补丁次数，不能互相赋值。
- 教训：**状态与消息必须在同一事务、同一语义下回滚**；「版本号减一」不是回滚，只是计数器。

### 13.3 玩家输入进了 trace，却没进 prompt

- 现象：预览里看得到 playerInput 块与预算占用，但真正的请求里没有最后那句话。
- 根因：`compile()` 创建了 playerInput 的 `ContextBlock` 与 trace entry，但**没有加入 `bySection`**，
  渲染阶段按 section 遍历时被跳过。
- 修正：在 `_reorderForRole`（`context_compiler.dart:377`）里显式把玩家输入追加为 body 的最后一段；
  这同时保证了「转录在前、玩家输入在后」的顺序，符合 chat 模型对末尾行的注意力偏好。
- 教训：**trace 记录不等于进入产物**；两类信息应共用同一份中间表示，避免「记账」与「渲染」各走一条路。

### 13.4 定长列表导致 `append` 崩溃

- 现象：模型返回 `append` 补丁时，深层路径抛出 `Cannot add to a fixed-length list`。
- 根因：`StoryState.canonicalize` 对 `Iterable` 用 `.toList(growable: false)` 做规范化，
  而 `PatchEngine.apply` 是在状态树上**原地** append。
- 修正：改为 growable（`story_state.dart:222`，并加注释说明为什么不能省这个参数）。
- 教训：**规范化产物会被下游就地修改**时，必须保留可变性；「更快/更省」的定长优化要和写入约定一起考虑。

### 13.5 插件子工程的 `compileSdk` 太低，AGP 拒绝打包

- 现象：代码与单元测试全绿，但 `flutter build apk` 在 `:app` 的 `checkDebugAarMetadata` 阶段失败——
  某个依赖的 AAR 元数据要求 `compileSdk` 至少 36，而 `file_picker` 8.x 自身是按 34 编译的。
- 根因：AGP 9.3.1 会强制校验依赖 AAR 声明的 `minCompileSdk`，不再容忍版本错配；Flutter 插件子工程
  沿用模板里的旧 `compileSdk`，而 `app` 模块抬高自己的值并不能改变子工程。
- 修正（`android/build.gradle.kts:23-31`）：在 `subprojects { }` 里对所有子工程注册 `afterEvaluate`，
  取 `extensions.findByName("android")` 后用反射调用 `compileSdkVersion(36)`（AGP 各版本的扩展类型
  不同，反射失败就保留该模块自己的值，不硬崩）。**这个 `afterEvaluate` 必须注册在
  `evaluationDependsOn(":app")`（`:34-36`）之前**，否则 AGP 抛
  `Cannot run Project.afterEvaluate(Action) when the project is already evaluated`——顺序比参数更容易踩坑。
- 教训：插件的行为由**插件自身的构建脚本**决定，宿主只能在 Gradle 配置阶段用反射或约定插件去纠偏；
  这类修正必须写注释说明「为什么不能 fork」，否则下一个人会当成脏 hack 删掉。

### 13.6 中文两字词搜不到（trigram 的 3 字符下限）

- 现象：搜「码头」这种两字词返回空，而搜「码头边」正常；没有报错，看起来像「确实没有这条消息」。
- 根因：FTS5 的 `trigram` 分词器只索引长度 ≥ 3 的 gram，查询串短于 3 个字符时 `MATCH` 不报错、
  直接返回 0 行；而中文最常用的词恰恰是两个字。
- 修正（`lib/core/persistence/messages_dao.dart:178-204`）：先用 `_terms`（`:223-228`，按空白切分、
  去引号、最多 8 个词）取词；**只有所有词都 ≥ 3 个 rune 时才走 FTS**（`:187-201`，
  `"词" AND "词"` + `ORDER BY seq ASC`），否则整体退到 `LIKE` 路径（`:206-216`，
  `content LIKE ? ESCAPE '\'` 逐词 AND，`%`/`_` 由 `_likePattern`（`:219-220`）转义）。
  两条路径都统一 `ORDER BY seq ASC`，这样「跳转到命中」的上下文窗口位置稳定，不再按相关度乱序。
- 教训：**分词器的能力边界属于查询构造逻辑**。选 FTS 时必须同时定义「什么样的查询不该进 FTS」，
  否则失败是静默的——这是最贵的一种 bug。

### 13.7 撤销会连带删掉别人的审计留档，版本号还取错了来源

- 现象：撤销一张插图后，上一轮回复的 `turns` 与 `state_patches` 记录一起消失，回溯里看不到那次提交；
  另一头，撤销后的 `head_version` 偶尔与对话对不上。
- 根因：撤销按 `turnId` 删 `turns` / `state_patches`，而插图消息**借用了文本回合的 `turnId`**——删图就连带删掉
  仍在屏幕上的那条回复的留档。同时回写用的 `head_version` 取自 `state.revision`（补丁应用次数），
  且 `UPDATE` 没有 CAS 条件。
- 修正（`story_session.dart:552-644`）：先算「可删回合」`droppableTurns`（`:578-589`）——只有当一个 `turnId`
  不再有任何 `seq < firstSeq` 的存活消息时才删它的记录；新的 head 取**被删消息中最小的 `version`**（`:591-594`）；
  `UPDATE` 带 `WHERE head_version = ?` 并断言 `updatedRows == 1`（`:629-641`）。
  另外新增 `StorySession.appendImage()`（`:154-200`）：出图不再由 UI 直接写 `messages`，而是插入消息并
  `UPDATE branches SET head_version = head_version + 1 ... WHERE head_version = ?`，让插图进入版本方案、可被撤销看到。
- 教训：**共享 id 的删除必须看「引用完整性」，不能看「谁传进来的 id」**；两个计数器（提交次数 / 补丁次数）
  不能互相赋值；任何改版本号的写入都要带 CAS。

### 13.8 「状态变更需确认」是个假开关

- 现象：设置在 confirm 模式，模型仍然直接改了世界状态，确认卡片从未出现。
- 根因：`_commitReply` 构造 `CommitRequest` 时把 `stateWriteMode` **硬编码成 `autoCommit`**，
  `precheckCommit` 的第 10 步（`turn.dart:368-374`）永远不成立。
- 修正：改读故事设置——`stateWriteMode: s.stateWriteMode` 与
  `userConfirmed: userConfirmed || s.stateWriteMode == StateWriteMode.autoCommit`（`story_session.dart:437-438`）。
  确认后的补交走 `confirmPatch()`（`:346-369`）：正文已提交、head 已前进、原 `requestId` 也已在账本里花掉，
  所以这次提交用**当前** head 当 `expectedVersion`（`:364`）、用 `${turn.requestId}:state` 当新幂等键（`:365`）。
- 教训：设置项必须在**决策点**读取，而不是在会话启动时抄一份；「先落正文、后补状态」的第二次提交
  必须重新取版本号与幂等键，否则会被自己的第一次提交判成冲突。

### 13.9 外发审计把 API key 明文写进了库

- 现象：用户把 key 拼在 `baseUrl` 里（`?key=...` 或 `https://user:pass@host`）时，`outbound_audit.destination`
  原样存下整串 URL，而这张表是普通 SQLite 表、会随备份一起导出。
- 修正：新增 `sanitizeDestination()`（`authorization.dart:88-107`），只保留 `scheme://host[:port]`
  （`http`/`https` 的默认端口省略，`:102-106`；是否带端口用 `uri.hasPort` 判断，`:104`，因此
  `https://user:pass@host:8080/v1` → `https://host:8080`）；三处外发都改用它：
  `story_session.dart:773`、`memory_service.dart:209`、`suggestions.dart:68`。
- 教训：**审计表是「要给人看、还会被导出」的表面**，任何自由文本字段都要按「默认泄露」处理；
  同时「脱敏」要脱在正确的维度上——先按结构化字段（scheme/host/port）重建，而不是对原串做子串裁剪，
  否则 userinfo、端口、IPv6 地址各有各的坑。

### 13.10 审计写在请求成功之后，失败就无记录

- 现象：401、超时、连接被拒的请求在隐私页里查不到，可数据其实已经尝试外发了。
- 根因：`record()` 被放在 `adapter.complete()` 返回之后，异常路径直接跳过。
- 修正：前移到请求之前，token 用估算值（真实 usage 只在响应里才有）——
  `memory_service.dart:200-224`（注释 `:200-202` 说明理由）与 `suggestions.dart:63-74`。
  对话路径（`story_session.dart:767-778`）本来就在请求前写，形状一致。
- 教训：**审计回答的是「什么数据被送出去了」，不是「什么请求成功了」**，所以它必须站在 try 之前。

### 13.11 提交与「turn 标 committed」分属两个事务

- 现象：崩溃/杀进程后出现「消息、快照、账本都在，但回合还停在 `drafting`」的死回合，用户既看不到它、
  也无法确认它。
- 根因：`TurnDao.commit` 提交完业务数据后返回，调用方再单独 `upsert(turn.copyWith(status: committed))`，
  中间这一个事务边界就是隐患。
- 修正：把状态机的终态挪进同一个事务——`turns_dao.dart:179-186`，
  `UPDATE turns SET status='committed', applied_patch=?, updated_at=? WHERE id=?`，注释 `:179-182` 记了原因。
- 教训：**状态机的终态必须和它所依赖的数据同事务落盘**，否则任何进程级中断都会留下「数据在、状态不在」的幽灵行。

### 13.12 玩家消息在预算校验前落库，留下孤儿气泡

- 现象：请求因超出接口上下文上限被拒，但玩家那句话已经进了消息表，界面上出现一条永远没有回复的输入。
- 根因：`_prepare` 里先 `insert` 玩家消息，再编译上下文、再比较 `contextWindow`。
- 修正：`_prepare` 只**构造**消息对象（`story_session.dart:690-704`），预算校验在 `:751-758`，
  全部检查通过后才 `db.write(insert)`（`:760-765`），随后才写审计（`:767-778`）。
- 教训：**所有会失败的检查都要排在副作用之前**；「构造」与「落库」分开写，才能自由决定顺序。

### 13.13 全新安装后第一次启动就崩溃（P0）

- 现象：卸载重装或首次安装后，应用停在启动闪屏；日志只有一条
  `AppException(storage): cannot open database ... unable to open database file`（`SQLITE_CANTOPEN`）。
- 根因：`AppDatabase.open` 用的是 `sql.OpenMode.readWrite`（`database.dart:39-41` 的 `mode:` 参数），
  这个模式**不创建**不存在的文件；全新安装时 `/data/user/0/com.aster.aster/files/aster.db` 还不存在，
  于是打开即失败。真机首次安装才会触发，开发机上库文件早就存在，所以测试与手测都没暴露。
- 修正：改成 `sql.OpenMode.readWriteCreate`（只读路径仍用 `readOnly`），并补一条回归用例
  「`AppDatabase.open` 到不存在的文件路径能建库建表」（`test/text_and_ids_test.dart`，0.1.0 末期的
  125 → 153 用例增量之一）。
- 教训：**「文件不存在」是真实的首次运行状态，不是边界情况**；任何对持久化路径的打开方式都要用
  「创建」语义，并在测试里用临时目录模拟全新安装。

### 13.14 新增文风种子时首启崩溃：DAO 把 `created_at` 绑成了 NULL（P0）

- 现象：加入两套内置文风后，全新安装第一次启动直接崩在 seed 阶段，
  `SqliteException(1299): NOT NULL constraint failed: style_profiles.created_at`。
- 根因：`StyleDao.upsert`（`misc_dao.dart:12`）与 `RegexDao.upsert`（`:67`）的 INSERT 列清单里有
  `created_at`，但绑参用的是领域对象 `toRow()` 的结果——而 `toRow()` 刻意不带时间戳（写时由 DAO 决定）。
  于是多出来的一列被绑成 `NULL`，撞上 `created_at INTEGER NOT NULL`。此前没有种子会写这两种表，
  所以第一次真正写入就暴露了。
- 修正：两个 `upsert` 自己提供时间戳——`msOf(at ?? DateTime.now())`（`:39`、`:87`），
  并把「`toRow()` 不带时间戳」的原因写在注释里（`:36-38`、`:86`）。
- 教训：**「行映射」和「写入参数」是两份契约，不能靠位置对齐**；只要 INSERT 里出现表级默认列，
  就必须由写入方显式给出，且这类路径要有「从空库跑一遍 seed」的测试。由
  `test/style_and_regex_dao_test.dart`（8 例）锁住。

### 13.15 流式过程中分段标签泄漏给读者

- 现象：落库正文是干净的，但边生成边显示时，读者会看到 `<seg kind="dialogue" speaker="林合">` 这样的机器语法。
- 根因：`StreamSanitizer`（`narrative_segments.dart:451-479`）只裁 ```state 围栏与 `<think>` 段，
  没有处理分段标签；而 `sanitizeProse`（`:400`）**刻意保留**标签——它是解析器的输入，删掉就等于丢结构。
  两个函数职责不同，却共用了同一个「清洗」心智模型，于是漏了一路。
- 修正：新增 `_stripSegTags`（`:418`），**只接在 `StreamSanitizer` 的两条出口上**——
  `_visible()`（`:483-484`）与 `flush()`（`:494`），每次吐字前把标签裁掉；`sanitizeProse` 保持原样。
  即「对外可见文本」与「供解析文本」从此是两个不同的裁剪策略。
- 证据：`test/e2e_smoke_test.dart:391` 断言所有 deltas 不含 `<seg`，同时落库 `segments.length == 2`
  （旁白 + 台词）——流式干净与结构化落库同时成立。
- 教训：**同一条链路上的两个消费者（人看 / 机器解析）需要各自的输出契约**，不要用一个「清洗函数」
  同时满足两者；这类缺陷机制级测试看不见，必须把链路接起来才暴露。

### 13.16 按块编辑改了正文，却不留修订记录

- 现象：用按块编辑器改写一段之后，界面显示「已修改」，但 `messages.revisions()` 为空——改了什么、
  改之前是什么，事后都无从还原。
- 根因：`StorySession.updateActiveSwipe`（`story_session.dart:715-748`）直接调 `setActiveSwipe(... edited: true)`，
  没有写 `message_revisions`；而这个方法同时服务「切换候选」与「人工改写」两种语义，前者本不需要修订，
  于是后者被顺手漏掉。`edited` 标记成了「有 flag、没内容」。
- 修正：在同一个 `db.write()` 事务里，`content != message.content` 时先写一条
  `MessageRevision(content: 旧正文, reason: 'segment edit', editedBy: RevisionAuthor.user)`（`:726-737`），
  再更新当前槽（`:738-745`）；只有真正改动才留痕，纯切换候选不会产生噪声记录。
- 证据：`test/e2e_smoke_test.dart:437` 断言恰好 1 条修订、`reason == 'segment edit'`、
  `editedBy == RevisionAuthor.user`、`content` 与编辑前正文逐字节相等。
- 教训：**一个方法服务两种语义时，最容易被牺牲的是「另一条语义才需要的副作用」**；改名/拆分方法
  （这里可拆成 `switchSwipe` 与 `editActiveSegment`）比在注释里解释更可靠。
上述十六条现在都有测试或冒烟覆盖：路径问题由 `patch_engine_test.dart` 的 parse/apply 用例保护，
撤销由 `undo_turn_test.dart` 与 `tool/turn_smoke.dart` 的 undo 段保护，玩家输入由
`context_compiler_test.dart` 的「玩家输入永不裁剪/顺序」用例保护，定长列表由 append 用例保护，
搜索语义由 `search_and_window_test.dart` 的短词/长词/多词/通配符用例保护；
13.7–13.10 与 13.12 由新增的回归锁覆盖：`test/session_regression_test.dart` 四条（出图后撤销不误删留档、
confirm 真挂起、预算超限不留消息、插图走正规提交）+ `authorization_matrix_test.dart` 的脱敏用例（含 userinfo 与
非默认端口两条）；13.11 靠 `turn_cas_test.dart` 的事务性用例与代码注释约束；
13.13 由「打开不存在的临时路径必须建库建表」用例保护；13.14 由 `style_and_regex_dao_test.dart`
的「空库 → 写入文风/正则 → 读回 `created_at` 非空」用例保护；13.15 与 13.16 由
`test/e2e_smoke_test.dart` 的同一条端到端用例同时保护（流式不含 `<seg` 且落库 `segments.length == 2`；
按块编辑恰好留下一条 `segment edit` 修订）；
打包链路（13.5）由 `flutter build apk` 两条通道的退出码 0 与产物本身证明（没有自动化测试）。

0.2.0 的新机制（第 14–22 节）大多是**新增能力**而非「修既有缺陷」，不在上面十六条里；但这轮确实
多了两条只有「链路接通」才暴露的问题（13.15、13.16），它们是 0.2.0 的产物。另外 §13.6 的搜索短词问题
也在 0.2.0 的搜索面板里第一次以 UI 形式暴露（此前只有 DAO 层）。

## 14. Schema v2 与迁移策略

第 7 节列的是表；这一节讲**怎么从 v1 走到 v2 而不丢一个字节**。

### 14.1 迁移的机制

- 版本号：`kSchemaVersion = 2`（`schema.dart:13`），`kMigrations`（`:23-508`）是有序列表。
- 执行：`AppDatabase.migrate()`（`database.dart:67-86`）读 `PRAGMA user_version`，逐条执行**大于**当前版本的
  `Migration`，每条都包在 `write()` 里——即 `BEGIN IMMEDIATE` → 执行 → `COMMIT`，失败整条回滚
  （`database.dart:168-206`）。因此「迁移 2 跑到一半崩了」的结果是 `user_version` 仍是 1、没有半成品列。
- 收尾：迁移完调用 `_ensureFts()`（`:94-147`），分词器不可用就降级，最差把 FTS 关掉（见第 9 节）。

### 14.2 v2 只做加法

`Migration(2, 'segments_swipes_presets')`（`schema.dart:458-508`）里每一条语句都是 `ALTER TABLE ... ADD COLUMN`
或 `CREATE TABLE / CREATE INDEX`，注释（`:454-457`）把这条约定写死了：**v1 库保留全部行**。

| 变更 | 内容 | 行号 |
| --- | --- | --- |
| `messages` | `segments TEXT DEFAULT '[]'`、`active_swipe_index INTEGER DEFAULT 0`、`reasoning TEXT DEFAULT ''` | `:460-462` |
| `characters` | `speech_examples TEXT`、`theme_color INTEGER` | `:464-465` |
| `lore_entries` | `secondary_keys`、`probability DEFAULT 100`、`position DEFAULT 'after'`、`depth DEFAULT 4`、`recursive DEFAULT 1` | `:467-471` |
| 新表 `message_swipes` | 11 列 + 唯一索引 `idx_swipes_slot (message_id, swipe_index)` + 普通索引 `idx_swipes_message` | `:474-488` |
| 新表 `presets` | 12 列（`blocks` / `prefill` / `authors_note(_depth)` / `enabled` / `is_default`）+ 索引 | `:492-507` |

为什么是加法：

1. **旧数据不能重写**。`ALTER TABLE ADD COLUMN` 在 SQLite 里只会改 schema 与行头（默认值按需展开），
   不需要把 5 万条消息复制一遍；这决定了升级是「秒级」还是「几十秒带崩溃风险」。
2. **新列全都有默认值**。`segments` 默认 `'[]'`、`active_swipe_index` 默认 0、`probability` 默认 100、
   `recursive` 默认 1——老行读出来就是「没有分段、停在第一个候选、必定命中、递归开」。语义上恰好是
   0.1.0 的行为，不需要回填脚本。
3. **新表先在空表上建唯一索引**。`idx_swipes_slot` 若建在已有数据的表上会触发全表检查；放在新表上
   则是 O(1)。

### 14.3 这条路径被测试钉住

`test/schema_migration_v2_test.dart`（4 条）刻意**不调用 `AppDatabase.open` 建库**，而是先用 v1 的语句
手写建表、插旧行，再让 `open` 触发迁移：

- `:63`：v1 行保留（消息正文、状态快照、角色卡都还在）；
- `:106`：新表可读写（插入 swipe、读回顺序）；
- `:144`：重复 `migrate()` 幂等（第二次不报错、不重复加列）；
- `:162`：迁移后 FTS 仍能搜到中文（触发器与 `rebuild` 没有被 schema 变更打坏）。

风险与边界：SQLite 不支持「ADD COLUMN 带 NOT NULL 且无默认值」，所以 v2 的新列要么可空要么带默认值；
未来加约束只能走「建新表 → 复制 → 改名」，届时需要单独一条 migration 与对应的迁移测试。

## 15. 结构化叙述：标签优先，启发式兜底

0.1.0 的回复是**一整块正文**，播放页只能按段落渲染。0.2.0 把它拆成 `NarrativeSegment` 列表，
好处有三：AVG 阅读面能把旁白与台词分别排版、台词能挂说话人与情绪、按块编辑只改一块。

### 15.1 两级解析

`SegmentParser.parse()`（`lib/core/domain/narrative_segments.dart:209`）按顺序尝试：

1. **显式标签**（`_parseTags` `:228`）。契约写在 `kSegmentTagInstruction`（`:163-166`）：

   ```
   <seg kind="narration">雨敲在铁皮棚上。</seg>
   <seg kind="dialogue" speaker="林合" emotion="冷淡">「你迟到了。」</seg>
   ```

   解析器**刻意宽松**：属性可单/双引号或裸写（`_attr` `:157-159`）、`kind` 可省（有 `speaker` 即视为台词）、
   流被打断时最后一段可以没有闭合标签（`:272-280`）。
2. **启发式**（`_heuristic` `:294`）。按 `名字：台词` 或段落里的引号切分（`_attribution` `:320`），
   其余整段算旁白。防误判是这条路径的核心：`时间：1927年`、`地点：码头` 这类「键：值」不能用名字判定，
   所以 `_looksLikeName()`（`:368`）限制了长度与字符集，并对照已知角色名。
3. 都失败时整段作为一条 narration，`SegmentParseResult.structured`（`:168-185`）为 false——调用方可据此
   决定是否在 UI 上退回「纯段落」。

### 15.2 两个清洗层，用途不同

| 函数 | 作用 | 位置 |
| --- | --- | --- |
| `sanitizeProse()` | 落库/展示前把 ```state 围栏、`<seg>` 标签、半截标记整段剥掉 | `narrative_segments.dart:398-405` |
| `StreamSanitizer` | 流式过程中**增量**屏蔽，且不吐出半个围栏 | `:451-479` |

`StreamSanitizer.push()`（`:461`）的难点是边界：缓冲区末尾若是 ``` 的前缀、`<seg` 的前缀或 `<think>` 的一部分，
就先扣住不发（`_trimPartialMarker` `:427-447`），等下一个 chunk 到了再判断。`flush()`（`:467`）在流结束时
把扣押部分做最后判定后吐出。

两条路径**同源**：流式显示用 `StreamSanitizer`，落库用 `sanitizeProse` + `SegmentParser`，
两者共享同一组标记常量（`_dropFences` `:407`、`_dropTagPair` `:416`），所以「屏幕上看到的」与「存下来的」
不会出现「流式干净、落库带围栏」这类分叉。

### 15.3 落到数据库

`messages` 表同时存 `content`（纯文本，供 FTS 与旧 UI）与 `segments`（JSON，供 AVG 与按块编辑），
`reasoning` 单独一列（思考链折叠用）。写入口是 `_commitReply()`（`story_session.dart:453`）：
`sanitizeProse`（`:467`）→ `SegmentParser.parse` → 两条一起写。`Message.segments` / `activeSwipeIndex` /
`reasoning` 的读写见 `message.dart:166-168` / `:189-191`。

## 16. Swipe：正文与状态必须一起动

一次回复可能有多个候选。0.2.0 的实现要点不是「能翻页」，而是**翻页时状态跟着回滚**——否则下一次
生成的提示词里会出现「旧状态 + 新正文」的混合物。

### 16.1 数据形状

- `message_swipes`（`schema.dart:474-488`）：`(message_id, swipe_index)` 唯一，每行带自己的 `content` /
  `segments` / `reasoning` / `state_patch_id` / `state_snapshot_id` / `turn_id`。
- `messages.active_swipe_index`：当前显示第几个候选（`Message.activeSwipeIndex` `message.dart:52`）。
- 第一条候选不是「另存」，而是提交本身：`_recordFirstSwipe()`（`story_session.dart:607`）在首次提交时
  把正文登记为槽 0，所以任何消息都有且只有一个可回退的基准。

### 16.2 切换：一个事务、一次 CAS、一条快照

`StorySession.swipeTo()`（`story_session.dart:655-709`）的顺序是刻意的：

1. 守卫（`:657-666`）：目标槽必须存在、与当前槽不同、消息未被删除——否则直接返回（no-op 也算成功）。
2. CAS 推进分支版本：`UPDATE branches SET head_version = head_version + 1 ... WHERE id = ? AND head_version = ?`
   （`:676-695`），`updatedRows != 1` 即版本冲突。
3. 写一条 `reason: 'swipe'` 的快照，`revision` 取目标候选隐含的状态版本。
4. `MessagesDao.setActiveSwipe()`（`messages_dao.dart:146-156`）**一条 UPDATE** 同时改
   `active_swipe_index` / `content` / `segments` / `reasoning` / `edited`——不允许多条语句改同一行。
5. `memory.invalidateRange()`（`:705`）把该消息之后的派生数据标脏（第 6 章）。

为什么 CAS 与快照必须在**同一个** `write()` 里：中途崩溃若只更新了分支版本而没有快照，下一次 `states.latest()`
会拿旧状态配新正文；只写快照没更新版本，则版本号不能作为并发令牌使用。

### 16.3 重新生成：候选不自动激活

`regenerateSwipe()`（`:745-909`）产出的是**候选**，不是当前回复：

- 上下文取「该消息之前」的转录（`:763-772`），编译（`:788-811`）、预算（`:813-820`）、审计（`:821-830`）
  都走与正常回合相同的代码；
- `stream: false`（`:840`）——候选不需要边生成边显示；
- 补丁按同一套引擎校验（`:855-872`），但不落成当前状态；
- 候选快照写成 `reason: 'swipe-candidate'` 且 **`version` 恒为 0**（`:876-891`），所以 `states.latest()`
  （`state_dao.dart:21` 的 `ORDER BY version DESC LIMIT 1`）永远不会选中它——这是「候选状态不污染当前状态」
  的实现手段，也解释了第 7.2 节那条 `?` 边。
- 用户 swipe 过去时，`swipeTo` 才把候选的状态版本写成分支当前状态。

### 16.4 按块编辑

`updateActiveSwipe()`（`:715-733`）改的是**当前槽**：同时更新 `content`（由各块拼回）、`segments`、
`reasoning`，并写 `message_revisions`。拼回纯文本与重新解析都走第 15 节的同一组函数，因此「按块编辑过」
与「模型直接输出」在数据形状上没有区别；`invalidateRange`（`:731`）在写完后执行。

## 17. 编译器 v2：槽位顺序与静态前缀

0.1.0 的编译器把「角色定义 + 状态 + 记忆」压成若干 system 消息，逐轮拼接。v2 改成：

```
[ 单一静态 system 前缀 ]  ← 逐字稳定，利于 prompt caching
[ user / assistant 转录 ]  ← 一条消息一条，保持原始角色
[ 可选：当轮 OOC 导演纸条 ]  ← 最后一条 system，不入库
```

### 17.1 十个 section，十一个槽位

`ContextSection`（`context_compiler.dart:25-44`）仍是**预算分组**；`_Slot`（`:52-64`）是**垂直顺序**，
两者刻意分开——世界书条目有「注入位置」，它要插进两个 section 之间，但不能因此变成另一个 section。

| 槽 | 常量 | 谁填 | 说明 |
| --- | --- | --- | --- |
| 1 | `guardrails` | `_guardrails` `:857` | 行为底线、视角规则、禁用词 |
| 2 | `outputContract` | `_outputContract` `:878` | `<seg>` 契约 + ```state 补丁契约 |
| 3 | `styleGuide` | `buildStyleGuide` `:976` | 文风（单一渲染权威，见 2.4） |
| 4 | `worldFacts` | `_worldFacts` `:894` | 世界观 / 前提 / 设定 / 规则 / 角色卡 |
| 5 | `loreBeforeChar` | `_loreBlocks` `:793` | `before_char` 条目 |
| 6 | `stateSnapshot` | `_stateSnapshot` `:929` | 状态按四组渲染（`state_view.dart:130-153`） |
| 7 | `loreAfterChar` | 同上 | `after_char` 条目 |
| 8 | `narrative` | `_memoryBlocks` `:841` | 记忆摘要与线索 |
| 9 | `loreBeforeNote` | 同上 | `before_authors_note` |
| 10 | `authorNote` | 预设 | `authors_note` + `depth` |
| 11 | `loreAfterNote` | 同上 | `after_authors_note` |

`at_depth` 条目不走槽位，由 `_insertAtDepth()`（`:593`）直接插进转录的第 N 条之前（N 从末尾数）。

### 17.2 为什么必须「一条静态前缀」

Prompt caching 的命中条件是**前缀逐字节相同**。v1 每轮把角色名、状态、时间戳混进同一条 system，前缀
必然变；v2 把它们拆开：时间只出现在 `{{time}}` / `{{date}}` 宏里，而宏上下文在生成前缀时用
`withTime: false`（`:324-327`）构造，于是「同一回合重试」「预览与实际发送」拿到的是同一份前缀。
`context_compiler_v2_test.dart:266` 专门锁这条：换一个时钟，前缀不变。

### 17.3 宏

`{{char}}` / `{{user}}` / `{{time}}` / `{{date}}` / `{{world}}` 由 `applyMacros()`（`lib/core/context/macros.dart:86`）
单遍替换，未识别的宏原样保留（`:19` 的 `_macroPattern`，`:59` 的 `resolve` 大小写不敏感）。单遍是为了让
「替换结果里再出现宏」不会被二次展开——避免角色名恰好是 `{{user}}` 时的自引用。

### 17.4 OOC 导演纸条

`context_compiler.dart:23` 的注释解释了 `ooc` 为什么在优先级表底部却「先占钱」：纸条虽然最后才出场
（`:540-543` 追加为最后一条 system，前缀 `【OOC】`），但它一旦存在就必须完整发出，因此预算在
`:348-366` 就先扣除。纸条**不入库**——它只影响当轮。

## 18. 世界书 v2：位置、掷点与递归

### 18.1 五个位置 → 五个落点

位置词表沿用酒馆（`memory.dart:148-153`）：`before_char` / `after_char` / `before_authors_note` /
`after_authors_note` / `at_depth`。`scanLore()`（`lorebook.dart:103-202`）把它们分桶
（`:161-180`），未知位置**不丢弃**，落到 `after_char` 并在 `notes` 里记一条（`:174-178`）——
导入别人的世界书时，位置拼错是常态，丢条目比放错位置更糟。

### 18.2 命中规则

- 禁用的条目永不入选；
- `constant` 条目**必中**，忽略关键词与概率（`:93-94`）——「常开」对稳定前缀必须是无条件的；
- 否则要求至少一个 `keys` 命中；`secondary_keys` 非空时还要再命中一个（AND，`:96`）；
- 没有主键的条目不会靠关键词命中；
- `probability < 100` 时用 `loreProbabilityRoll()`（`:79-87`）掷点。

### 18.3 掷点为什么必须确定性

`loreProbabilityRoll` 用 FNV-1a 对 `'${seedSeq ?? 0}|$id'` 取模 100（`:79-87`）。seed 是**下一轮的 seq**
（`ContextCompiler._seedSeq` `:835-839`），因此：

- 同一回合重复编译（预览、重试、测试）得到同一结果；
- 不同回合结果会变（seq 变了），概率语义仍然成立。

如果换成 `Random()`，「预览里没有、发送时突然出现」会变成不可复现的 bug；现在它是可测试的
（`lorebook_v2_test.dart:156/168/179/201` 锁四组边界）。

### 18.4 递归与扫描深度

`scanLore` 的 `maxDepth` 默认 3（`:108`），`scanDepth` 默认 4（`:107`）：

- 递归只由 `recursive` 条目扩大扫描文本（`:141-143`），且**同一条目永不被选中两次**（`selectedIds`）；
- 某一轮没有新增条目就停止（`:145`）；新增的条目都不带正文时也停止（`:149`）——避免空转消耗轮次；
- 选择结果按 `priority` 降序、再按标题、再按 id 稳定排序（`:204-205`），保证同文本条目不会在轮次间换位。

## 19. 多协议适配

### 19.1 四种接口，一处分派

`ProviderKind { openAiCompatible, comfyUi, anthropic, gemini }`（`lib/core/domain/provider.dart:5-17`），
`ProviderKindDefaults.defaultBaseUrl`（`:19-29`）给出默认端点（Anthropic `https://api.anthropic.com/v1`、
Gemini `https://generativelanguage.googleapis.com/v1beta`）。分派只有一处：
`AppRuntime.textAdapter()`（`app_runtime.dart:192-201`）的 `switch (profile.kind)`——
anthropic → `AnthropicAdapter`，gemini → `GeminiAdapter`，openAiCompatible / comfyUi → `OpenAiCompatibleAdapter`。
`requireTextProvider()`（`:222` 起）在选择时跳过 comfyUi（它不是文字接口）。

### 19.2 三个协议在哪些地方不同

| 关注点 | OpenAI 兼容 | Anthropic | Gemini |
| --- | --- | --- | --- |
| 鉴权 | `Authorization: Bearer` | `x-api-key` + `anthropic-version`（`anthropic.dart:81-86`） | `x-goog-api-key`（`gemini.dart:97`） |
| system | messages 里的 system 角色 | 顶层 `system` 字段 + `cache_control`（`:97`、`:119`） | `systemInstruction`（`gemini.dart:147`） |
| 流式 | SSE `data:` | SSE `event:` + `data:`（`AnthropicStreamParser:420`） | `streamGenerateContent?alt=sse`（`:85`） |
| 续写 | 不特殊处理 | 转录以 assistant 结尾时用 prefill（`:119-127`），并以 user 补齐首条（`:134`） | 不特殊处理 |
| 思考链 | 无 | `thinking_delta` → `reasoningDelta` | 同左（解析器在 `:434`） |
| 缓存用量 | 无 | `cache_read_input_tokens` → `cachedTokens` | 无 |

### 19.3 请求与 usage 的公共形状

采样参数在 `GenerationRequest`（`text_generation.dart:13-`）里是**可空**的：`frequencyPenalty` /
`presencePenalty` / `minP` / `reasoningEffort`（`:45-52`）。适配器只在非 null 时写入 body——
`anthropic_gemini_test.dart:368` 锁的就是「四个字段都为空时请求体里不出现这些键」，
避免某些兼容端点对未知字段直接 400。

回包侧同理：`GenerationChunk.reasoningDelta`（`:114`）默认空串，`TokenUsage.cachedTokens`（`:136`）
默认 0。UI 只在非空时渲染折叠的思考链，审计只在非 0 时展示缓存命中。

## 20. 酒馆资产导入：容错优先

导入的目标是「别人的卡能跑起来」，因此每一步的选择都是**能救则救，救不了降级并记 warning**。

### 20.1 PNG 角色卡

流程在 `lib/core/tavern/png_chunks.dart`：

1. `hasPngSignature()`（`:37`）先验 8 字节签名；
2. `parsePngChunks()`（`:49`）逐块走（`_walk` `:117`），每块校验 CRC（`pngCrc32` `:106`）——
   CRC 不对的块**跳过而不是整体失败**；
3. `readPngTextChunks()`（`:61`）取出 `tEXt` / `iTXt`（`zTXt` 不支持，遇到就跳过）；
4. `extractCharaPayload()`（`:81`）优先 `chara`、其次 `ccv3`，Base64 解码成 UTF-8 JSON（`:97`）。

`character_card.dart` 再把它解释为 V1（扁平）/ V2（`spec: 'chara_card_v2'` + `data`）/ V3 三种形状，
`parseCharacterCardPng()`（`:161-166`）是入口；形状不认识就抛 `TavernParseException`（`:80`），
由导入向导显示原因而不是白屏。

### 20.2 世界书

`world_info.dart` 处理两代格式：`parseLoreEntries()`（`:165`）接受 `entries` 为 map（酒馆原生，键是序号）
或 list；位置字符串按 `:12-16` 的五个常量归一，legacy 的 `position: 0..4` 按 `:18-36` 映射回字符串。
`secondary_keys`、`probability`、`depth`、`recursive` 缺省时分别取 空 / 100 / 4 / true——
与 v2 列的默认值一致，所以「导入 → 直接能跑」不需要用户补参数。

导出走 `exportWorldInfo()`（`:105`），形状对齐酒馆，便于再导回去。

### 20.3 预设

`preset.dart` 把 `prompts` 数组按 `prompt_order` 重排（`_applyPromptOrder` `:169-209`），
`enabled` 为假的块不参与；`exportPresetJson()`（`:134`）逆向写回。当前**只读**：
可以导入、启停、删除、导出，没有块级编辑（见第 12 节）。

### 20.4 示例对话

`splitSpeechExamples()`（`character_card.dart:177`）按 `<START>` 切分，去掉行首 `{{char}}:` / `{{user}}:`
标记，最多 8 段、每段截到 400 字——写进 `characters.speech_examples`，供文风与示例块使用。

## 21. 新手路径与专家面板

### 21.1 默认能直接说话

装好一个文字接口、打开开关，就能开始对话：`chat` 类别在「接口已启用」时走隐式允许（第 5.1 节）。
敏感类别仍然要显式打开，并且每次外发都有审计——「免门槛」只针对最低敏感度的那一类。

### 21.2 授权矩阵收进「高级隐私（专家）」

`settings_page.dart:115` 起是折叠区：strict 开关（`:118-123`）、故事选择器、类别开关
（`:132-159`）。默认收起意味着新手不需要理解矩阵，而需要控制的用户在同一个页面里能找到全部开关。
`vision` 列被过滤（`:143`），原因见第 12 节。

### 21.3 专家面板

入口 `openExpertsHome()`（`lib/features/experts/experts_home_page.dart:20`），从播放页菜单进
（`play_page.dart:514`）：

| 面板 | 入口 | 能做什么 |
| --- | --- | --- |
| 记忆编辑 | `openMemoryEditor`（`memory_editor_page.dart:22`） | 手动触发总结、置顶、标脏、删除 |
| 叙事线程 | `openThreadsEditor`（`threads_editor_page.dart:20`） | 编辑线索/节拍，标记完结 |
| Persona | `openPersonaManager`（`persona_manager_page.dart:19`） | 多身份管理 |
| 正则管道 | `openRegexEditor`（`regex_editor_page.dart:25`） | input / output / display 三阶段规则 |

这些面板直接写 DAO，不经过对话管线——它们是「修数据」的工具，因此不受预算与授权的约束
（但也因此不会触发审计：它们不发送任何数据）。

## 22. 卷轴阅读面（AVG）

### 22.1 两种渲染模式

`StorySettings.scrollAvg`（`story.dart:40`）记录当前模式；播放页可在 AVG 与气泡之间切换
（`play_page.dart:251` / `:312`）。AVG 模式下每条消息由 `AvgMessageView`（`avg_reader.dart:52`）渲染：
旁白按书页排版，台词走 `DialogueCard`（`:155`）——角色色竖线 + 头像 + 主题色背景。

### 22.2 排版是由读者调的

`ReadingStyle`（`avg_reader.dart:16-29`）把三个设置值 clamp 到可用区间：`fontScale` 0.8–1.6、
`lineHeight` 1.4–2.6、`paragraphSpacing` 0.0–2.0（`:21-23`）。设置里改的是
`narrationFontScale` / `narrationLineHeight` / `narrationParagraphSpacing`（`story.dart:41-43`），
阅读面只读、不写。

### 22.3 与回合交互有关的三个部件

- `SwipeBar`（`swipe_bar.dart:7-29`）：显示 `2 / 3` 与左右箭头，回调 `StorySession.swipeTo` / `regenerateSwipe`。
- `PresenceBar`（`presence_bar.dart:10-26`）：展示在场角色，点名字把 `@名字` 插入输入框（点名加权重由
  群聊调度消费，第 12 节）。
- `QuickSymbolsBar`（`quick_symbols_bar.dart:29-39`）：成对符号（「」、（）等，`_QuickPair:84`）插入时
  自动配对并把光标放中间，避免手机上先打左括号再找右括号。

### 22.4 按块编辑

长按一条消息 → 「编辑这一块」→ `showSegmentEditor()`（`segment_editor_sheet.dart:22`），
弹出单块的文本与说话人；保存返回 `SegmentEditResult`（`:10`），由 `updateActiveSwipe` 写回
（第 16.4 节）。这与「编辑整条消息」（`editMessage`，写 `message_revisions`）是两条不同入口：
按块编辑改的是候选内容，整条编辑改的是已提交正文。

### 22.5 流式与 OOC

生成中由 `_StreamingBubble`（`play_page.dart:1251`）显示增量文本，数据源经过 `StreamSanitizer`（第 15.2 节），
所以围栏与 `<seg>` 标签不会漏出来。输入框允许带一条 OOC 纸条（`play_page.dart:1406-1458`），
`send(directorNote:)` 把它交给编译器，只注入当轮（第 17.4 节）。

## 23. 术语表

| 术语 | 含义 |
| --- | --- |
| 承重线 | 一旦改坏就会导致数据错误或隐私泄露的核心链路（本文四章） |
| 快照 / snapshot | 某一版本的世界状态 JSON，`state_snapshots` 一行 |
| 补丁 / patch | 对状态的一组路径操作，需经 `PatchEngine` 校验 |
| 提案 / proposal | 未应用的补丁记录（`applyPatch:false` 或等待确认） |
| 幂等账本 / request_ledger | 以 `request_id` 为主键的提交记录，用于重放与冲突检测 |
| CAS | compare-and-swap，此处指单条带 `WHERE head_version = ?` 的 UPDATE |
| 标脏 / stale | 派生数据已过期，不应再被召回或展示 |
| trace | 上下文编译的逐块决策记录 |
| section / 槽位 | section 是预算分组（`ContextSection`），槽位是垂直顺序（`_Slot`），两者刻意分离 |
| 静态前缀 | 逐字稳定、可被 prompt caching 命中的那段 system 文本 |
| 分段 / segment | 一次回复里的一段旁白或台词（`NarrativeSegment`），带说话人与情绪 |
| 结构化解析 | 优先读 `<seg>` 标签、失败后用 `名字：台词` 推断的降级解析 |
| swipe / 候选 | 同一条消息的多个回复版本，存在 `message_swipes`，切换时状态一起回滚 |
| 候选快照 | `reason: 'swipe-candidate'`、`version` 恒 0 的快照，不参与 `latest()` |
| 导演纸条 / OOC | 只影响当轮、不入库的一条 system 提示 |
| 预设 / preset | 酒馆的 prompt 块集合，导入后只读（可启停/删除/导出） |
| 掷点 / roll | 世界书概率命中：按 FNV-1a(seedSeq\|id) mod 100 的确定性判定 |
| 宏 / macro | `{{char}}` 一类占位符，单遍替换、未知者原样保留 |

## 23. 0.3.0 扩展：共享记忆、统一资源、插件与绘图任务

本节只记录 0.3.0 相对前文的增量；前 22 节仍是理解核心架构的入口。

### 23.1 schema v3 的四条数据线

| 表 / 列 | 用途 | 关键约束 |
| --- | --- | --- |
| `memory_records.scope`、`owner_character_id`、`source_story_id`、`source_branch_id`、`status`、`conflict_key`、`content_hash` | 故事私有 vs 角色共享；来源追踪；待确认/冲突 | `story_id` 改为可空；共享行 `scope='character'`，`source_story_id` 用 `ON DELETE SET NULL`；`(owner_character_id, content_hash)` 唯一（部分索引）；共享记录不随来源故事级联删除 |
| `characters.identity_id` + `character_links` | 只有用户显式关联的角色才共享全局身份；同名不自动合并 | 关联时把旧 `owner_character_id` 迁移到身份键（`UPDATE OR IGNORE`） |
| `images` 新列 + `art_refs` | 统一图库：哈希、MIME、宽高、字节数、来源、世界/角色分类、模式、参考资源、标签、缺失标记；封面/头像/背景/参考图引用 | 复用旧 `images` 表，不再建第二套图库；`art_refs(kind, owner_id)` 唯一；删除故事只把图片改为未归档并清引用 |
| `plugins` / `plugin_kv` / `plugin_logs`、`image_tasks`、`story_memory_prefs`、`memory_exclusions` | 插件注册与私有存储、可恢复绘图任务、每故事继承开关、单条排除 | 插件日志与 KV 有硬上限；任务状态显式，重启把未完成标为 `interrupted` |

迁移是「重建记忆表 + 加法列」：旧行复制到新表，`scope='story'`、`source_story_id=story_id`，
图片按来源故事回填 `world_id`，无法确定的进入未分类。v1/v2 库都已由测试验证可升级且幂等。

### 23.2 记忆装配顺序

`ContextCompiler` 新增 `CompileRequest.sharedMemories`：共享角色记忆作为 `narrative` 段的一部分，
排在故事记忆之前（`order 0..` vs `10..`），trace 来源为 `mem.shared.<layer>`；两者都受同一 token
预算、过期标记和角色认知边界约束。`MemoryService.sharedRecall` 负责按本故事继承开关、排除表、
冲突状态和说话者过滤。

分支/撤销/编辑只会把共享记忆标为 `pending`（并在 UI 显示来源与影响故事数），不会回滚内容；
冲突记录不进入提示词，用户在角色卡或记忆面板显式选择保留版本后才回到 `active`。

### 23.3 绘图请求与任务

`ImageRequest`（mode / 正负提示词 / 尺寸 / 种子 / 强度 / 参考资源 / refAssetIds）取代位置参数。
`ImageAdapter.generateRequest` 的默认实现拒绝参考模式，绝不静默退回文生图；ComfyUI 是当前唯一
真正实现上传 `LoadImage` + `denoise` 的适配器。远程适配器按 `ProviderCapabilities` 声明能力，
UI 只展示声明为可用的模式与参数，并在预览页标注“不会发送”的负面提示词/种子/尺寸。

`ImageTaskService` 的提交顺序：校验故事/分支/接口/能力 → 复核 `imagePrompt`（有参考图再加
`imageInput`）→ 审计 → 流式生成（可取消，迟到结果丢弃）→ 临时文件 + 头部校验 → 单事务写
消息 + 资源 + 任务 → 失败补偿删除。参考图字节在服务层重新从资源库读取，调用方传入的旧字节
不会被信任。启动时 `recoverOnStartup` 标记中断并清理 `.tmp`。

### 23.4 插件边界

`.asterplugin` 只允许声明式贡献：提示词块、display 正则、世界书/主题/工作流占位、受限
`beforeCompile` / `afterReply` 钩子。宿主校验 ZIP 路径、文件数/体积、manifest、API 版本、
权限，默认停用；钩子有输入/输出上限与每插件时间预算，异常只隔离当前插件并写日志。
插件包不进入备份，恢复后不会自动安装；详细格式见 `docs/plugins.md`。

### 23.5 备份

`.astb` 容器版本不变（AES-256-GCM + PBKDF2），payload 升到 `formatVersion: 2`：新增
`sharedMemories`、`assets`（可选 base64 字节）、`imageTasks`、`pluginConfigs`、`minAppVersion`。
恢复使用 `BackupRestoreService`：全部重新分配 id，资源文件重写并重映射消息路径/封面，
共享记忆作为新角色的副本写入，插件配置只作记录不安装。旧 payload 没有新字段时按原行为恢复。
