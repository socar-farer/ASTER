# Aster 0.7.2 交接文档（RP-OS 五层升级版）

> 面向下一位维护者：先读本文件，再按需查阅 [README.md](README.md) 与 `docs/architecture.md`。
> 版本：`0.7.2+10`（`pubspec.yaml`），`kPluginAppVersion = '0.7.2'`，SQLite schema **v10**。
> 验证环境：Flutter 3.50.4 / Dart 3.14.4（Linux，无 Android SDK / JDK 真机环境）。

## 1. 交付范围与五层改动

0.7.2 在 0.7.1 源码基础上完成 RP-OS 五层改造，原则是：**模型只提议，确定性服务校验、提交、回滚；不引入平行影子状态或重型框架。**

| 层 | 完成内容 | 关键文件 |
| --- | --- | --- |
| L1 记忆与身份 | 结构化 `meta`（`memoryType/entities/relations/validFromSeq/validToSeq/confidence/evidence/sourceMessageIds/consolidatedFrom`）；时序过滤与诊断；实体/别名加权；分支感知去重；摘要反思记录；`CharacterStateResolver`；角色自动收录（`cast` 解析、校验、三档模式、持久化、撤销/swipe/编辑清理、备份恢复） | `lib/core/domain/memory.dart`、`lib/core/domain/cast_proposal.dart`、`lib/core/context/character_state.dart`、`lib/core/persistence/memory_dao.dart`、`lib/core/persistence/character_proposals_dao.dart`、`lib/core/services/memory_service.dart`、`lib/core/services/story_session.dart` |
| L2 世界状态与编排 | `ActionRegistry`（`state.patch/cast.propose/outline.report`）；`SceneSnapshot/ScenePlan/TurnPlan/SceneManager/TurnOrchestrator`；`PlayController`/`GroupChatRunner` 统一编排入口；世界大纲→故事大纲（`generateFromWorld`、`worldRef/source`、指导提示、预览/追加/替换、节点编辑与来源标记） | `lib/core/domain/action.dart`、`lib/core/services/scene_manager.dart`、`lib/core/services/turn_orchestrator.dart`、`lib/core/services/outline_service.dart`、`lib/core/domain/outline.dart`、`lib/features/play/outline_sheet.dart`、`lib/features/play/outline_editor_page.dart` |
| L3 多 Agent 叙事 | 群聊调度场景关键词/重要度/点名/久未发言；`GroupChatRunner` 单次玩家消息、失败停止、实际执行 Director 的 `allowedSpeakerIds/顺序/maxSpeakers`；可选 LLM Critic（提交后异步、写 trace、不阻塞、不阻断）；可选 LLM Director（8s 超时、确定性回退、trace 记录 `scenePlan`） | `lib/core/services/group_chat.dart`、`lib/core/services/narrative_critic.dart`、`lib/core/services/narrative_director.dart`、`lib/core/services/story_session.dart`、`lib/features/play/play_controller.dart` |
| L4 成本与延迟 | `ModelRouter` 按任务路由（prose/utilityExtract/summary/outline/critic/director/imagePrompt）；能力感知 `buildRequest`；显式 fallback（正文流式 + utility `completeWithFallback`）；`prefixHash/cacheableTokens/volatileTokens`；`cacheFriendly` 布局；派生工件精确缓存；utility 单次提取 state+cast；`ttft_ms/total_ms`；每日 token 预算；上下文降级 warning | `lib/core/services/model_router.dart`、`lib/core/context/context_compiler.dart`、`lib/core/services/story_session.dart`、`lib/core/services/memory_service.dart`、`lib/core/services/outline_service.dart`、`lib/core/services/auto_image_prompt_service.dart`、`lib/core/services/style_extractor.dart` |
| L5 前端交互 | 状态栏自主编辑（值编辑、管理器排序/固定/删除/自定义字段、JSON 配置编辑、手动路径与完整路径列表、类型化编辑、预设、角色头像/主题色/48px、分隔线）；待确认补丁/角色卡片可读化与批量处理；只读诊断面板；大纲指导与来源标记；阶段事件；消息菜单钉正史/诊断；状态浏览器直接编辑任意叶子值；双语同步 | `lib/features/play/status_bar.dart`、`lib/features/play/play_page.dart`、`lib/features/play/play_controller.dart`、`lib/features/play/turn_diagnostics_sheet.dart`、`lib/features/play/state_browser_sheet.dart`、`lib/features/play/outline_sheet.dart`、`lib/features/play/outline_editor_page.dart`、`lib/features/home/world_editor_page.dart`、`lib/features/home/character_card_page.dart`、`lib/features/import/import_wizard_page.dart`、`lib/l10n/strings.dart` |

