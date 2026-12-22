# Aster

> 以「世界、角色、故事状态、记忆」为中心的 AI 角色扮演 / 互动叙事应用。  
> Flutter + Dart，本地优先，Android 7.0（API 24）及以上。  
> 当前版本：**0.7.2**（`pubspec.yaml`：`version: 0.7.2+10`，SQLite schema **v10**）

Aster 把世界设定、角色卡、故事状态与分层记忆当作一等公民保存在本机 SQLite 里。模型只负责写正文和提交**结构化提议**（`state` / `cast` / `outline`），所有提议都先经过本地解析与确定性校验，再由事务提交到权威数据源；外发数据按**故事 × 接口 × 类别**授权，API Key 只进系统钥匙串，不写入数据库。

- 架构与承重线：[docs/architecture.md](docs/architecture.md)（历史版本详述，最新机制以本文件与 [HANDOVER.md](HANDOVER.md) 为准）
- 交接文档：[HANDOVER.md](HANDOVER.md)
- 测试策略与历史结果：[docs/testing.md](docs/testing.md)
- 许可证（MIT-NC，禁止商用；禁止 Anthropic/Claude 训练与爬取）：[LICENSE](LICENSE)

## 截图

三张真机原图（1080×2400，早期版本实拍，界面以当前代码为准）：

| 首页 | 开篇卡 | 外发授权 |
| --- | --- | --- |
| ![首页](docs/images/home.png) | ![开篇卡](docs/images/play.png) | ![外发授权](docs/images/privacy.png) |

## 0.7.2 RP-OS 五层升级

0.7.2 在 0.7.1 基线上完成 RP-OS 五层改造，核心判断是：**LLM 不是世界状态的修改者，而是 ActionIntent / StateDelta 的提议者；权威世界状态由确定性服务校验、提交、回滚。**

### 第一层：记忆与身份一致性

