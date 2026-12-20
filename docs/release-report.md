# Aster 交付报告

> 版本：**0.2.0**（`pubspec.yaml` 的 `version: 0.2.0+2`，versionCode 2） · 平台：Android 12 / API 31+ · 工具链：Flutter 3.50.1 / Dart 3.14.0
> 详细设计见 [architecture.md](architecture.md)，测试细节见 [testing.md](testing.md)。

## 1. 结论摘要

- **0.1.0 的核心链路仍然完整**：建世界/角色/故事 → 对话生成 → 上下文编译与预览 → 状态补丁 → 单事务提交
  （CAS + 幂等）→ 记忆滚动 → 编辑/撤销/分叉 → 外发授权与审计 → 加密导出与恢复。
- **0.2.0 增加了六个模块**（专章见 architecture §14–§22）：schema v2 与平滑迁移、结构化段落与双层解析、
  Swipe 候选与状态同步、编译器 v2（槽位 + 宏 + 掷点）、多协议（Anthropic / Gemini）、酒馆角色卡与世界书导入；
  另有三处体验层改造：新手免门槛授权、卷轴 AVG 阅读面、专家面板（记忆/线程/Persona/正则）。
- **两处既有技术偏离**（见第 5 节）：放弃 `drift` 改原生 `sqlite3` + 手写 DAO/迁移；放弃 `gen-l10n` 改手写双语表。
  0.2.0 新增一处**产品性取舍**：授权默认从「全拒」改为「已启用接口的对话正文放行」，专家可用严格模式恢复全拒
  （判定链见 architecture §5，回归见 `test/privacy_default_allow_test.dart`）。
- **测试**：`flutter test --no-pub` = 31 个文件、**296 个用例**，0 跳过、0 失败
  （JSON reporter：`{"success":true,"type":"done","time":20336}`；含 `test/e2e_smoke_test.dart` 4 条把 DoD 主链路
  串起来的端到端冒烟；明细见 `docs/testing.md` 第 5 节）。
- **静态检查**：`flutter analyze --no-pub` = 0 error、0 warning；`42 issues found`，全部是
  `deprecated_member_use`（`material_ui` / `cupertino_ui` 未随 SDK 发布）。0.2.0 期间出现过的 4 条
  `unintended_html_in_doc_comment` 已修掉（`<seg …>` 示例改为文本围栏）。有 info 也会返回退出码 1。
- **0.2.0 收尾修掉两个「只有链路接通才暴露」的缺陷**（详见 architecture §13.15、§13.16）：
  流式过程中 `<seg …>` 标签会显示给读者；按块编辑改了正文却不写修订记录。两条都由
  `test/e2e_smoke_test.dart` 的同一链路用例锁住（deltas 不含 `<seg`、落库 `segments.length == 2`；
  一次编辑恰好一条 `segment edit` 修订）。
- **性能参考值**（内存库、单机冷测，仅作回归基线）：50 000 条消息下 `tail(30)` 1.46 ms、
  keyset 翻页 0.80 ms/页、FTS 19.20 ms、记忆 recall 6.09 ms、上下文编译 2.21 ms。
- **构建产物**（2026-11-24 重打，退出码 0）：
  `app-debug.apk` = **177 004 934 B**（≈168.8 MiB，22:13:29）、`app-release.apk` = **70 034 174 B**
  （≈66.8 MiB，22:16:09）；`aapt`：`versionCode 2` / `versionName 0.2.0` / `minSdk 31` / `compileSdk 36` /
  `targetSdk 36` / 三 ABI；release 包内 `lib/arm64-v8a/libapp.so` 抽样可见 0.2.0 新字面量。
  工具链为 Flutter 3.50.1 / Temurin JDK 21.0.13.1+2 / Gradle 9.5.0 / AGP 9.3.1 / Kotlin 2.4.20 /
  Android SDK Platform 36 / NDK 28.2.13676358 / CMake 3.22.1。
- **真机验证的边界**：**0.2.0 没有跑过真机**，本轮全部验证来自自动化测试与静态检查。
  真机只验证过 0.1.0 的首屏与开篇卡（`README.md` 的三张截图均为 0.1.0 实拍）。
- **已知未完成**：`presets` 编辑器是只读版；`greetings` 只由开篇卡消费；`vision` 类别在 UI 中隐藏且仍无调用方；
  图像生成需用户自备 ComfyUI 模型、未端到端验证；release 签名仍是 debug key、不能上架；
  AVG 阅读面 / swipe 栏 / 专家面板 / 导入向导没有 widget 级测试。

## 2. 需求 → 实现 → 验证

图例：✅ 已实现 · ◐ 部分实现 · ✗ 未实现。

### 2.1 世界与故事

| # | 需求 | 实现位置 | 验证 | 级别 |
| --- | --- | --- | --- | --- |
| 1 | 世界的标题/前提/设定/规则/基调 | `lib/core/domain/world.dart`（`World`）、`lib/core/persistence/worlds_dao.dart:35` `upsert` | 手工：首页「新世界」→ 填五项 → 重启可见 | ✅ |
| 2 | 角色卡（persona/风格/目标/禁忌/排序） | `lib/core/domain/world.dart` 的 `Character`；`worlds_dao.dart:83` `upsertCharacter` | 手工：示例世界「雾港 1927」含两张角色卡（`lib/app/seed.dart:37-60`） | ✅ |
| 3 | 玩家身份 persona | `lib/core/domain/world.dart` 的 `Persona`；`worlds_dao.dart:140` | 同上（`seed.dart:28-35` 写入「沈默」） | ✅ |
| 4 | 叙述者角色 / 视角人称 | `story.dart:180` `NarratorVoice`；`context_compiler.dart:498-517` `_guardrails` | 手工：切换第二/第三人称，预览里 guardrails 文案变化 | ✅ |
| 5 | 故事 + 简介 + 封面 + 故事级设置 | `lib/core/domain/story.dart:191` `Story`、`:7` `StorySettings`；`stories_dao.dart:39` `create`、`:72` `updateSettings` | `patch_engine_test.dart` 不覆盖；手工：设置页改动后重启仍在 | ✅ |
| 6 | 分支（主分支唯一、活动分支、归档） | `story.dart:282` `Branch`；`stories_dao.dart:110-166`；`schema.dart:109` 唯一索引 | 手工：分叉后出现两个分支 | ✅ |
| 7 | 首次启动非空界面 | `lib/app/seed.dart:10` `seedIfEmpty`；`main.dart:21` | 手工：清数据重装后首页有 1 世界 1 故事 | ✅ |

### 2.2 对话与上下文

