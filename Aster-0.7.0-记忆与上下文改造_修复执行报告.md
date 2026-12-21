# Aster 0.7.0 记忆与上下文改造 · 修复执行报告

- 依据：`Aster-0.7.0_记忆与上下文改造_AI执行提示词.md`
- 源码基线：`Aster-0.7.0-source.zip`（Flutter 3.50.3 / Dart 3.14.3）
- 验证结果：`flutter analyze` 0 error / 0 warning；`flutter test` **475 通过、0 失败**（原有 464 + 新增 11）

---

## 阶段 A · 代码审计（基线关键问题）

| 模块 | 基线问题 | 影响 |
|---|---|---|
| `memory_service.dart` | 无正文提交后的写入钩子；`maybeRoll` 按固定 24 条判断，忽略 `summarizeEveryTurns`；提示词要求 JSON 未做结构化解析/重试/降级；仅捕获 `AppException`；`sharedRecall` 未严格按发言者隔离角色认知 | 记忆链断裂、闲聊也注入、摘要失败会拖垮回合 |
| `memory_dao.dart` | `recall` 只取最近 400 条后按重要度排序，无相关度、无分支过滤；不排除 `superseded`/`conflict`；无诊断输出；`meta_json`/`supersedes_id` 未持久化 | 召回噪声大、跨分支串记忆、无法解释"为何没注入" |
| `context_compiler.dart` | 预算无分类配额、无转录保留区；记忆平铺且与转录同处前缀；无知识/离场/动态状态；lore 跳过原因不进 trace；trace 字段不完整且不能反序列化 | 预算互相挤占、提示词缓存失效、审计不可追溯 |
| `story_session.dart` | 上下文预算固定取 `min(maxContextTokens, window)`；召回未带分支/相关度；撤销/编辑/swipe 用全局失效 | 大窗口模型被 6000 截断、撤销后仍召回旧摘要、影响其他分支 |
| `schema.dart` | v8；缺 `meta_json`/`supersedes_id`/`trace_json`/lore 来源列及召回索引 | 结构化摘要、trace、来源清理无处存储 |
| `backup_*` | 仅导出当前分支、记忆缺 meta/stale/来源/scope、消息缺角色/编辑/候选、无知识/叙事线/离场事件；恢复会丢一半状态 | 备份不可作为完整回滚点 |
| `status_bar.dart` | 字段只能全局绑定，无角色绑定与 `{characterId}` 模板 | 多角色时显示别人的数值 |
| `memory_editor_page.dart` | 角色筛选会把所有角色的共享记忆混入；重算按钮只清 stale 标记 | 编辑/重算结果不可信 |

---

## 阶段 B · 修复内容

### 1. Schema v9（纯 additive 迁移）
`schema.dart` 新增 `Migration(9)`：
- `memory_records`：`meta_json`、`supersedes_id`、`idx_memory_recall`、`idx_memory_owner_recall`、`idx_memory_meta_story`
- `turns`：`trace_json`
- `lore_entries`：`source_kind`、`source_ref`
- 旧库升级与旧备份恢复均保留默认值，不重建表；`MemoryStatus` 新增 `superseded`。

### 2. 记忆写入闭环与分层摘要（WP1 / WP2 / WP5）
`memory_service.dart` / `story_session.dart` / `memory_dao.dart`
- 回合提交成功后幂等写入 `immediate`（`sourceTurnId` 去重；角色名解析带安全回退，不再截断关键信息）。
- `maybeRoll` 使用 `summarizeEveryTurns` 作为真实窗口（钳制 4..40，强制模式 1..40），仅当前分支、按 `toSeq` 推进；摘要插入与旧记录 `stale` 标记在同一事务内完成。
- 结构化摘要协议（事件/事实/承诺/伏笔/关系/知识/未决问题/关键原话）：优先提取 ```memory / ```json；失败重试一次，再失败降级纯文本，不丢摘要、不炸回合；调用走 `DataCategory.memory` 授权与审计、支持 utility 模型。
- 摘要 `meta` 持久化到 `meta_json`；`knowledge` 项按故事角色写入 `knowledge_entries`（不静默降低已有秘密标记/确定性）。
- 正史 pin：`rememberCanon` / `pinCanonFromMessage` / `unpinCanon`；同 `conflictKey` 新版本 supersede 旧版本并记录 `supersedesId`；记忆编辑器菜单新增「钉为正史 / 取消正史」。
- `sharedRecall` 严格按发言者隔离角色认知（无发言者不返回），分支持续去重、待确认降权并带标签。
- `PlayController._afterCommit`：建议与记忆滚动并行、互不阻塞，全部 `on Object` 兜底。
- 记忆编辑器：共享记忆按当前角色筛选归属；重算改为真实 `rebuildStale`（删除 stale 摘要、按可见转录补齐 immediate、重新滚动）；编辑层/认知/角色字段可修改；新增 `superseded` 状态显示。

