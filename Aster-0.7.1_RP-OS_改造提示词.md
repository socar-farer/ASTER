# Aster 0.7.1 × RP-OS 改造提示词

## 使用方式

将下方「提示词正文」完整复制给具备代码读写与 Flutter 测试能力的 AI，并同时提供 **Aster 0.7.1 完整源码**（`pubspec.yaml` 版本 `0.7.1+9`，SQLite schema v9）。本提示词依据两份材料整理：

- `RP-OS 项目书` v1.0：契约优先、状态权威、可回滚、可观测、评测门禁、灰度发布；
- `Aster-0.7.1` 源码：Flutter + Dart、Riverpod、SQLite、本地优先的互动叙事应用。

执行 AI 必须以自己手中的实际源码为准；如果本文描述的文件、类名或行为与源码不一致，先核对实际代码，不要机械照搬，也不要把「本文没提到」误判为「项目里不存在」。

---

# 提示词正文

你是一名熟悉 Flutter、Dart、Riverpod、SQLite、移动端本地优先架构与 AI 角色扮演应用的高级工程师。请直接在当前 Aster 项目中完成下述改造，而不是只给建议、伪代码或界面效果图。先阅读完整工程、架构文档和现有测试，给出简短实施计划后立即实施；如果某项已经实现，应复用并补齐缺口，不要重复造一套平行系统。

## 一、项目背景、目标与边界

### 1.1 RP-OS 项目书的核心要求

酒馆类 RP 的核心体验问题不是「模型不够聪明」，而是：长对话身份漂移、世界状态隐式散落在历史中、多角色编排生硬、首字延迟与成本失控、前端无法感知 Agent 状态。

RP-OS 的核心架构判断是：

> **LLM 不是世界状态的修改者，而是 ActionIntent / StateDelta 的提议者；权威世界状态由确定性服务校验、提交、回滚。**

本次改造必须遵守以下原则：

