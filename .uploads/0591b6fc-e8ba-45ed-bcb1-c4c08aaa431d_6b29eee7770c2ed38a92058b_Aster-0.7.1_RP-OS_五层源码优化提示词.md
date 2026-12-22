# Aster 0.7.1 × RP-OS 五层源码优化提示词（AI/Agent 最新技术版）

## 使用方式

将下方「提示词正文」完整复制给具备代码读写与 Flutter 测试能力的 AI，并同时提供 **Aster 0.7.1 完整源码**（`pubspec.yaml`：`version: 0.7.1+9`，SQLite schema v9）。

本提示词依据三部分材料整理：

1. `RP-OS 项目书` v1.0：契约优先、状态权威、可回滚、可观测、评测门禁、灰度发布；
2. `Aster 0.7.1` 实际源码：Flutter + Dart、Riverpod、SQLite、本地优先的互动叙事应用；
3. 当前 AI/Agent 工程方向：时序知识图谱与可溯源记忆、Agentic Memory、结构化工具/动作协议、可预测的 Agent 编排、多 Agent 叙事（Director / Actor / Critic / Planner）、提示词缓存与模型路由、事件驱动与生成式 UI。

执行 AI 必须以手中的实际源码为准。本文中的文件、类名、行为是基线审查结论；如果与源码不一致，先核对实际代码，再调整实现。不要为了追新引入新的重型依赖或云端服务。

---

# 提示词正文

你是一名熟悉 Flutter、Dart、Riverpod、SQLite、移动端本地优先架构、LLM Agent 编排与互动叙事应用的高级工程师。请直接在当前 Aster 项目中完成下述改造，而不是只给建议、伪代码或界面效果图。

先阅读 `docs/architecture.md`、`README.md`、`HANDOVER.md`、`lib/` 与 `test/` 的关键实现，运行一次基线检查，给出简短实施计划后立即实施。若某项已经实现，应复用并补齐缺口，不要重复造一套平行系统。

## 〇、总原则与五层路线

### 0.1 RP-OS 的核心判断

> **LLM 不是世界状态的修改者，而是 ActionIntent / StateDelta 的提议者；权威世界状态由确定性服务校验、提交、回滚。**

所有改造必须服从：

1. **契约优先**：模型输出是待校验提议，不是直接生效的事实；`state` / `cast` / `outline` / 记忆摘要都必须有明确、可验证的契约。
2. **状态权威**：`StoryState`、`characters`、`story_outlines` / `outline_nodes`、`memory_records` 是唯一权威数据源；不要维护第二套影子状态。
3. **可回滚**：沿用现有快照、版本号、CAS、撤销、swipe、分支机制；新增角色、提案、记忆、大纲进度不能破坏它们。
4. **可观测**：生成 trace、外发审计、token、TTFT、记忆召回诊断、补丁校验问题必须可查看、可解释。
5. **评测门禁与灰度**：新增自动行为默认保守、可关闭/显式开启；用确定性单元/Widget 测试锁住关键行为。
6. **本地优先与最小外发**：解析、校验、预览、UI 展示都在本地完成；不要为了解析角色卡、展示状态或生成诊断额外调用模型。

### 0.2 最新技术方向与 Aster 的映射（概念参考，不是强制依赖）

| 技术方向 | 代表概念 | 在 Aster 中的落地方式 |
| --- | --- | --- |
| 时序知识图谱 / 可溯源记忆 | Zep/Graphiti 的 valid_at / invalid_at、provenance；Mem0 的 user/agent/session 作用域；Letta/MemGPT 的核心记忆与归档记忆 | 复用 `MemoryRecord` 的 `fromSeq`/`toSeq`、`status`、`conflictKey`、`supersedesId`、`scope`、`meta`；用 SQLite + FTS5 + 结构化 `meta` 实现时序有效性、来源、冲突裁决和实体关联，不引入向量库/图数据库。 |
| Agentic Memory | A-MEM 的动态索引/链接/记忆演化；生成式 Agent 的 reflection/consolidation | 在现有摘要/滚动整理中增加结构化事实、实体链接、合并与反思；不新增必选模型调用，不做静默改写。 |
| 结构化动作 / 工具协议 | MCP、JSON Schema、function calling、Agent Skills | 将 ` ```state ` / ` ```cast ` / ` ```outline ` 统一为可注册的 Action 契约（解析、校验、提交、trace），保持现有 fenced block 格式兼容；不要求引入 MCP Server。 |
| Agent 编排 | 确定性状态机 + 可选 LLM Planner；Scene Manager；Model Router | 把 `StorySession` 的隐式流程显式化为可测试的阶段：准备 → 编译 → 生成 → 提取 → 校验 → 确认 → 提交 → 派生；复用 `StorySession`、`GroupChatRunner`、`ContextCompiler`，不引入 LangGraph/LangChain 等新框架。 |
| 多 Agent 叙事 | AdaMARP 的 Actor / User Model / Scene Manager；Agents' Room 的规划/写作分工；生成式 Agent 的反思 | 先做确定性 Director/Scene Manager + 现有角色 Actor + 可选 Critic/Planner；Agent 之间通过共享世界状态/记忆/大纲协作，不做自由聊天式 agent-to-agent 对话。 |
| 推理成本与延迟 | prompt caching、模型路由/级联、自适应推理预算、token budget、流式输出、服务端 speculative decoding | 复用主/副模型、稳定前缀、预算裁剪、降级重试；增加按任务路由、缓存友好布局、TTFT/token 观测；不把语义缓存用于正文生成。 |
| 事件驱动 / 生成式 UI | AG-UI / A2UI 的流式事件与结构化 UI 载荷、human-in-the-loop | 扩展 Flutter 内部事件流与结构化卡片（待确认补丁、角色提议、大纲指导、诊断）；模型只产出结构化数据，客户端用已知 Widget 渲染，不执行任意 HTML/JS。 |

### 0.3 五层结构

请按以下五层组织实现与测试，后一层依赖前一层：

```text
第一层：记忆与身份一致性
  └─ 角色身份、别名、记忆作用域、时序有效性、召回、角色自动收录的身份校验

第二层：世界状态与 Agent 编排
  └─ 权威状态、Action 契约、TurnOrchestrator/SceneManager、世界大纲→故事大纲、工具/插件边界

第三层：多 Agent 叙事
  └─ Director / Actor / Narrator / Planner / 可选 Critic、群聊调度、叙事线程与大纲推进

第四层：推理成本与延迟
  └─ ModelRouter、提示词缓存、预算与降级、utility 单次提取、TTFT/成本观测

第五层：前端沉浸交互
  └─ 事件流、状态栏可见性与简化、角色提议/补丁/大纲卡片、AVG 阅读面、诊断面板