| # | 需求 | 实现位置 | 验证 | 级别 |
| --- | --- | --- | --- | --- |
| 8 | OpenAI 兼容接口（多接口、启停、连通性测试） | `lib/data/adapters/openai_compatible.dart:21`；`settings_page.dart:183-197` `_testProvider` | 手工：设置页点「测试」 | ✅ |
| 9 | SSE 流式输出 | `openai_compatible.dart:82` `stream`；`lib/core/text/sse.dart:25` `SseDecoder` | `test/sse_test.dart`（跨 chunk、CRLF、多行 data、`[DONE]`、超长行）+ `tool/turn_smoke.dart`；真机未验证真实模型回合（模拟器 OOM），设备侧只确认了安装与首屏 | ✅ |
| 10 | 停止 / 重试 / 失败分类 | `play_controller.dart:298` `stop`；`lib/core/failures.dart:7-55` `FailureKind` | 手工：生成中按停止；`turn_precheck_test.dart` 覆盖冲突类失败码 | ✅ |
| 11 | 8 级上下文优先级与预算 | `context_compiler.dart:16-34`、`:237-363` `compile`、`:240` `limit` | `test/context_compiler_test.dart` 预算与裁剪用例 | ✅ |
| 12 | 保留玩家输入 / required 块溢出 | `context_compiler.dart:258-269`、`:288-300` | 同上「玩家输入永不裁剪」「required 溢出不丢弃」 | ✅ |
| 13 | 尾部截断而非头部 | `context_compiler.dart:303-325` → `token_estimator.dart:71` `truncateTail` | 同上「可选块优先截断尾部」 | ✅ |
| 14 | `GenerationTrace` 可审计 | `context_compiler.dart:111-161`；`turn.dart` 的 `traceId` | 同上 trace 一致性用例；手工看 UI trace 面板 `play_page.dart:849-870` | ✅ |
| 15 | 发送前预览（与发送同源） | `story_session.dart:211` `preview`；`context_compiler.dart:221`；`play_page.dart:1250` `_PreviewSheet`（入口 `_showPreview:514`） | `context_compiler_test.dart` 预览用例；手工：输入后点预览 | ✅ |
| 16 | 世界书按 key 命中注入 | `context_compiler.dart:454-480` `_loreBlocks`；`worlds_dao.dart:168` `lore`；`schema.dart:252` | `context_compiler_test.dart` lorebook 用例 | ✅ |
| 17 | 上下文窗口超限提前失败 | `story_session.dart:610-617` `BudgetExceededException` | 手工：把接口上下文设为极小值 → 得到可读错误 | ✅ |

### 2.3 状态与补丁

| # | 需求 | 实现位置 | 验证 | 级别 |
| --- | --- | --- | --- | --- |
| 18 | 6 种补丁操作 | `state_patch.dart:11` `PatchKind`、`:496-575` `_applyOp` | `test/patch_engine_test.dart` 逐 kind | ✅ |
| 19 | 模型输出容错解析（尾逗号/别名/简写/裸 map） | `state_patch.dart:141-201` `parseModelBlock`、`:203-220` `_tryDecode` | 同文件 parse 用例 | ✅ |
| 20 | 路径校验 | `story_state.dart:189-204` `validatePath` | `patch_engine_test.dart` `invalid_path` 用例 | ✅ |
| 21 | 问题码表（9 种） | `state_patch.dart:322-482` `validate` | 同文件逐码用例（含 `type_conflict`、`large_value`、`stale_base_revision`；空补丁不报警告） | ✅ |
| 22 | 锁定事实（含整棵子树） | `state_patch.dart:223-271` `LockedFacts`；`schema.dart:220`；`memory_service.dart:176-178` `pinFact` | 同文件 `locked_fact` 祖先/后代用例 | ✅ |
| 23 | 状态规范化（序列化稳定） | `story_state.dart:207-232` `canonicalize`/`normalizeTree` | `patch_engine_test.dart` 插入顺序无关用例 | ✅ |
| 24 | 自动应用 / 先确认两种模式 | `story.dart:183-189` `StateWriteMode`；`turn.dart:368-374`；`story_session.dart:437-438`（决策点读设置，不再是硬编码 `autoCommit`）、`:346-369` `confirmPatch`（用当前 head 与新幂等键 `:364-365`） | `turn_precheck_test.dart` 的 `patchNeedsConfirmation` 用例；`test/session_regression_test.dart:232`「confirm 模式真的挂起：正文落库、revision 不动，确认后才提交 patch」 | ✅ |
| 25 | 模型禁止写状态时的降级 | `turn.dart:352-367`；`context_compiler.dart:405-410` 改写 outputContract | 同文件 `writes_disabled` 用例 | ✅ |

### 2.4 提交事务与历史

| # | 需求 | 实现位置 | 验证 | 级别 |
| --- | --- | --- | --- | --- |
| 26 | 11 步 precheck 顺序 | `turn.dart:291-381` `precheckCommit` | `turn_precheck_test.dart`（顺序类用例构造双重失败条件） | ✅ |
| 27 | 版本严格相等 | `turn.dart:317-323` | 同文件 `versionMismatch` 用例 | ✅ |
| 28 | 请求幂等重放 | `turns_dao.dart:91-97` `requestHash`；`schema.dart:176` `request_ledger` | 同文件 `PrecheckReplay` 用例 | ✅ |
| 29 | 同 id 不同内容报冲突 | `turn.dart:328-332`；`payloadHash` 在 `story_session.dart:339-344` | 同文件 `requestConflict` 用例 | ✅ |
| 30 | CAS 原子更新 | `turns_dao.dart:127-137`（单条 UPDATE + `updatedRows==1`） | `test/turn_cas_test.dart:127`（首个回合推进到 1）、`:135`（同 baseVersion 第二个抛 `versionConflict` 且回滚）、`:160`（基于新 head 重试成功）、`:175`（基于最新 head 放行） | ✅ |
| 31 | 单事务写消息+快照+补丁+账本 | `turns_dao.dart:104-185`，外层 `database.dart:168-206` | `turn_cas_test.dart`（真实内存库）+ `tool/turn_smoke.dart`（20 项断言含 v0→v1、快照 v1/v2）；真机上未验证真实回合 | ✅ |
| 32 | 未应用的补丁保留为提案 | `turns_dao.dart:157-168` | 手工：关闭写状态后仍能在补丁记录里看到模型提案 | ✅ |
| 33 | 编辑消息保留 revision | `story_session.dart:449-468` `editMessage`；`messages_dao.dart:130-136`；`schema.dart:138` | 手工：编辑后看修订记录 | ✅ |
| 34 | 撤销整轮并清干净派生数据 | `story_session.dart:552-644` `undoLastMessage`：回复 + 触发它的玩家输入一起删（`:560-568`）、只删「消息全在删除集合内」的回合（`:578-589`）、删该回合的 `state_patches`/`turns`（`:598-604`）、删 `seq>target` 的 `state_snapshots`（`:605-608`）、写 `reason:'undo'` 快照（`:609-620`）、重算 `head_message_id` 并把 `head_version` 设为被删消息的最小 version（`:591-594`、`:625-633`，带 CAS `:634-641`） | 手工：撤销后本轮两条消息一起消失、状态回到上一快照，再发一轮无版本跳变 | ✅ |
| 35 | 从任意消息分叉 | `story_session.dart:542-561`；`turns_dao.dart:189-268`（seq 重排 `:217-247`） | 手工：分叉后旧分支不受影响 | ✅ |
| 36 | 失败回合落库可追溯 | `story_session.dart:295-302`；`turn.dart:143-162` | 手工：断网发送 → 重启后仍显示失败原因 | ✅ |