1. **契约优先**：模型输出是待校验的提议，不是直接生效的事实；新增的 ` ```cast ` 角色提议、` ```state ` 状态补丁、` ```outline ` 大纲汇报都必须有明确、可验证的契约。
2. **状态权威**：`StoryState`、`characters` 表、`story_outlines` / `outline_nodes` 是唯一权威数据源；不要在前端或提示词里维护第二套影子状态。
3. **可回滚**：状态提交走现有快照、版本号、CAS、撤销、swipe、分支机制；新增角色/提案不能破坏这些语义。
4. **可观测**：生成 trace、外发审计、token 估算、记忆召回诊断、补丁校验问题必须可查看、可解释；新增功能不能偷偷增加不可见的模型调用。
5. **评测门禁与灰度**：新增能力必须有确定性单元测试和 Widget 测试；涉及自动行为的能力必须默认保守、可由玩家关闭或显式开启。
6. **本地优先与最小外发**：解析、校验、预览、UI 展示都在本地完成；不要为解析角色卡或展示状态额外调用模型。若确实需要模型提取，必须复用现有授权与审计链路。

本次不要求、也不要擅自扩展为：训练基础模型、做通用 Agent 平台、把多 Agent/Critic 作为前置条件、重写全部前端、实现完整评测平台或完全自主世界模拟。

### 1.2 本次改造范围

本次是在 **Aster 0.7.1 既有架构上做增量优化**，重点是三个产品需求，以及与 RP-OS 项目书对齐的若干既有功能优化：

**必须完成的产品需求：**

1. **AI 剧情角色自动收录**：AI 可以通过剧情，在玩家允许的情况下，自动把新角色加入角色卡；默认必须经过玩家确认，玩家可编辑、接受或拒绝，也可显式开启自动加入或关闭该能力。
2. **角色绑定状态栏明显化 + 状态栏玩家简化**：修复「绑定在角色卡上的状态栏不明显」的问题，并让状态栏对普通玩家不再复杂（不再强迫玩家理解原始状态路径、JSON 和内部字段）。
3. **世界大纲指导故事大纲**：让世界大纲真正成为故事大纲的上位指导，而不是只在提示词里顺带出现的一段文字；覆盖故事创建、故事大纲生成/拆分、运行时叙事引导和 UI 入口。

**必须一并完成的既有功能优化：**

4. 统一角色状态路径契约（角色 ID / 名字 / 别名），让状态栏、上下文编译器、状态快照展示使用同一套解析规则；写入仍走现有补丁校验与用户状态编辑流程。
5. 状态补丁确认卡可读化，复用现有 `StatePatch` / `PatchEngine`，把原始 `op path=value` 变成玩家能看懂的变更预览。
6. 回合诊断可观测化：把已持久化的 `turns.trace_json`、token、记忆召回诊断、世界书跳过原因、补丁/角色提议结果暴露到 UI，不新增模型调用。
7. 回滚、分支、swipe、备份恢复、国际化、可访问性与相关小修，保证新增功能不破坏既有不变式。

**需求与原有机制的对应关系（必须优先复用）：**

| 需求 | 复用的原有机制 | 不要新建 |
| --- | --- | --- |
| AI 剧情角色收录 | 模型块解析/清洗（`json_x.dart`、`narrative_segments.dart`）、纯函数校验（参照 `PatchEngine`）、`TurnDao.commit` 事务、`Character` / `WorldDao`、`StorySettings` JSON、`PlayState`/`PlayController` 待确认流程、备份恢复 | 第二套角色表、第二套回合事务、独立于角色卡的「临时角色」系统、额外的必选模型调用 |
| 状态栏明显化与简化 | `StatusBarItem` / `StorySettings`、`StoryState`、`setUserStateValue` 的 CAS/快照/user patch、`StatusBarView`/`StatusBarSheet`、`groupState`、`CharacterCardPage`、`AppStrings` | 第二套状态存储、绕过快照/版本的状态编辑、独立于故事状态的「角色属性表」 |
| 世界大纲指导故事大纲 | `World.outline`（`extra['outlineTemplate']`）、`OutlineService` / `OutlineDao`、`StoryOutline` / `OutlineNode`、`ContextCompiler`、`createStoryWithRuntime`、`OutlineSheet`/`OutlineEditorPage` | 第二套大纲表、独立的「世界剧情状态机」、静默覆盖已有故事大纲的同步逻辑 |

### 1.3 硬约束

1. **不要换技术栈**：继续使用 Flutter + Dart、Riverpod、`go_router`、原生 `sqlite3` + 手写 DAO/迁移、手写 `AppStrings` 双语表；不要引入 `build_runner`、`drift`、`gen-l10n` 或新的重型框架。
2. **不要新建平行系统**：角色仍然写 `characters` 表；状态仍然写 `StoryState`；大纲仍然写 `story_outlines` / `outline_nodes`；设置仍然写 `stories.settings` JSON。新增字段优先复用现有 JSON 列，只有确实需要查询/级联/备份的实体才加表或加列。
3. **数据库迁移只做加法**：不要修改已有 migration，追加新 migration 并提升 `kSchemaVersion`；旧库升级不能丢数据，旧备份必须还能恢复。
4. **保持既有不变式**：玩家输入不被裁剪、分支 CAS、撤销与 swipe 状态同步、上下文预览与发送同源、密钥不入库、外发审计目标脱敏、补丁校验/锁定事实/证据核对、`maxOps`/`maxValueBytes` 等限制不能被绕过。
5. **默认保守**：AI 自动添加角色默认必须询问；自动加入必须是玩家显式开启，并在开启时给出明确说明/确认。任何自动行为都必须有开关和可撤销路径。
6. **完整双语言与响应式**：所有新文案同时补齐中文和英文；适配 375–430px 手机宽度和不低于 1024px 的宽屏；无 hover 才能用的操作；触控目标至少 44px；处理安全区、软键盘和长文本。
7. **不虚构验证结果**：必须实际运行 `flutter analyze --no-pub` 和 `flutter test --no-pub`，记录真实结果；不要把历史文档里的「475 个用例通过」当作本次结果。

## 二、基线事实（执行前先核对）

### 2.1 关键现有能力与位置

| 模块 | 位置 | 现有能力与改造意义 |
| --- | --- | --- |
| 状态模型 | `lib/core/domain/story_state.dart` | `StoryState` 是 canonical JSON 树；`validatePath` 目前只允许 `[A-Za-z0-9_-]+` 路径段；`leafPaths()` 用于状态浏览/状态栏路径选择。 |
| 状态补丁 | `lib/core/domain/state_patch.dart` | `PatchOp` / `StatePatch` / `PatchEngine.validate/apply`；支持 `set/merge/remove/increment/append/appendUnique`；已有锁定事实、证据核对、值体积、操作数上限。 |
| 回合提交 | `lib/core/domain/turn.dart`、`lib/core/persistence/turns_dao.dart` | `precheckCommit` 是纯函数；`TurnDao.commit` 在单个 `db.write` 事务里做 CAS、消息、快照、补丁记录、幂等 ledger 和 turn 状态更新。 |
| 会话编排 | `lib/core/services/story_session.dart` | `send` 流式生成 → 解析 ` ```state ` / ` ```outline ` → 校验 → `_commitReply`；`confirmPatch` 处理确认模式；`setUserStateValue` 写用户状态编辑；`undoLastMessage`、`regenerateSwipe`、`swipeTo`、`forkAt`。 |
| 故事设置/状态栏模型 | `lib/core/domain/story.dart` | `StorySettings` 整体存 `stories.settings` JSON；`StatusBarItem` 有 `label` / `path` / `characterId`；`kDefaultStatusBarItems` 是地点/时间/天气；`StateWriteMode` 有 `autoCommit` / `confirm`；`maxStatusBarItems = 12`。 |
| 状态栏 UI | `lib/features/play/status_bar.dart` | `StatusBarView` 是 40px 横向 chip 条；`StatusBarSheet` 管理字段；`parseStatusBarValue` 保持已有类型；当前角色绑定字段只在 `speakerId` 匹配时显示。 |
| 播放页/控制器 | `lib/features/play/play_page.dart`、`lib/features/play/play_controller.dart` | 顶部渲染 `PresenceBar`、`StatusBarView`；`_PendingPatchCard` 展示待确认补丁；`PlayState` 有 `pending` / `pendingProposal`；`_finishTurn` 处理提交/等待确认。 |
| 上下文编译 | `lib/core/context/context_compiler.dart` | `CompileRequest`、固定 system 前缀、预算分配、`_outputContract`、`_worldFacts`、`_stateSnapshot`、`_dynamicSpeakerState`、`buildOutlineFreeGuide`、`GenerationTrace`。 |
| 世界/角色 | `lib/core/domain/world.dart`、`lib/core/persistence/worlds_dao.dart` | `World.outline` 实际存在 `extra['outlineTemplate']`；`Character` 有 `importance` / `aliases` / `extra` / `themeColor` / `memoryKey`；`WorldDao.upsertCharacter`、`deleteCharacter`、`characters`。 |
| 角色卡页面 | `lib/features/home/character_card_page.dart`、`lib/features/home/world_editor_page.dart` | 角色卡展示/编辑/导出；世界编辑器里添加/编辑/删除角色；目前没有 AI 来源标记，也没有角色状态栏字段区。 |
| 大纲 | `lib/core/domain/outline.dart`、`lib/core/services/outline_service.dart`、`lib/core/persistence/outline_dao.dart` | `StoryOutline`（text/enabled/minTurns/maxTurns）+ `OutlineNode`（position/title/detail/status/completedSeq）；`OutlineService` 有 `splitText`、`digest`、`applyReport`、`generateOutline`、`generateSequel`、`aiSplit`、`metrics`。 |
| 故事创建 | `lib/features/home/story_creation.dart` | `createStoryWithRuntime` 新建故事/主线；若 `world.extra['outlineTemplate']` 非空，会复制为故事大纲并拆分节点。 |
| 记忆/可观测 | `lib/core/services/memory_service.dart`、`lib/core/context/context_compiler.dart` | 四层记忆、`recallForTurn`、召回诊断、`turns.trace_json` 持久化、外发审计、token 估算。 |
| 数据库/备份 | `lib/core/persistence/schema.dart`、`lib/core/services/backup_service.dart`、`lib/core/services/backup_restore_service.dart` | 当前 `kSchemaVersion = 9`；故事导出 bundle `formatVersion: 3`；全量备份 `formatVersion: 2`；恢复兼容 v1/v2/v3 备份。 |
| 文案/测试 | `lib/l10n/strings.dart`、`test/` | 手写中英双语表；`test/l10n_consistency_test.dart` 检查文案一致性；已有 `status_bar_worldview_free_test.dart`、`outline_test.dart`、`workshop_outline_test.dart`、`world_canon_outline_group_test.dart` 等回归测试。 |

### 2.2 已确认的现状问题（这些是改造依据）

1. **角色绑定状态栏「不明显」的根因是多层的**：
   - `StatusBarView` 只展示 `characterId == speakerId` 的字段；`speakerId` 来自流式发言者或最后一条角色消息；旁白回合为 `null`，绑定字段直接消失；群聊里只显示最后一个发言者。
   - 状态栏整体只有 40px 高，chip 视觉弱；角色绑定字段与故事级字段混在一起，没有角色头像/名字/主题色分组；管理面板副标题显示原始 `characterId`。
   - **路径契约不统一**：状态栏绑定字段按 `characters.{characterId}.affection` 读取；但 `ContextCompiler._dynamicSpeakerState` 先读 `characters.<name>` 再读 `characters.<id>`，且不考虑别名；模型输出契约示例是 `actors.hina.mood`；状态快照保留模型实际写的任意路径。结果是模型写了角色状态，状态栏却读不到。
   - 玩家编辑状态栏字段时直接看到原始状态路径和文本/JSON 输入框；没有类型化编辑、预设字段或「从现有状态选择」的友好流程；`StatusBarView._displayValue` 里还硬编码了中文「是/否」。
2. **世界大纲与故事大纲的关系没有真正建立**：
   - `World.outline` 存在 `extra['outlineTemplate']`；新建故事时只是把模板文本复制为故事大纲并拆分节点。
   - `OutlineService.generateOutline` 虽然把世界大纲塞进 `_storyContext`，但只是「附带上下文」，没有要求模型把故事节点映射到世界大纲的阶段/约束，没有结构化 `worldRef`，没有预览/追加/替换的区分，也没有「故事大纲是否尊重世界大纲」的可视化提示。
   - `OutlineService.digest` 只输出故事节点；当故事没有独立大纲但世界有世界大纲时，`ContextCompiler` 仍会注入通用的 `buildOutlineFreeGuide`（无大纲引导），没有让世界大纲承担指导作用。
   - 没有「按世界大纲生成故事大纲」「查看世界大纲」「重新从世界大纲派生」的 UI 入口，也没有来源/关联标记。
3. **AI 自动添加角色没有现成链路**：
   - 模型目前只被要求输出 ` ```state ` 和 ` ```outline `；`sanitizeProse` / `_dropFences` / `stripFencedBlock` 只清理这两个块；`Turn` / `turns` 表没有角色提议存储；角色创建只存在于世界编辑器、导入向导、创作工坊、种子数据和备份恢复。
4. **状态补丁确认卡过于技术化**：`_PendingPatchCard` 展示的是 `_proposalText` 拼出来的 `set path = value（reason）`，普通玩家难以理解变更前后差异和影响。
5. **已有 trace 没有变成玩家可用的诊断**：`turns.trace_json`、token 统计、召回诊断、世界书跳过原因已经持久化或可计算，但播放页没有便捷的「本轮诊断」入口。
6. **schema/备份需要同步**：任何新增表/列都必须走 schema v10 迁移；任何新持久化数据都要纳入备份/恢复或明确说明不进入备份的边界。

## 三、必须完成的产品需求

### 需求 1：AI 剧情角色自动收录（剧情驱动 + 玩家许可）

#### 1.1 体验目标

- 当模型在正文中首次引入一个值得保留的新角色时，可以在正文之后追加一个机器可读的 ` ```cast ` 提议块；该块**绝不能泄漏到读者正文**。
- 默认行为是 **询问玩家**：正文正常提交后，播放页出现「剧情中出现新角色」的待确认卡片，展示角色名、身份、人设摘要、重要度、剧情依据（evidence）等；玩家可以编辑后「加入角色卡」，也可以「暂不添加」。
- 玩家可以在故事设置中明确选择：
  - **关闭**：不提示模型输出 ` ```cast `，也不处理该块；
  - **每次询问（默认）**：生成待确认提议，玩家确认后才写入角色卡；
  - **自动加入**：玩家显式开启后，校验通过的提议自动写入角色卡（仍受确定性校验和数量上限约束）。
- 一旦加入，新角色就是正常的 `Character` 行：属于当前世界（`worldId = story.worldId`），状态 `active`，参与后续上下文编译、群聊调度、在场角色栏、状态栏绑定、角色卡编辑/导出、备份恢复。不要另建「临时角色」平行表。
- 不允许覆盖、合并或修改已有角色；同名/同别名/与玩家 persona 冲突的提议必须被拒绝。坏 JSON、缺失字段、证据不匹配、超长/超数量提议只能被丢弃并记录日志，**不能让已经生成的正文回合失败**。

#### 1.2 数据契约与领域模型

新增 `lib/core/domain/cast_proposal.dart`（或同等职责的领域文件），定义：

- `CastProposalDraft`：`name`、`role`、`persona`、`appearance`、`speechStyle`、`background`、`goals`、`aliases`、`importance`、`reason`、`evidence`。
- `CastProposalStatus`：`pending`、`accepted`、`rejected`（可选 `dismissed`）。
- `CastProposal`：`id`、`storyId`、`branchId`、`turnId`、`messageId`、`draft`、`status`、`characterId`、`createdAt`、`resolvedAt`、`payloadJson`（或等价序列化）。
- `CastProposalBatch` / 解析结果：`proposals`、`ignored`、`warnings`（不要因为部分坏条目丢掉整批可解析条目，除非整块 JSON 不可解析）。

模型输出契约（追加到现有输出契约中，保持固定文本以利前缀缓存）：

````text
如果剧情中首次出现了一个值得保留的新角色，可以在正文之后追加一个角色提议块：

```cast
{"create":[{"name":"角色名","role":"身份/叙事功能","persona":"第二人称人设","appearance":"外貌","speechStyle":"说话方式","background":"背景","goals":["目标"],"aliases":["别名"],"importance":2,"reason":"为什么值得加入角色卡","evidence":"正文中首次出场的一句原文"}]}
```

规则：
- 只提议剧情中已经明确出场、后续可能继续使用的非玩家角色；
- 已有角色（包括别名）不要重复提议；
- 一次最多 2 个新角色；没有新角色就不要输出该块；
- evidence 必须是正文中出现的原句片段，不得编造；
- 不要输出其他文字。
````

（上面是提示词示例；实际代码中按 Dart 字符串正确转义。）

校验规则（放在纯函数/服务里，便于单测）：

- `name` 去空白后非空，长度上限建议 40 字符；不允许换行/控制字符；不能等于旁白角色、玩家 persona 名字，或现有角色的 `name` / `aliases`（忽略大小写与首尾空白；中文按 trim 后比较）。
- 同一批提议内名字/别名不能重复。
- `importance` 夹到 1–5，默认 2（配角/客串），不要默认 5；`isNarrator` 恒为 false；`status` 为 active。
- 字段长度上限：`role` ≤ 120、`persona` ≤ 2000、`appearance` ≤ 1000、`speechStyle` ≤ 500、`background` ≤ 2000；`goals` / `aliases` 各最多 8 项，单项去空白、去重；`aliases` 不得包含 `name` 自身。
- `evidence` 去空白并压缩连续空白后必须非空，且必须能在本回合清洗后的正文中找到（与 `PatchEngine` 的 evidence 核对方式一致，复用/抽取同一个 squash 函数）。不满足则拒绝该条提议。
- 每回合最多接受 2 条；每个世界活跃角色总数建议上限 50（常量可调），超出则拒绝并记录原因。
- 不提供「更新已有角色」操作；匹配到已有角色时只记录 `duplicate_character`，不创建。

持久化建议（schema v10，纯加法）：

```sql
CREATE TABLE character_proposals (
  id TEXT PRIMARY KEY,
  story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
  branch_id TEXT NOT NULL,
  turn_id TEXT,
  message_id TEXT,
  payload_json TEXT NOT NULL DEFAULT '{}',
  status TEXT NOT NULL DEFAULT 'pending',
  character_id TEXT,
  created_at INTEGER NOT NULL,
  resolved_at INTEGER
);
CREATE INDEX idx_cast_proposals_story ON character_proposals(story_id, status, created_at);
CREATE INDEX idx_cast_proposals_turn ON character_proposals(turn_id);
```

（表名/列名可按现有命名风格微调，但必须有 story 级联、turn 查询索引、payload 和解析状态。）

角色来源信息写进 `Character.extra`（已有 JSON 列，不需要改 `characters` 表）：

```json
{
  "aiIntake": {
    "source": "ai_plot",
    "storyId": "...",
    "branchId": "...",
    "turnId": "...",
    "messageId": "...",
    "proposalId": "...",
    "reason": "...",
    "evidence": "...",
    "createdAt": "..."
  }
}
```

不要破坏 `Character.extra['cardRaw']` 等既有字段；`aiIntake` 是应用内来源标记，不需要写进酒馆卡导出（如果导出会带 `extra`，确认不影响 V2/V3 往返）。

`StorySettings` 增加：

```dart
enum CharacterIntakeMode { off, ask, auto }
```

- `characterIntakeMode` 默认 `CharacterIntakeMode.ask`。
- 写入 `StorySettings.toJson()` / `fromJson()`；旧故事缺少该字段时回落到 `ask`。
- `copyWith` 支持该字段；`StorySettings` 仍整体存 `stories.settings`，不需要数据库迁移。
- 设置页/故事设置中提供三档选择，文案明确说明：默认每次询问；自动加入需玩家显式开启，并提示「AI 可能误判，建议定期检查角色卡」。

#### 1.3 生成、解析、校验与回合集成

- **提示词**：在 `ContextCompiler._outputContract` 中按 `characterIntakeMode != off` 追加上述 ` ```cast ` 契约。若 `allowModelStateWrites == false`，现有逻辑仍会输出「状态由用户手动维护」的契约；请确保 ` ```cast ` 契约在该分支也按 `characterIntakeMode` 独立追加，不要因为关闭状态写入就顺带关闭角色提议（除非玩家把 intake 设为 off）。
- **清洗**：
  - 在 `lib/core/domain/narrative_segments.dart` 的 `sanitizeProse` / `_dropFences` 中加入 `cast`，确保流式输出不会把 ` ```cast ` 闪给读者；`StreamSanitizer` 的 `_trimPartialMarker` 已能识别 ` ```cast ` 这种 fence word，但要补测试。
  - 在 `StorySession.send` 中增加 `extractFencedBlock(raw, tag: 'cast')`，并在 `cleanProse` 的 `stripFencedBlock` 链中移除 `cast`。
  - `regenerateSwipe` 的候选正文也必须移除 `cast` 块，不能泄漏。
- **解析**：新增纯函数解析器（如 `CastProposalParser.parseBlock`），容错处理 ` ```json ` 围栏、缺尾围栏、常见尾逗号/单引号；整块不可解析时返回空结果并记录日志，不要抛到回合失败。
- **校验**：校验必须在正文清洗后、提交前完成；证据核对使用清洗后的正文。校验结果（接受/忽略/原因）写入日志或 turn trace（见 4.2）。
- **提交原子性**：
  - 推荐把校验通过的 `CastProposal` 列表放进 `CommitRequest`（可选字段），由 `TurnDao.commit` 在同一个 `db.write` 事务里写入 `character_proposals`；这样正文、状态、提案要么一起落，要么一起不落。
  - 如果实现成本过高，至少在同一回合提交成功后立即写入，并以 `turnId`/`messageId` 幂等；提案写入失败只能记录日志并保留正文，不能把已提交回合标记为失败。
  - **确认模式**：当 `stateWriteMode == confirm` 时，正文会先以 `messagesOnly` 提交并进入 `TurnAwaitingConfirmation`。角色提议必须跟随这次正文提交一起持久化，不能等到 `confirmPatch` 才保存，否则玩家拒绝/延迟状态补丁时会丢角色提议。
  - `confirmPatch` 只负责状态补丁，不应重复创建角色提议；如果提案已存在则跳过。
