# Aster

> 以「世界、角色、故事状态、记忆」为中心的 AI 角色扮演 / 互动叙事应用。  
> Flutter + Dart，Android 7.0（API 24）及以上。  
> 当前版本：**0.7.0**（`pubspec.yaml`：`version: 0.7.0+8`）

Aster 把世界设定、角色卡、故事状态与四层记忆当作一等公民保存在本机 SQLite 里：模型只负责写正文和提交**状态补丁**，补丁经过校验、版本比对与（可配置的）用户确认才会落到世界状态上。外发数据按**故事 × 接口 × 类别**授权，API Key 只进系统钥匙串。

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

## 0.7.0 新增

### 1. 对话内可开关、可自主编辑的状态栏

- 对话顶部（在场角色栏下方）新增**状态栏**，默认开启，可在「播放页菜单 → 状态栏」或「设置 → 故事设置」里关闭。
- 状态栏字段直接映射故事状态路径（默认：`scene.location` / `scene.time` / `scene.weather`）。
- **点任意字段即可改值**：用户编辑会写入新的状态快照、抬升分支版本并记录 `user` 来源补丁，下一轮提示词立即生效；留空表示清除该字段。
- **完全自定义**：在状态栏管理面板里可以添加 / 删除 / 改名 / 恢复默认字段，支持从当前已有状态路径中选择，也可手填任意合法路径（如 `actors.linhe.mood`、`player.gold`）。
- 类型保持：编辑时尽量沿用原值类型（数字、布尔、JSON 数组/对象），不会把 `10` 悄悄变成 `"10"`。

### 2. 世界观整体设定条目（与传说栏融合）

- 「传说」面板顶部新增固定的**世界观整体设定**卡片，和普通传说条目共用同一张表、同一套备份与导出。
- 该条目固定为：常驻注入、`before_char` 位置、优先级 9、不参与概率判定，因此每轮都会进入上下文，且排在普通传说之前。
- 可在「世界详情 → 菜单 → 传说与世界观」或「编辑世界 → 传说与世界观」进入同一编辑器。
- 备份恢复与世界书（World Info）导出/导入都会保留它的特殊身份（`worldview:<worldId>` / `extensions.aster_worldview`）。

### 3. 无大纲玩家的剧情体验优化

- 没有启用大纲时，上下文会注入轻量的**无大纲叙事引导**：按已发生回合数自动切换「开局 / 展开 / 深化 / 推进新章」阶段，并要求每 3–5 回合至少发生一次不可逆变化、让角色保持主动性、结尾留下可回应的钩子。
- 该引导是独立块，预算紧张时会整块让位给正文转录，不会挤掉玩家输入或历史。
- 大纲面板的空状态会明确提示「无大纲模式」正在工作；行动建议的本地兜底也会结合当前场景地点给出更具体的选项。

### 4. 许可证与反爬虫

- 许可证从 MIT 改为 **MIT-NC（Aster Non-Commercial License）**：仅限非商业使用；针对 **Anthropic / Claude** 明确禁止训练、微调、评测、蒸馏与自动抓取（含 ClaudeBot / Claude-User / Claude-SearchBot / Claude-Web / anthropic-ai）。
- 其他 AI 训练与爬虫不再额外禁止，但须遵守非商业与署名条款；商业使用仍需另行联系版权方。
- 仓库根目录附带 `robots.txt` 与 `ai.txt`，仅针对 Anthropic / Claude 爬虫与训练进行限制。

## 核心功能

### 世界与故事

- 世界：标题、一句话前提、场景与时代、规则与禁忌、基调、世界大纲、封面；世界下挂角色卡与传说（lorebook）条目。
- 角色卡：persona、说话风格、外貌、背景、目标、禁忌、台词样本、重要度（1–5）、别名、主题色；可标记叙述者。
- 玩家身份（persona）：名字、描述、外貌、代词、说话方式。
- 故事：所属世界、简介、封面、故事级设置（上下文预算、温度、采样、写状态模式、推进速度、群聊人数、状态栏等）。
- 首次启动写入可玩的示例世界「雾港 1927」与故事「第三个雨夜」，全部数据可编辑或删除。

### 对话与叙事