```

### 0.4 硬约束

1. 不换技术栈：Flutter + Dart、Riverpod、`go_router`、原生 `sqlite3` + 手写 DAO/迁移、手写 `AppStrings` 双语表；不引入 `build_runner`、`drift`、`gen-l10n`、向量数据库、图数据库或新的 Agent 框架。
2. 不新建平行系统：角色写 `characters`；状态写 `StoryState`；大纲写 `story_outlines` / `outline_nodes`；记忆写 `memory_records`；设置写 `stories.settings` JSON。新增字段优先复用现有 JSON 列；确需查询/级联/备份的实体才加表/列。
3. 数据库迁移只做加法：追加 migration、提升 `kSchemaVersion`；旧库升级不丢数据，旧备份仍可恢复。
4. 保持既有不变式：玩家输入不被裁剪、分支 CAS、撤销与 swipe 状态同步、上下文预览与发送同源、密钥不入库、外发审计目标脱敏、补丁校验/锁定事实/证据核对、`maxOps`/`maxValueBytes` 限制不被绕过。
5. 默认保守：AI 自动添加角色默认询问；自动加入必须玩家显式开启；Critic/Planner 等额外 Agent 默认不增加必选模型调用。
6. 双语言、响应式、可访问性：新文案中英同步；适配 375–430px 手机与 ≥1024px 宽屏；触控目标 ≥44px；无 hover-only 操作；处理安全区、软键盘、长文本。
7. 不虚构验证结果：实际运行 `flutter analyze --no-pub`、`flutter test --no-pub`，记录真实数字。

### 0.5 基线现状与关键文件

| 模块 | 位置 | 现有能力 |
| --- | --- | --- |
| 状态模型 | `lib/core/domain/story_state.dart` | `StoryState` canonical JSON；`validatePath` 路径段 `[A-Za-z0-9_-]+`；`leafPaths()`。 |
| 状态补丁 | `lib/core/domain/state_patch.dart` | `PatchOp` / `StatePatch` / `PatchEngine.validate/apply`；支持 `set/merge/remove/increment/append/appendUnique`；锁定事实、证据核对、值体积/操作数限制。 |
| 回合提交 | `lib/core/domain/turn.dart`、`lib/core/persistence/turns_dao.dart` | `precheckCommit` 纯函数；`TurnDao.commit` 单 `db.write` 事务做 CAS、消息、快照、补丁记录、幂等 ledger、turn 状态。 |
| 会话编排 | `lib/core/services/story_session.dart` | `send` 流式生成 → 解析 ` ```state ` / ` ```outline ` → 校验 → `_commitReply`；`confirmPatch`；`setUserStateValue`；`undoLastMessage`；`regenerateSwipe`；`swipeTo`；`forkAt`。 |
| 故事设置/状态栏模型 | `lib/core/domain/story.dart` | `StorySettings` 存 `stories.settings` JSON；`StatusBarItem`（label/path/characterId）；`kDefaultStatusBarItems`；`StateWriteMode`；`maxStatusBarItems = 12`。 |
| 状态栏 UI | `lib/features/play/status_bar.dart` | `StatusBarView` 40px chip 条；`StatusBarSheet`；`parseStatusBarValue`；角色绑定字段只在 `speakerId` 匹配时显示；`_displayValue` 硬编码中文「是/否」。 |
| 播放页/控制器 | `lib/features/play/play_page.dart`、`lib/features/play/play_controller.dart` | `PresenceBar`、`StatusBarView`、`_PendingPatchCard`；`PlayState.pending/pendingProposal`；`_finishTurn`。 |
| 上下文编译 | `lib/core/context/context_compiler.dart` | `CompileRequest`、固定 system 前缀、预算分配、`_outputContract`、`_worldFacts`、`_stateSnapshot`、`_dynamicSpeakerState`、`buildOutlineFreeGuide`、`GenerationTrace`。 |
| 世界/角色 | `lib/core/domain/world.dart`、`lib/core/persistence/worlds_dao.dart` | `World.outline` 存 `extra['outlineTemplate']`；`Character` 有 `importance` / `aliases` / `extra` / `themeColor` / `memoryKey` / `identityId`；`WorldDao.upsertCharacter`、`deleteCharacter`。 |
| 角色卡页面 | `lib/features/home/character_card_page.dart`、`lib/features/home/world_editor_page.dart` | 角色卡展示/编辑/导出；世界编辑器增删改角色；目前无 AI 来源标记、无角色状态栏字段区。 |
| 记忆 | `lib/core/domain/memory.dart`、`lib/core/services/memory_service.dart`、`lib/core/persistence/memory_dao.dart` | 四层记忆（immediate/scene/arc/canon）、三种认知视角、story/character scope、`meta` 结构化摘要、`status`/`conflictKey`/`supersedesId`、`fromSeq/toSeq`、`recallForTurn`、`recall` 诊断。 |
| 大纲 | `lib/core/domain/outline.dart`、`lib/core/services/outline_service.dart`、`lib/core/persistence/outline_dao.dart` | `StoryOutline`（text/enabled/minTurns/maxTurns）+ `OutlineNode`（position/title/detail/status/completedSeq）；`splitText`、`digest`、`applyReport`、`generateOutline`、`generateSequel`、`aiSplit`、`metrics`。 |
| 故事创建 | `lib/features/home/story_creation.dart` | `createStoryWithRuntime`；若 `world.extra['outlineTemplate']` 非空，复制为故事大纲并拆分节点。 |
| 群聊 | `lib/core/services/group_chat.dart` | `GroupChatScheduler` 按重要度/点名/久未发言/目标/禁区加权；`GroupChatRunner` 串行生成多个角色回合。 |
| 可观测 | `lib/core/context/context_compiler.dart`、`turns.trace_json`、`outbound_audit` | `GenerationTrace`、召回诊断、token 估算、外发审计；已有 `trace_json` 持久化。 |
| 数据库/备份 | `lib/core/persistence/schema.dart`、`lib/core/services/backup_service.dart`、`lib/core/services/backup_restore_service.dart` | `kSchemaVersion = 9`；故事 bundle `formatVersion: 3`；全量备份 `formatVersion: 2`；兼容旧备份。 |
| 文案/测试 | `lib/l10n/strings.dart`、`test/` | 手写中英双语；`l10n_consistency_test.dart`；`status_bar_worldview_free_test.dart`、`outline_test.dart`、`workshop_outline_test.dart`、`world_canon_outline_group_test.dart`、`memory_context_overhaul_test.dart` 等。 |

---

## 第一层：记忆与身份一致性

### 1.1 目标

解决长对话中的身份漂移、记忆串味、角色知识泄漏、同名角色误合并、记忆过期/冲突无解释等问题。原则：

- **记忆是带作用域、时间有效性和来源的证据，不是无边界的聊天摘要**；
- **角色身份以稳定 ID 为锚，名字/别名只是可变的检索入口**；
- **新事实可以演化旧记忆，但必须可追溯、可裁决、可回滚，不能静默改写正史**；
- **不引入向量数据库/图数据库**：用现有 SQLite、FTS5、结构化 `meta`、`conflictKey`、`supersedesId` 实现时序知识图谱的核心语义。

### 1.2 记忆模型：时序、来源、类型与链接

复用 `MemoryRecord` / `MemoryDao` / `MemoryService`，不新建平行记忆表。优先扩展现有 `meta_json` 和查询/召回逻辑：

1. **结构化 `meta` 约定**（向后兼容，旧记录缺失时按默认处理）：
   - `memoryType`：`episodic`（事件）/ `semantic`（事实）/ `procedural`（习惯/规则）/ `relationship`（关系）；
   - `entities`：涉及的稳定实体引用（角色 ID/名字/别名、地点、物品等）；
   - `relations`：`[{subject, predicate, object, confidence}]`，用于关系事实与冲突裁决；
   - `validFromSeq` / `validToSeq`（或复用 `fromSeq` / `toSeq`）：事实有效窗口；
   - `confidence`：0–1，摘要推断值低于玩家确认值；
   - `evidence` / `sourceMessageIds`：来源片段/消息，支持「为什么记得」；
   - `consolidatedFrom`：由哪些旧记忆合并/演化而来；
   - `supersedesId` 继续使用现有列，不要重复造字段。
2. **记忆写入**：
   - 现有 `MemoryService` 摘要已要求模型输出 events/facts/promises/foreshadowing/relationships/knowledge/quotes。扩展解析：把 facts/relationships 写入 `meta.memoryType/entities/relations`，把 knowledge 继续写 `knowledge_entries`；
   - 同一 `conflictKey` 的新事实：不静默覆盖；保留旧记录并 `superseded`，新记录写 `supersedesId`；玩家确认/正史 pin 优先；
   - 摘要/整理仍走现有授权与审计；不新增必选模型调用；合并/链接尽量在现有摘要调用内完成，或使用纯本地规则；
   - 记忆写入必须幂等（按 `sourceTurnId`/内容哈希去重），重复提交/confirmPatch 不产生重复。
3. **记忆召回**：
   - 在现有 `recallForTurn` 的相关度/重要度/新近度/层权重/正史加权上，增加：
     - **实体命中**：查询中的角色名/别名/地点/物品命中 `meta.entities` 时加权；
     - **时序有效**：当前 seq 不在 `validFromSeq..validToSeq` 内的事实降权或过滤（除非玩家查看历史）；
     - **来源可信**：玩家确认/正史 > 模型摘要推断；`pending`/`conflict` 降权并带标签；
     - **知识隔离**：继续严格按 `cognition`、`characterId`、`awayCharacterIds` 过滤；其他角色私有记忆不得进入当前发言者上下文。
   - 召回诊断继续进入 `GenerationTrace`：选中/跳过原因、分数、时效/冲突原因；UI 在第五层展示。
4. **记忆演化/反思（可选但推荐，复用现有滚动摘要）**：
   - 每次滚动摘要时，把新事实与同一实体/`conflictKey` 的旧记忆做确定性链接/合并；
   - 生成一条简短的「关系/状态变化」反思记录（仍写 `memory_records`，layer 可为 `arc`/`canon`），不要凭空创造未发生事实；
   - 不自动把故事私有记忆提升为跨故事共享；共享角色记忆仍需玩家确认或明确规则。

**验收**：同一事实在旧 seq 有效、新 seq 被替代时，召回只给当前有效版本；旧版本可追溯但不污染当前上下文；角色 A 的私有记忆不出现在角色 B 的提示词；别名查询能召回同一实体的记忆；重复提交不产生重复记忆；诊断能解释每条选中/跳过原因。

### 1.3 身份一致性：稳定 ID、别名与角色锚点

1. **统一角色身份解析**：
   - `Character.id` 是稳定主键；`identityId`/`memoryKey` 只用于玩家显式关联的跨故事同一人；同名但不同 ID 不得自动合并；
   - 新增 `CharacterStateResolver`（建议 `lib/core/context/character_state.dart` 或 `story_state.dart` 内）：
     - 读取候选顺序：`characters.<id>.<field>` → `characters.<name>.<field>` → `characters.<alias>.<field>`；
     - 只接受通过 `validatePath` 的候选；旧名字路径非法时跳过，写入使用规范 `characters.<id>.<field>`；
     - 若已有合法旧路径，优先写回旧路径以保持连续性；否则写规范 ID 路径；
     - 所有写入仍走 `StorySession.setUserStateValue` 的 CAS/快照/`PatchSource.user` 流程。
   - 更新 `ContextCompiler._dynamicSpeakerState` 使用同一解析器（目前只查 name 再 id、忽略别名）；`_stateSnapshot` 保留真实路径，不改写模型回写地址。
   - 更新 `CastDossier` / `_outputContract`：给模型明确角色状态路径前缀 `characters.<id>`，减少模型写 `actors.hina.mood` 之类不一致路径；同时保留对旧路径的读取兼容。
2. **角色锚点（Persona Anchor）**：
   - 复用 `CastDossier.full/compact`、`Character` 的 `role/persona/appearance/speechStyle/goals/forbidden/speechExamples/importance/aliases`，为当前发言者/核心角色注入稳定、紧凑的「身份锚点」；
   - 明确提示词优先级：`当前状态快照 > 正史/角色设定 > 场景/剧情摘要`；角色状态与旧摘要冲突时以已提交状态为准；
   - 离场角色不主动出场、不隔空喊话；新角色默认 `importance = 2`，不压过核心角色；
   - 不在每次生成中重复整张长卡，控制 token；锚点只放稳定字段，动态状态放在易变尾部。
3. **知识隔离**：
   - `KnowledgeEntry` 继续按 `characterId` 作用域注入；新收录角色不得天然知道玩家/其他角色秘密；
   - 离场角色私有记忆/知识继续被过滤；共享角色记忆严格按当前发言者认知返回。
4. **可选的身份一致性检查**：
   - 第三层的可选 Critic 可检查 OOC/身份漂移，但默认不增加必选模型调用；
   - 先用确定性规则：状态路径未知角色、角色名/别名冲突、被锁定事实冲突、知识越界等，写入 trace/warning。

### 1.4 AI 剧情角色自动收录（身份生命周期）

这是「身份一致性」的写入入口：模型在剧情中提议新角色，玩家许可后成为正常 `Character`。

1. **输出契约**：在 `ContextCompiler._outputContract` 中按故事设置追加 ` ```cast ` 块（仅当 `characterIntakeMode != off`；即使 `allowModelStateWrites == false`，角色提议也应独立按该模式工作）：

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