### 2.5 记忆与派生

| # | 需求 | 实现位置 | 验证 | 级别 |
| --- | --- | --- | --- | --- |
| 37 | 四层记忆（immediate/scene/arc/canon） | `memory.dart:18-23`；`memory_service.dart:96-173` `maybeRoll`；`schema.dart:231` | 手工：连聊 ≥ 24 轮后出现场景摘要；`memory_service` 的 `catch` 保证不阻塞对话 | ✅ |
| 38 | 三层认知（objective/character/player） | `memory.dart:27-36`；`memory_dao.dart:105-154` `recall` 的 SQL 过滤 | 手工：切角色视角时召回内容不同 | ✅ |
| 39 | 召回评分（重要度/新鲜度/置顶/失效） | `memory_dao.dart:138-152` | `tool/bench_50k.dart` 的 recall 项（6.09 ms / 400 候选） | ✅ |
| 40 | 编辑/撤销后派生失效 | `memory_dao.dart:84-97` `invalidateRange`（含 `derived_artifacts`）；`story_session.dart:465` | 手工：编辑旧消息后旧摘要不再被注入 | ✅ |
| 41 | 摘要滚动不抛异常 | `memory_service.dart:169-172` | 手工：断网时对话仍继续 | ✅ |
| 42 | 角色知识（certainty / secret） | `memory.dart:208-275` `KnowledgeEntry`；`memory_dao.dart:170-207`；编辑 UI `lib/features/play/knowledge_editor.dart:15` `showKnowledgeEditor`（入口在记忆浏览 `memory_browser_sheet.dart:130`） | 手工：记忆浏览 → 选中角色 → 编辑知识条目，重启后仍在 | ✅ |
| 43 | 线索/节拍/场外事件摘要 | `narrative.dart`；`narrative_dao.dart:19-148`（`digest` 在 `:126`）；`schema.dart:283-327` | 手工：注入到 narrative 段（`context_compiler.dart:428-430`）；记忆浏览里只读展示线索与下一步提示（`memory_browser_sheet.dart:107-110`） | ◐（数据与注入完整，线索本身无编辑入口） |

### 2.6 群聊、建议、正则

| # | 需求 | 实现位置 | 验证 | 级别 |
| --- | --- | --- | --- | --- |
| 44 | 群聊多人轮流发言 | `group_chat.dart:31-118` `GroupChatScheduler`、`:149` `GroupChatRunner`；`play_controller.dart:167` | `test/group_chat_test.dart` 6 例（点名加分、连续发言规避、旁白/归档过滤、上限夹取、空池兜底）；UI 开关在 `play_page.dart:109-111` | ✅ |
| 45 | 启发式权重（点名/沉默/重复） | `group_chat.dart:71-87`（`mentionWeight=3.2`、`recencyPenalty=2.4`、`silenceWeight=0.45`） | 代码可读 + 手工对比不同输入 | ✅ |
| 46 | 输入候选建议 | `suggestions.dart:18-113`（模型优先，`_heuristic` 兜底 `:96`） | 手工：打开开关后出现候选 | ✅ |
| 47 | 正则三阶段 | `regex_pipeline.dart:93-133`；`misc_dao.dart:59-99`；`schema.dart:395` | `test/regex_pipeline_test.dart`（阶段隔离、顺序、大小写、非法 pattern、命中计数、trace 不含正文） | ✅ |

### 2.7 隐私与数据

| # | 需求 | 实现位置 | 验证 | 级别 |
| --- | --- | --- | --- | --- |
| 48 | 故事×接口×类别授权矩阵，缺省拒绝 | `provider.dart:261-274`、`:312-337`；`providers_dao.dart:92-99`；`authorization.dart:17-35`；UI `settings_page.dart:87-130`（`setGrant` 在 `:115`） | `test/authorization_matrix_test.dart` 6 例（缺省拒绝、三维矩阵、`revokeAll` 作用域、审计写入）；手工：不开开关时发送 → 明确授权错误 | ✅ |
| 49 | 外发审计（发送前写、失败也留、目标地址脱敏） | `authorization.dart:42-80`、`:88-107` `sanitizeDestination`（`uri.hasPort` 保留非默认端口，剥掉查询串/路径/userinfo）；`provider.dart:341-394`；`schema.dart:361`；调用点 `story_session.dart:767-778`、`memory_service.dart:204-224`、`suggestions.dart:63-74` | `test/authorization_matrix_test.dart` 9 例（缺省拒绝、三维矩阵、`revokeAll` 作用域、审计写入时机、脱敏：query/fragment、userinfo、非默认端口、默认端口省略）；手工：隐私页审计列表（`providers_dao.dart:139-157`，截图见 `docs/images/privacy.png` 的授权矩阵）；真机上未发出过真实请求，审计行仅由单测验证 | ✅ |
| 50 | API key 只进 keychain | `secrets.dart:19-47`；`providers_dao.dart:8-11`（表内只有 `secret_ref`）；`settings_page.dart:262-264` | 手工：用 SQLite 工具打开 `aster.db`，`providers` 表无密钥 | ✅ |
| 51 | 加密备份（AES-256-GCM + PBKDF2） | `backup_service.dart:344-395`；格式常量 `:211-213` | `test/backup_crypto_test.dart` 9 例：往返、空明文、错密码、篡改单字节、随机 salt/nonce、magic 不符、短密码 | ✅ |
| 52 | 可读导出（Markdown/文本/JSON） | `backup_service.dart:128` `toMarkdown`、`:189` `toPlainText`、`:57` `toJson`、`:269-295` `writeExport`；UI `play_page.dart:493` `_export` | 手工：导出后打开文件 | ✅ |
| 53 | 导入/恢复 | `lib/features/settings/restore_backup_sheet.dart`：`decryptBackup` 调用 `:208`、`_restore` `:234`；设置页入口 `settings_page.dart:155`；文案 `strings.dart`「选择 .astb 文件，输入密码后按新故事导入；不会覆盖已有故事。」 | 手工：导出一份备份 → 在同机恢复 → 多出同样条数的新故事，原故事不变 | ✅ |
| 54 | 全文搜索（CJK 可搜） | `database.dart:94-147`（trigram → unicode61 降级）；`messages_dao.dart:178-216`（短词走 `LIKE`，见 §5.3）；UI `lib/features/play/search_sheet.dart:26` `openMessageSearch`（应用栏搜索按钮 `play_page.dart:203`） | `tool/bench_50k.dart` 搜索项 19.20 ms；`test/search_and_window_test.dart` 10 例（两字词 LIKE、三字 FTS、多词 AND、通配符转义、`around` 窗口）；`test/text_and_ids_test.dart:190` 在 5 万条数据上跑通同一 SQLite；手工：搜中文子串能命中 | ✅ |
| 55 | 中英双语 | `lib/l10n/strings.dart`（1 316 行，zh/en 两张 const map 各 629 键）；`settings_page.dart:42-55` 切换 | 手工：切换语言后界面全量更新 | ✅ |