- **结构化记忆 meta**：`MemoryRecord` 支持 `memoryType` / `entities` / `relations` / `validFromSeq` / `validToSeq` / `confidence` / `evidence` / `sourceMessageIds` / `consolidatedFrom`，旧记录缺失字段时按默认值兼容。
- **时序与来源召回**：当前 seq 不在有效窗口内的记忆会被过滤并在诊断中标记 `expired` / `future_seq`；实体/别名命中加权；`pending` 降权；正史/玩家确认优先；分支、认知、离场角色过滤保持严格。
- **分支感知幂等**：`byStoryHash` 按分支去重，摘要、反思与事实写入不会跨分支互相吞掉；重复提交、重试、confirmPatch 不产生重复记录。
- **Agentic Memory 反思**：滚动摘要时按结构化关系/承诺变化确定性生成一条 `【关系/状态变化】…` 反思记录，按内容哈希幂等，不新增模型调用。
- **统一身份解析**：`CharacterStateResolver` 统一 `characters.<id>` → `<name>` → `<alias>` 的读写顺序；只接受通过 `validatePath` 的路径；旧合法路径优先写回，否则写规范 ID 路径。
- **AI 剧情角色收录**：`character_proposals`（schema v10）持久化待确认提议；`CastProposalParser` 容错解析 ```cast；`CastProposalValidator` 校验重名/别名/证据/字段长度/数量上限；支持 `off / ask / auto` 三档模式，默认 `ask`；`auto` 模式在提交后自动接受合法提议；撤销、编辑、删除、swipe 会清理失效 pending 提议；备份/恢复保留来源。
- **角色卡往返**：导入/导出保留 `role / appearance / background / speechStyle / goals / forbidden / speechExamples / importance / aliases / identityId / themeColor / aiIntake`，导出 PNG/JSON 与重新导入可往返。

### 第二层：世界状态与 Agent 编排

- **统一 Action 契约**：`ActionRegistry` 注册 `state.patch` / `cast.propose` / `outline.report`，保持现有 fenced block 格式兼容；解析、校验、接受/拒绝原因写入 `Turn.traceJson.actions`。
- **权威状态不变式**：`PatchEngine.validate/apply` 仍是唯一状态变更入口；`precheckCommit` 保持纯函数；`TurnDao.commit` 保持单事务 CAS、消息、快照、补丁记录、幂等 ledger 与 pending 提议原子写入。
- **SceneManager / TurnOrchestrator**：新增 `SceneSnapshot`、`ScenePlan`、`TurnPlan`、`SceneManager`、`TurnOrchestrator` 薄抽象；`PlayController` 单聊与 `GroupChatRunner` 群聊统一通过 `TurnOrchestrator.send` 进入回合管线，不引入新 Agent 框架。
- **世界大纲指导故事大纲**：`OutlineService.generateFromWorld` 支持世界大纲生成并预览；`outline_nodes` 增加 `world_ref` / `source`；`generateOutline` / `generateSequel` / `aiSplitPlan` 携带世界大纲或 `worldRef`；`digest` 与 `ContextCompiler` 在无独立故事大纲但存在世界大纲时注入 `buildWorldOutlineGuide` 而非通用无大纲引导；节点可手动编辑 `worldRef` 并显示来源标记。

### 第三层：多 Agent 叙事

- **群聊调度增强**：`GroupChatScheduler` 支持场景关键词加权、重要度、点名/别名、久未发言、上一位发言者惩罚；新角色默认 `importance = 2`，不额外获得“新角色”权重。
- **群聊执行器**：`GroupChatRunner` 玩家消息一拍只存一次；单个角色回合失败即停止后续发言，不无限重试/不串台；可选 Director 产出的 `ScenePlan` 现在会实际约束 `allowedSpeakerIds`、顺序与 `maxSpeakers`。
- **可选 Director**：`NarrativeDirector` 默认关闭，开启后仅使用副模型产出结构化场景计划；8 秒超时/坏 JSON/无授权自动回退确定性规则，不阻塞首字；决策写入 `traceJson.scenePlan`。
- **可选 Critic**：确定性检查（未知角色状态路径、别名冲突、未知发言者、秘密知识越界、补丁锁定事实/证据问题）始终在提交后零成本运行并写入 trace；可选 LLM Critic 默认关闭，开启后在提交后异步运行，结果追加到 trace，不阻塞提交、不阻塞正文、不直接改写正文；诊断面板严格只读，不触发模型调用。
- **叙事推进闭环**：故事大纲完成报告受 `minTurns` 硬门槛约束，用户手动决定优先；撤销/swipe 会回滚受影响 seq 的完成进度；分叉只复制截至分叉点的记忆。

### 第四层：推理成本与延迟

- **ModelRouter 任务路由**：`prose` 走主模型；`utilityExtract / summary / outline / imagePrompt` 优先副模型，未配置时回落主模型；`critic / director` 无可用副模型时禁用。解析 provider/model 时检查启用状态、文本类型与能力；`buildRequest` 只发送端点支持的采样参数，不伪造不支持字段。
- **显式 fallback**：正文流式生成仅在主接口失败且未产生任何输出时尝试已配置且授权的备用接口，并记录 trace 与审计；摘要、大纲、出图提示词、utility 提取、Critic、Director 统一通过 `ModelRouter.completeWithFallback`，每次尝试都执行授权检查、记录真实 model/destination 审计并写日志，不静默切换。
- **Prompt 缓存友好**：trace 记录 `prefixHash` / `cacheableTokens` / `volatileTokens`；`ContextLayoutMode.cacheFriendly` 可将易变状态快照与动态角色状态移到转录之后，默认仍保持历史布局；静态 system 前缀保持稳定。
- **派生工件精确缓存**：出图提示词、文风提取、已固定输入的大纲草稿按精确输入哈希缓存在现有 `app_meta`，命中时零外发、零审计；不对正文生成做语义缓存。
- **单次 utility 提取**：副模型模式下主模型只写正文，一次 utility 调用同时提取 `state` + `cast`，不新增第二次请求；解析失败本地降级，不让正文失败。
- **观测与预算**：`turns.ttft_ms` / `turns.total_ms` 真实记录；诊断展示上下文预算/前缀哈希/缓存估算/耗时/usage/fallback/裁剪/记忆/世界书/补丁/动作/角色提议/Critic；故事级每日 token 预算超限时在写入玩家消息前明确失败；接近上下文上限时写入 warning，超窗时 `_compileWithDegrade` 降级重试且永不裁剪玩家输入。

### 第五层：前端沉浸交互

- **状态栏自主编辑**：
  - 状态栏按故事字段 / 角色字段展示，角色 chip 使用头像（`ArtBox` 或首字母回退）、主题色、当前发言高亮与离场弱化；故事区与角色区之间有轻量分隔。
  - 点按字段弹出类型化编辑器（数字/步进、布尔开关、选项、列表 chips、进度滑块、文本、对象摘要 + JSON 校验）；默认不暴露路径，路径放在“高级设置”折叠区。
  - 长按字段或点管理按钮打开管理器：直接修改当前值、上移/下移、固定/取消固定、删除、自定义字段；自动清理重复绑定。
  - 字段编辑弹窗支持“从现有状态选择”、手动填写路径、完整路径列表、角色绑定、展示元数据、`min/max/step/options`、JSON 配置编辑与合法性校验。
  - 预设提供基础场景、关系与状态、战斗/生存；预设只添加配置，不写状态初始值；`StatusBarSheet` 中显示角色名与当前值，角色卡页面可查看/编辑绑定字段。
- **待确认卡片**：补丁确认卡按分组展示「旧值 → 新值」、`remove`/`increment`/`append` 可读 diff、reason/evidence 与校验问题，存在错误时禁用应用；角色提议卡展示人设/外貌/说话方式/正文依据，可编辑后加入、拒绝或批量处理；`auto` 模式显示加入提示。
- **大纲与诊断**：大纲面板/编辑页展示世界大纲指导卡，支持查看世界大纲、按世界大纲生成并预览编辑、替换前确认、节点 `worldRef`/来源标记与“未关联世界大纲”提示；本轮诊断只读展示所有既有 trace 数据；消息长按菜单支持钉为正史、本轮诊断；状态浏览器支持直接编辑任意状态叶子值。
- **事件与反馈**：`TurnStageEvent` 提供 preparing / generating / validating / committing 粗粒度阶段提示，不暴露思维链；`cast` / `state` / `outline` 块在流式与落库前均被清洗隐藏；状态值提交后轻量高亮，遵循 reduced motion。
- **双语与可访问性**：新增文案中英同步，手写 `AppStrings` 表；`l10n_consistency_test` 通过；触控目标 ≥44px（角色状态 chip ≥48px），窄屏横向滚动不溢出。

## 跨层：迁移、备份与隐私

- **Schema v10（纯加法）**：新增 `character_proposals` 表与索引；`outline_nodes` 增加 `world_ref` / `source`；`turns` 增加 `ttft_ms` / `total_ms`；v1–v9 旧库升级不丢数据。
- **备份兼容**：故事 bundle 保持 `formatVersion: 3`，新增导出 `castProposals`、节点 `worldRef/source`、角色完整字段（含 `isNarrator/status/avatarPath/themeColor/identityId/sortOrder`）与世界 `status/coverPath`；恢复时重建 ID、映射资源路径并兼容旧备份缺省字段；全量加密备份 `formatVersion: 2` 仍可恢复。
- **隐私不变式**：API Key 不写入数据库；外发审计目标脱敏；解析/校验/预览/诊断零外发；utility 调用沿用 `DataCategory.chat` / `memory` 授权；本地解析不执行模型生成的 HTML/JS。

## 核心功能

### 世界与故事

- 世界：标题、一句话前提、场景与时代、规则与禁忌、基调、世界大纲、封面；世界下挂角色卡与传说（lorebook）条目。
- 角色卡：persona、说话风格、外貌、背景、目标、禁忌、台词样本、重要度（1–5）、别名、主题色、AI 来源标记；可标记叙述者与离场。
- 玩家身份（persona）：名字、描述、外貌、代词、说话方式。
- 故事：所属世界、简介、封面、故事级设置（上下文预算模式与上限、温度、采样、写状态模式、推进速度、群聊人数、状态栏、角色收录模式、Critic/Director、fallback、每日 token 预算等）。
- 首次启动写入可玩的示例世界「雾港 1927」与故事「第三个雨夜」，全部数据可编辑或删除。

### 对话与叙事

- 流式生成（SSE），可停止、重试；发送前可预览完整请求与上下文 trace；TTFT/总耗时与 usage 可观测。
- 世界书按关键字 / 常驻条目注入，支持递归、概率、注入位置、对话深度、选择性逻辑、整词与大小写匹配。
- 记忆四层滚动：即时 → 场景摘要 → 弧线摘要 → 正史（canon）；结构化摘要、角色知识/秘密、跨故事共享角色记忆与冲突裁决。
- 群聊模式：多角色按重要度、点名、久未发言、场景关键词等权重轮流发言；可选 Director 规划约束。
- 正则管道：input / output / display 三阶段，可逐条启停。
- 全文搜索：FTS5（trigram 优先，降级 unicode61 / LIKE），结果可跳转到对应消息。
- 结构化段落（旁白 / 台词 + 说话人 + 情绪）、卷轴 AVG 阅读面与经典气泡互切、字号 / 行高 / 段距 / 阅读主题可调。
- Swipe 候选版本、按块编辑、多开场白、OOC 导演纸条、在场角色栏与点名、快捷符号条。
- 大纲：自由文本 + 有序节点 + 最少/最多回合硬指标 + 完成门禁 + 逾期警告 + 世界大纲指导生成 + 续纲生成。
- 无大纲模式：自动阶段引导，不强制玩家写大纲也能保持剧情推进。

### 导入与多协议

- 酒馆（SillyTavern）角色卡 PNG / JSON（V1 / V2 / V3）导入与导出，支持 `character_book`、多开场白、台词样本、扩展字段与 Aster 扩展字段往返。
- 世界书 JSON 导入 / 导出；酒馆预设导入。
- 多协议：OpenAI 兼容、Anthropic（Claude）、Gemini；主副模型双模式（主模型写作、副模型提取/摘要/大纲/Critic/Director）；显式备用接口。
- 出图：ComfyUI、OpenAI Images、Stability AI、火山方舟 Seedream。

### 美术与文风

- 内置图集、相册导入、本故事生成插图统一管理；封面、头像、聊天背景（透明度可调）。
- 文风编辑：视角 / 时态、叙述 / 对白 / 场景、句式节奏、禁用词、范文样例；支持从范文提取并精确缓存。
- 内置「硬冷黑白」与「潮湿抒情」两套样板。

### 状态与一致性

- 模型通过 ```state 代码块提交补丁：`set` / `merge` / `remove` / `increment` / `append` / `appendUnique`。
- 补丁校验：路径合法性、类型冲突、操作数上限、值体积、锁定事实、证据核对；支持自动应用或确认后应用；确认卡可读化。
- 每条消息可编辑并保留修订历史；可撤销上一轮；可从任意消息分叉分支；消息可钉为正史。
- 分支使用 CAS（`head_version`）保护；swipe 切换会同步正文、段落与世界状态快照；撤销/编辑/删除只失效当前分支受影响派生数据。
- SQLite schema v10，迁移只做加法，旧库升级不丢数据。