## 2. 关键设计决策与数据流

### 2.1 回合管线

1. `PlayPage._send` → `PlayController.send`（立即设置 `TurnStage.preparing`）→ 单聊 `TurnOrchestrator.send` 或群聊 `GroupChatRunner.run`。
2. `StorySession.send`：
   - `_prepare`：授权检查、每日 token 预算、构建玩家消息、转录窗口、`_gatherMemories` 召回、`ContextCompiler.compile`、`_compileWithDegrade` 超窗降级、审计记录；
   - 流式输出经 `StreamSanitizer` 清洗，`state/outline/cast` 块与 `<think>` 不进入正文；
   - 解析 fenced blocks：主模型路径走 `ActionRegistry` 校验 `state/cast/outline`；utility 模式由 `_utilityExtract` 单次调用同时产出 `state + cast`；
   - `_commitReply`：`precheckCommit` 纯函数校验 → `TurnDao.commit` 单事务 CAS、消息、快照、补丁记录、幂等 ledger、pending 提议原子写入；
   - 提交后：大纲汇报（受 `minTurns` 门槛约束）、确定性 Critic 写入 `traceJson.critic`、`MemoryService.noteExchange` 幂等写入即时记忆、`TurnCommitted` 携带完整 `messageIds/patch/usage/estimated/timings/trace`；
   - `PlayController._afterCommit`：异步记忆滚动、建议、可选 LLM Critic、自动插图，均不阻塞正文。
3. `confirmPatch` 保留原回合 usage/estimated/timings 与 trace，避免确认状态时丢失观测数据。

### 2.2 权威状态与 Action 契约

- `PatchEngine.validate/apply` 仍是唯一状态变更入口；`precheckCommit` 保持纯函数；`TurnDao.commit` 保持单事务 CAS。
- 模型 `state` / `cast` / `outline` 输出统一视为提议，接受/拒绝原因写入 `Turn.traceJson.actions`。
- 保持既有不变式：玩家输入永不裁剪、分支 CAS、撤销与 swipe 状态同步、上下文预览与发送同源、密钥不入库、外发审计脱敏、锁定事实/证据核对、`maxOps`/`maxValueBytes` 不绕过。
- `CharacterStateResolver` 统一 `characters.<id> → <name> → <alias>` 读写；旧合法路径优先写回，新写入使用规范 ID 路径；状态快照保留真实路径。

### 2.3 记忆与身份

- `MemoryRecord` 的结构化 meta 全部存于现有 `meta_json`，旧记录缺失按默认值处理。
- `recallForTurn` 过滤 `stale/superseded/conflict/future_seq/expired`、其他分支、离场角色私有记忆；对实体/别名命中、重要度、新近度、层权重、正史/pin、confidence 综合评分，并将选中/跳过原因写入诊断。
- `byStoryHash` 支持按分支去重；`noteExchange` 按 `sourceTurnId` 幂等；摘要写入与旧记录标 stale 同事务；反思记录按内容哈希幂等。
- 角色收录：`character_proposals`（schema v10）保存 pending 提议；`off/ask/auto` 默认 `ask`；`auto` 提交后自动接受；接受时在写事务内重新检查重名/别名并核对来源消息证据；撤销删除清理 pending 提议，仅清理由被撤销回合自动创建且无任何引用的角色；分支不复制 pending 提议；备份恢复保留来源并映射角色引用。

### 2.4 世界大纲与故事大纲

