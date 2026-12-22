# Aster 0.7.0 交接文档

> 面向下一位维护者：先读本文件，再按需查阅 `README.md` 与 `docs/architecture.md`。
> 版本：`0.7.0+8`（`pubspec.yaml`），`kPluginAppVersion = '0.7.0'`。

## 1. 这次交付做了什么

| 需求 | 实现 | 主要文件 |
| --- | --- | --- |
| 对话内可选择使用、可自主编辑的状态栏 | 故事级开关 + 字段列表；字段映射 `StoryState` 路径；点字段改值，写入用户状态快照；可增删改名字段、恢复默认 | `lib/core/domain/story.dart`、`lib/core/services/story_session.dart`、`lib/features/play/status_bar.dart`、`lib/features/play/play_page.dart`、`lib/features/play/play_controller.dart`、`lib/features/settings/settings_page.dart` |
| 世界观整体设定条目，与传说栏融合 | 固定 id 的常驻传说条目（`worldview:<worldId>`，`before_char`，priority 9）；传说面板顶部固定卡片；世界详情 / 世界编辑入口；备份与 World Info 往返保留身份 | `lib/core/persistence/worlds_dao.dart`、`lib/features/play/lore_editor.dart`、`lib/features/home/world_detail_page.dart`、`lib/features/home/world_editor_page.dart`、`lib/core/services/backup_service.dart`、`lib/core/services/backup_restore_service.dart`、`lib/core/tavern/world_info.dart`、`lib/features/import/world_info_import.dart` |
| 优化无大纲玩家体验 | 无大纲叙事引导（按回合分阶段 + 节奏/变化/钩子要求）；预算紧张时整块让位；大纲空状态提示；行动建议本地兜底结合场景地点 | `lib/core/context/context_compiler.dart`、`lib/core/persistence/messages_dao.dart`、`lib/core/services/story_session.dart`、`lib/features/play/outline_sheet.dart`、`lib/features/play/outline_editor_page.dart`、`lib/core/services/suggestions.dart` |
| MIT-NC + 防 Claude 爬虫 | 非商用 + 仅针对 Anthropic/Claude 的禁止训练/抓取条款；`robots.txt` 显式拒绝 ClaudeBot / Claude-User / Claude-SearchBot / Claude-Web / anthropic-ai；`ai.txt` 机器可读声明；`NOTICE` | `LICENSE`、`robots.txt`、`ai.txt`、`NOTICE`、`README.md` |
| 交接文档与 README | 本文件 + 重写 `README.md`，版本信息、构建方式、功能与许可证同步到 0.7.0 | `HANDOVER.md`、`README.md` |
| 顺手优化 | 版本号提升；备份默认 `appVersion` 跟随 `kPluginAppVersion`；状态栏编辑与传说编辑改为自持有 controller 的 StatefulWidget 对话框，避免退场动画期间使用已释放 controller | 见上列文件 |

## 2. 关键设计决策

### 2.1 状态栏（StorySettings + StoryState）

- **不是独立数据源**：状态栏只是 `StoryState` 的视图。默认字段为
  `scene.location` / `scene.time` / `scene.weather`，与示例世界初始状态一致。
- **设置存储**：`StorySettings` 新增
  - `statusBarEnabled`（默认 `true`，可按故事关闭）
  - `statusBarItems`（`List<StatusBarItem>`，`label + path`）
  - `statusBarItemsCustomized`（区分「从未编辑，用默认字段」与「显式清空」）
  全部走 `stories.settings` JSON，无需 schema 迁移。
- **用户改值**：`StorySession.setUserStateValue(path, value)`
  1. `load()` 取最新状态；
  2. 构造 `StatePatch(source: user)`，空值用 `remove`；
  3. 校验（不套用模型锁定事实，用户是最终权威）；
  4. `PatchEngine.apply` 使 revision +1；
  5. 事务内抬升 `branches.head_version`（CAS）并写入 `state_snapshots`（reason `manual`）与 `state_patches`（source `user`）；
  6. 重新 `load()`。
  这样撤销、分支、状态历史与模型补丁保持同一套版本语义。