### 隐私与数据

- 外发授权矩阵：故事 × 接口 × 类别（对话 / 记忆 / 图片 / 出图提示词）；默认放行已启用接口的对话正文，可开严格模式恢复全拒。
- 外发审计：每次发送前记录去向、模型、估算 token，失败请求也留痕；备用接口调用同样审计。
- API Key 只进系统钥匙串，数据库仅存指针。
- 导出：Markdown / 纯文本 / JSON；加密备份 `.astb`（AES-256-GCM + PBKDF2，默认 150 000 次迭代）；故事备份格式 v3。
- 中英双语界面（手写文案表，新增功能同步补齐两种语言）。

## 快速开始

环境要求：

- Flutter stable（本项目在 **Flutter 3.50.4 / Dart 3.14.4** 下完成静态分析与全量测试）
- Android SDK；`minSdk 24`（Android 7.0+），`compileSdk` / `targetSdk` 跟随 Flutter 模板
- 无需代码生成：项目不使用 `build_runner`、`drift` 或 `gen-l10n`

```bash
flutter pub get

# 连真机或启动模拟器
flutter devices
flutter run

# 静态分析（0 error / 0 warning）
flutter analyze --no-pub

# 全量测试（545 个用例全部通过）
flutter test --no-pub

# 打包
flutter build apk --debug --no-pub
flutter build apk --release --no-pub
```

