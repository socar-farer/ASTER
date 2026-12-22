# Aster

> 以「世界、角色、故事状态、记忆」为中心的 AI 角色扮演 / 互动叙事应用。  
> Flutter + Dart，Android 7.0（API 24）及以上。  
> 当前版本：**0.7.1**（`pubspec.yaml`：`version: 0.7.1+9`，数据库 schema **v9**）

Aster 把世界设定、角色卡、故事状态与分层记忆当作一等公民保存在本机 SQLite 里：模型只负责写正文和提交**状态补丁**，补丁经过校验、版本比对与（可配置的）用户确认才会落到世界状态上。外发数据按**故事 × 接口 × 类别**授权，API Key 只进系统钥匙串。

- 仓库地址：<https://github.com/socar-farer/ASTER>
- 架构与承重线：[docs/architecture.md](docs/architecture.md)
- 测试策略与结果：[docs/testing.md](docs/testing.md)
- 0.7.0 交接文档：[HANDOVER.md](HANDOVER.md)
- 许可证（MIT-NC，禁止商用；禁止 Anthropic/Claude 训练与爬取）：[LICENSE](LICENSE)

## 截图

三张真机原图（1080×2400，早期版本实拍，界面以当前代码为准）：

| 首页 | 开篇卡 | 外发授权 |
| --- | --- | --- |
| ![首页](docs/images/home.png) | ![开篇卡](docs/images/play.png) | ![外发授权](docs/images/privacy.png) |

## 0.7.1 新增与修复

本次版本聚焦「记忆与上下文改造」：让记忆真正闭环、召回可解释、上下文预算可控、备份可完整回滚。

### 1. 记忆写入闭环与分层摘要

- **每轮自动记录**：回合提交成功后幂等写入 `immediate` 记忆（按 `sourceTurnId` 去重），角色名解析带安全回退，不再截断关键信息。
- **滚动摘要真实生效**：`summarizeEveryTurns` 成为实际窗口（上限/下限钳制 4–40，手动"立即整理"例外）；摘要写入与旧记录标 `stale` 在同一事务内完成；arc 摘要按 4 个场景递增滚动。
- **结构化摘要**：要求模型返回事件 / 事实 / 承诺 / 伏笔 / 关系 / 知识 / 未决问题 / 关键原话；支持 ```memory / ```json 围栏解析、失败重试一次、再失败降级纯文本；结果持久化到 `memory_records.meta_json`，知识项写入角色 `knowledge_entries`。
- **摘要调用受隐私保护**：走 `DataCategory.memory` 授权与审计，支持单独配置 utility 模型。
- **正史 pin 与冲突裁决**：支持手动钉为正史 / 取消钉选；同一 `conflictKey` 的新正史会 supersede 旧版本并记录 `supersedes_id`，旧版本不再参与召回；记忆编辑器提供冲突裁决、共享归属筛选、字段编辑与重算入口。
- **跨故事共享角色记忆**：按稳定角色身份隔离；共享回忆严格按当前发言者认知返回，待确认记录降权并带标签；故事可停用继承或单条排除。

### 2. 召回评分与边界

- 新增 `recallForTurn`：CJK 双字 / 拉丁词切分、相关度 + 重要度 + 新近度 + 层权重 + 正史/pin 加权，带 `below_relevance_threshold` 相关度门槛，闲聊不再硬塞无关 scene/arc。
- 严格过滤 `stale` / `future_seq` / `superseded` / `conflict` / 其他分支 / 离场角色私有记忆；按内容哈希去重（共享 ↔ 故事记忆）。
- 每次召回都产出诊断：选中/跳过原因、相关度分数，直接进入生成 trace。
- 撤销、编辑、删除、swipe、局部改写只失效当前分支内受影响序号之后的记忆与派生工件；分叉只复制截至分叉点的记忆，不复制未来事实。

### 3. 上下文编译器与预算

- **预算默认自动**：`ContextBudgetMode.auto` 跟随所选接口的 `contextWindow` 并扣除回复预留，不再被默认 6000 硬截断；可在设置中切换为手动上限。
- **预算分配**：转录保留区防止可选块挤空对话；memory / lore / plugin 分类配额；超限原因写入 trace；超窗时限制内重试降级。
- **稳定前缀与易变尾部**：正史、共享固定事实、当前发言者知识与秘密、状态快照留在稳定前缀；场景/弧线/即时摘要与共享非固定记忆放在转录之后、玩家输入之前，利于提示词缓存。
- **角色一致性与离场**：知识/秘密仅注入当前发言角色；离场角色标记不主动出场；`characters.<name|id>` 动态状态覆盖旧摘要；状态快照按场景 > 发言角色 > 物品优先裁剪。
- **世界书诊断**：支持状态/场景/在场角色/记忆作为额外扫描文本；跳过原因（禁用/未命中/概率未中）进入 trace 与 warnings；条目来源持久化，角色卡重导只清理旧批次条目，不碰手写条目。
- **生成 Trace 持久化**：`turns.trace_json` 保存块决策、预算原因、召回诊断、lore 跳过、插件归因，可反序列化审计。