- **utility 模型模式**：现有 `_utilityPatch` 在主模型只写正文时用副模型提取 ` ```state `。请复用同一次副模型调用（扩展指令让它同时输出 ` ```cast `），不要为了角色提议再发一次模型请求；若副模型输出无法解析，降级为无角色提议。所有副模型调用继续走现有 `Chat` 授权和审计。
- **重试/幂等**：`retryLastTurn`、重复提交、swipe 重新生成都要避免同一 `turnId`/`messageId` 产生重复 pending 提案；已接受/已拒绝的提案不要被重复创建。
- **编辑/swipe/撤销后的证据一致性**：
  - 提案关联 `messageId`；当该消息被编辑或切换到其他 swipe 后，如果 `evidence` 不再出现在当前消息正文中，pending 提案应自动标记为 `dismissed`（或忽略），不能拿旧证据继续提议。
  - 撤销/删除消息时，清理该消息/回合的 pending 提案；已接受角色按 1.4 的回滚规则处理。

#### 1.4 权限、接受与回滚语义

**三档模式行为：**

| 模式 | 提示词是否含 ` ```cast ` | 模型输出后 | 玩家看到 |
| --- | --- | --- | --- |
| `off` | 否 | 忽略 `cast` 块（仍要清洗，不能泄漏） | 无 |
| `ask`（默认） | 是 | 校验后写 pending 提案，不创建角色 | 待确认卡片，可编辑/加入/拒绝 |
| `auto` | 是 | 校验后自动创建角色（或写 pending 后立即自动接受） | 提示「已根据剧情加入角色：X」，可在世界/角色卡中编辑或删除 |

**接受提议（`CastIntakeService.accept` 或等价服务）：**

1. 在 `db.write` 事务里重新检查角色是否仍存在、是否与当前角色重名/重别名/与 persona 冲突（防止多个提议并发或玩家刚手动创建了同名角色）。
2. 创建 `Character`：
   - `id = runtime.newId()`
   - `worldId = story.worldId`
   - 字段映射：`name`、`role`、`persona`、`appearance`、`speechStyle`、`background`、`goals`、`aliases`、`importance`（clamp 1–5）
   - `sortOrder` 取当前世界角色数量（或现有排序末尾）
   - `isNarrator = false`、`status = EntityStatus.active`
   - `extra` 合并 `aiIntake` 来源信息；保留已有 `extra` 结构
3. 更新提案 `status = accepted`、`characterId = 新角色 id`、`resolvedAt = now`。
4. 返回新角色；调用方刷新 `StorySession.load()`（重载 `_cast`）、`dataRevisionProvider`、世界角色列表；后续回合立即能看到新角色，群聊调度器也会把它纳入候选。
5. 拒绝：只更新提案状态，不创建角色；记录原因。

**自动加入（`auto`）：**

- 只有玩家在设置中明确选择 `auto` 才生效；从 `ask` 切到 `auto` 时弹出确认说明（AI 可能误判、会直接写入世界角色卡、可随时删除）。
- 自动加入仍必须经过同一套校验（证据、重名、数量上限、字段限制）；校验失败则降级为 pending 或忽略，不要创建脏角色。
- 自动加入建议与回合提交在同一事务或紧随提交后幂等执行；如果事务内创建失败，保留 pending 提案，让玩家手动确认，不能丢正文。

**撤销/分支/回滚语义（必须明确并测试）：**

- 角色卡是**世界级资产**，可能被多个故事/分支引用；不要因为撤销一个故事回合就无条件删除已加入角色。
- 至少必须做到：撤销/删除消息时清理该回合的 pending 提案；若该角色是由被撤销回合自动创建的、且没有任何保留消息/记忆/知识引用它，可以在同一事务里删除该角色（并清理其私有知识/记忆，复用 `WorldDao.deleteCharacter` 的语义）；否则保留角色，并在撤销结果/提示中说明「角色卡已保留，可在世界中删除」。
- 分叉分支不复制 pending 提案；已接受的角色作为世界角色在两个分支都可用（世界级共享），但故事内消息引用仍按分支隔离。
- 删除故事/世界时，`character_proposals` 随故事级联；删除角色时保留提案记录或标记 `characterId` 为空，不要留下悬空 UI 引用。

#### 1.5 UI 与交互

- **播放页待确认卡片**：在 `lib/features/play/play_page.dart` 的 `_PendingPatchCard` 附近增加 `_PendingCastCard`（或统一「待确认」区域）。每个提案显示：
  - 角色名、身份、重要度（1–5 星/文字）、人设摘要、外貌/说话方式摘要；
  - 剧情依据 `evidence`（引用正文原句，可折叠）；
  - 「加入角色卡」「暂不添加」；「加入」前可打开编辑弹窗修改 name/role/persona/importance/aliases（复用/抽取现有角色编辑表单，不要另造字段模型）；
  - 多个提案时逐条处理或「全部加入/全部忽略」，不要遮挡输入框。
- **自动加入反馈**：`auto` 模式成功后用 SnackBar/信息条提示新角色已加入，并提供「查看角色卡」入口。
- **角色卡/世界编辑器**：
  - `CharacterCardPage` 显示 AI 来源标记（如「由剧情自动收录」）和来源故事/依据；不破坏现有编辑、导出、删除、共享记忆。
  - `WorldEditorPage` 角色列表显示 AI 标记（可从 `extra['aiIntake']` 读取），不改变排序/删除逻辑。
- **设置**：`settings_page.dart` 的故事设置增加「AI 角色收录」三档选择/开关和说明；新文案中英同步。
- **状态刷新**：接受/拒绝后更新 `PlayState`、`StorySession`、`dataRevisionProvider`、必要时 `worldsProvider`；不要要求用户退出重进故事。
- **无障碍/响应式**：卡片按钮 ≥44px；长角色名/长 evidence 可换行/省略；窄屏不横向溢出；英文文案不截断关键操作。

#### 1.6 验收标准

- `ask` 模式下，模型输出合法 ` ```cast `：正文/状态正常提交，`character_proposals` 出现 pending 记录，`characters` 不新增；玩家点「加入」后新增 active 角色，来源信息完整；点「暂不添加」不新增。
- `off` 模式下，模型即使输出 ` ```cast `，正文清洗后不泄漏，且不产生提案/角色。
- `auto` 模式下，合法提议自动创建角色（或先 pending 再自动接受），提示可见；非法提议不创建角色且不失败回合。
- 同名/别名/persona 冲突、证据不在正文、超过每回合 2 条、超长字段、坏 JSON 均被拒绝/忽略并有日志或 trace 记录。
- 新角色加入后，下一次 `StorySession.load()` 的 `cast` 包含它；上下文编译、群聊调度、在场角色栏、状态栏绑定均可使用它。
- 确认模式（`stateWriteMode == confirm`）下，角色提议不会因为等待状态确认而丢失；`confirmPatch` 不会重复创建角色。
- 撤销/编辑/swipe 后 pending 提案被清理或按证据失效；已接受角色的回滚行为符合 1.4 的确定性规则。
- 备份/恢复保留 AI 来源信息与提案（或明确按备份边界处理）；旧备份恢复不报错。
- 新增解析/校验/服务/Widget/双语文案测试通过。

### 需求 2：状态栏可见性与玩家简化

#### 2.1 目标

- 绑定在角色卡上的状态栏必须**明显可见**：玩家一眼能看出「这是哪个角色的状态」「现在有哪些值」「在哪里改」。
- 状态栏对普通玩家必须**简单**：默认不暴露原始路径/JSON/内部 ID；提供类型化编辑、预设字段和从现有状态选择；高级能力收进「高级」入口。

#### 2.2 统一角色状态路径契约（先做这一层，否则 UI 改了也读不到值）

新增一个可单测的解析器（建议 `lib/core/context/character_state.dart` 或 `story_state.dart` 内的 `CharacterStateResolver`），职责：

- 给定 `Character`（id/name/aliases）和字段模板（如 `characters.{characterId}.affection` 或 `characters.{characterId}.mood`），生成候选路径顺序：
  1. 角色 ID：`characters.<id>.<field>`（规范路径）；
  2. 角色名：`characters.<name>.<field>`（兼容旧数据/手动状态）；
  3. 每个别名：`characters.<alias>.<field>`（兼容旧数据）；
  4. 只保留通过 `validatePath` 的候选（例如名字含空格/标点时跳过；不要因为旧路径非法就报错）。
- 读取：返回第一个在 `StoryState` 中存在的候选值；如果都不存在，返回 `null`（UI 显示「—」）。
- 写入：如果某个候选路径当前存在且合法，优先写回该路径（保持旧数据连续）；否则写规范路径 `characters.<id>.<field>`。写入仍走现有 `StorySession.setUserStateValue` 的 CAS/快照/`PatchSource.user` 流程，不要绕开。
- 提供 `statusBarPathFor(item, character, state)` 或等价函数，供 `StatusBarView`、`StatusBarSheet`、`CharacterCardPage` 共用。
- 更新 `ContextCompiler._dynamicSpeakerState`：优先读角色 ID 路径，再读名字/别名；不要只检查 name 再 id，且不要把别名漏掉。保持 `_stateSnapshot` 中实际路径原样输出（路径是模型回写地址，不能改写）。
- 更新 `CastDossier` / `ContextCompiler` 的提示词：在角色档案中给模型明确的「状态路径前缀：`characters.<id>`」，并在 `_outputContract` 里说明写角色状态时使用该前缀（例如 `characters.<id>.mood`）；同时保留对旧 `characters.<name>` 路径的读取兼容。注意：如果角色很多，不要为每个角色无限加长提示词，至少给当前发言者/重要角色明确前缀，或在状态快照中保持真实路径。
- 不要破坏 `validatePath` 的既有安全约束；如果希望兼容 CJK 名字路径，只在读取候选时容忍，写入优先用合法 ID 路径，不要放开路径正则导致空格/注入类路径混入。
- 单测：状态在 `characters.<id>.x`、`characters.<name>.x`、`characters.<alias>.x` 三种情况下，状态栏/编译器/编辑写入都能正确读写；优先级符合上述顺序；非法名字路径被跳过。

#### 2.3 让角色绑定状态栏明显

修改 `lib/features/play/status_bar.dart` 与 `lib/features/play/play_page.dart`：

- **分组展示**：把状态栏拆成「场景/故事状态」与「角色状态」两个视觉区；角色绑定字段按角色分组，而不是混在一条 chip 里。
- **角色身份可见**：每个角色状态组显示头像（复用 `ArtBox` 或现有头像组件）、角色名、主题色（`Character.themeColor` 或由名字稳定派生的颜色）、当前是否发言/在场；不要只显示一个 16px 图标。
- **不再因旁白/群聊隐藏**：
  - 不再只依赖 `speakerId`；根据 `session.cast` 和 `awayCharacterIds` 计算在场角色。
  - 当前发言者高亮置顶；旁白回合仍展示在场且有绑定字段的角色（可显示最近发言者/全部在场者，横向滚动或折叠「其他角色」）。
  - 若角色被标记离场，仍可在角色卡/管理面板查看，但状态栏可弱化或折叠，不要静默消失到玩家找不到。
- **视觉强化**：角色状态区使用独立卡片/容器（surfaceContainer、边框/主题色强调、至少 48px 触控高度），带「角色状态」标题/图标；空值显示「—」并保留字段，不要因为值为空就隐藏整个角色组。
- **角色卡页面联动**：在 `CharacterCardPage` 增加「状态栏字段」区：
  - `CharacterCardPage` 可增加可选 `storyId` 参数：从播放页/在场角色栏进入时传入当前故事；从世界详情进入时，取该世界最近游玩的故事，或提示玩家先进入一个故事/选择故事；
  - 读取该故事活动分支最新 `StoryState`（没有活动故事/状态时给出说明）；
  - 列出绑定到该角色的 `StatusBarItem` 及当前解析后的值；
  - 点击字段直接编辑（复用 `StatusBarView` 的值编辑逻辑/`setUserStateValue`）；
  - 提供「添加角色状态字段」入口，扩展 `showStatusBarSheet` 支持可选的 `initialCharacterId` / 直接打开新增字段，并预选该角色；这直接回应「绑定在角色卡上的状态栏不明显」。
- **管理面板**：`StatusBarSheet` 中绑定角色的副标题显示角色名而不是裸 `characterId`；列表按「故事级 / 角色绑定」分组；编辑弹窗显示当前角色名与预览值。
- 保持 `statusBarEnabled == false` 时整体隐藏；保持默认 3 个故事级字段不变；老故事不自动塞入角色字段（通过预设/手动添加）。

#### 2.4 让状态栏对玩家简单

在 `StatusBarItem` 的 JSON 序列化中增加**可选**展示元数据（全部有默认值，旧 JSON 完全兼容）：

```json
{
  "label": "好感",
  "path": "characters.{characterId}.affection",
  "characterId": "c1",
  "display": "progress",
  "min": 0,
  "max": 100,
  "step": 1,
  "options": ["陌生", "熟悉", "信任"],
  "pinned": true
}
```

- `display` 取值建议：`auto`（默认）、`number`、`progress`、`boolean`、`choice`、`text`；`fromJson` 遇到未知值回落 `auto`；`min/max/step/options/pinned` 做边界校验；`StatusBarItem` 的 `==`/`hashCode`/`copyWith`/`toJson` 同步更新；`StorySettings.maxStatusBarItems = 12` 保持不变。
- **简单模式（默认）**：
  - chip 只显示「友好标签 + 格式化值」，不显示原始路径、JSON、角色 ID；
  - 点按打开类型化编辑：
    - 数字：数字键盘 + 步进/滑块（有 `min/max` 时）；保留类型，复用 `parseStatusBarValue`；
    - 布尔：开关；
    - 列表：chips 增删；
    - 对象：显示摘要，复杂编辑收进「高级」；
    - 字符串：普通文本输入；
  - 支持「清除该字段」；空值显示「—」。
- **快速添加与预设**：
  - 不再要求玩家手写状态路径。添加字段时默认打开「从现有状态选择」：用 `groupState` 按场景/角色/物品/其它分组，展示路径、当前值和友好标签；选择后自动生成标签（常见 key 本地化：location→地点、time→时间、weather→天气、mood→情绪、affection→好感、trust→信任、relationship→关系、status→状态、hp→生命、stamina→体力、sanity→理智 等）。
  - 提供预设模板：
    - 故事级「基础场景」：地点/时间/天气（即现有默认）；
    - 角色级「关系与状态」：好感/信任/关系/情绪/当前状态，路径模板 `characters.{characterId}.affection` 等；
    - 可选「战斗/生存」：生命/体力/理智。
  - 预设只添加字段配置，不自动向 `StoryState` 写入初始值（避免污染状态）；值不存在时显示「—」，玩家/模型写入后立即显示。
- **高级模式**：状态栏管理/编辑弹窗提供「高级」折叠区，才显示原始 `path`、`{characterId}` 模板、JSON 编辑、角色绑定下拉和完整路径列表；默认收起。保留现有路径校验和 `maxStatusBarItems` 限制。
- **减少视觉负担**：简单模式下默认只展示前 5 个已固定/已配置字段，其余收进「更多」；允许玩家在管理面板固定/排序（`pinned` 或列表顺序），不要默认把所有空字段铺满屏幕。
- **修复既有小问题**：`_displayValue` 的硬编码「是/否」改为 `AppStrings` 的对应键（中英都补）；管理面板副标题显示角色名；长标签/长值省略且可点开看全文。
- **兼容性**：`statusBarItemsCustomized == false` 时继续使用 `kDefaultStatusBarItems`；显式清空列表仍然为空；`setUserStateValue` 的快照/CAS/user patch 语义不变；现有 `status_bar_worldview_free_test.dart` 的行为必须继续通过（如 API 扩展，测试可同步扩展但不要削弱原断言）。

#### 2.5 验收标准

- 状态在 `characters.<id>.x` / `characters.<name>.x` / `characters.<alias>.x` 时，状态栏都能显示；编辑写回正确路径或规范 ID 路径；编译器动态状态块能读到；状态快照路径不被改写。
- 旁白回合、群聊多角色、角色离场/在场切换时，角色绑定状态栏不再静默消失；当前发言者高亮；角色头像/名字/主题色可见；空值仍显示「—」。
- 角色卡页面能看到并编辑绑定到该角色的状态字段，可一键添加绑定字段。
- 默认简单模式不出现原始路径/JSON；数字/布尔/列表/对象编辑类型正确；预设和「从现有状态选择」可用；高级模式仍保留完整能力。
- 中英文文案完整，`l10n_consistency_test` 通过；窄屏不溢出；触控目标 ≥44px。
- 既有状态栏设置往返、值解析、用户编辑写快照/CAS、默认字段、显式清空等测试继续通过。

### 需求 3：世界大纲指导故事大纲

#### 3.1 语义与原则

明确区分两层：

- **世界大纲**（`World.outline`，存 `worlds.extra['outlineTemplate']`）：宏观世界主线、时代/规则约束、不可偏离的世界事实、可选的故事模板。它属于世界级设定，多个故事共享。
- **故事大纲**（`StoryOutline` + `OutlineNode`）：某个具体故事的推进计划，节点是可完成、可跳过、可回滚的剧情步骤。

要求：

- 保留 `World.outline` 的存储 key `extra['outlineTemplate']` 和现有读取方式，不重命名、不迁移旧数据；保持 `createStoryWithRuntime` 现有「新故事自动带上模板并拆分节点」行为，避免破坏 `workshop_outline_test.dart`。
- 世界大纲必须成为故事大纲的**上位指导**：生成故事大纲时以世界大纲为约束和结构来源；运行时若故事没有独立大纲，也要让世界大纲承担引导；故事大纲节点可以关联世界大纲的具体段落/主线（`worldRef`），UI 可查看和提示。
- **不要静默覆盖已有故事大纲**：世界大纲修改后，已有故事大纲保持不变；提供显式「按世界大纲更新/重新生成」操作，并先预览、再确认。

#### 3.2 生成与派生

在 `OutlineService` 中新增/增强（保持现有 `generateOutline` / `generateSequel` / `aiSplit` 的公开行为兼容）：

- `String worldOutlineFor(Story story)` / `String worldOutlineDigest(Story story)`：读取世界大纲并裁剪（复用 `CastDossier.clip` 或同等限制）。
- `Future<List<OutlineNodeDraft>> generateFromWorld(Story story, {bool includeExisting = false})`：
  - 使用现有 `_complete` 授权/审计路径（`DataCategory.chat`），不新增网络调用类型；
  - 提示词明确：世界大纲是宏观主线与不可违背的世界事实；故事大纲是本次故事的具体推进计划；每个节点必须服务于世界大纲的至少一个阶段/约束；不得改写世界规则；若世界大纲只是模板，可具体化但不能背离；
  - 输入包含：世界标题/前提/设定/规则/基调/世界大纲、角色（`CastDossier.compact` 按重要度）、玩家 persona、故事简介、已有故事大纲与进度（`includeExisting` 时）、最近剧情摘要（可复用 `_storyContext` 的最近消息）；
  - 输出结构化 ` ```json ` 数组，元素：`{"title":"节点标题","detail":"剧情描述","worldRef":"对应世界大纲的原文短语或主线名称"}`；6–12 个节点；解析失败抛 `FailureKind.invalidOutput`，沿用 `aiSplit` 的容错风格；
  - 解析时校验 `title/detail` 非空；`worldRef` 对 AI 生成节点要求非空（若模型漏掉，可保留节点但标记未关联并在结果中返回 warning，不要静默假装关联）；若 `worldRef` 能在世界大纲中找到原文/近似短语则更可信，但不要做脆弱的强制字符串匹配导致正常生成失败；
  - 返回结果供 UI 预览；UI 确认后才 `replaceNodes` 或 `appendNodes`。追加时保留已有节点进度；替换时明确提示会重置进度。