### 2.8 工程与性能

| # | 需求 | 实现位置 | 验证 | 级别 |
| --- | --- | --- | --- | --- |
| 56 | 无代码生成即可构建 | `pubspec.yaml`（无 `drift`/`build_runner`）；`l10n.yaml` 为残留未启用 | 手工：`flutter pub get` 后直接 `flutter run` | ✅ |
| 57 | keyset 分页 | `messages_dao.dart:33-49` `pageBefore`（`LIMIT limit+1` 判 hasMore） | `test/text_and_ids_test.dart:154-190`（120 条 3 页、末页 `hasMore=false`、排他边界、5 万条 1250 页）；基准 0.80 ms/页 | ✅ |
| 58 | WAL + `BEGIN IMMEDIATE` + SAVEPOINT | `database.dart:56-63`、`:168-206` | `test/turn_cas_test.dart:121`（内存库迁移 + 真实事务）；基准脚本在内存库上跑 | ✅ |
| 59 | 5 万条消息可用 | `tool/bench_50k.dart` | 插入 8.81 s、`tail` 1.46 ms、`count` 3.04 ms、FTS 19.20 ms、recall 6.09 ms、编译 2.21 ms（5078/6000 tokens） | ✅ |
| 60 | 图像生成（ComfyUI） | 适配器 `comfyui.dart:18-208`（workflow 注入 `:50`、轮询 `:149`、落盘 `:204`）；装配 `app_runtime.dart:160-163`；出图面板 `lib/features/play/image_gen_sheet.dart`（就绪判定 `:77-93`、按 `ArtFrame` 改尺寸 `:134-155`）；插图库 `lib/features/art/art_gallery_page.dart` | 手工：配置 ComfyUI → 播放页菜单「出图」→ 选画幅 → 生成并落库；本机未接 ComfyUI，未做端到端验证 | ◐（代码通路完整，端到端待用户环境验证） |

### 2.9 本轮新增的辅助入口

这些不是原始需求条目，但补齐了「看得见、改得动」的最后一公里，一并列出以便验收。

| # | 能力 | 实现位置 | 验证 | 级别 |
| --- | --- | --- | --- | --- |
| 61 | 状态浏览（当前世界状态 + 锁定事实） | `lib/features/play/state_browser_sheet.dart`（`showStateBrowser`），入口 `play_page.dart:375` | 手工：菜单「状态」→ 看到 `a.b: value` 展平表 | ✅ |
| 62 | 记忆浏览（四层 + 置顶/失效标记 + 线索） | `lib/features/play/memory_browser_sheet.dart`（`:19` `showMemoryBrowser`、按层分组 `:67-91`、线索 `:107-110`），入口 `play_page.dart:377` | 手工：菜单「记忆」→ 分组与 stale 标记正确 | ✅ |
| 63 | 世界书编辑 | `lib/features/play/lore_editor.dart`（`showLoreEditor`），入口 `play_page.dart:389` | 手工：新增条目 → 下一轮预览的 lorebook 段出现 | ✅ |
| 64 | 消息搜索（FTS 命中 + 跳转到 seq） | `lib/features/play/search_sheet.dart:26`，入口 `play_page.dart:203` | 手工：搜关键词 → 点击结果跳到该消息附近（顶部有「回到最新」） | ✅ |
| 65 | 插图库 | `lib/features/art/art_gallery_page.dart`（`openArtGallery`），入口 `home_page.dart:51` | 手工：首页进入插图库，看到已生成图片与品牌图 | ✅ |
| 66 | 内置美术资源与统一画风 | `lib/core/services/art_direction.dart`（`kArtStyle` / `kArtNegative` / `ArtFrame` / `build*Prompt`）；`lib/features/art/art.dart`（`kBrandAssets` / `ArtBox`）；资源 `assets/brand/`（4 张 + `manifest.json` + `ART_NOTES.md`） | 见第 7 节：4 张已交付（456 876 / 1 518 889 / 908 767 / 903 450 B；768×432 / 768×1024 / 832×832 ×2），另 4 个角色走 `ArtBox` 占位 | ◐（8 个角色交付 4 个，按用户要求不再新增） |

### 2.10 本轮新增的四项能力

| # | 能力 | 实现位置 | 验证 | 级别 |
| --- | --- | --- | --- | --- |
| 67 | 美术资源可从手机相册导入 | `lib/features/art/art_import.dart`（`importImagesFromGallery:36`：魔数判型 `:17`、写 `imageDir` `:46`、`ImageDao.insert` `:58`；`pickAndImportFromGallery:78`：`pickMultiImage(imageQuality: 92)` `:85`）；统一入口 `lib/features/art/art.dart:234` `pickArtSource`（三来源）；插图库按钮 `art_gallery_page.dart:144-150` | 手工：插图库 → 「从相册导入」→ 选图 → 网格出现新图；取消返回不写库（空列表分支 `art_import.dart:89`） | ✅ |
| 68 | 聊天背景可设置（可用美术资源） | 域字段 `lib/core/domain/story.dart:30-31`（`chatBackgroundPath` / `chatBackgroundOpacity`，默认 0.18，`fromJson` clamp `:193-195`）；面板 `lib/features/play/background_sheet.dart:17`（透明度 Slider `:132`，0.10–0.60）；渲染 `play_page.dart:743-782` `_ChatBackdrop`（`resolveArt` 为空则不加层 `:759`） | `test/settings_roundtrip_test.dart` 6 例（序列化、clamp、`copyWith` 清空、真实 DAO 往返）；手工：菜单「聊天背景」→ 选图 → 拖动透明度 → 列表即时变化 → 清除后回到纯色 | ✅ |
| 69 | 角色头像可用美术资源 | `lib/core/domain/world.dart:150` `Character.copyWith(clearAvatar)`（`:163`、`:180`）；面板 `lib/features/art/avatar_sheet.dart:14` `openAvatarSheet`（`_save:51`、清除 `:55`）；入口 `play_page.dart:320`（气泡头像长按）与 `:397`（菜单「角色形象」，列表 `_showCast:452`） | `test/style_and_regex_dao_test.dart` 的 `clearAvatar` 三例；手工：长按气泡头像 → 换图 → 立即刷新；清除后回落到首字母占位 | ✅ |
| 70 | 文风制作与优化 | 渲染唯一实现 `lib/core/context/context_compiler.dart:639` `buildStyleGuide`；回退链 `lib/core/services/story_session.dart:815-831`；范文提取 `lib/core/services/style_extractor.dart:33`（授权 `:47`、审计 `:59`）；编辑器 `lib/features/style/style_editor_page.dart:15`、字段编辑 `style_edit_sheet.dart:17`、完整预览 `style_preview_sheet.dart:14`；内置样板 `lib/app/seed.dart:80`/`:106` | `test/style_guide_test.dart` 6 例（渲染顺序、样例截断、往返逐字节一致）、`test/session_regression_test.dart:314`（回退链）；手工：菜单「文风」→ 新建/编辑 → 预览与发送前预览的文风段一致 | ✅ |