2. **解析与清洗**：
   - 新增纯函数 `CastProposalParser`（容错 ` ```json `、缺尾围栏、尾逗号/单引号；整块坏 JSON 返回空，不失败回合）；
   - `sanitizeProse` / `_dropFences` 增加 `cast`，`StorySession.send` 的 `stripFencedBlock` 链移除 `cast`，`regenerateSwipe` 候选正文也移除；流式输出绝不能闪现该块；
   - 证据核对使用清洗后的正文，复用 `PatchEngine` 的 squash 逻辑。
3. **确定性校验**：
   - `name` 去空白非空，≤40 字符，无换行/控制字符；不等于旁白/玩家 persona/现有角色 `name`/`aliases`（忽略大小写与首尾空白）；
   - 批内名字/别名不重复；`aliases` 不含 `name`；`importance` clamp 1–5，默认 2；`isNarrator=false`；`status=active`；
   - 字段长度上限：role ≤120、persona ≤2000、appearance ≤1000、speechStyle ≤500、background ≤2000；goals/aliases ≤8；
   - `evidence` 必须非空且出现在本回合清洗后的正文；每回合最多 2 条；每个世界活跃角色建议上限 50；
   - 只创建新角色，不更新/覆盖已有角色；重复匹配记录 `duplicate_character`。
4. **权限模式**：`StorySettings.characterIntakeMode`（`off` / `ask` / `auto`，默认 `ask`，存 `stories.settings` JSON，旧数据缺失回落 `ask`）：
   - `off`：不输出契约，忽略块，仍清洗；
   - `ask`：校验后写 pending 提议，不创建角色；
   - `auto`：玩家显式开启后，校验通过自动创建角色（可写 pending 后立即接受），开启时弹确认说明。
5. **持久化与提交**：
   - schema v10 新增 `character_proposals`（id、story_id、branch_id、turn_id、message_id、payload_json、status、character_id、created_at、resolved_at；story 级联、turn 索引）；
   - 接受时在 `db.write` 事务里重新检查重名/别名/persona 冲突，创建 active `Character`（`worldId = story.worldId`、`sortOrder` 末尾、`extra.aiIntake` 记录来源故事/分支/回合/消息/证据），更新提案；
   - 推荐把 pending 提议写入放进 `TurnDao.commit` 同一事务（`CommitRequest` 可加可选列表）；至少提交后立即幂等写入，提案失败不能失败正文；
   - `stateWriteMode == confirm` 时，角色提议必须随正文的 `messagesOnly` 提交一起持久化，不能等 `confirmPatch`；
   - utility 模型模式下复用同一次副模型调用同时输出 `state` + `cast`，不新增请求；授权/审计沿用 `Chat`。
   - 撤销/删除清理 pending 提议；已接受角色是世界级资产，默认保留；仅当由被撤销回合自动创建且无任何保留消息/记忆/知识引用时删除（复用 `WorldDao.deleteCharacter` 语义）；分支不复制 pending 提议。
   - 编辑消息/切换 swipe 后，若证据不再出现在当前正文，pending 提议自动 `dismissed`。
6. **UI 放在第五层**：待确认卡片、编辑后加入、自动加入提示、角色卡 AI 来源标记；不要在本层堆 Widget。

**验收**：`ask` 不创建角色直到玩家确认；`auto` 合法提议创建、非法提议不创建且不失败回合；重名/别名/证据不匹配被拒；确认模式不丢提议；新角色进入 `session.cast`、群聊、状态栏、上下文；备份/恢复保留来源；旧备份可恢复。

---

## 第二层：世界状态与 Agent 编排

### 2.1 目标

把 Aster 现有的「隐式回合流程」升级为可测试、可观测、可扩展的 Agent 编排，同时保持状态权威与本地优先：

- 世界状态只由确定性服务校验/提交/回滚；
- 模型的所有结构化输出统一为 Action 提议；
- 场景管理（在场角色、当前大纲节点、节奏、活跃发言者）成为显式、可测试的纯逻辑；
- 世界大纲真正指导故事大纲；
- 不引入完整 Agent 框架；在 `StorySession` / `GroupChatRunner` / `ContextCompiler` 上做薄抽象。

### 2.2 权威状态与 Action 契约

1. **统一 Action 概念**（可在 `lib/core/domain/action.dart` 或 `lib/core/services/action_registry.dart` 定义轻量结构）：
   - `ActionSpec`：`name`（`state.patch` / `cast.propose` / `outline.report`）、`fenceTag`、`schemaVersion`、`parse`、`validate`、`commit`、`traceSource`；
   - `ActionProposal`：解析后的候选 + 来源 turn/message + 校验结果；
   - 现有 `StatePatch`、`CastProposal`、`OutlineReportResult` 保持现有公开类型/测试兼容，只是被注册进统一接口；
   - 不要改变现有 ` ```state ` / ` ```outline ` 文本格式；新增 ` ```cast ` 按第一层契约。