### 4. 状态栏、备份与数据层

- **状态栏角色绑定**：字段可绑定角色并使用 `characters.{characterId}.affection` 模板路径，仅在绑定的发言者出场时显示；支持在管理面板绑定角色与校验路径。
- **备份 v3**：导出/恢复全部分支（含各自转录与状态）、消息角色/软删/编辑标记/候选 swipe/修订历史、记忆 `meta/stale/scope/来源 id/supersedes`、共享记忆来源、角色知识、全部叙事线与 beat、离场事件、共享记忆偏好、lore 来源；旧 v1/v2 备份仍可恢复。
- **删除角色清理**：同步清理该角色知识/私有认知记忆，共享记忆仅在无其他角色共享同一身份时删除。
- **Schema v9（纯加法迁移）**：新增 `memory_records.meta_json` / `supersedes_id`、`turns.trace_json`、`lore_entries.source_kind` / `source_ref` 与召回索引；旧库升级不丢数据。
- **UI 修复**：记忆编辑器共享记忆按当前角色筛选、重算改为真实重建、编辑可改层/认知/角色；设置页新增上下文预算模式切换。

### 5. 质量验证

- `flutter analyze`：0 error / 0 warning（仅 Flutter 3.50 的 deprecated info）
- `flutter test`：**475 个用例全部通过**（55 个测试文件；含 11 条记忆/上下文改造回归测试）

## 0.7.0 主要功能

- 对话内可开关、可点选编辑的状态栏；字段映射 `StoryState` 路径，支持自定义字段与类型保持。
- 世界观整体设定条目（`worldview:<worldId>`），与传说栏共用编辑器、备份与导出。
- 无大纲叙事引导：按回合阶段自动调整节奏要求，预算紧张时整块让位。
- MIT-NC 许可证与针对 Anthropic / Claude 的 `robots.txt` / `ai.txt` 声明。

## 核心功能

### 世界与故事

- 世界：标题、一句话前提、场景与时代、规则与禁忌、基调、世界大纲、封面；世界下挂角色卡与传说（lorebook）条目。
- 角色卡：persona、说话风格、外貌、背景、目标、禁忌、台词样本、重要度（1–5）、别名、主题色；可标记叙述者与离场。
- 玩家身份（persona）：名字、描述、外貌、代词、说话方式。
- 故事：所属世界、简介、封面、故事级设置（上下文预算模式与上限、温度、采样、写状态模式、推进速度、群聊人数、状态栏等）。
- 首次启动写入可玩的示例世界「雾港 1927」与故事「第三个雨夜」，全部数据可编辑或删除。

### 对话与叙事

- 流式生成（SSE），可停止、重试；发送前可预览完整请求与上下文 trace。
- 世界书按关键字 / 常驻条目注入，支持递归、概率、注入位置、对话深度、选择性逻辑、整词与大小写匹配。
- 记忆四层滚动：即时 → 场景摘要 → 弧线摘要 → 正史（canon）；结构化摘要、角色知识/秘密、跨故事共享角色记忆与冲突裁决。
- 群聊模式：多角色按重要度、点名、久未发言等启发式权重轮流发言。
- 正则管道：input / output / display 三阶段，可逐条启停。
- 全文搜索：FTS5（trigram 优先，降级 unicode61 / LIKE），结果可跳转到对应消息。
- 结构化段落（旁白 / 台词 + 说话人 + 情绪）、卷轴 AVG 阅读面与经典气泡互切、字号 / 行高 / 段距 / 阅读主题可调。
- Swipe 候选版本、按块编辑、多开场白、OOC 导演纸条、在场角色栏与点名、快捷符号条。
- 大纲：自由文本 + 有序节点 + 最少/最多回合硬指标 + 完成门禁 + 逾期警告 + 续纲生成。
- 无大纲模式：自动阶段引导，不强制玩家写大纲也能保持剧情推进。

### 导入与多协议

- 酒馆（SillyTavern）角色卡 PNG / JSON（V1 / V2 / V3）导入与导出，支持 `character_book`、多开场白、台词样本、扩展字段。
- 世界书 JSON 导入 / 导出；酒馆预设导入。
- 多协议：OpenAI 兼容、Anthropic（Claude）、Gemini；主副模型双模式（主模型写作、副模型出状态补丁）。
- 出图：ComfyUI、OpenAI Images、Stability AI、火山方舟 Seedream。

### 美术与文风