> 发布签名：`android/app/build.gradle.kts` 会读取 `android/keystore.properties`；
> 没有该文件时 release 构建回退到 debug 签名，仅适合本地试装，不能上架。

首次启动：

1. 自动建库并写入示例世界、故事、两套文风与初始状态；
2. 到「设置 → 模型接口」添加一个文字接口（OpenAI 兼容 / Claude / Gemini）；
3. 直接进入故事发一句即可对话；记忆摘要、图片识别、出图提示词仍需在授权矩阵里显式开启；
4. 想调整上下文预算：设置 → 故事设置 → 上下文预算模式（默认自动跟随模型窗口）；
5. 想改状态栏：点状态栏字段直接改值，长按或点管理按钮管理字段（可绑定角色、自定义路径、JSON 编辑、排序与固定）；
6. 想写世界观总设定：播放页菜单 →「传说」→ 顶部「世界观整体设定」；
7. 想用世界大纲指导故事：播放页菜单 →「大纲」→ 世界大纲指导卡 →「按世界大纲生成故事大纲」并预览确认。

## 目录结构

```text
lib/
  app/          应用入口、路由、Riverpod provider、示例数据
  core/
    domain/     世界、角色、故事、状态、补丁、大纲、文风、动作契约、角色提议等领域模型
    context/    上下文编译器、世界书扫描、宏、状态分组、角色档案、角色状态解析
    persistence/SQLite schema（v10）、手写 DAO（含 character_proposals）、事务写入
    services/   回合会话、记忆、大纲、群聊、Scene/Turn 编排、ModelRouter、Critic/Director、
                备份恢复、插件、出图任务
    tavern/     酒馆角色卡 / 世界书 / 预设解析与导出
    text/       SSE、正则管道、重复抑制、token 估算
  data/         多协议文本适配器、出图适配器、密钥存储
  features/     首页、播放页（AVG）、状态栏、待确认卡片、诊断、传说、大纲、设置、图库、文风、创作工坊
  l10n/         中英文手写文案表
test/           62 个测试文件、545 个用例（含 rp_os_layer1–5、schema_migration_v10 等）
tool/           基准、本地假接口、构建脚本
```