2. **状态权威不变式**：
   - `PatchEngine.validate/apply` 仍是唯一状态变更入口；`precheckCommit` 保持纯函数；`TurnDao.commit` 保持单事务 CAS；
   - 世界规则/锁定事实/证据核对继续生效；模型补丁不得绕过 `maxOps`、`maxValueBytes`、路径校验；
   - 用户状态编辑走 `setUserStateValue`（CAS + snapshot + user patch），不要在前端直接改 `StoryState`；
   - 可选增加确定性状态约束：角色状态路径必须指向已知角色 ID/别名（未知路径给 warning 而非直接拒绝，保持开放世界兼容）；`characters.<name>` 旧路径读取兼容，规范写入优先 ID。
3. **可回滚与审计**：
   - 每个 Action 的接受/忽略/失败原因写入 trace 或日志；
   - 状态快照、补丁记录、撤销/swipe/分支语义不变；
   - 新增 Action 的持久化必须可备份/恢复（见跨层章节）。

### 2.3 TurnOrchestrator 与 SceneManager（薄抽象）

不要把逻辑搬进新的重框架；从现有流程中抽取可测试的纯函数/服务：

1. **`SceneSnapshot`**（纯数据）：
   - 故事/分支/当前状态 revision/场景状态（`scene.*`）；
   - 在场角色（`cast` 减去 `awayCharacterIds`）、离场角色、当前发言者/最近发言者；
   - 当前故事大纲节点、`world.outline` 是否存在、`pacing`、回合阶段（无大纲时的 replyCount 阶段）；
   - 当前激活的 `NarrativeThread` / 最近记忆摘要；
   - 当前可用模型/预算/授权状态（可选）。
2. **`TurnPlan`**（纯数据 + 确定性构建）：
   - 本回合谁发言（单人或群聊 `SpeakerPlan`）；
   - 需要注入的上下文类别与优先级（世界/角色/状态/大纲/记忆/世界书/插件）；
   - 使用的主/副模型任务（`prose` / `utilityExtract` / `summary` / `outline` / `critic`）；
   - 本回合预算（context/output/reserved）与降级策略；
   - 预估/实际 trace 归因。
3. **`TurnOrchestrator`**：
   - 复用 `StorySession` 作为执行器，把 `_prepare → stream → parse → validate → confirm → commit → derive` 显式化；
   - 允许 `PlayController` / `GroupChatRunner` 通过同一编排入口提交单人或群聊回合；
   - 保持 `StorySession.send`、`retryLastTurn`、`confirmPatch` 等现有签名兼容（内部委托新阶段即可）；
   - 所有阶段可被脚本化 `TextAdapter` 测试，不依赖 Widget。
4. **`SceneManager`**：
   - 负责在场/离场、场景切换、当前大纲节点、节奏提示、角色出场建议；
   - 默认用确定性规则（现有 `PresenceBar`、`awayCharacterIds`、`GroupChatScheduler`、`OutlineService.metrics`），可选 LLM 规划放在第三层且默认关闭；
   - 场景状态变化仍通过 `StatePatch` 提交，不直接写 `StoryState`。
5. **工具/插件边界**：
   - 复用 `PluginManager` 的 `PromptNote` / 结构化 prompt notes；模型不能执行任意工具/代码；
   - 内部 Action（state/cast/outline）就是受控工具调用；如需扩展，先在 `ActionRegistry` 注册 schema/validator/commit，不要给模型开放任意文件/网络操作；
   - 插件仍走现有权限/日志/授权，不新增网络外发类别。

### 2.4 世界大纲指导故事大纲

1. **语义**：
   - 世界大纲（`World.outline`，存 `worlds.extra['outlineTemplate']`）= 宏观世界主线、时代/规则约束、不可偏离的世界事实、可选模板；世界级共享；
   - 故事大纲（`StoryOutline` + `OutlineNode`）= 具体故事的推进计划，节点可完成/跳过/回滚；
   - 保留 `extra['outlineTemplate']` 和 `createStoryWithRuntime` 现有「新故事自动继承模板并拆分节点」行为；不要静默覆盖已有故事大纲。