### 2.11 0.2.0 六模块与三处体验改造

延续的编号（71 起）。六个模块对应 architecture 第 14–19 章，体验改造对应第 20–22 章。

| # | 需求 | 实现位置 | 验证 | 级别 |
| --- | --- | --- | --- | --- |
| 71 | schema v2 与平滑迁移 | `lib/core/persistence/schema.dart:13`（`kSchemaVersion = 2`）、`:458-508`（`Migration(2,'segments_swipes_presets')`：messages 三列 `:460-462`、characters 两列 `:464-465`、lore 五列 `:467-471`、`message_swipes:474-487` + 唯一索引 `:488`、`presets:492-505` + `:507`） | `test/schema_migration_v2_test.dart` 4 条（v1 库保留旧行、新列默认值、新表可读写、重复 migrate 幂等、迁移后中文 FTS 仍可搜） | ✅ |
| 72 | 结构化段落（旁白/对白分离） | `lib/core/domain/narrative_segments.dart`：`SegmentParser:194-387`（标签 `:228`、未闭合 `:272-280`、启发式 `:294`、归因 `:320`、`_looksLikeName:368`）、`sanitizeProse:398`、`StreamSanitizer:451-479` | `test/narrative_segments_test.dart` 21 条（混合文本、截断流、不误判「时间：1927年」、JSON 往返、流式不泄漏围栏） | ✅ |
| 73 | Swipe 切换候选并同步状态 | `lib/core/services/story_session.dart:655-709`（守卫 `:657-666`、CAS + `reason:'swipe'` 快照 `:676-695`、`setActiveSwipe:697-704`、`invalidateRange:705`）、`lib/core/persistence/swipes_dao.dart:16` | `test/swipe_state_test.dart` 8 条（首轮建槽、切换与回退、非法槽、no-op、派生标脏、就地改写） | ✅ |
| 74 | 重新生成候选（不自动激活） | `story_session.dart:745-909`（上下文取该消息之前 `:763-772`、补丁校验 `:855-872`、候选快照 version 0 `:876-891`） | `test/swipe_regenerate_test.dart` 6 条（slot 递增、不推进版本、上下文边界、玩家消息拒绝、空正文 `invalidOutput`、候选快照不影响 `latest()`） | ✅ |
| 75 | 按块编辑已生成回复 | `lib/features/play/widgets/segment_editor_sheet.dart:22`、`story_session.dart:715-733`（同时写 `message_revisions`） | `test/swipe_state_test.dart:390` 就地改写；手工：长按消息 → 按块编辑 → 保存后正文与更新记录都在 | ✅ |
| 76 | 编译器 v2：静态前缀 + 槽位装配 | `lib/core/context/context_compiler.dart`：`_Slot:52-64`（11 槽）、`compile:317-556`、`_renderPrefix:570`、`_insertAtDepth:593`、`_mergePieces:631` | `test/context_compiler_v2_test.dart` 22 条（前缀后 user/assistant 交替、静态块合并唯一 system 且顺序固定、换时钟不改前缀、lore 落槽、状态四分组） | ✅ |
| 77 | 世界书 v2：五位置 / 概率 / 递归 / 二级键 | `lib/core/context/lorebook.dart:103-202`（recursive `:128-153`、position `:161-180`、未知位置兜底 `:174-178`）、`:79-87` `loreProbabilityRoll` | `test/lorebook_v2_test.dart` 21 条（二级键 AND、掷点确定性、recursive 上限、稳定排序、scanDepth） | ✅ |
| 78 | 宏替换 `{{char}}/{{user}}/{{time}}/{{date}}/{{world}}` | `lib/core/context/macros.dart:19`（模式）、`:26`（上下文）、`:86`（单遍替换，未知宏原样保留） | `test/context_compiler_v2_test.dart:583`（`now` 只影响时间宏） | ✅ |
| 79 | 多协议：Anthropic / Gemini 原生适配 | `lib/data/adapters/anthropic.dart:21`（`cache_control:97`、prefill `:119-127`、thinking→`reasoningDelta:420`）、`gemini.dart:19`（`?alt=sse:85`、`systemInstruction:147`）、分派 `app_runtime.dart:192-201`、`ProviderKind:5-17` | `test/anthropic_gemini_test.dart` 19 条（请求体、cache_control、prefill、端点去重、空采样字段不改请求体）；**响应侧错误映射与真实网络未验证** | ◐ |
| 80 | 酒馆角色卡导入（PNG / JSON） | `lib/core/tavern/png_chunks.dart:61-97`（tEXt/iTXt、`chara` 优先于 `ccv3`）、`character_card.dart:161`、`import_wizard_page.dart:35` | `test/tavern_parsing_test.dart` 22 条（签名/CRC/两种 chunk/V1-V2-V3/坏输入）；手工：导入向导选 PNG → 预览 → 落库 | ✅ |
| 81 | 世界书导入导出 | `lib/core/tavern/world_info.dart:165`（解析）、`:18-36`（legacy 位置映射）、`lib/features/import/world_info_import.dart:30`/`:105` | `test/tavern_parsing_test.dart`（五位置往返）；手工：导入向导 → 选世界书 JSON → 条目进世界 | ✅ |
| 82 | 预设导入与注入 | `lib/core/tavern/preset.dart:169-209`（按 prompt_order 拼装）、`lib/core/persistence/presets_dao.dart:41`、编辑器 `preset_editor_page.dart:22` | `test/opening_and_preset_test.dart:250`/`:289`（enabled 才注入、作者注排预设块之后）；**编辑器是只读版**，只能启停/删除 | ◐ |
| 83 | 新手免门槛 + 严格模式 | `lib/core/services/authorization.dart:26-32`（`_granted` 四步）、`settings_page.dart:115-123`（`privacy.strict`）、`strictByDefault:15-17` | `test/privacy_default_allow_test.dart` 7 条（隐式放行、只覆盖 chat、显式 false 压过隐式、三态、严格全拒、停用失效、memory 显式授权） | ✅ |
| 84 | 卷轴 AVG 阅读面 | `lib/features/play/widgets/avg_reader.dart:52`（`ReadingStyle:16-29`）、`swipe_bar.dart:7-29`、`presence_bar.dart:10-26`、`quick_symbols_bar.dart:29-39`、切换 `play_page.dart:251`/`:312`、OOC 纸条 `:1406-1458` | 手工路径（**未在设备上执行**）；无 widget 测试 | ✅ |
| 85 | 专家面板：记忆 / 线程 / Persona / 正则 | `lib/features/experts/`：`memory_editor_page.dart:22`（含手动总结/置顶/标脏）、`threads_editor_page.dart:20`（含完结）、`persona_manager_page.dart:19`、`regex_editor_page.dart:25`；入口 `play_page.dart:514` | 手工路径（未在设备上执行）；记忆置顶复用 `pinFact` → `locked_facts` | ✅ |
| 86 | 多开场白 | `story_session.dart:216` `appendOpening`（`SegmentParser:224`）、`StorySettings.greetings:39`、开篇卡列表 `play_page.dart:884-905` | `test/opening_and_preset_test.dart` 前 6 条（seq/版本推进、分段优先级、空串不写、角色归属、连续两次） | ✅ |
| 87 | 主副模型双模式 | `StorySettings` 的 `useUtilityModel/utilityProviderId/utilityModelId`（`story.dart:36-38`）、`story_session.dart:1205` `_utilityPatch`；主模型不再出状态契约、副模型出的补丁走同一 `precheckCommit` | `test/settings_roundtrip_test.dart` 序列化往返；**生成侧无专门测试**，靠冒烟与手工 | ✅ |