### 3. 召回评分、分支/认知/离场边界与预算（WP3 / WP4）
`memory_dao.dart` / `sampling.dart` / `context_compiler.dart` / `story_session.dart`
- `recallForTurn`：确定性 CJK 双字 + 拉丁词切分；相关度 + 重要度 + 新近度 + 层权重 + pin/canon 加权；`below_relevance_threshold` 门槛；`superseded/conflict/stale/future_seq/branch/away` 过滤；内容哈希去重；返回每次跳过原因与分数。
- `console` 召回输入包含玩家输入、最近转录、场景状态与在场角色名/别名。
- 分支隔离：所有 recall/all 支持 `branchId`；撤销/编辑/删除/swipe/局部改写只失效当前分支，`invalidatedRangeInBranch` 同时失效同分支派生工件；分叉只复制截至分叉点的记忆。
- 自动预算：`SamplingPlan.resolveContextBudget` 默认 `ContextBudgetMode.auto` 跟随 provider `contextWindow`（仍扣回复预留与 `reservedOutputTokens`）；`manual` 保留旧上限；预算模式可在设置页切换；超窗时编译器限制内重试降级，仍超才报错。
- 编译器预算：转录保留区防止可选块挤空对话；memory/lore/plugin 分类配额；超限 trace 记录 `budget` / `category_cap:<group>`，叙述块保留尾部裁剪并记录原/现 token 数。
- 稳定前缀/易变尾部分离：正史、共享 canon/pinned、知识、状态快照留在静态前缀；scene/arc/immediate 摘要与共享非固定记忆渲染在转录之后、玩家输入之前。

### 4. 知识、离场、动态状态、状态栏（WP4 / WP6 / WP7）
- 编译器新增说话者知识/秘密块（仅当前发言角色）、离场角色标记（不主动出场）、`characters.<name|id>` 动态状态覆盖块（提示状态快照优先于旧摘要）；状态快照按 场景 > 发言角色 > 物品 优先裁剪到 60 项，超限写入 trace warning。
- 世界/角色 guardrails 补充信息权限、优先级、离场规则。
- `StatusBarItem` 新增 `characterId` 与 `{characterId}` 路径模板；`StatusBarView` 仅当绑定角色为当前发言者时显示该字段，读取/写入使用解析后的真实路径；状态栏编辑器支持绑定角色与模板路径校验，去重键改为 `(path, characterId)`。
- `Character.awayCharacterIds` 持久化到故事设置（`togglePresence`），编译与召回读取同一来源。

### 5. 世界书、Trace、备份、插件归因（WP8 / WP9 / WP10 / WP11）
- Lore：支持 `extraText`（状态/场景/在场角色/记忆文本）扫描；跳过原因 `disabled/keyword_miss/probability_miss` 进入 trace，概率未命中写入 warnings；条目来源 `source_kind/source_ref` 持久化，卡片重导按批次清理旧条目、不碰手写条目。
- Trace：`TraceEntry` 增加 `id/score/reason/candidateKind/pluginId/originalSource`；`GenerationTrace.fromJson`；`turns.trace_json` 随回合落库（含召回诊断、lore 跳过、预算原因、插件归因）。
- 插件：`PluginManager` 返回带 `pluginId/pluginName/candidateId` 的结构化提示块，编译器按 plugin 配额与归因写入 trace；保留旧 `beforeCompile/promptBlocksFor` 接口。
- 备份 v3：导出/恢复全部分支（含各自转录与状态）、消息角色/别名/编辑标记/软删/候选 swipes/修订历史、记忆 `meta/stale/scope/来源 id/supersedes`、共享记忆归属与来源、角色知识、全部叙事线与 beat、离场事件、共享记忆偏好、lore 来源；旧 v1/v2 备份仍可恢复。
- 删除角色：清理该角色知识/角色私有认知记忆，共享记忆仅在无其他角色共享同一 identity 时删除；lore 仍按旧约定解绑保留（兼容现有测试语义）。

---

## 新增测试（11 条）
`test/memory_context_overhaul_test.dart`
1. schema v9 additive 列与索引存在
2. 提交后幂等 immediate 写入与不安全角色回退
3. 滚动摘要窗口触发、事务化 stale、结构化 meta 落库、知识写入
4. 相关度门槛与召回诊断理由
5. 分支隔离、离场隔离、撤销失效
6. 正史 pin 冲突 supersede、共享认知仅本人可见
7. auto/manual 预算、前缀/尾部分离、知识注入、trace
8. Turn trace 持久化（窗口预算、记忆/lore 跳过原因）
9. 备份 v3 多分支/记忆/知识/叙事/离场往返
10. 状态栏角色绑定、模板解析与默认设置
11. 分叉记忆复制不越过分叉点

## 验证命令
```bash
export PATH=/opt/flutter-sdk/flutter/bin:$PATH
flutter analyze --no-fatal-infos
flutter test
```

## 已知边界（未硬做，避免越权/破坏现有兼容）
- 摘要中的 `facts` 目前只保存为候选元数据，不自动写入状态补丁（需用户确认，符合"不绕过确认"）；后续可接入 patch 建议 UI。
- `narrative_threads/beats/offscreen_events` 的自动抽取未从摘要 JSON 自动生成，仍由专家编辑器/既有服务维护（提示词中列为选做项）。
- 插件候选去重键/完整 FAQ 文档未单独新增，插件归因与配额已落地。