2. **生成与派生**（`OutlineService`）：
   - 新增 `generateFromWorld(Story story, {bool includeExisting = false})`：提示词明确世界大纲是上位约束、故事节点必须服务世界大纲的至少一个阶段/约束、不得改写世界规则；输入世界/角色/persona/简介/已有大纲与进度/最近剧情；输出 ` ```json ` 数组 `[{"title","detail","worldRef"}]`，6–12 个节点；坏 JSON 抛 `invalidOutput`；沿用 `_complete` 的授权与审计；
   - `generateOutline` 在世界大纲非空时走该指导提示词（保持返回 `String` 兼容）；`generateSequel` 同样带入世界大纲/当前大纲/已完成节点；
   - `aiSplit` 保持「只拆分不新增剧情」，可接受可选 `worldRef`；不要因旧输出缺 `worldRef` 失败；
   - 结果先预览，确认后 `replaceNodes`（提示重置进度）或 `appendNodes`（保留进度）。
3. **节点来源**（schema v10 纯加法）：
   - `outline_nodes` 增加 `world_ref TEXT NOT NULL DEFAULT ''`、`source TEXT NOT NULL DEFAULT 'manual'`；
   - `OutlineNode` 增加 `worldRef`/`source`，同步 `OutlineDao`、备份/恢复；旧备份回落默认值；
   - UI 显示来源/关联标记；AI 生成但无 `worldRef` 显示「未关联世界大纲」提示，不阻塞。
4. **运行时**：
   - `OutlineService.digest`：故事无节点仍返回空（保持现有测试）；有节点时增加「故事大纲服从世界大纲；冲突以世界大纲/世界规则为准」提示，并显示当前/后续节点的 `worldRef`；不要重复整段世界大纲；
   - `ContextCompiler`：`_worldFacts` 已有世界大纲；guardrails/world facts 增加优先级语句；
   - 当 `outlineDigest` 为空但 `world.outline` 非空时，不要注入通用 `buildOutlineFreeGuide`；改为世界大纲引导块（`buildWorldOutlineGuide`：无独立故事大纲，以世界大纲为主线，按开局/展开/深化/推进新章给节奏；预算紧张整块让位；进入 trace，source 如 `outline.world`）；世界大纲也为空才用原引导；
   - 世界大纲修改不自动覆盖已有故事大纲；UI 提供显式「按世界大纲更新/重新生成」并预览确认。
5. **验收**：世界大纲存在、故事大纲为空时注入世界大纲引导而非通用无大纲引导；`digest` 无节点仍空；`generateFromWorld` 授权/审计/预览/追加/替换正确；v9→v10 迁移与旧备份兼容；`workshop_outline_test` 继续通过。

---

## 第三层：多 Agent 叙事

### 3.1 目标与边界

参考 AdaMARP 的 Actor / User Model / Scene Manager、Agents' Room 的规划/写作分工、生成式 Agent 的 reflection/planning，但**不要把这些当成必选的重型多 Agent 系统**：

- 默认路径仍是「单 Narrator 或现有群聊」，不增加必选模型调用；
- 多 Agent 角色通过共享权威状态（`StoryState` / `memory_records` / `outline_nodes`）协作，不做自由文本的 agent-to-agent 对话，避免成本、延迟和一致性失控；
- 所有 Agent 输出仍是提议，不直接改状态；
- 多 Agent 行为必须可关闭/可配置，并在 trace 中可解释。

### 3.2 Agent 角色（轻量、可插拔）

1. **Director / Scene Manager**（默认确定性，可选 LLM）：
   - 输入 `SceneSnapshot` + 玩家输入；
   - 输出 `ScenePlan`：本回合场景目标/节拍、允许发言者、发言顺序/上限、是否推进大纲节点、是否触发场景切换；
   - 默认复用 `GroupChatScheduler`、`OutlineService.metrics`、`awayCharacterIds`、`pacing`，不调用模型；
   - 可选 LLM 规划（utility 模型）仅作为专家设置，输出结构化 JSON，失败回退确定性规则；授权/审计走现有链路。
2. **Character Actor**：
   - 复用现有 `StorySession.send(speaker: character)` 与 `GroupChatRunner`；
   - 每个角色只看到自己的知识/私有记忆/状态；角色间不共享隐藏上下文；
   - 角色发言仍受 `Character` 重要度、别名、目标、禁区、口吻、台词样本约束；新收录角色默认 importance 2，避免抢戏；
   - 角色状态通过第一层的统一路径读取/写入。
3. **Narrator**：
   - 现有旁白/叙述者路径；负责场景、动作、氛围、转场；
   - 不替玩家做决定，不写玩家内心独白；保持视角/文风。
4. **Planner / Outline Agent**：
   - 复用 `OutlineService`：世界大纲 → 故事大纲、续纲、智能拆分、节点完成报告；
   - 复用 `NarrativeThread` 的叙事线/伏笔/关系推进；不新建第二套大纲；
   - Planner 的产出必须先预览/确认，不静默替换已有进度。
5. **Critic / Continuity Reviewer（可选，默认关闭）**：
   - 复用 `utilityProvider` 或显式开启的专家设置；输出结构化问题列表：`{severity, code, characterId, messageId, evidence, suggestion}`；
   - 检查：角色 OOC/身份漂移、知识越界、与世界规则/锁定事实冲突、与当前大纲节点严重偏离、记忆矛盾；
   - **不直接改写正文、不阻塞提交**；默认在提交后异步运行或按需运行，问题进入诊断面板/警告；玩家可选择重新生成或忽略；
   - 不新增必选模型调用；授权/审计沿用 `Chat`；无授权时静默跳过；
   - 先用确定性检查（未知角色状态路径、锁定事实冲突、别名冲突、知识泄漏）作为零成本 Critic。
6. **Memory Curator / Reflector**：
   - 复用 `MemoryService` 的摘要/滚动整理；第一层的记忆演化/反思在这里执行；
   - 不额外调用模型；摘要失败不影响已提交回合。

### 3.3 群聊调度优化（现有 `GroupChatRunner` 上增强）

- 保留 `GroupChatScheduler` 的确定性、可测试特性；扩展权重/约束：
  - 在场/离场（`awayCharacterIds`）继续排除；
  - 玩家点名/别名命中优先；
  - 场景相关性：角色目标/关系/当前场景关键词命中加权；
  - 重要度、久未发言、上一位发言者惩罚（现有）；
  - 新加入角色默认 importance 2，不因“新”获得过高权重；
  - 每回合最大发言人数仍受 `groupMaxSpeakers`（1–4）限制；不要所有角色轮流刷屏。
- `GroupChatRunner`：
  - 第一位发言者存储玩家消息，后续回合不重复插入玩家气泡（现有）；
  - 每个角色回合独立走 `StorySession.send`，独立状态/提案/记忆；群聊中一个角色回合失败不应无限重试其他角色；
  - `GroupPlanEvent` / `GroupTurnEvent` / `GroupFinishedEvent` 继续供 UI 消费；可增加 `ScenePlan` 摘要字段，不破坏现有监听。
- 可选 Director LLM：
  - 仅在群聊且专家设置开启时，用 utility 模型产出 `ScenePlan` JSON；失败/超时回退启发式；不阻塞首字；trace 记录决策。

### 3.4 叙事规划与涌现

- **大纲推进**：当前节点/`worldRef`/硬指标/节奏继续由 `OutlineService` 驱动；模型 ` ```outline ` 报告只标记 pending 节点完成，用户手动决定永远优先；撤销/swipe 回滚完成进度（现有）。
- **叙事线程**：复用 `NarrativeThread`/`NarrativeDao`；不要新增平行线程表；Planner 可建议推进但需用户确认。
- **玩家 Agency**：多 Agent 不得替玩家做决定或强行推进剧情；结尾停在可回应动作/话语/悬念（现有 guardrails）。
- **涌现而非脚本化**：世界大纲给约束、故事大纲给方向，具体对话/行动由角色 Actor 与玩家互动产生；不要让 Critic/Planner 把故事写成固定剧本。
- **验收**：
  - 群聊确定性调度在现有测试下保持/增强；新角色加入后下一回合可被调度但不抢戏；
  - 角色知识隔离、离场过滤、玩家消息只存一次、失败不串台；
  - Critic 默认不调用模型；开启后输出结构化问题、不阻塞提交、有审计；
  - 世界大纲→故事大纲→节点推进→撤销/swipe 回滚闭环。