## 3. 分级汇总

0.1.0 的 70 条（原 60 + 辅助入口 61–66 + 上一轮能力 67–70）+ 0.2.0 的 17 条（71–87），共 **87 条**：

- **已实现（✅）82 条**：1–41、44–59、61–65、67–70、71–78、80–81、83–87
- **部分实现（◐）5 条**：
  - 43：线索数据与注入完整，线索本身没有编辑 UI（只读展示）；
  - 60：ComfyUI 通路（适配器 + 出图面板 + 插图库）齐全，端到端需用户自备模型文件；
  - 66：画风常量与 4 张图已定，8 个角色中另 4 个按要求不再新增（`ArtBox` 占位）；
  - 79：多协议请求构造与流式解析有 19 条测试，但响应侧错误映射、代理/网关兼容性、真实网络**未验证**；
  - 82：预设能被导入并按 `prompt_order` 注入，但编辑器**只读**（只能启停/删除，不能改内容）。
- **未实现（✗）0 条**

与上一版相比：新增 71–87 共 17 条；其中 79/82 如实标为 ◐（不是「全绿」粉饰）；
剩余三处诚实边界写在 5.3：`presets` 只读、`greetings` 只由开篇卡消费、`vision` 在 UI 隐藏且无调用方。

## 4. 验证方式说明

1. **自动化测试**：`flutter test --no-pub` → 31 个文件、**296 个用例**，0 跳过、0 失败
   （Flutter 3.50.1 / Dart 3.14.0；JSON reporter 一轮 20 s，热缓存下更快）。按文件的用例数与各自保护的
   不变式见 `docs/testing.md` 第 3、5 节；跑法（含必须的环境变量重定向）见同文档第 2 节。
   0.2.0 的七个新机制各有专属回归：`schema_migration_v2_test.dart` 4 条（迁移不丢数据）、
   `narrative_segments_test.dart` 21 条（解析与流式不泄漏）、`swipe_state_test.dart` 8 条 +
   `swipe_regenerate_test.dart` 6 条（切换原子性与候选隔离）、`context_compiler_v2_test.dart` 22 条 +
   `lorebook_v2_test.dart` 21 条（槽位、前缀稳定、掷点确定性）、`tavern_parsing_test.dart` 22 条（卡解析容错）、
   `anthropic_gemini_test.dart` 19 条（协议请求体）、`privacy_default_allow_test.dart` 7 条（免门槛判定链）、
   `opening_and_preset_test.dart` 8 条（开场白与预设注入）。
   0.1.0 修掉的 9 组缺陷（`docs/architecture.md` §13.7–§13.14）仍由 `session_regression_test.dart` 的
   四条回归锁、`authorization_matrix_test.dart` 的 9 条脱敏/矩阵用例、`style_and_regex_dao_test.dart` 的
   8 条 DAO 用例，以及「打开不存在的临时路径必须建库建表」这条首次启动回归用例保护；
   0.2.0 收尾修掉的两条（§13.15 流式泄漏分段标签、§13.16 按块编辑不留修订）由 `test/e2e_smoke_test.dart`
   的同一条链路用例锁住。全部启用（无 `skip`）。
2. **端到端冒烟**（两条）：① `flutter test tool/turn_smoke.dart`（内存库 + 假 adapter 走完编译 → 生成 →
   解析补丁 → precheck → commit）；② `test/e2e_smoke_test.dart` 4 条，覆盖 DoD 主链路：PNG 卡导入 → 建世界/
   多开场白/绑文风 → 含 OOC 的一轮（流式不含 `<seg`、落库 2 段）→ 两次 `regenerateSwipe` + `swipeTo`
   状态同步 → 按块编辑写修订。①的断言如下：20 项断言覆盖：两条消息 seq 1/2、正文不含 `state` 围栏块、`scene.weather=='大雨'`、
   `flags.rainLevel==2`、state revision 1、head_version 1、快照 v1、补丁记录、turn `committed`；
   第二轮后 4 条消息且快照 v2；撤销后回到 2 条、revision 1。v2 的段结构与 swipe 由②覆盖。
3. **基准脚本**：`tool/bench_50k.dart`（50 000 条消息、内存 SQLite、单分支），数字见第 2.8 节；
   它是参考基线不是 SLA——换机器、换磁盘、换并发都会变。
4. **静态检查**：`flutter analyze --no-pub` → 0 error、0 warning，`42 issues found`，全部是
   `deprecated_member_use`（`material_ui` / `cupertino_ui` 未随 SDK 发布）。注意该命令**即使只有 info
   也返回退出码 1**，不代表构建失败。