- **UI**：`StatusBarView` 渲染横向 chip；`StatusBarSheet` 管理开关与字段；
  入口在播放页菜单「状态栏」、播放页顶部状态栏右侧管理按钮、设置 → 故事设置。
- **注意**：如果用户在状态栏编辑后立刻执行「撤销上一轮」，撤销会回退最后一轮消息及其状态，这是预期行为。

### 2.2 世界观整体设定（复用 LoreEntry）

- 没有新增表或字段，而是复用 `lore_entries`：
  - 固定 id：`WorldDao.worldviewId(worldId) == 'worldview:<worldId>'`
  - 默认标题：`世界观整体设定`（可在编辑器修改）
  - 固定属性：`constant = true`、`position = before_char`、`priority = 9`、
    `insertionOrder = 0`、`selective = false`、`probability = 100`
- 因此它天然参与：
  - `scanLore`（常驻必选）
  - `ContextCompiler`（required block，位于世界事实之后、普通传说之前）
  - 备份导出 / 恢复（`worldview: true` 标记，恢复时重映射到新世界的固定 id）
  - SillyTavern World Info 导出 / 导入（`extensions.aster_worldview: true`）
- 传说面板将它置顶显示，但仍作为普通条目出现在导出文件里；用户可编辑标题与正文、启用/停用或删除，删除后顶部会回到「添加世界观整体设定」入口。
- 旧库 / 旧备份没有该条目时行为不变，只是顶部显示添加入口。

### 2.3 无大纲叙事引导

- `CompileRequest` 新增 `storyReplyCount`（默认 0，向后兼容），由
  `StorySession` 通过 `MessageDao.replyCountInBranch` 传入。
- `ContextCompiler._fixedBlocks` 在 `outlineDigest` 为空时加入
  `narrative.free` 块，文本来自 `buildOutlineFreeGuide(replyCount)`：
  - 0–1 回合：开局
  - 2–8 回合：展开
  - 9–20 回合：深化
  - 21+ 回合：推进新章
- `ContextBlock` 新增 `trimOnBudget`（默认 `true`），无大纲引导设为 `false`：
  预算不足时整块丢弃，不做半截裁剪，也不挤占转录预算。这样既保住老测试的
  「超预算只裁剪 transcript」不变式，也避免半条导演指令污染 prompt。
- 有大纲（`outlineDigest` 非空）时不会注入无大纲引导，避免两套导演指令冲突。
- UI 层：大纲面板空状态展示「无大纲模式」说明；编辑页空节点时提示；建议服务在无叙事线程时结合 `scene.location` 生成一条具体选项。

## 3. 数据流速查

1. **回合**：`PlayPage._send` → `PlayController.send` → `StorySession.send`
   → `_prepare`（`ContextCompiler.compile`）→ 流式正文 → 解析 ```state / ```outline → `_commitReply` 事务提交（消息 + 快照 + 补丁 + CAS）。
2. **状态**：`state_snapshots` 以 `version` 对应分支 `head_version`；`StoryState.revision` 每次补丁 +1。
3. **撤销 / swipe / 分支**：都围绕 `messages.seq`、`branches.head_version` 与 `state_snapshots.version/seq` 对齐。
4. **备份**：`BackupService.exportStory` 输出自包含 bundle；`BackupRestoreService` 重建全部 id 并重映射资源、世界观固定 id。
5. **World Info**：`lib/core/tavern/world_info.dart` 纯解析/导出；`writeLoreEntries` 按标题 upsert，保留 `characterId` 与 `worldview` 身份。

## 4. 验证结果（本次环境实测）

环境：Flutter 3.50.3 stable / Dart 3.14.3（Linux，无 Android SDK 真机）。