---

## 第四层：推理成本与延迟

### 4.1 目标

在不牺牲一致性的前提下，把 TTFT、每轮 token、模型调用次数、缓存命中、降级行为变成可观测、可预算、可优化：

- 默认路径不增加额外模型调用；
- 主模型只负责正文；副模型（utility）负责状态/角色提取、摘要、大纲、可选 Critic；
- 保持静态前缀稳定以利用 provider prompt caching；
- 能降级、能记录、能解释。

### 4.2 ModelRouter（复用主/副模型与 Provider 能力）

在 `lib/core/services/model_router.dart`（或 `StorySession` 内聚服务）实现轻量任务路由，不改变现有 Provider/Adapter 协议：

| 任务 | 默认模型 | 说明 |
| --- | --- | --- |
| `prose` | 故事主模型 | 正文生成，流式 |
| `utilityExtract` | 副模型（若配置），否则主模型 | 一次调用同时提取 `state` + `cast`；无副模型时主模型输出块 |
| `summary` | 副模型，否则主模型 | 现有记忆滚动摘要；授权 `DataCategory.memory` |
| `outline` | 副模型，否则主模型 | 世界大纲→故事大纲、续纲、AI 拆分 |
| `critic` | 副模型，否则不启用 | 可选 Critic；默认关闭 |
| `imagePrompt` | 副模型，否则主模型 | 现有出图提示词服务 |

要求：

- 复用 `StorySettings.useUtilityModel` / `utilityProviderId` / `utilityModelId`、`ProviderProfile`、`SamplingPlan`；新增任务级 `maxTokens`/temperature/可选 reasoning effort（仅当 adapter 支持，不支持则省略，不发送假参数）；
- 解析 provider/model 时检查 `enabled`、`kind.isTextKind`、`capabilities.text`；无可用模型时按现有 `requireTextProvider` 行为报错；
- 可选 fallback provider：仅当玩家配置了备用且授权允许时使用；失败/降级写入 trace，不静默切换；
- 每次调用继续走 `AuthorizationService.assertAllowed` + `auth.record`；审计记录真实 model/destination/estimated tokens。

### 4.3 提示词缓存与上下文布局

- 复用 `ContextCompiler` 的固定 system 前缀、槽位顺序和预算；**不要把当前时间、随机数、易变状态放进静态前缀**（现有 `now` 只在尾部宏使用，保持）。
- 现有 `_stateSnapshot` 在固定前缀中会随状态变化；不要直接破坏现有前缀测试。优先：
  1. 在 trace 中记录 `prefixHash` / 可缓存 token 估算 / 静态与易变块标记；
  2. 把世界/角色静态锚点与动态角色状态拆分：静态部分留在前缀，动态状态/大纲/记忆放易变尾部或固定尾部槽位；
  3. 如需改变布局，增加可选 `ContextLayoutMode`（如 `default` / `cacheFriendly`）默认保持旧行为，A/B 测试后再启用；
  4. 对支持显式缓存控制的 adapter（如 Anthropic `cache_control`）可在静态 system 块上添加提示；OpenAI/Gemini 等依赖自动前缀缓存，不要伪造参数。
- 记忆/世界书/大纲的注入继续受预算比例限制；预算紧张时按现有优先级裁剪，不挤占玩家输入和转录保留区。
- 缓存友好的代价：不要为了缓存把动态状态放到模型看不到的位置；所有布局变更必须通过现有上下文测试和预览同源检查。

### 4.4 提取、解析与降级策略

- **单次 utility 提取**：`state` + `cast` 在同一副模型调用中输出两个 fenced block；不要为角色提议再发一次请求；解析失败本地修复/忽略，不让正文失败。
- **摘要/大纲**：按需/按滚动窗口调用；不要每回合生成大纲；世界大纲→故事大纲只在用户触发或显式确认时调用。
- **本地解析优先**：JSON 修复、校验、证据核对、路径解析、状态 diff 全部本地完成，不调用模型。
- **降级顺序**（记录在 trace）：
  1. 丢弃可选插件/非必需 prompt notes；
  2. 降低记忆召回条数/裁剪非固定记忆；
  3. 降低世界书/大纲可选块；
  4. 群聊减少发言人数；
  5. 降低 `maxOutputTokens` 或切到配置的备用模型（如允许）；
  6. 永不裁剪玩家输入；超窗时按现有 `_compileWithDegrade` 逻辑重试并记录。
- **缓存边界**：不要对正文生成做语义缓存（相同相似输入可能产生不同剧情且受状态影响）；只对确定性派生工件（如风格提取、出图提示词、已固定输入的大纲草稿）按精确输入哈希做本地缓存，并写入现有 meta/settings，不新建缓存服务。
- **语义缓存警示**：若未来引入 embedding/语义缓存，必须限定在非叙事、无状态副作用的任务；本次不要求引入 embedding 依赖。

### 4.5 成本/延迟观测与预算

- 复用 `Turn.promptTokens/completionTokens/estimated`、`turns.trace_json`、`outbound_audit`；新增可选时序字段（schema v10 加法）：
  - `turns.ttft_ms`（首个可见 delta 时间）、`turns.total_ms`、可选 `utility_ms` / `queue_ms`；
  - 使用可注入 `Clock` 或现有 clock 计算，测试用 `FixedClock` 可得确定性 0/固定值；
  - 若不想加列，至少写入 `trace_json` 的 timing meta；推荐加列便于查询/统计。
- 在 `GenerationTrace` 中记录：上下文预算/使用量、裁剪原因、模型任务、是否降级、是否命中缓存估算、utility 调用耗时。
- 可选预算护栏（复用现有设置，不新建计费系统）：
  - 每回合 token 预算告警（接近 `maxContextTokens + maxOutputTokens` 时提示）；
  - 故事级每日/会话 token 预算（从 `turns`/`outbound_audit` 聚合）可选开关；超限时提示/降级，不静默失败；
  - 不在本地保存 API Key；不把成本估算发送到外部。
- **验收**：
  - 无副模型配置时，主模型路径行为与现有测试兼容；有副模型时 `state`+`cast` 只发一次 utility 请求；
  - 本地解析/预览/诊断零外发、零审计；
  - trace 能看到预算/裁剪/模型任务/耗时；
  - 降级顺序测试；玩家输入永不被裁剪；
  - `flutter analyze/test` 通过，记录真实 TTFT/成本相关测试结果。

---

## 第五层：前端沉浸交互

### 5.1 目标与最新方向

参考 AG-UI / A2UI 的事件驱动与结构化 UI 载荷思路，但 Aster 是本地 Flutter 应用：用现有 `TurnEvent` / `GroupChatEvent` / Riverpod 状态驱动 UI，模型只输出结构化数据，客户端用已知 Widget 渲染，不执行模型生成的 HTML/JS。

目标：

- 玩家能实时感知「正在准备/召回/生成/校验/提交」而不看到思维链；
- 角色绑定状态栏明显、简单；
- 新角色提议、状态补丁、大纲更新都以可理解、可编辑、可撤销的卡片呈现；
- 长文本阅读（AVG）保持沉浸，动效服务于信息而非炫技；
- 诊断透明但不打扰阅读。

### 5.2 事件流与阶段反馈