5. **构建**：0.2.0 两条通道均构建成功（退出码 0）：`app-debug.apk` 177 004 934 B（22:13:29）、
   `app-release.apk` 70 034 174 B（22:16:09），产物在 `build/app/outputs/flutter-apk/`；
   工具链与环境变量见 `docs/testing.md` 的「构建 APK 的环境」一节（含「release 前必须移除
   `integration_test`」那条）。release 沿用 debug keystore 签名，只能安装试用。
6. **手工步骤**：上表标「手工」的条目，最短路径是「首页 → 故事 → 播放页菜单」；涉及隐私的条目请用
   SQLite 客户端**只读**打开 `aster.db` 核对（写打开会干扰 WAL）。
7. **真机验证的范围**：**0.2.0 没有真机验证**，本轮结论全部来自自动化测试与静态检查。
   真机上验证过的是 0.1.0 的「干净安装 + 启动不崩溃 + 首屏与开篇卡渲染正确」，证据为 `docs/images/`
   下的 3 张截图（1080×2400，0.1.0 实拍）。AVG 阅读面的滚动与字号、swipe 手势、酒馆卡导入、
   出图面板都没有在设备上走过；本地假接口自测入口见 `docs/testing.md` 第 8 节（未完成、无截图）。

## 5. 关键设计偏离与已知限制

### 5.1 偏离 1：`drift` → 原生 `sqlite3` + 手写 DAO / 迁移

- 现状：`AppDatabase`（`database.dart:18`）直接包 `package:sqlite3`；14 个 DAO/写接口约 2 700 行；
  迁移是手写 SQL 列表（`schema.dart:23-508`，当前 `kSchemaVersion = 2`，v2 那段 `:458-508` 只做加列与加表）。
- 理由：不需要 codegen（离线/沙箱构建更稳）；CAS 必须是一条带 `WHERE head_version = ?` 的 UPDATE
  并能断言 `updatedRows == 1`；FTS5 分词器降级与触发器要完全掌控；依赖面更小。
  0.2.0 加 v2 时这条选择兑现了价值：整个升级是「追加迁移 + 追加 fromRow/toRow 字段」，没有生成器版本对齐问题。
- 代价：没有编译期列类型检查，SQL 错误只能在运行时暴露；新增表要同步改迁移、DAO、`fromRow/toRow` 三处。

### 5.2 偏离 2：`gen-l10n`/ARB → 手写 `AppStrings`

- 现状：`lib/l10n/strings.dart`（1 316 行，zh 起 `:14`、en 起 `:652`，两张 const map **各 629 个 key**），
  缺 key 时回退显示 key 本身；仓库里的 `l10n.yaml` 是**未启用的残留配置**，没有 ARB 文件与生成目录。
  0.2.0 新增约 276 个键（`segments.*`、`swipe.*`、`import.*`、`experts.*`、`avg.*`、`privacy.*` 等）。
- 理由：无 SDK/离线环境里 codegen 是额外失败点；键值回退语义简单；只有两种语言。
- 代价：没有编译期 key 校验；ICU 复数/性别需自己实现（当前只有 `{n}` 占位替换）。

### 5.3 已知限制

| 限制 | 说明 |
| --- | --- |
| 单机单用户、无云同步 | SQLite 文件即全部数据；备份是手动导出，不是持续同步 |
| 图像生成依赖用户自建 ComfyUI 与自备模型 | 出图面板、插图库与内置工作流 JSON（`assets/comfy/anima_workflow.json`）都已就绪，但工作流引用的 `anima-base-v1.0.safetensors` / `qwen_3_06b_base.safetensors` / `qwen_image_vae.safetensors` 需用户在自己的 ComfyUI 里装好；未在打包设备上端到端验证 |
| `vision` 类别没有调用方 | 授权矩阵与审计通路已支持 `vision`，但本轮没有「读图/看图说话」的功能入口，因此该类别恒为未使用 |
| 美术 8 个角色只交付 4 个 | `persona_shenmo` / `ambience_dock_rain` / `keyvisual_aster` / `emblem_aster` 未生成（用户要求不再新增）；缺图处由 `ArtBox` 的确定性渐变 + 首字母占位（`art.dart:139`、`:199-220`）兜底，功能不受影响 |
| 相册导入的图片不随导出/备份迁移 | 图片被复制进应用私有目录并在 `images` 表登记（`art_import.dart:46-71`），但 Markdown/JSON 导出与 `.astb` 备份都不含图片二进制；换设备要重新导入 |
| 备份恢复只导入为新故事 | 恢复语义刻意保守：只新建故事，不覆盖、不合并既有数据；因此重复导入会产生同名故事 |
| 测试覆盖偏窄 | 31 个文件 / 296 用例以 core 纯逻辑与内存库为主；UI 只有 3 个 widget 测试文件 8 条（首页冒烟、文风页、聊天背景），0.2.0 的 AVG 阅读面 / swipe 栏 / 专家面板 / 导入向导没有 widget 级测试；适配器的 HTTP 错误映射、重试、轮询无自动化测试 |
| 群聊为启发式调度 | 权重打分（`group_chat.dart:71-87`），非模型决策；同一输入总得同一顺序 |
| FTS 可能不可用 | 设备 SQLite 若两种分词器都缺，搜索退化为 `LIKE` 或关闭（`database.dart:94-147`） |
| token 数为估算 | `TokenEstimator` 不接真实词表，预算判断有偏差；CJK 与拉丁字符按不同系数折算 |
| 仅 Android | `minSdk 31`；桌面/iOS 未适配 |
| 文风提取会把范文发给文字接口 | `StyleExtractor.extract()`（`style_extractor.dart:33`）受 `chat` 授权约束并在请求前写审计（`:47`、`:59`），但范文内容本身会离开设备；没有「仅本地处理」路径 |
| 预设编辑器只读 | `preset_editor_page.dart:22` 只能启停/删除，不能改块内容或顺序；导入进来的预设按 `prompt_order` 原样生效（`preset.dart:169-209`） |
| 开场白只由开篇卡消费 | `greetings`（`story.dart:39`）只在开篇卡列表里出现（`play_page.dart:884-905`），聊天中途无法再触发或追加开场白 |
| `vision` 类别在 UI 中隐藏 | 0.2.0 把该行从授权矩阵里过滤掉（`settings_page.dart:143`），因为仍无调用方；数据层与审计仍支持该类别，接功能时删掉这个过滤即可 |
| 多协议只验证了请求侧 | `AnthropicAdapter` / `GeminiAdapter` 的请求体、`cache_control`、prefill、流式 chunk 解析有 19 条测试；响应侧错误码映射、代理/网关兼容、超时重试未验证，也没有真实网络调用 |
| **0.2.0 没有真机验证** | 本轮全部验证来自自动化测试与静态检查；真机只验证过 0.1.0 的首屏与开篇卡。AVG 滚动/字号、swipe 手势、酒馆卡导入、出图面板都未在设备上走过；`docs/images/` 的 3 张截图是 0.1.0 实拍，没有用模拟图冒充 |
| analyze 的 info 级提示 | `42 issues found`，全部是 `deprecated_member_use`（Flutter 3.50 把 `package:flutter/material.dart` 等标为弃用，官方建议的 `material_ui` / `cupertino_ui` 尚未随 SDK 发布）。没有 error / warning；该命令只要发现 issue 就返回退出码 1 |
| APK 用 debug key 签名 | 0.2.0 的 debug（177 004 934 B）与 release（70 034 174 B）均已构建成功，但 release 沿用 Flutter 模板的 debug 签名（`android/app/build.gradle.kts:33-36`），仅供安装试用，不能上架——正式分发须自行 `keytool` 生成 keystore 并配置 `signingConfigs.release` |
| 审计只保留出口主机名 | `sanitizeDestination` 只留 `scheme://host[:port]`：查询串、路径、userinfo 全部剥掉，默认端口（80/443）省略。`https://user:pass@host:8080/v1` → `https://host:8080`（`authorization.dart:106-125`）。属刻意收窄，审计行不足以还原端点 |