- `generateOutline`：当世界大纲非空时，优先走「世界大纲指导」的提示词（可以返回同样带 `worldRef` 的文本/编号格式，保持返回 `String` 的现有签名和测试）；当世界大纲为空时保持现有行为。提示词必须显式要求「先遵循世界大纲，再展开故事节点」。
- `generateSequel`：把世界大纲、当前故事大纲和已完成节点一并放入上下文，要求续篇不违背世界大纲、延续未完成的世界主线/角色目标。
- `aiSplit`：保持现有「只拆分不新增剧情」行为；解析 JSON 时可接受可选的 `worldRef` 字段并保留到节点草稿；不要因为旧输出没有 `worldRef` 而失败。

`OutlineNode` 增加可选来源/关联字段（schema v10 纯加法）：

```sql
ALTER TABLE outline_nodes ADD COLUMN world_ref TEXT NOT NULL DEFAULT '';
ALTER TABLE outline_nodes ADD COLUMN source TEXT NOT NULL DEFAULT 'manual';
```

- `OutlineNode` 增加 `worldRef`、`source`（`manual` / `ai` / `world` / `import` 等，默认 `manual`）；`fromRow/toRow/copyWith`、`OutlineDao` 的 upsert/查询、备份导出/恢复同步更新；旧备份缺字段时回落默认值。
- `OutlineNodeDraft` 可增加可选 `worldRef`（注意 Dart record 类型变更会影响现有调用，优先新增字段/新类型或保持旧构造函数兼容；如果改 record，更新所有调用和测试）。
- 节点 UI 显示来源/关联标记：`来自世界大纲`、`worldRef` 摘要；AI 生成但无 `worldRef` 的节点显示「未关联世界大纲」提示（不阻塞使用）。
- 世界大纲模板复制产生的新故事节点，`source` 可标记 `world`（或 `manual`，但 UI 至少能识别模板来源）；不要改变现有测试对文本/节点数的断言。