## 验证结果

当前环境实测（Flutter 3.50.4 / Dart 3.14.4，Linux）：

```text
flutter analyze --no-pub
# 75 issues found，全部为既有 deprecated / style info；0 error / 0 warning

flutter test --no-pub
# 545 tests passed
```

重点覆盖：

- `test/rp_os_layer1_test.dart`：记忆 meta/时序/实体别名/知识隔离/幂等/反思、身份解析、角色提议三档模式、确认模式、utility 单次提取、撤销清理；
- `test/rp_os_layer2_test.dart`：ActionRegistry、Scene/TurnPlan/SceneManager、世界大纲→故事大纲、worldRef/source、trace、v10 迁移相关；
- `test/rp_os_layer3_test.dart`：群聊调度/执行、Critic 确定性/可选 LLM、Director、叙事闭环；
- `test/rp_os_layer4_test.dart`：ModelRouter 路由、buildRequest、fallback trace/审计、TTFT/total、缓存前缀、预算降级、cacheFriendly 布局；
- `test/rp_os_layer5_test.dart`：状态栏分组/类型化编辑/管理器直接改值与排序、待确认卡片、诊断面板、大纲指导、流式清洗、阶段事件；
- `test/rp_os_cache_budget_list_test.dart`：派生缓存、出图路由、每日 token 预算、状态栏列表字段；
- `test/schema_migration_v10_test.dart`：v9→v10 迁移与幂等。