- 世界大纲存 `World.extra['outlineTemplate']`；故事节点存 `outline_nodes`，新增 `world_ref` / `source`（`manual/ai/world`）。
- `OutlineService.generateFromWorld` 输出可预览节点；`generateOutline` / `generateSequel` 带入世界大纲约束；`aiSplitPlan` 保留可选 `worldRef`。
- `OutlineService.digest` 无节点仍返回空；有节点时提示服从世界大纲并展示当前/后续节点 `worldRef`。
- `ContextCompiler` 在无故事大纲但存在世界大纲时注入 `buildWorldOutlineGuide`（source `outline.world`），预算紧张整块让位；无世界大纲才走通用 `buildOutlineFreeGuide`。
- UI 支持查看世界大纲、生成预览、替换确认、追加/替换、节点编辑 `worldRef`、来源与“未关联世界大纲”标记。

### 2.5 多 Agent 与降级

- `GroupChatScheduler` 保持纯函数与确定性；`GroupChatRunner` 每拍只保存一次玩家消息；一个角色失败即停止，不无限重试。
- `NarrativeDirector` 仅在 `enableDirector` 且可用副模型/授权时调用；8 秒超时或坏 JSON 回退确定性 `ScenePlan`；`GroupChatRunner` 实际按 `ScenePlan.allowedSpeakerIds` 顺序与 `maxSpeakers` 约束发言者。
- `NarrativeCritic` 确定性检查始终运行且零模型调用；可选 LLM Critic 默认关闭，开启后在 `PlayController` 提交后异步执行并追加到 trace；诊断面板只读，不触发模型调用。
- `ModelRouter`：
  - `prose` 主模型；`utilityExtract/summary/outline/imagePrompt` 优先副模型，否则主模型；`critic/director` 无可用副模型时禁用；
  - `buildRequest` 根据 `ProviderCapabilities` 过滤不支持的采样参数；
  - 正文流式 fallback 仅在主接口失败且无任何输出、备用已配置且授权时触发，写 trace/审计；
  - `completeWithFallback` 用于 utility 提取、摘要、大纲、出图提示词、Critic、Director：每次尝试授权 + 审计真实 model/destination + 日志，主失败且备用可用时切换，不静默；
  - 派生缓存使用现有 `app_meta`：`cache.imagePrompt.<hash>`、`cache.styleExtract.<hash>`、`cache.outline.<hash>`，仅缓存确定性派生工件，不做正文语义缓存。

### 2.6 状态栏与前端编辑

- `StatusBarItem` 存于 `stories.settings` JSON，新增 `display/min/max/step/options/pinned`，旧 JSON 完全兼容。
- 状态栏只是 `StoryState` 视图：用户编辑走 `StorySession.setUserStateValue`（CAS + 快照 + user 补丁），角色路径经 `CharacterStateResolver` 解析；不写第二套状态。
- 管理器支持直接改值、上移/下移、固定/取消固定、删除、自定义字段、JSON 配置编辑、手动路径与完整路径列表、去重与 12 字段上限；预设只添加配置不写状态。
- 值编辑器支持数字/布尔/选项/列表/进度/文本/对象 JSON 校验；路径默认折叠在高级区；对象值显示摘要并校验 JSON 格式。
- 状态浏览器支持直接编辑任意状态叶子值，复用同一值编辑器；消息长按菜单支持钉为正史与查看本轮诊断。
- `TurnDiagnosticsSheet` 严格只读：显示预算/缓存前缀/耗时/usage/fallback/裁剪/记忆/世界书/补丁/校验问题/动作契约/角色提议/Critic；不调用模型。

## 3. Schema v10 与备份兼容

### 3.1 Schema v10（纯加法）

在 `lib/core/persistence/schema.dart` 追加 `Migration(10, 'proposals_outline_refs_turn_timing', ...)`：

- 新建 `character_proposals` 表与 `idx_cast_proposals_story`、`idx_cast_proposals_turn` 索引；
- `outline_nodes` 新增 `world_ref TEXT NOT NULL DEFAULT ''`、`source TEXT NOT NULL DEFAULT 'manual'`；
- `turns` 新增 `ttft_ms INTEGER NOT NULL DEFAULT 0`、`total_ms INTEGER NOT NULL DEFAULT 0`。