- 流式生成（SSE），可停止、重试；发送前可预览完整请求与上下文 trace。
- 世界书按关键字 / 常驻条目注入，支持递归、概率、注入位置、对话深度、选择性逻辑、整词与大小写匹配。
- 记忆四层滚动：即时 → 场景摘要 → 弧线摘要 → 定论（canon）；支持跨故事共享角色记忆与冲突提示。
- 群聊模式：多角色按重要度、点名、久未发言等启发式权重轮流发言。
- 正则管道：input / output / display 三阶段，可逐条启停。
- 全文搜索：FTS5（trigram 优先，降级 unicode61 / LIKE），结果可跳转到对应消息。
- 结构化段落（旁白 / 台词 + 说话人 + 情绪）、卷轴 AVG 阅读面与经典气泡互切、字号 / 行高 / 段距 / 阅读主题可调。
- Swipe 候选版本、按块编辑、多开场白、OOC 导演纸条、在场角色栏与点名、快捷符号条。
- 大纲：自由文本 + 有序节点 + 最少/最多回合硬指标 + 完成门禁 + 逾期警告 + 续纲生成。
- **无大纲模式**：自动阶段引导，不强制玩家写大纲也能保持剧情推进。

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
- SQLite schema v8，迁移只做加法，旧库升级不丢数据。

### 隐私与数据

- 外发授权矩阵：故事 × 接口 × 类别（对话 / 记忆 / 图片 / 出图提示词）；默认放行已启用接口的对话正文，可开严格模式恢复全拒。
- 外发审计：每次发送前记录去向、模型、估算 token，失败请求也留痕。
- API Key 只进系统钥匙串，数据库仅存指针。
- 导出：Markdown / 纯文本 / JSON；加密备份 `.astb`（AES-256-GCM + PBKDF2，默认 150 000 次迭代）。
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

# 静态分析（当前 0 error / 0 warning，仅 Flutter 3.50 的 deprecated info）
flutter analyze --no-pub

# 全量测试（当前 464 个用例全部通过）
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
4. 想改状态栏：播放页菜单 →「状态栏」，点字段改值，点右上角管理字段；
5. 想写世界观总设定：播放页菜单 →「传说」→ 顶部「世界观整体设定」。

## 目录结构

```text
lib/
  app/          应用入口、路由、Riverpod provider、示例数据
  core/
    domain/     世界、角色、故事、状态、补丁、大纲、文风等领域模型
    context/    上下文编译器、世界书扫描、宏、状态分组、角色档案
    persistence/SQLite schema（v8）、手写 DAO、事务写入
    services/   回合会话、记忆、大纲、群聊、备份恢复、插件、出图任务
    tavern/     酒馆角色卡 / 世界书 / 预设解析与导出
    text/       SSE、正则管道、重复抑制、token 估算
  data/         多协议文本适配器、出图适配器、密钥存储
  features/     首页、播放页（AVG）、状态栏、传说、大纲、设置、图库、文风、创作工坊
  l10n/         中英文手写文案表
test/           54 个测试文件、464 个用例
tool/           基准、本地假接口、构建脚本
```

## 已知边界

- 仓库未包含真实 API Key；未配置文字接口时仍可浏览世界、故事、状态与设置。
- 本仓库的自动化验证覆盖单元 / Widget / 端到端测试与静态分析；APK 真机安装与发布签名需在具备 Android SDK 的环境中完成。
- 针对 Anthropic / Claude 的限制由许可证、`robots.txt` 与 `ai.txt` 共同声明，无法从技术上阻止恶意抓取；发现侵权请联系版权方。
- `docs/release-report.md` 与 `docs/testing.md` 记录了 0.2.0 时期的历史验证数据，最新改动与验证见 [HANDOVER.md](HANDOVER.md)。

## 许可证

本项目采用 **Aster Non-Commercial License (MIT-NC)**：

- 仅允许**非商业**使用、修改与分发；
- **禁止 Anthropic / Claude** 将本项目及其任何部分用于模型训练、微调、评测、蒸馏或数据集构建，也禁止其爬虫（ClaudeBot / Claude-User / Claude-SearchBot / Claude-Web / anthropic-ai）抓取或批量下载；
- 其他 AI 训练与爬虫不在此条款额外禁止范围内，但须遵守非商业与署名要求；
- 商业使用需获得版权方另行书面授权。

完整条款见 [LICENSE](LICENSE)，机器可读声明见 [robots.txt](robots.txt) 与 [ai.txt](ai.txt)。