## 产品默认与设计原则

- **契约优先**：模型输出只是提议；`state` / `cast` / `outline` 均在本地解析、校验后再提交。
- **状态权威**：`StoryState`、`characters`、`story_outlines` / `outline_nodes`、`memory_records` 是唯一权威源，不维护平行影子状态。
- **默认保守**：角色收录默认 `ask`；Critic / Director 默认关闭；`ContextLayoutMode` 默认 `defaultLayout`；fallback 需显式配置；每日 token 预算默认 0（不限）；状态栏默认 3 个故事字段；群聊每拍默认最多 3 人（硬上限 4）；每回合最多提议 2 个新角色，活跃角色上限 50；状态栏字段上限 12。
- **可回滚**：沿用快照、版本号、CAS、撤销、swipe、分支机制；新增角色/提议/记忆/大纲进度不破坏回滚语义。
- **本地优先**：解析、校验、预览、诊断、缓存命中都在本地完成；除显式模型请求外不产生网络流量。

## 已知边界

- 仓库未包含真实 API Key；未配置文字接口时仍可浏览世界、故事、状态与设置。
- 本次未引入向量数据库、图数据库或新 Agent 框架；记忆召回使用 SQLite + FTS5 + 结构化 meta + 确定性评分。
- 摘要中的 `facts` 目前作为候选元数据保存，不自动写入状态补丁（仍需用户确认或手动编辑）；叙事线 / beat / 离场事件的自动抽取仍沿用既有服务与专家编辑器。
- 状态栏复杂对象使用摘要 + JSON 编辑；超长路径/对象建议使用状态浏览器或专家编辑器。
- 本环境完成静态分析、单元/Widget/端到端测试；APK 真机安装与发布签名需在具备 Android SDK / JDK / Gradle 的环境中完成。
- 可选多模态能力（TTS/语音/环境音/立绘动效）按原要求保持可选，未引入重型依赖或云端服务。
- `docs/architecture.md`、`docs/testing.md`、`docs/release-report.md` 与 `从这里开始.txt` 含历史版本说明；最新行为与验证数据以本文件与 [HANDOVER.md](HANDOVER.md) 为准。
- 针对 Anthropic / Claude 的限制由许可证、`robots.txt` 与 `ai.txt` 共同声明，无法从技术上阻止恶意抓取；发现侵权请联系版权方。

## 许可证

本项目采用 **Aster Non-Commercial License (MIT-NC)**：

- 仅允许**非商业**使用、修改与分发；
- **禁止 Anthropic / Claude** 将本项目及其任何部分用于模型训练、微调、评测、蒸馏或数据集构建，也禁止其爬虫（ClaudeBot / Claude-User / Claude-SearchBot / Claude-Web / anthropic-ai）抓取或批量下载；
- 其他 AI 训练与爬虫不在此条款额外禁止范围内，但须遵守非商业与署名要求；
- 商业使用需获得版权方另行书面授权。

完整条款见 [LICENSE](LICENSE)，机器可读声明见 [robots.txt](robots.txt) 与 [ai.txt](ai.txt)。