- 复用 `TurnEvent`（`TurnStarted` / `TurnDelta` / `TurnReasoningDelta` / `TurnCommitted` / `TurnAwaitingConfirmation` / `TurnFailed`）与 `GroupChatEvent`；
- 可增加轻量 `TurnStageEvent`（stage：preparing / recalling / generating / validating / committing）供 UI 显示「记忆召回中 / 正在校验状态」等状态；**不要暴露 chain-of-thought**，`TurnReasoningDelta` 继续只在折叠面板按现有隐私策略展示；
- 事件顺序：`TurnStarted` → 可选 stage → `TurnDelta` → 提案/提交事件 → `TurnCommitted` / `TurnAwaitingConfirmation` / `TurnFailed`；任何 `cast` 块都必须在 `TurnDelta` 前被 sanitizer 隐藏；
- `TurnCommitted` 可携带/触发查询本轮 `CastProposal`、`StatePatch` 应用结果、trace 摘要；`PlayController` 负责刷新 `PlayState`、`session.load()`、`dataRevisionProvider`；
- 群聊 `GroupPlanEvent` 可带 `ScenePlan` 摘要（谁发言/为什么），UI 用轻量提示展示，不打断阅读。

### 5.3 状态栏：明显化 + 玩家简化

1. **统一路径解析**（复用第一层 `CharacterStateResolver`）：
   - 状态栏读取/写入支持 `characters.<id>` / `characters.<name>` / 别名；写入优先规范 ID 路径；不修改状态快照真实路径；
   - `StatusBarView`、`StatusBarSheet`、`CharacterCardPage`、`ContextCompiler._dynamicSpeakerState` 共用同一解析器。
2. **角色绑定明显化**：
   - 状态栏拆成「场景/故事状态」与「角色状态」两个视觉区；角色绑定字段按角色分组；
   - 每个角色组显示头像（复用 `ArtBox` 或现有头像组件）、角色名、主题色、是否当前发言/在场；不要只有 16px 图标；
   - 不再只依赖 `speakerId`：旁白回合仍展示在场且有绑定字段的角色；当前发言者高亮置顶；群聊/离场可折叠但不要静默消失；
   - 角色状态区使用独立卡片/容器（surfaceContainer、边框/主题色强调、≥48px 触控高度），空值显示「—」并保留字段；
   - `StatusBarSheet` 副标题显示角色名而非裸 ID；按故事级/角色绑定分组；编辑弹窗显示当前角色名与预览值；
   - `CharacterCardPage` 增加「状态栏字段」区：可选 `storyId`（从播放页传入；从世界页取最近游玩故事或提示选择），读取该故事活动分支最新 `StoryState`，列出绑定字段与解析值，点击编辑，提供「添加角色状态字段」入口（扩展 `showStatusBarSheet` 支持 `initialCharacterId` / 打开新增）。
3. **玩家简化**：
   - `StatusBarItem` JSON 增加可选展示元数据：`display`（`auto`/`number`/`progress`/`boolean`/`choice`/`text`）、`min`/`max`/`step`/`options`/`pinned`；旧 JSON 完全兼容；`fromJson` 未知值回落 `auto`；`==`/`hashCode`/`copyWith`/`toJson` 同步；
   - 默认简单模式：chip 只显示友好标签 + 格式化值，不显示路径/JSON/角色 ID；点按类型化编辑（数字步进/滑块、布尔开关、列表 chips、对象摘要+高级、字符串文本）；复用 `parseStatusBarValue` 保持类型；
   - 添加字段默认「从现有状态选择」：用 `groupState` 按场景/角色/物品/其它分组，显示路径/当前值/友好标签；常见 key 自动本地化（location/time/weather/mood/affection/trust/relationship/status/hp/stamina/sanity）；
   - 预设：故事级「基础场景」（地点/时间/天气）；角色级「关系与状态」（好感/信任/关系/情绪/当前状态，路径模板 `characters.{characterId}.affection` 等）；可选「战斗/生存」（生命/体力/理智）；预设只添加配置，不自动写状态初始值；
   - 高级折叠区才显示原始 path、`{characterId}` 模板、JSON 编辑、角色绑定下拉、完整路径列表；
   - 简单模式默认展示前 5 个固定/已配置字段，其余「更多」；支持 `pinned`/排序；`maxStatusBarItems = 12` 不变；
   - 修复 `_displayValue` 硬编码「是/否」；补中英 `common.yes/no` 或状态栏专用键；长文本省略可展开；窄屏不溢出；触控 ≥44px。
   - 保持 `statusBarEnabled == false` 整体隐藏；默认 3 个故事字段不变；老故事不自动塞角色字段；现有 `status_bar_worldview_free_test` 继续通过。

### 5.4 待确认卡片：角色提议 / 状态补丁 / 大纲更新

- **角色提议卡**（`_PendingCastCard` 或统一待确认区）：
  - 展示角色名、身份、重要度、人设/外貌/说话方式摘要、`evidence` 原文（可折叠）；
  - 按钮「加入角色卡」「暂不添加」；加入前可编辑 name/role/persona/importance/aliases（复用/抽取现有角色编辑表单，不另造字段模型）；
  - 多提案逐条处理或全部加入/忽略；不遮挡输入框；`auto` 模式成功提示新角色已加入，可跳转角色卡；
  - 角色卡/世界编辑器显示 AI 来源标记与来源故事/依据。
- **状态补丁确认卡可读化**：
  - 复用 `StatePatch` / `PatchEngine` / `_PendingPatchCard`；把 `_proposalText` 原始 `op path=value` 改为按 `groupState` 分组的「旧值 → 新值」预览；
  - `remove` 显示删除；`increment` 显示当前值+delta=结果；`append/appendUnique` 显示新增项；显示 reason/evidence 和 `PatchIssue` 警告；错误阻止应用并说明原因；原始 JSON/路径收进高级折叠；
  - 保留 `applyPending` / `discardPending` 语义：应用走 `confirmPatch` CAS/快照/补丁记录；丢弃只丢状态补丁，不误删正文/角色提议。
- **大纲指导 UI**：
  - 故事创建对话框若世界大纲存在，显示「将作为故事大纲模板/指导」提示，可提供「使用模板」/「创建后按世界大纲生成」；默认保持现有复制模板行为，不阻塞创建；
  - 大纲面板/编辑页顶部/空状态显示「世界大纲指导」卡片：摘要、查看世界大纲、`按世界大纲生成故事大纲` / `重新生成`；
  - 生成结果先预览可编辑，确认后替换/追加；替换提示重置进度；节点显示 `worldRef`/来源标记；无独立大纲但有世界大纲时，空状态说明「当前由世界大纲引导」而非只显示通用无大纲模式；
  - 世界详情/编辑器说明「修改世界大纲不会自动覆盖已有故事大纲」。

### 5.5 沉浸阅读与交互细节

- 保持现有 AVG 卷轴阅读面、气泡模式、字号/行高/段距/主题、背景图、头像、Swipe、按块编辑、在场角色栏、快捷符号条、OOC 导演纸条；
- 新增/优化：
  - 角色状态值变化时，在提交后做轻量高亮/过渡（仅对已提交状态，不预测未确认补丁）；
  - 角色出场/离场、当前发言者切换用 presence 高亮，不打断滚动；
  - 流式生成时显示「场景准备/记忆召回/生成中/校验中」阶段提示（不显示思维链）；首字前不要空白无反馈；
  - 待确认卡片、诊断入口、状态栏管理入口在窄屏不遮挡输入；支持安全区/软键盘；
  - 动效遵循 reduced motion；长文本可读性优先；不在阅读区堆调试信息；
  - 可选多模态（TTS/语音/环境音/立绘动效）只在现有依赖/权限内做，不作为本次硬性要求；不要引入重型依赖或云端服务。