#### 3.3 运行时叙事指导

- **`OutlineService.digest`**：
  - 保持「故事没有节点时返回空」的既有语义（现有测试依赖 `digest == ''`）；
  - 有故事节点时，在摘要中增加世界大纲约束提示：例如「本故事大纲必须服从世界大纲；若冲突，以世界大纲/世界规则为准」；当前节点/后续节点若有 `worldRef`，显示 `（世界大纲：...）`；不要无节制复制整段世界大纲（世界大纲已在 `world facts` 中，避免双份膨胀；可引用短句/上限裁剪）。
- **`ContextCompiler`**：
  - `_worldFacts` 已包含世界大纲；在 guardrails 或 world facts 中增加明确的优先级语句：「故事大纲必须服务世界大纲；冲突时以世界大纲和世界规则为准，不得改写世界事实」。
  - 当 `outlineDigest` 为空但 `world.outline` 非空时，**不要注入通用的 `buildOutlineFreeGuide` 无大纲引导**；改为注入「世界大纲引导」块（可新增 `buildWorldOutlineGuide(worldOutline, replyCount: ...)`）：说明当前没有独立故事大纲，以世界大纲为主线推进；按回合阶段（开局/展开/深化/推进新章）给出节奏要求；预算紧张时整块让位（沿用 `trimOnBudget: false` 或现有策略，不要挤占转录预算）。若世界大纲也为空，才使用原 `buildOutlineFreeGuide`。
  - 该世界大纲引导块要进入 `GenerationTrace`（`source` 如 `outline.world`），便于预览和诊断；保持静态前缀稳定（不要注入当前时间）。
  - 世界大纲与故事大纲同时存在时，确保世界大纲在 `world facts`、故事大纲在 narrative 槽位，顺序/优先级清晰；不要重复注入大段相同文本。