```bash
flutter pub get
flutter analyze --no-pub
# 67 issues found，全部为 Flutter 3.50 的 deprecated_member_use info；
# 0 error / 0 warning

flutter test --no-pub
# 464 tests passed
```

新增回归测试：`test/status_bar_worldview_free_test.dart`（8 个用例），覆盖：

- 状态栏设置 JSON 往返、默认字段、显式空列表、非法/重复路径过滤；
- 状态栏值类型解析与清空语义；
- 用户改状态写快照 / 抬版本 / 记录 user 补丁 / 清除；
- 世界观整体设定常驻注入、进入 trace、位于普通词条前；
- 备份恢复保留世界观固定 id；
- World Info 导出导入保留 `aster_worldview` 标记；
- 无大纲引导分阶段、有大纲时不注入；
- `StatusBarView` 渲染与点按编辑对话框。

未在本环境执行：`flutter build apk`（需要 Android SDK / JDK 21 / Gradle 工具链）、真机安装与发布签名。

## 5. 已知限制与后续建议

1. **GitHub 发布**：已推送到 <https://github.com/socar-farer/ASTER> 的 `main` 分支（初始发布提交 `18e0d4c`，基于远端原有 `9c65cd2 Initial commit` 快进推送）。后续改动直接在该仓库继续提交即可。
2. **许可证可执行性**：`MIT-NC`、`robots.txt`、`ai.txt` 是法律与协议层面的声明，不能从技术上阻止恶意爬虫；当前仅针对 Anthropic / Claude 限制训练与爬取，其他 AI/爬虫按非商业与署名条款放行。若需更强保护，可考虑私有仓库、README 水印或对发布站点加 WAF / 限流。
3. **状态栏边界**：当前只支持标量、列表、对象值的文本/JSON 编辑；复杂对象建议继续使用「故事状态」浏览面板或锁定事实。状态栏字段上限 12 个。
4. **世界观总设定与故事覆盖**：若用户新建一个与总设定**同名**的故事级传说条目，按现有「故事覆盖世界级」规则会覆盖总设定；编辑器顶部仍显示世界级总设定，改名前请留意。
5. **旧文档**：`docs/release-report.md`、`docs/testing.md`、`从这里开始.txt` 含历史版本数据，最新行为以本文件与 `README.md` 为准。
6. **APK 签名**：`android/app/build.gradle.kts` 已支持 `android/keystore.properties`；上架前务必配置 release 签名，不能使用 debug 回退。

## 6. 常用命令

```bash
# 依赖与验证
flutter pub get
flutter analyze --no-pub
flutter test --no-pub

# 只跑本次新增回归
flutter test --no-pub test/status_bar_worldview_free_test.dart

# 本地打包
flutter build apk --debug --no-pub
flutter build apk --release --no-pub

# 查看当前改动（若在 Git 仓库中）
git status
git log --oneline -5
```

## 7. 本次涉及文件清单

新增：

- `lib/features/play/status_bar.dart`
- `test/status_bar_worldview_free_test.dart`
- `HANDOVER.md`、`robots.txt`、`ai.txt`、`NOTICE`

修改：

- `pubspec.yaml`、`lib/core/domain/plugin.dart`
- `lib/core/domain/story.dart`
- `lib/core/services/story_session.dart`
- `lib/core/services/suggestions.dart`
- `lib/core/services/backup_service.dart`
- `lib/core/services/backup_restore_service.dart`
- `lib/core/context/context_compiler.dart`
- `lib/core/persistence/messages_dao.dart`
- `lib/core/persistence/worlds_dao.dart`
- `lib/core/tavern/world_info.dart`
- `lib/features/play/play_page.dart`、`play_controller.dart`
- `lib/features/play/lore_editor.dart`、`outline_sheet.dart`、`outline_editor_page.dart`
- `lib/features/home/world_detail_page.dart`、`world_editor_page.dart`
- `lib/features/settings/settings_page.dart`
- `lib/features/import/world_info_import.dart`
- `lib/l10n/strings.dart`
- `LICENSE`、`README.md`