## 6. 后续路线

按「先补正确性缺口，再补能力，最后补体验」排序：

1. **0.2.0 的设备验收**（当前最大缺口）：在真机上走三条路径——① 开篇卡 → 发一句 → 流式 → AVG 阅读面滚动与字号；
   ② swipe 左右切换与重新生成；③ 导入一张酒馆 PNG 卡 → 预览 → 落库。全部走通再补截图。
2. **发布签名与体积优化**：补 `signingConfigs.release`、用 `--split-per-abi` 压体积，产出可上架包。
3. **多协议的现实世界验证**：真实 Anthropic / Gemini key 下跑一次 `ping` 与一轮对话，覆盖错误码映射、
   代理/网关、超时重试；再补响应侧 SSE 差异的单元测试。
4. **ComfyUI 端到端验证**：在装有模型的机器上导入工作流 → `imagePrompt` 授权 → 出图 → 落
   `images` 表 → 消息附图，确认轮询超时与失败提示可读。
5. **并发正确性验证**：多 isolate 同时提交同一分支，断言只有一个 CAS 成功、另一个得到 `versionConflict`；
   把 `tool/turn_smoke.dart` 扩成 CI 可跑的集成用例，并补 v2 的段落/swipe 断言。
6. **适配器测试**：HTTP 状态码 → `FailureKind` 映射、重试退避、SSE 分块边界（用本地假服务器）；
   备份加解密加固定测试向量（现在只保证自洽，不保证跨版本互通）。
7. **UI 测试补齐**：AVG 阅读面、swipe 栏、专家面板、导入向导各补最少的 widget 测试（打开 + 关键回写），
   不做黄金截图。
8. **预设编辑器升级为可写**：目前只读（能启停/删除）；下一步支持改块内容、拖 `prompt_order`、
   与 `authors_note` / `prefill` 联动，并把「导入即生效」做成可预览。
9. **开场白的更多消费点**：`greetings` 目前只出现在开篇卡；可加「中途插入新开场」「为分支另存开场」。
10. **`vision` 类别落地**：要么接「看图续写」入口把该类别用起来并从矩阵里恢复，要么彻底移出数据模型。
11. **线索与记忆的手工编辑**：专家面板已提供记忆编辑（含置顶/标脏/手动总结）与线程完结；剩下的是
    lore 条目的批量编辑与导入后的去重。
12. **多语言扩展**：若超过两种语言，评估是否值得换成 ARB 工具链；否则维持手写表并加 key 唯一性测试。
13. **桌面/平板适配**：布局与输入法；`main.dart:31-38` 的非移动分支目前只跳过 SQLite workaround。

## 7. 美术资源

内置美术由本机 ComfyUI 串行生成，统一走一份画风常量（`lib/core/services/art_direction.dart`）：
`kArtStyle`（1927 南方雾港雨夜、油画厚涂、青绿+赭黄+暗红、体积雾、胶片颗粒）、
`kArtNegative`（含「任何文字/字母/水印」）、`ArtFrame`（`banner` 832×480、`poster` 832×1216、
`portrait` 1024×1024）。

**已交付 4 张**（数字取自 `assets/brand/manifest.json`，与盘上文件一致）：

| 角色 | 文件（`assets/brand/`） | 尺寸 | 字节 | 用途 |
| --- | --- | --- | --- | --- |
| `worldCover` | `world_fog_harbor.png` | 768×432 | 456 876 | 世界「雾港 1927」封面 |
| `storyCover` | `story_third_rainy_night.png` | 768×1024 | 1 518 889 | 示例故事「第三个雨夜」封面（1024×1024 源图居中竖裁） |
| `characterAvatar` | `char_linhe.png` | 832×832 | 908 767 | 林鹤 角色卡 |
| `characterAvatar` | `char_ayuan.png` | 832×832 | 903 450 | 阿鸢 角色卡 |

**未生成 4 项**（用户明确「就用手上这些图，不再新增」）：`persona_shenmo.png`（玩家角色「沈默」）、
`ambience_dock_rain.png`（码头雨夜氛围）、`keyvisual_aster.png`（主视觉）、`emblem_aster.png`（徽记）。
`kBrandAssets`（`lib/features/art/art.dart:38-48`）仍声明 8 个角色，`ArtAssets.prime()`（`:59`）
读 `AssetManifest` 判断文件是否真的打包，缺失时 `resolveArt`（`:78`）返回 `null`，
由 `ArtBox`（`:139`）画确定性渐变 + 首字母占位（`:199-220`）——**不影响功能**，只是观感不完整。

生成参数：workflow `anima`，内置图与内置工作流 JSON（`assets/comfy/anima_workflow.json`，9 个节点：
UNETLoader / CLIPLoader / VAELoader / 两个 CLIPTextEncode / EmptyLatentImage / KSampler / VAEDecode / SaveImage）
同源。模型 `anima-base-v1.0.safetensors` + `qwen_3_06b_base.safetensors`（CLIP）+ `qwen_image_vae.safetensors`；
KSampler `er_sde` + `simple` + cfg 4；逐图步数与 seed 见 manifest
（world 20 步 / seed 19271101、story 30 步 / seed 2234362494、两张角色 22 步 / seed 4011931、4091933）。

已知瑕疵与限制（摘自 `assets/brand/ART_NOTES.md`）：`char_linhe.png` 大衣前襟有串珠状高光；
`char_ayuan.png` 是第 2 次生成（首版把风筝画成了灯笼）；单模型一次性出图、无角色 LoRA 与 seed 锁定，
**同一角色跨图不保证同一张脸**。manifest 每条含 file / role / prompt / negativePrompt / seed / steps /
bytes / width / height / verified，可原样复现。