- 内置图集、相册导入、本故事生成插图统一管理；封面、头像、聊天背景（透明度可调）。
- 文风编辑：视角 / 时态、叙述 / 对白 / 场景、句式节奏、禁用词、范文样例；支持从范文提取。
- 内置「硬冷黑白」与「潮湿抒情」两套样板。

### 状态与一致性

- 模型通过 ```state 代码块提交补丁：`set` / `merge` / `remove` / `increment` / `append` / `appendUnique`。
- 补丁校验：路径合法性、类型冲突、操作数上限、值体积、锁定事实、证据核对；支持自动应用或确认后应用。
- 每条消息可编辑并保留修订历史；可撤销上一轮；可从任意消息分叉分支。
- 分支使用 CAS（`head_version`）保护；swipe 切换会同步正文、段落与世界状态快照。
- SQLite schema v9，迁移只做加法，旧库升级不丢数据。

### 隐私与数据

- 外发授权矩阵：故事 × 接口 × 类别（对话 / 记忆 / 图片 / 出图提示词）；默认放行已启用接口的对话正文，可开严格模式恢复全拒。
- 外发审计：每次发送前记录去向、模型、估算 token，失败请求也留痕。
- API Key 只进系统钥匙串，数据库仅存指针。
- 导出：Markdown / 纯文本 / JSON；加密备份 `.astb`（AES-256-GCM + PBKDF2，默认 150 000 次迭代）；备份格式 v3。
- 中英双语界面（手写文案表，新增功能同步补齐两种语言）。

## 快速开始

环境要求：

- Flutter stable（本项目在 **Flutter 3.50.3 / Dart 3.14.3** 下完成分析与全量测试）
- Android SDK；`minSdk 24`（Android 7.0+），`compileSdk` / `targetSdk` 跟随 Flutter 模板
- 无需代码生成：项目不使用 `build_runner`、`drift` 或 `gen-l10n`

```bash
flutter pub get

# 连真机或启动模拟器
flutter devices
flutter run

# 静态分析（0 error / 0 warning）
flutter analyze --no-pub

# 全量测试（475 个用例全部通过）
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
5. 想改状态栏：播放页菜单 →「状态栏」，点字段改值，点右上角管理字段（可绑定角色）；
6. 想写世界观总设定：播放页菜单 →「传说」→ 顶部「世界观整体设定」。

## 目录结构

```text
lib/
  app/          应用入口、路由、Riverpod provider、示例数据
  core/
    domain/     世界、角色、故事、状态、补丁、大纲、文风等领域模型
    context/    上下文编译器、世界书扫描、宏、状态分组、角色档案
    persistence/SQLite schema（v9）、手写 DAO、事务写入
    services/   回合会话、记忆、大纲、群聊、备份恢复、插件、出图任务
    tavern/     酒馆角色卡 / 世界书 / 预设解析与导出
    text/       SSE、正则管道、重复抑制、token 估算
  data/         多协议文本适配器、出图适配器、密钥存储
  features/     首页、播放页（AVG）、状态栏、传说、大纲、设置、图库、文风、创作工坊
  l10n/         中英文手写文案表
test/           55 个测试文件、475 个用例
tool/           基准、本地假接口、构建脚本
```

## 已知边界

- 仓库未包含真实 API Key；未配置文字接口时仍可浏览世界、故事、状态与设置。
- 摘要中的 `facts` 目前只作为候选元数据保存，不自动写入状态补丁（仍需用户确认）。
- 叙事线 / beat / 离场事件的自动抽取尚未从摘要 JSON 自动生成，仍由专家编辑器与既有服务维护。
- 本仓库的自动化验证覆盖单元 / Widget / 端到端测试与静态分析；APK 真机安装与发布签名需在具备 Android SDK 的环境中完成。
- 针对 Anthropic / Claude 的限制由许可证、`robots.txt` 与 `ai.txt` 共同声明，无法从技术上阻止恶意抓取；发现侵权请联系版权方。
- `docs/release-report.md` 与 `docs/testing.md` 记录了历史版本验证数据，最新改动与验证见本 README 与 [HANDOVER.md](HANDOVER.md)。

## 许可证

本项目采用 **Aster Non-Commercial License (MIT-NC)**：

- 仅允许**非商业**使用、修改与分发；
- **禁止 Anthropic / Claude** 将本项目及其任何部分用于模型训练、微调、评测、蒸馏或数据集构建，也禁止其爬虫（ClaudeBot / Claude-User / Claude-SearchBot / Claude-Web / anthropic-ai）抓取或批量下载；
- 其他 AI 训练与爬虫不在此条款额外禁止范围内，但须遵守非商业与署名要求；
- 商业使用需获得版权方另行书面授权。

完整条款见 [LICENSE](LICENSE)，机器可读声明见 [robots.txt](robots.txt) 与 [ai.txt](ai.txt)。