旧库 v9→v10 升级不丢数据；`test/schema_migration_v10_test.dart` 覆盖迁移与幂等。

### 3.2 备份格式与兼容

- 故事 bundle 保持 `formatVersion: 3`，新增导出：
  - `castProposals`（含 payload、状态、来源分支/回合/消息、角色名）；
  - `outline.nodes[].worldRef / source`；
  - 角色 `isNarrator / status / avatarPath / themeColor / identityId / sortOrder` 及完整 `extra`；
  - 世界 `status / coverPath`。
- 恢复时重建 ID、映射资源路径（角色头像/世界封面/消息图片）、兼容旧备份缺省字段；旧 v1/v2/v3 故事备份仍可恢复。
- 全量加密备份保持 `formatVersion: 2`，复用故事 bundle；插件配置不自动安装；恢复时任务历史非终态转为 `interrupted`。

## 4. 产品默认值

- 角色收录：`CharacterIntakeMode.ask`（`off/ask/auto`）；每回合最多 2 个新角色，世界活跃角色建议上限 50；
- Critic / Director：默认关闭；
- 上下文布局：`ContextLayoutMode.defaultLayout`（`cacheFriendly` 需显式开启）；
- fallback provider：默认未配置；仅在显式配置、授权且主失败时使用；
- 每日 token 预算：默认 0（不限制）；超限时在写入玩家消息前抛 `BudgetExceededException`；
- 状态栏：默认开启，默认 3 个故事字段（`scene.location/time/weather`），字段上限 12；
- 群聊：每拍默认最多 3 人，硬上限 4；
- 记忆：滚动摘要默认 `summarizeEveryTurns = 12`，召回默认 `memoryRecallLimit = 12`；`facts` 仅作为候选元数据保存，不自动写状态补丁。

## 5. 验证结果（本环境实测）

```bash
flutter analyze --no-pub
# 75 issues found，全部为既有 deprecated / style info；0 error / 0 warning

flutter test --no-pub
# 545 tests passed（62 个测试文件）
```

新增/重点测试文件：

- `test/rp_os_layer1_test.dart`：记忆 meta/时序/实体别名/知识隔离/幂等/反思、身份解析、角色提议三档模式与清理、utility 单次提取；
- `test/rp_os_layer2_test.dart`：ActionRegistry、Scene/TurnPlan/SceneManager、TurnOrchestrator、世界大纲→故事大纲、worldRef/source、trace；
- `test/rp_os_layer3_test.dart`：群聊调度/执行、Critic 确定性/可选 LLM、Director、叙事闭环与撤销回滚；
- `test/rp_os_layer4_test.dart`：ModelRouter 路由、buildRequest、fallback、timing、缓存前缀、cacheFriendly、预算降级；
- `test/rp_os_layer5_test.dart`：状态栏分组/类型化编辑/管理器改值与排序、补丁/角色卡片、诊断、大纲指导、流式清洗、阶段事件；
- `test/rp_os_cache_budget_list_test.dart`：出图/文风/大纲精确缓存、出图任务路由、每日预算、列表字段；
- `test/schema_migration_v10_test.dart`：v9→v10 迁移与幂等。

未在本环境执行：`flutter build apk`、真机安装与发布签名（需要 Android SDK / JDK / Gradle 工具链）。

## 6. 常见命令

```bash
# 依赖与验证
flutter pub get
flutter analyze --no-pub
flutter test --no-pub

# 只跑 RP-OS 相关测试
flutter test --no-pub test/rp_os_layer1_test.dart test/rp_os_layer2_test.dart \
  test/rp_os_layer3_test.dart test/rp_os_layer4_test.dart \
  test/rp_os_layer5_test.dart test/rp_os_cache_budget_list_test.dart \
  test/schema_migration_v10_test.dart

# 本地打包（需 Android SDK）
flutter build apk --debug --no-pub
flutter build apk --release --no-pub

# 查看改动
git status
git log --oneline -5
```