- **世界大纲修改**：不自动改写已有故事大纲；可在世界详情/世界编辑器给出提示，并提供跳转到某个故事大纲执行「按世界大纲更新」的入口（可选，但至少文案说明）。

#### 3.4 UI 入口

- **故事创建**（`home_page.dart` / `world_detail_page.dart` / `story_creation.dart`）：
  - 保留现有模板自动复制行为；
  - 若世界大纲存在，在创建故事对话框中显示一条提示：「该世界有大纲，将作为故事大纲模板/指导」；可提供「使用模板」与「创建后按世界大纲生成」选项（默认保持现有行为，避免破坏老流程）；
  - `createStoryWithRuntime` 仍可同步创建；若需要异步 AI 生成，放在创建后由大纲页触发，不要在无网络/无授权时阻塞创建。
- **故事大纲面板/编辑页**（`outline_sheet.dart` / `outline_editor_page.dart`）：
  - 世界大纲存在时，顶部/空状态显示「世界大纲指导」卡片：世界大纲摘要、查看世界大纲、`按世界大纲生成故事大纲` / `重新按世界大纲生成`；
  - 生成结果先预览（可编辑文本/节点），确认后再替换或追加；替换已有节点时明确提示「会重置节点进度」；
  - 节点列表显示 `worldRef`/来源标记；
  - 故事无独立大纲但世界大纲存在时，空状态不再只显示通用「无大纲模式」，要说明「当前由世界大纲引导，可一键生成故事大纲」。