- **生成式 UI 安全边界**：模型只输出结构化数据（角色字段、补丁、诊断），Flutter 端用白名单 Widget 渲染；不渲染模型返回的 HTML/JS/Markdown 原始脚本；链接/外部资源遵守现有隐私与授权。

### 5.6 诊断与透明

- 在消息长按菜单/播放页提供「本轮诊断」入口，只读现有数据：
  - token 估算/实际 usage、TTFT/total 耗时、预算/裁剪原因；
  - 记忆召回选中/跳过原因与分数（复用 `MemoryTraceCandidate`）；
  - 世界书命中/跳过原因；
  - 状态补丁应用结果、校验警告、锁定事实冲突；
  - 角色提议结果（接受/忽略/原因）；
  - 可选 Critic 问题列表（若开启）。
- 不新增模型调用；不重新生成；隐私边界沿用现有，不外发诊断；审计目标脱敏。

### 5.7 验收

- 状态栏在旁白/群聊/离场/别名路径下正确显示；角色卡可查看/编辑绑定字段；简单模式不暴露路径/JSON；类型化编辑保持类型；预设/从现有状态选择/高级模式可用；
- 角色提议卡可编辑/加入/拒绝；自动加入有提示；补丁确认卡显示可读 diff；大纲指导卡/生成预览/来源标记可用；
- 流式输出不泄漏 `cast`/`state`/`outline` 块；阶段提示不暴露思维链；错误/降级有可见反馈；
- 中英文完整、`l10n_consistency_test` 通过、窄屏不溢出、触控 ≥44px；
- 现有播放页/状态栏/大纲 Widget 测试继续通过。

---

## 跨层：数据迁移、备份、隐私、测试与实施

### 6.1 Schema v10（纯加法）

在 `lib/core/persistence/schema.dart`：`kSchemaVersion = 10`，在 `kMigrations` 末尾追加 `Migration(10, ...)`，不改 v1–v9：

- `CREATE TABLE character_proposals (...)` + 索引（story/status/created_at、turn_id）；
- `ALTER TABLE outline_nodes ADD COLUMN world_ref TEXT NOT NULL DEFAULT ''`；
- `ALTER TABLE outline_nodes ADD COLUMN source TEXT NOT NULL DEFAULT 'manual'`；
- 可选：`ALTER TABLE turns ADD COLUMN ttft_ms INTEGER NOT NULL DEFAULT 0`、`ALTER TABLE turns ADD COLUMN total_ms INTEGER NOT NULL DEFAULT 0`（若不加列，timing 写 `trace_json`，但需可查询/可测试）；
- `memory_records.meta_json` 已有，不需要新列；新增 meta 约定通过 JSON 向后兼容；
- `StatusBarItem` 新可选字段与 `StorySettings.characterIntakeMode` 存 `stories.settings` JSON，无需迁移。

要求：v9 旧库升级后旧数据完整、新表/列默认值正确；新增 `test/schema_migration_v10_test.dart`。

### 6.2 备份/恢复与删除语义

- `BackupService` 故事 bundle / 全量备份加入 `character_proposals`、`outline_nodes.worldRef/source`、可选 timing；`BackupRestoreService` 恢复时重建 ID/引用、旧版本缺字段回落默认值；旧 v1/v2/v3 备份仍可恢复；
- 删除故事/世界：`character_proposals` 随故事级联；`outline_nodes` 已有级联；删除角色时提案 `character_id` 置空或保留历史，不产生悬空引用；
- 保持 `TurnDao.commit` 原子性、`precheckCommit` 纯函数、`undoLastMessage` 版本回滚、swipe 状态同步；新增写入不绕过；
- 隐私：不新增外发类别；不把 API Key 写库；本地解析/预览/诊断零外发；utility 调用沿用 `DataCategory.chat`/`memory` 授权与审计；审计目标脱敏。

### 6.3 测试与验收门禁

先建立基线：

```bash
flutter pub get
flutter analyze --no-pub
flutter test --no-pub
```

必须补充（按现有 `AppDatabase.inMemory()`、`FixedClock`、脚本化 `TextAdapter`、Widget 测试风格）：

**第一层：**
- 记忆 meta 往返、时序有效过滤、冲突/supersede、实体命中加权、别名召回、知识隔离、重复提交幂等；
- `CharacterStateResolver` id/name/alias 读写优先级、非法名字跳过、规范路径写回、快照路径不改写；
- `CastProposalParser` / 校验器 / 三档模式 / 接受拒绝 / 确认模式 / utility 单次提取 / 撤销与 swipe 证据失效 / 备份恢复。

**第二层：**
- `ActionRegistry` 解析/校验/提交兼容 `state`/`cast`/`outline`；
- `SceneSnapshot`/`TurnPlan`/`SceneManager` 纯逻辑测试；现有 `precheckCommit`/CAS/撤销测试不回归；
- 世界大纲→故事大纲生成、`worldRef`、digest、编译器世界大纲引导、v10 迁移、旧备份；
- 插件/权限边界不变。

**第三层：**
- `GroupChatScheduler` 新权重/在场/新角色不抢戏；`GroupChatRunner` 玩家消息只存一次、失败不串台；
- 可选 Critic 默认零调用；开启后结构化问题、不阻塞提交、有审计；无授权跳过；
- 大纲/叙事线程推进与撤销/swipe 回滚闭环。

**第四层：**
- `ModelRouter` 任务路由、副模型缺失回落、无支持参数不发送、审计正确；
- utility 单次提取 state+cast；无额外调用；
- 预算/降级顺序、玩家输入不裁剪、trace 记录模型/耗时/裁剪；
- 可选 timing 字段/测试；缓存布局变更（如有）不破坏现有前缀测试。

**第五层：**
- 状态栏分组/旁白/群聊/离场/角色卡/简化/预设/高级/类型化编辑；
- 角色提议卡、补丁 diff 卡、大纲指导卡、诊断面板；
- 流式不泄漏块；阶段提示不暴露思维链；双语文案/窄屏/触控；
- 现有 `status_bar_worldview_free_test`、`outline_test`、`workshop_outline_test`、`world_canon_outline_group_test`、`memory_context_overhaul_test` 继续通过（必要时仅扩展新断言，不削弱旧断言）。

**通用：**
- `flutter analyze --no-pub`：0 error / 0 warning（既有 deprecated info 不算新错误）；
- `flutter test --no-pub`：全部通过；记录真实用例数；
- `l10n_consistency_test.dart` 通过；不新增未被测试覆盖的核心分支。

### 6.4 推荐实施顺序

1. 基线审查与测试记录；
2. 第一层：记忆 meta/召回/身份解析/角色提议领域与 schema v10；
3. 第二层：ActionRegistry、TurnOrchestrator/SceneManager 薄抽象、世界大纲指导、提交管线；
4. 第三层：群聊调度增强、可选 Critic/Planner、叙事闭环；
5. 第四层：ModelRouter、缓存/预算/降级/timing、utility 单次提取；
6. 第五层：事件流、状态栏、待确认卡、大纲/诊断 UI、双语与响应式；
7. 备份/迁移/回归测试、analyze/test、报告。

### 6.5 完成后报告

请用简洁清单报告：

1. 五层各自完成的改动；
2. 新增/修改的主要文件与关键类；
3. schema v10 迁移与备份格式变化、旧备份兼容性；
4. 实际 `flutter analyze --no-pub` / `flutter test --no-pub` 结果（真实数字）；
5. 产品默认决策（默认 intake 模式、上限、回滚语义、缓存/路由默认）；
6. 未完成项/已知限制/阻塞问题。

---

# 提示词正文结束