## 7. 主要新增/修改文件索引

新增核心文件：

- `lib/core/domain/action.dart`：ActionSpec / ActionProposal / ActionRegistry；
- `lib/core/domain/cast_proposal.dart`：CastProposalDraft / CastProposal / CastProposalParser / CastProposalValidator；
- `lib/core/context/character_state.dart`：CharacterStateResolver；
- `lib/core/persistence/character_proposals_dao.dart`：CharacterProposalDao；
- `lib/core/services/model_router.dart`：ModelTask / ModelRoute / ModelRouter（含 `completeWithFallback`）；
- `lib/core/services/narrative_critic.dart`：NarrativeCritic / CriticIssue；
- `lib/core/services/narrative_director.dart`：NarrativeDirector / ScenePlan 解析；
- `lib/core/services/scene_manager.dart`：SceneSnapshot / ScenePlan / TurnPlan / SceneManager；
- `lib/core/services/turn_orchestrator.dart`：TurnOrchestrator；
- `lib/features/play/turn_diagnostics_sheet.dart`：只读本轮诊断面板；
- `test/rp_os_layer1_test.dart`、`rp_os_layer2_test.dart`、`rp_os_layer3_test.dart`、`rp_os_layer4_test.dart`、`rp_os_layer5_test.dart`、`rp_os_cache_budget_list_test.dart`、`schema_migration_v10_test.dart`。

主要修改模块：

- 数据层：`schema.dart`、`memory_dao.dart`、`outline_dao.dart`、`turns_dao.dart`、`state_dao.dart`、`worlds_dao.dart`、`backup_service.dart`、`backup_restore_service.dart`；
- 领域/上下文：`story.dart`、`memory.dart`、`outline.dart`、`turn.dart`、`narrative_segments.dart`、`context_compiler.dart`；
- 服务层：`story_session.dart`、`memory_service.dart`、`outline_service.dart`、`group_chat.dart`、`model_router.dart`、`narrative_critic.dart`、`narrative_director.dart`、`auto_image_prompt_service.dart`、`style_extractor.dart`、`suggestions.dart`、`creation_studio.dart`；
- UI：`status_bar.dart`、`play_page.dart`、`play_controller.dart`、`turn_diagnostics_sheet.dart`、`state_browser_sheet.dart`、`outline_sheet.dart`、`outline_editor_page.dart`、`character_card_page.dart`、`world_editor_page.dart`、`import_wizard_page.dart`、`settings_page.dart`、`strings.dart`。

## 8. 已知限制与后续建议

1. **APK / 真机**：本环境无 Android SDK / JDK / Gradle，未执行 APK 构建与真机安装；发布前需配置 `android/keystore.properties`，不能依赖 debug 签名回退。
2. **可选多模态**：TTS/语音/环境音/立绘动效按要求保持可选，未引入重型依赖或云端服务。
3. **记忆 facts**：摘要 `facts` 仅保存为候选元数据，不自动转状态补丁；叙事线/离场事件自动抽取仍由既有服务与专家编辑器维护。
4. **fallback 观测**：正文 fallback 写入 `traceJson.fallback`；utility fallback 记录审计与日志，但不会写入独立 Turn trace（无对应 Turn 的辅助调用）；若后续需要更强可观测性，可在 `app_meta` 或派生记录中追加 fallback 来源。
5. **状态栏复杂值**：对象使用摘要 + JSON 编辑；超长复杂结构建议使用状态浏览器或专家编辑器；状态栏字段上限 12。
6. **历史文档**：`docs/architecture.md`（0.2.0 基线）、`docs/testing.md`、`docs/release-report.md`、`从这里开始.txt` 含历史版本数据；最新架构与验证以本文件与 `README.md` 为准。
7. **源码包**：分发源码包时已排除 `.dart_tool/`、`build/`、`.git/`、`.uploads/`、`android/local.properties`、`.flutter-plugins-dependencies` 等本机/生成物；拿到源码包后先执行 `flutter pub get`，Android 构建前按本机 SDK 路径生成 `android/local.properties`。