- **世界详情/编辑器**（`world_detail_page.dart` / `world_editor_page.dart`）：
  - 世界大纲区域说明「世界大纲用于指导该世界下的故事大纲；修改不会自动覆盖已有故事大纲」；
  - 可选：提供跳转到故事列表/大纲的入口。
- 所有新文案中英同步；窄屏卡片不溢出；生成按钮在 busy 时禁用并显示状态。

#### 3.5 验收标准

- 世界有世界大纲、故事无故事大纲时：编译器注入世界大纲引导块而不是通用无大纲引导；`OutlineService.digest` 仍为空（不破坏既有测试）；预览 trace 能看到该块来源。
- 故事有故事大纲时：`digest` 包含世界大纲优先/关联信息；节点带 `worldRef` 时在摘要/UI 可见；世界大纲在 world facts 中仍存在且不重复膨胀。
- `generateFromWorld` 的提示词包含世界大纲并明确要求映射；返回结构化节点可预览；确认后替换/追加正确；追加保留进度；坏 JSON 抛 `invalidOutput` 且不写库；未授权时零外发、有审计。
- 新建故事仍自动继承 `extra['outlineTemplate']` 并拆分节点（现有 `workshop_outline_test` 通过）；模板来源可识别。
- 修改世界大纲不会自动改写已有故事大纲；UI 有明确提示和显式更新入口。
- schema v9 → v10 迁移测试通过；旧备份恢复后 `worldRef=''`、`source='manual'`；新备份往返保留字段。
- 新增生成/解析/编译器/UI/双语测试通过。

## 四、与 RP-OS 项目书对齐的既有功能优化

以下不是另起炉灶，而是在现有实现上补齐可观测性、状态权威和玩家可用性。按优先级完成，至少完成 4.1–4.5。

### 4.1 状态补丁确认卡可读化

- 复用 `StatePatch` / `PatchEngine` / `_PendingPatchCard`，不新建状态系统。
- 将 `_proposalText` 的原始 `op path = value（reason）` 改为玩家可读的变更预览：
  - 按 `groupState` 分组（场景/角色/物品/其它）；
  - 每条显示「旧值 → 新值」（从当前 `StoryState` 读取旧值；`remove` 显示「删除」；`increment` 显示「当前值 + delta = 结果」；`append/appendUnique` 显示新增项）；
  - 显示 `reason` / `evidence`（若有）和 `PatchIssue` 警告（如 `evidence_unverified`、`large_value`）；错误阻止应用并说明原因；
  - 原始 JSON/路径收进「高级/原始补丁」折叠区。
- 保留现有 `applyPending` / `discardPending` 语义：应用走 `confirmPatch` 的 CAS/快照/补丁记录；丢弃只丢弃状态补丁，不误删已提交正文/角色提议。
- 补 Widget/单元测试：数字增减、删除、合并、多个 op、警告展示、应用后快照/版本变化。

### 4.2 回合诊断与成本/召回可观测

- 复用已持久化的 `turns.trace_json`、`Turn.promptTokens/completionTokens/estimated`、`GenerationTrace`、`MemoryTraceCandidate`、世界书跳过原因、`StatePatch` 校验问题。
- 在消息长按菜单/播放页提供「本轮诊断」入口（新 sheet 或页面），展示：
  - 本轮 token 估算/实际 usage、上下文预算与裁剪原因；
  - 记忆召回选中/跳过原因与分数（复用现有诊断字段）；
  - 世界书命中/跳过原因（若 trace 已有）；
  - 状态补丁应用结果、校验警告、锁定事实冲突；
  - 角色提议结果（接受/忽略/原因）。
- **不要新增模型调用**；不要为了诊断重新生成。只读现有数据/日志。
- 在 `GenerationTrace` 中为新增的 `cast` 契约/角色提议、世界大纲引导块增加可归因的 entry（source/decision/tokens），让预览和诊断能看到它们是否进入上下文。
- 注意 trace 可能含用户正文/记忆摘要：UI 展示沿用现有隐私边界，不要写入新的外发；审计目标继续脱敏。

### 4.3 角色一致性与知识隔离增强

- 统一角色状态路径（2.2）后，确保 `ContextCompiler._dynamicSpeakerState`、`_stateSnapshot` 优先级、状态栏读取一致；角色状态优先于旧摘要，且不把其他角色私有状态泄漏给当前发言者。
- 新收录角色默认 `importance = 2`，不会压过核心角色；群聊调度器继续按 `importance` / 点名 / 久未发言加权；新角色加入后下一回合即可参与，但不要自动抢占所有发言。
- 保持知识隔离：新角色不应天然知道玩家/其他角色的秘密；`KnowledgeEntry` 仍按 `characterId` 作用域注入；离场角色私有记忆/知识继续被过滤。
- `CastDossier` 中角色别名/重要度/状态路径前缀的展示要一致；不要破坏现有 `CastDossier.full/compact` 的既有断言（如 `world_canon_outline_group_test`）。
- 不要求新增 Critic/多 Agent；如果未来要做，必须可插拔且不作为本次前置。

### 4.4 回滚、分支、备份与删除语义

- 新增 `character_proposals`、`outline_nodes.world_ref/source` 必须纳入：
  - schema v10 迁移（追加 migration，不改旧 migration；写 v9 → v10 迁移测试）；
  - `BackupService` 故事 bundle 与全量备份导出、`BackupRestoreService` 恢复（ID 重映射、旧版本缺字段默认值、故事级联）；
  - 删除故事/世界时的清理（`character_proposals` 随故事级联；`outline_nodes` 已有故事级联）；
  - 删除角色时提案 `character_id` 置空或保留历史，不产生悬空引用。
- 保持 `TurnDao.commit` 的原子性、`precheckCommit` 纯函数、`undoLastMessage` 的版本回滚、swipe 的状态同步；新增写入不要绕过这些机制。
- 外发授权/审计：新增的 `cast` 块属于同一次聊天响应，不新增外发类别；若 utility 模型提取，沿用 `DataCategory.chat` 授权和 `auth.record` 审计；本地解析/预览不产生外发审计。

### 4.5 国际化、可访问性与小修

- 修复状态栏 `_displayValue` 硬编码「是/否」，补 `common.yes/no` 或状态栏专用键；所有新文案中英同步，跑 `l10n_consistency_test`。
- 状态栏管理副标题显示角色名而不是裸 ID；长文本省略但可查看完整内容；触控目标 ≥44px；无 hover-only 操作；适配窄屏/宽屏。
- 检查新增 `cast` 块在流式输出中不会闪现；检查 `regenerateSwipe`、`editMessage`、`undo`、分支切换后 UI 不显示过期提案。
- 不引入新依赖；如确需小工具，优先放在现有 `core/domain` / `core/services` / `core/context`，保持纯函数可测。

## 五、数据迁移、备份与兼容性要求

1. **Schema v10**：
   - `lib/core/persistence/schema.dart`：`kSchemaVersion = 10`，在 `kMigrations` 末尾追加 `Migration(10, ...)`；只做加法（`CREATE TABLE character_proposals`、`ALTER TABLE outline_nodes ADD COLUMN ...`、索引）。
   - 不要修改 v1–v9 的 migration SQL；不要重建已有表。
   - 新增 `test/schema_migration_v10_test.dart`（或沿用现有命名风格），验证 v9 旧库升级后旧数据完整、新表/新列默认值正确、`user_version` 正确。
2. **备份/恢复**：
   - `BackupService` 导出故事时包含 `character_proposals`（或至少 pending/accepted 提案与来源）和 `outline_nodes.worldRef/source`；全量备份同理。
   - `BackupRestoreService` 恢复时重建 ID/引用、兼容旧版本缺字段；旧 v1/v2/v3 备份仍可恢复。
   - 若调整 bundle 版本号，保持对旧版本号的读取；不要只接受新版本。
3. **设置兼容**：
   - `StorySettings.characterIntakeMode` 旧 JSON 缺失回落 `ask`；`StatusBarItem` 新可选字段缺失回落 `auto`；`statusBarItemsCustomized` 语义不变。
4. **数据不丢**：
   - 升级、恢复、删除角色/故事/世界、撤销/分支/swipe 都不能留下悬空角色引用、孤儿提案或错误版本号。
5. **隐私**：
   - 不新增外发类别；不把 API Key 写入数据库；审计目标继续脱敏；本地解析/预览不调用网络。

## 六、测试与验收门禁

### 6.1 建立基线

在修改前运行并记录：

```bash
flutter pub get
flutter analyze --no-pub
flutter test --no-pub
```

记录已有失败（如有），不要把原有问题冒充为本次新增问题；不要在没有实际运行的情况下声称通过。

### 6.2 必须补充的测试

按现有测试风格（`AppDatabase.inMemory()`、`FixedClock`、脚本化 `TextAdapter`、Widget 测试）补充：

**角色收录：**

- `CastProposalParser`：合法 ` ```cast `、缺尾围栏、` ```json ` 围栏、坏 JSON、空列表、部分坏条目、超数量。
- 校验器：空名、超长、重名/别名/persona 冲突、批内重复、证据缺失/不在正文、importance 夹取、别名清理。
- 模式：`off` 不输出契约/不落库/不泄漏；`ask` 生成 pending 不创建角色；`auto` 自动创建；旧设置 JSON 默认 `ask`。
- 提交流程：正文/状态/提案原子提交；确认模式不丢提案；`confirmPatch` 不重复创建；utility 模型路径；未授权零外发、有审计。
- 服务：accept 创建 active 角色 + `extra.aiIntake`；重复接受幂等；拒绝；世界角色上限；删除/撤销/swipe/编辑证据失效；新角色进入 `session.cast` / 群聊 / 状态栏。
- 备份/恢复：提案与 AI 来源往返；旧备份恢复。
- Widget：待确认卡片展示/编辑/加入/拒绝；`auto` 提示；角色卡 AI 标记；双语文案。

**状态栏：**

- 路径解析器：id/name/alias 读写优先级、非法名字跳过、规范路径写回、状态快照不改写。
- 编译器：`_dynamicSpeakerState` 能读 id/name/alias 路径；不泄漏其他角色状态。
- 视图：旁白/群聊/离场时绑定字段可见；头像/名字/主题色；空值「—」；角色卡状态区；管理面板显示角色名。
- 简化：类型化编辑保持类型；预设字段；从现有状态选择；高级模式才显示路径/JSON；`StatusBarItem` 新旧 JSON 往返；`maxStatusBarItems`。
- 回归：现有 `status_bar_worldview_free_test.dart` 的设置往返、值解析、用户状态写入/CAS/快照、默认字段、显式清空全部通过。

**世界大纲：**

- 编译器：世界大纲存在/故事大纲为空时注入世界大纲引导而不是通用无大纲引导；世界大纲为空时行为不变；trace 记录来源；预算紧张时正确让位。
- `digest`：无节点仍为空；有节点包含世界优先提示与 `worldRef`；不重复膨胀。
- `generateFromWorld`：提示词包含世界大纲与映射要求；解析 `worldRef`；坏 JSON 抛 `invalidOutput`；未授权零外发、有审计；追加保留进度、替换重置进度。
- `createStoryWithRuntime`：仍继承模板并拆分节点；旧测试通过；`source` 标记正确。
- 迁移/备份：`outline_nodes` 新列往返；旧备份恢复默认值。
- Widget：世界大纲指导卡片、生成预览/确认、节点来源标记、空状态入口、双语文案。

**通用：**

- `flutter analyze --no-pub`：0 error / 0 warning（现有 deprecated info 不算新错误）。
- `flutter test --no-pub`：全部通过；记录实际用例数。
- `test/l10n_consistency_test.dart` 通过。
- 不新增未被测试覆盖的核心分支；纯函数/服务优先，不要把核心逻辑堆进 Widget。

## 七、推荐实施顺序

1. **基线审查**：读 `docs/architecture.md`、`README.md`、相关源码与测试，运行 analyze/test，记录基线。
2. **领域与持久化**：`cast_proposal.dart`、`CharacterIntakeMode`、`StatusBarItem` 可选元数据、`OutlineNode` 新字段、schema v10 迁移、DAO、备份/恢复。
3. **纯逻辑与编译层**：角色路径解析器、cast 解析/校验、`ContextCompiler` 输出契约/世界大纲引导/trace、`OutlineService` 生成与 digest。
4. **回合管线**：`StorySession` 的 `send`/`retry`/`regenerateSwipe`/`confirmPatch`/`undo` 集成，`TurnDao.commit` 原子写入，`CastIntakeService`。
5. **UI**：状态栏分组/简化/角色卡联动、待确认角色卡、大纲指导入口、设置项、双语。
6. **收尾**：备份/迁移/回归测试、analyze/test、修复回归、报告结果。

## 八、完成后向我报告

请用简洁清单报告：

1. 实际完成的改动（按需求分组）；
2. 新增/修改的主要文件与关键类；
3. schema 迁移与备份格式变化（v9 → v10、旧备份兼容性）；
4. 实际运行的 `flutter analyze --no-pub` 与 `flutter test --no-pub` 结果（真实数字，不要编造）；
5. 你做出的产品默认决策（如默认模式、上限、回滚语义）；
6. 未完成项/已知限制/需要我确认的阻塞问题（如有）。

## 附录 A：关键文件速查

| 关注点 | 优先查看/修改的文件 |
| --- | --- |
| 状态树与路径 | `lib/core/domain/story_state.dart`、`lib/core/domain/state_patch.dart` |
| 回合/提交/事务 | `lib/core/domain/turn.dart`、`lib/core/persistence/turns_dao.dart`、`lib/core/services/story_session.dart` |
| 角色/世界/角色卡 | `lib/core/domain/world.dart`、`lib/core/persistence/worlds_dao.dart`、`lib/features/home/character_card_page.dart`、`lib/features/home/world_editor_page.dart` |
| 状态栏 | `lib/core/domain/story.dart`、`lib/features/play/status_bar.dart`、`lib/features/play/play_page.dart`、`lib/features/settings/settings_page.dart` |
| 上下文编译 | `lib/core/context/context_compiler.dart`、`lib/core/context/cast_dossier.dart`、`lib/core/context/state_view.dart` |
| 大纲 | `lib/core/domain/outline.dart`、`lib/core/services/outline_service.dart`、`lib/core/persistence/outline_dao.dart`、`lib/features/play/outline_sheet.dart`、`lib/features/play/outline_editor_page.dart` |
| 故事创建 | `lib/features/home/story_creation.dart`、`lib/features/home/home_page.dart`、`lib/features/home/world_detail_page.dart` |
| 解析/清洗 | `lib/core/json_x.dart`、`lib/core/domain/narrative_segments.dart` |
| 记忆/可观测 | `lib/core/services/memory_service.dart`、`lib/core/persistence/turns_dao.dart`、`lib/core/context/context_compiler.dart` |
| 迁移/备份 | `lib/core/persistence/schema.dart`、`lib/core/services/backup_service.dart`、`lib/core/services/backup_restore_service.dart` |
| 文案/测试 | `lib/l10n/strings.dart`、`test/status_bar_worldview_free_test.dart`、`test/outline_test.dart`、`test/workshop_outline_test.dart`、`test/world_canon_outline_group_test.dart` |

## 附录 B：默认产品决策（如无额外说明按此执行）

- 角色收录默认模式：`ask`；自动加入必须显式开启；每回合最多 2 个新角色；新角色默认 `importance = 2`。
- 角色提议字段限制：按 1.2 节；证据必须来自本回合清洗后的正文；不修改已有角色。
- 角色卡回滚：pending 提案随消息/回合清理；已接受角色是世界级资产，默认保留，仅在「由被撤销回合自动创建且无任何保留引用」时删除。
- 状态栏：默认简单模式；故事级默认字段仍是地点/时间/天气；角色级预设只添加配置不写初始状态；最大字段数仍为 12；简单模式默认展示前 5 个，其余可展开。
- 状态路径：规范写路径优先 `characters.<characterId>.<field>`；读取兼容 `characters.<name>` / 别名；不修改状态快照中已有真实路径。
- 世界大纲：保留 `extra['outlineTemplate']`；新故事仍自动继承模板；世界大纲修改不自动覆盖已有故事大纲；故事大纲无节点时 `digest` 仍为空，由编译器注入世界大纲引导。
- 不新增模型调用类别、不新增必选模型调用；角色提议优先复用主模型输出或现有 utility 模型调用。

---

# 提示词正文结束
