# Aster 测试说明

本文记录测试**策略**、**跑法**、**不变式与测试的对应关系**，以及当前实测结果。
用例清单以最后一次 `flutter test` 输出为准（见第 5 节）。

## 1. 分层策略

| 层 | 测试手段 | 要不要 Flutter 引擎 | 覆盖对象 |
| --- | --- | --- | --- |
| 纯逻辑（无 IO） | `dart test` / `flutter test` 直接构造对象 | 否 | `state_patch`、`turn.precheckCommit`、`context_compiler`（v1 与 v2）、`lorebook`、`narrative_segments`、`text/*`、`group_chat` 打分 |
| 持久层 | `AppDatabase.inMemory()` + 真实 SQLite | 否 | 迁移（v1→v2）、CAS、分页、FTS、快照、swipe 槽位、记忆标脏 |
| 服务编排 | 内存库 + 假 adapter / 假 runtime | 否 | `StorySession` 提交与 swipe 分支、`MemoryService` 滚动 |
| 协议解析 | 纯构造请求体/响应体，不打网络 | 否 | `AnthropicAdapter` / `GeminiAdapter` 的 body、SSE 解析、usage |
| 酒馆导入 | 构造 PNG/JSON 字节流 | 否 | chunk 解析、CRC、Base64、V1/V2/V3 卡、世界书、预设 |
| 端到端冒烟 | 真实 `AppRuntime` + 内存库 + 脚本化假 adapter（`e2e_smoke_test.dart` 4 条） | 否 | 导入 → 建库 → 一轮含 OOC 的提交 → 刷卡 → 单块编辑 |
| UI | 内存库 + 真实入口的 widget 测试（3 个文件 8 条：首页冒烟 1、文风页 4、聊天背景 3） | 是 | `HomePage` 冷启动、`openStyleEditor`、`openBackgroundSheet` |
| 适配器联网 | 手工 + 冒烟脚本（无自动化网络测试） | 否 | 真实端点的行为差异 |

设计约束（为什么能这样测）：`AppRuntime` 是普通类而不是 Riverpod 集合（`lib/core/services/app_runtime.dart:30-34`
的注释说明），`SecretStore` 有 `MemorySecretStore` 实现（`lib/data/secrets.dart:49-68`），
`Clock` 有 `FixedClock`（`lib/core/clock.dart`），`newId` 与 `TokenEstimator` 都可注入。
因此绝大多数测试不需要 widget 树、不需要平台通道、不需要网络。

## 2. 怎么跑

在本机（项目依赖重定向到工作区 `.tools`，不写用户目录）用下面的命令块。**这一段是本仓库验证过的
唯一跑法**，直接照抄：

```
$ws='<工程上级目录>'
$t=Join-Path $ws '.tools'
$env:APPDATA=Join-Path $t 'appdata'
$env:LOCALAPPDATA=Join-Path $t 'localappdata'
$env:HOME=$env:APPDATA
$env:PUB_CACHE=Join-Path $t 'pubcache'
$env:TMP=Join-Path $t 'tmp'; $env:TEMP=$env:TMP
$env:FLUTTER_SUPPRESS_ANALYTICS='true'
Set-Location (Join-Path $ws 'aster_rp')
& (Join-Path $t 'flutter\bin\flutter.bat') test --no-pub
```

为什么需要这些重定向：

- `APPDATA` / `LOCALAPPDATA` / `HOME`：Flutter 与 pub 默认往用户目录写缓存，受限环境里写不进去；
  重定向到工作区后整套工具链自包含，删掉 `.tools` 即可复原。
- `PUB_CACHE`：与上一条同理，且保证离线依赖只解析一次。
- `TMP` / `TEMP`：`dart test` 的编译产物与临时库文件走这里，避免落在系统盘。
- `--no-pub`：`flutter test` 默认会先跑 `pub get`，在离线环境会卡住或失败；依赖已经解析过就直接跳过。
- `FLUTTER_SUPPRESS_ANALYTICS`：避免首次运行时的匿名统计请求与提示。

其他常用命令：

```bash
# 单文件
flutter test test/patch_engine_test.dart --no-pub

# 名称过滤
flutter test --no-pub --plain-name "CAS"

# 静态检查（见第 6 节）
flutter analyze --no-pub

# 端到端冒烟：这是一个 flutter test 文件（用到 dart:ui），不是 dart run 脚本
flutter test tool/turn_smoke.dart

# 性能基准：纯 Dart，不依赖 Flutter 引擎
dart run tool/bench_50k.dart
```

### 2.1 构建 APK 的环境（与测试不同的一套约束）

测试只需要 Dart 侧工具链，**打包还要过 Gradle**，而 Flutter 3.50 把 Gradle 下限抬到了 9.3.1，
低于它直接拒绝构建。本机实测可用组合：

| 组件 | 版本 | 为什么是这个 |
| --- | --- | --- |
| Flutter | 3.50.1 stable（`.tools\flutter`） | 项目基准版本 |
| Gradle | 9.5.0 | Flutter 3.50 要求 ≥ 9.3.1，不能降 |
| AGP | 9.3.1 | 与 Gradle 9.5 配套 |
| Kotlin | 2.4.20 | 插件子工程共用同一套 |
| JDK | Temurin 21（`.tools\jdk21\jdk-21.0.13.1+2`） | Android Studio 自带 JBR 是 Java 25，Gradle 9.5 不接受 |
| Android SDK | Platform 36（另装 33/34/35） | AGP 9.3 编译目标；`file_picker` 的 AAR 元数据也要求 ≥ 36 |
| NDK | 28.2.13676358 | Flutter 3.50 的默认 NDK |
| CMake | 3.22.1 | `sqlite3_flutter_libs` 的原生构建 |

命令（0.2.0 两条通道都在 2026-11-24 晚间跑通，退出码 0）：

```powershell
flutter build apk --debug --no-pub
# → build/app/outputs/flutter-apk/app-debug.apk
#   177 004 934 B（≈168.8 MiB），2026-11-24 22:13:29，多 ABI、未裁剪符号

flutter build apk --release --no-pub
# → build/app/outputs/flutter-apk/app-release.apk
#   70 034 174 B（≈66.8 MiB），2026-11-24 22:16:09，AOT + 裁剪，仍含多 ABI
```

`aapt dump badging` 复核（0.2.0 的 release 包）：`package name='com.aster.aster'`、`versionCode='2'`、
`versionName='0.2.0'`、`compileSdkVersion='36'`、`sdkVersion:'31'`、`targetSdkVersion:'36'`、
`application-label:'Aster'`、native-code `arm64-v8a armeabi-v7a x86_64`（`pubspec.yaml` 为 `0.2.0+2`）。
抽样确认包内 `lib/arm64-v8a/libapp.so` 含 0.2.0 新字面量（`play.greeting.title`、`settings.privacyStrict`、
`message_swipes`、`segment edit`、`swipe-candidate`），不是旧包。

除第 2 节的缓存重定向外，打包还额外需要：

- `GRADLE_USER_HOME` 指到工作区内（例如 `.tools\gradle-home`），否则会尝试写用户主目录；
- `ANDROID_USER_HOME` 同理（`.tools\android-home`）；
- `gradle.properties` 里 `org.gradle.daemon=false`——受限环境里 Gradle 守护进程常常连不上；
- `java` 来自 Temurin 21，**不要**用 Android Studio 的 JBR。

> debug APK 明显更大，是因为同时打了三个 ABI 且未裁剪符号；release 走 AOT + 裁剪，仍含多 ABI。
> 两版都**用 AGP 自动生成的 debug keystore 签名**（`android/app/build.gradle.kts:33-36` 仍是模板写法），
> 只能安装试用，不能上架。插件子工程的 `compileSdkVersion` 被统一抬到 36 的原因见
> `docs/architecture.md` §13.5。

> **复现打包前请确认 `pubspec.yaml` 的 `dev_dependencies` 里没有 `integration_test`。**
> release 首次失败在 `:app:compileReleaseJavaWithJavac`，报
> `程序包dev.flutter.plugins.integration_test不存在`：这个只在 `dev_dependencies` 里的插件会被写进
> **debug** 的 `GeneratedPluginRegistrant.java`，而 release 构建不包含它，于是 javac 找不到符号。
> 本项目的测试全部是 `flutter_test` 的纯 Dart/Widget 用例，不需要它，已从依赖里移除。

构建日志里还有两条**无害**警告，属于环境现象，不影响产物：

- `Unable to initialize metrics, ensure <用户目录>\.android is writable`——沙箱不许可写用户目录，
  Gradle 的分析上报被跳过；
- `MaterialIcons-Regular.otf` 的字体 tree-shaking 精简掉 99.5%（约 1.6 MB → 8 KB 量级），是预期行为。

版本号为 `0.2.0`（`version: 0.2.0+2`，`versionCode 2`）；`aapt` 复核见上。

## 3. 不变式 → 测试

「不变式」指一旦破坏就会静默产生错误数据或隐私问题的性质。下表是每条不变式当前的保护方式；
测试文件是分层的，`test/` 下按能力命名。

### 3.1 提交事务（`lib/core/domain/turn.dart:291-381`、`lib/core/persistence/turns_dao.dart:104-185`）

| 不变式 | 保护方式 |
| --- | --- |
| 判定顺序固定：story → branch → 归属 → 已提交 → 版本 → 重放/冲突 → 空提交 → 补丁 → 写开关 → 确认 | `test/turn_precheck_test.dart` 逐条构造 `PrecheckInputs`，断言 `PrecheckCode`；顺序类用例会同时满足两个条件（例如「分支不存在 + 版本也过期」）断言返回前者 |
| 版本必须严格相等 | 同上，`expectedVersion = head - 1` / `head + 1` 都断言 `versionMismatch` |
| 同 requestId 同 payload 只提交一次 | `turn_precheck_test.dart` 断言返回 `PrecheckReplay` 且 `actualVersion == head` |
| 同 requestId 不同 payload 必须报冲突 | 同上，断言 `requestConflict` |
| 非法补丁在写开关之前被拒 | 断言同时满足「非法补丁 + writes disabled」时返回 `patchInvalid` |
| `writes disabled` 退回 `Pass(applyPatch:false)` 并带 warning | 断言 `warnings` 含 `writes_disabled` 且不是 Block |
| 快照、补丁、账本、消息、CAS 在同一事务 | 需要真实库；由 `test/` 下持久层用例 + `tool/turn_smoke.dart` 冒烟脚本覆盖（见 3.8） |

### 3.2 状态补丁（`lib/core/domain/state_patch.dart`）

| 不变式 | 保护方式 |
| --- | --- |
| 6 种 `PatchKind` 语义 | `test/patch_engine_test.dart` 对 `apply` 逐 kind 断言结果树与 `revision + 1` |
| `set` 自动建中间 map、`append` 只能对 list、`increment` 只能对 number | 同文件 `type_conflict` 用例 |
| 锁定事实含祖先/后代冲突 | `LockedFacts.conflicts` 用例：锁 `npc.aria` 时写 `npc`、`npc.aria`、`npc.aria.mood` 都报 `locked_fact`（`/` 写法同样归一） |
| 操作数上限 40、值体积上限 8192 字节 | `too_many_ops` / `large_value` 用例 |
| 模型输出容错：尾逗号、`op` 别名、简写、裸 map | `parseModelBlock` 用例 |
| 路径非法必须报 `invalid_path` 而不是静默丢弃 | `invalid_path` 用例覆盖空串、首尾 `/`、`..`、非法字符 |
| `apply` 后状态规范化（map key 排序） | 断言两次不同插入顺序得到相同 `toJsonString()` |

### 3.3 上下文编译（`lib/core/context/context_compiler.dart`）

| 不变式 | 保护方式 |
| --- | --- |
| 玩家输入永不裁剪 | `test/context_compiler_test.dart` 把预算压到极小，断言 `playerInput` 仍在且 warning 出现 |
| required 块溢出不丢弃 | 断言 `guardrails` 决策为 `overflow` 而非 `dropped` |
| 可选块优先截断尾部 | 断言 `transcript` 决策为 `trimmed`、内容保留的是尾部 |
| trace 与实际消息一致 | 断言 `trace.usedTokens` 等于逐条消息估算之和、`entries` 覆盖所有候选块 |
| 预览与发送同源 | `preview` 用例断言不落库、不写审计，且内容与 `compile` 结果一致 |
| lorebook 命中规则 | `constant` 必注入、`priority>=5 && constant` 为 required、keys 命中才注入、`scanDepth<=0` 关闭 |

### 3.4 文本工具（`lib/core/text/`）

| 不变式 | 保护方式 |
| --- | --- |
| SSE 分帧不丢事件：跨 chunk、CRLF、多行 data、事件字段重置、`[DONE]` | `test/sse_test.dart`（按 chunk 任意切分的用例） |
| 超长无换行必须抛错而不是无界缓冲 | `maxLineLength` 用例 |
| 正则三阶段互不串台 | `test/regex_pipeline_test.dart` 按 `RegexStage` 断言只应用对应阶段 |
| 非法 pattern 只进 `failures`，不中断后续规则 | 同文件容错用例 |
| 命中计数等于实际替换次数 | `hit` 计数用例 |
| `toTrace` 不含正文（避免把敏感文本写进日志） | 同文件 `toTrace` 用例 |

### 3.5 外发授权（`lib/core/services/authorization.dart:17-64`、`lib/core/persistence/providers_dao.dart:81-116`）

| 不变式 | 保护方式 |
| --- | --- |
| 缺省拒绝：没有授权行的类别 `isAllowed=false`，`assertAllowed` 抛 `AuthorizationException` | `test/authorization_matrix_test.dart:36` |
| 种子数据只授权 `chat`，其余三类全拒 | `:62` |
| 矩阵是三维的（故事 × 接口 × 类别）：授权 `memory` 不影响 `vision` | `:75` |
| `revokeAll` 收回本故事全部类别 | `:93` |
| `revokeAll` 只影响本故事，别故事不受牵连 | `:109` |
| 外发前写审计，`audits` 能读回并保留 `estimatedTokens` | `:146` |
| 审计的 `destination` 只留 `scheme://host[:port]`：query 与 fragment 被剥掉 | `:172`（`?key=`、`#frag`、裸 `localhost`） |
| 带 userinfo 的 URL 必须剥掉账号密码 | `:194`——`sanitizeDestination('https://user:pass@host:8080/v1')` 得 `https://host:8080`：userinfo 与路径被剥掉、非默认端口保留（实现用 `uri.hasPort` 判定，见 `authorization.dart:88-107`） |

### 3.6 群聊调度（`lib/core/services/group_chat.dart:31-118`）

| 不变式 | 保护方式 |
| --- | --- |
| 点名加分生效：被点名者分数最高，且刚说过话的人不排第一 | `test/group_chat_test.dart:50` |
| 上一位发言者被压到第二位（`_avoidImmediateRepeat`） | `:75` |
| 旁白角色与归档角色永远不进候选池，也不参与打分 | `:109` |
| `maxSpeakers` 受 `hardMaxSpeakers` 夹取（传 99 只取 4，传 1 只取 1） | `:129` |
| 空 `cast` 不抛异常，返回空计划并给出原因 | `:153` |
| `recent` 为空时按 `sortOrder` 兜底选人 | `:166` |

### 3.7 搜索与窗口（`lib/core/persistence/messages_dao.dart:178-211`、`:33-49`、`:88-90`）

| 不变式 | 保护方式 |
| --- | --- |
| 短词（< 3 字符）走 `LIKE` 回退——trigram 不索引短串，否则中文两字词会静默 0 命中 | `test/search_and_window_test.dart:70` |
| ≥ 3 字符走 FTS5 `MATCH`，结果按 `seq` 升序而非相关度 | `:85` |
| 多词是 AND 语义（含长短词混合） | `:93`、`:99` |
| `%` / `_` 按字面量处理，不当通配符 | `:108` |
| 引号不构成注入、不抛异常 | `:119` |
| 空白查询返回空集，不退化成全表扫描 | `:134` |
| `around` 半径内齐全、按 `seq` 升序，首尾自动截断 | `:141`、`:153` |
| `pageBefore` 连续三页不重不漏，`hasMore` 只在末页为 `false` | `:165` |

### 3.8 持久层（真实 SQLite，内存库）

| 不变式 | 保护方式 |
| --- | --- |
| 迁移能在空库上跑到最新版 | `test/turn_cas_test.dart:121`「内存库可打开并完成迁移（CAS 测试的前提）」 |
| CAS 只有一个赢家，输家得 `versionConflict` | `turn_cas_test.dart:135`「两个回合基于同一 expectedVersion：第二个抛 versionConflict」，并断言事务回滚后 head 未被推进 |
| 冲突后基于新 head 可重试成功 | `turn_cas_test.dart:160` |
| 基于最新 head 时正常放行 | `turn_cas_test.dart:175` |
| keyset 分页不重不漏、`beforeSeq` 排他 | `test/text_and_ids_test.dart:154`（120 条 3 页）、`:172`（末页 `hasMore=false`）、`:179`（排他边界） |
| 5 万条消息下分页仍不重不漏 | `text_and_ids_test.dart:190`（1250 页翻到底 + 随机抽 30 页校验） |

### 3.9 备份加解密

| 不变式 | 保护方式 |
| --- | --- |
| 加密再解密字节完全一致（含空明文） | `test/backup_crypto_test.dart:43`、`:51` |
| 错误密码返回 `unauthorized` 而不是崩溃 | `:59` |
| 密文任意一字节被改都必须失败（GCM 认证） | `:70`、`:84` |
| 同一明文两次加密得到不同密文（salt/nonce 随机） | `:98` |
| 长度不足 / magic 不符按 `malformed` 拒绝 | `:110` |
| 过短密码给出可读的 `badRequest` | `:126` |
| `BackupCodec` 包裹的 JSON 能还原字段 | `:135` |

### 3.10 会话级回归锁（`test/session_regression_test.dart`）

这一组是修复 `docs/architecture.md` §13.7–§13.12 时补的，每条都直接对着一个曾经的缺陷：

| 缺陷（architecture §13） | 保护方式 |
| --- | --- |
| 13.7 撤销按 `turnId` 删记录，会连带删掉仍在屏幕上的文本回合留档 | `:191`「撤销插图不删除上一轮文本回合的 turn 与 patch 审计记录」：插图借用 turnId 后撤销，断言上一轮 `turns` / `state_patches` 仍在 |
| 13.8 `stateWriteMode` 硬编码，confirm 是假开关 | `:233`「confirm 模式真的挂起：正文落库、revision 不动，确认后才提交 patch」 |
| 13.12 玩家消息在预算校验前落库 | `:285`「预算超限的失败不得留下孤儿玩家消息」：断言抛 `budgetExceeded` 且消息表条数不变 |
| 文风回退链（§2.4） | `:314`「显式绑定 → isDefault → 故事专属 → 唯一存在」：四个 `StyleProfile` 场景逐一断言 `_resolveStyle` 的选择 |
| 13.9 审计 destination 未脱敏 | 第 4 条落在 `test/authorization_matrix_test.dart:172`（脱敏主用例：查询串与 userinfo 被剥掉）；`:194` 覆盖 userinfo + 非默认端口，断言端口保留 |

### 3.11 冒烟

- `test/app_smoke_test.dart:16` 是最早的 widget 测试：空库冷启动 → 种子数据 → 断言首页出现示例故事
  「第三个雨夜」与新建按钮。它验证的是「应用能起来」，不验证交互细节；本轮又补了两组更细的
  widget 测试（见 3.13），所以现在 `test/` 下共有 3 个 widget 测试文件。
- `tool/turn_smoke.dart` 是一次跑通完整回合的冒烟测试（内存库 + 假 adapter）：编译 → 生成 → 解析补丁 →
  precheck → commit → 校验消息、快照、账本落库。它是 `flutter test` 文件（依赖 `dart:ui`），
  所以要用 `flutter test tool/turn_smoke.dart` 跑，`dart run` 会失败；它不在 `test/` 下，因此不计入
  `flutter test` 的默认用例数，用于定位端到端断裂点。

### 3.12 文风、设置序列化与 DAO 时间戳

本轮新增的三组测试，保护的都是「文风 / 背景 / 头像」这条新链路里最容易悄悄坏掉的性质：

| 文件 | 用例 | 保护的不变式 |
| --- | --- | --- |
| `test/style_guide_test.dart` | 6 | `buildStyleGuide` 的渲染契约：空 profile 只声明视角/时态与结尾约束；全字段按「硬约束 → 口味 → 禁用词 → 范例 → 优先级」顺序；禁用词用直角引号 + 顿号；样例最多 3 条且 composite 优先、weight 降序、weight=0 过滤；`fromRow(toRow())` 往返后**文本逐字节一致**；pov/tense/SampleKind 的中文标签固定 |
| `test/settings_roundtrip_test.dart` | 6 | `StorySettings` 的 JSON 契约：背景字段无损往返、透明度越界 clamp 到 `[0,1]`、旧版 JSON 缺键回落 `null`/`0.18`、`copyWith` 的「传值 / 传 null 不改 / clear 清空」三段语义、背景经真实 DAO 落库再读回、新故事默认无背景 |
| `test/style_and_regex_dao_test.dart` | 8 | `StyleDao.upsert` / `RegexDao.upsert` 的 `created_at`（不传 `at` 由 DAO 补时钟、传了就精确等于、重复 upsert 不改写）+ `Character.copyWith(clearAvatar)` 的三段语义（见 architecture §13.14） |

> 注意：`test/style_guide_test.dart` 曾被一次编码事故整份重写，用例数与覆盖面不变（仍是 6 条）；
> 重写后原先那 5 条 `unnecessary_const` 已清零，见第 6 节。

### 3.13 面板级 widget 回归（文风页 / 聊天背景 sheet）

这两组是本轮唯一「跑真实入口、真实数据库」的 UI 测试：`AppDatabase.inMemory()` +
`AppRuntime.fromDatabase(secrets: MemorySecretStore())` + `seedIfEmpty`，窗口固定 1080×2400，
每条断言都同时检查 `tester.takeException() == null`，所以「渲染时不炸」是被显式验证的。

| 文件 | 用例 | 覆盖 |
| --- | --- | --- |
| `test/ui_style_editor_test.dart` | 4 | `openStyleEditor` 列出种子里两个文风、只有绑定项带「当前」角标；「从空白新建 → 填名 → 保存」后 `styles.all(storyId)` 数量 +1 且名称落库；展开「效果预览」时 `SelectableText` 里出现权威渲染的 `写作风格：`；删除非绑定的「潮湿抒情」经对话框确认后数量 −1、绑定项仍在 |
| `test/ui_background_sheet_test.dart` | 3 | `openBackgroundSheet` 打开即见浓度 `Slider` 与「清除背景」；拖动浓度并保存后 `chatBackgroundOpacity` 变大且 ≤ 0.60、`chatBackgroundPath` 不变；清除并保存后 `chatBackgroundPath == null` 且浓度保持 |

> 这两组盯的是「入口与状态回写」而不是像素：不比对颜色、间距、字体，所以文案微调不会让它们变红；
> 但改坏 `showModalBottomSheet` 的参数、`copyWith` 语义或保存路径，它们会立刻失败。

### 3.14 编译器 v2：静态前缀、槽位与宏（`test/context_compiler_v2_test.dart`，22 条）

0.2.0 最大的结构性改动（见 architecture §17），因此这组测试盯的是**逐字节稳定性**：

| 用例位置 | 锁住的不变式 |
| --- | --- |
| `:178` | 前缀之后严格 user/assistant 交替，且与转录顺序一致 |
| `:220` | 静态块合并为**唯一**一条 system，且槽位顺序固定（世界事实 → 状态 → 记忆 → 世界书落点） |
| `:266` | 换一个时钟，静态前缀**逐字节不变**（prompt caching 的前提） |
| `:447` / `:476` / `:500` | 世界书按 position 落到对应槽位；`at_depth` 插到倒数第 N 条之前 |
| `:539` | 状态按 `scene` / `characters` / `items` / `other` 四组渲染，组内路径排序稳定 |
| `:583` | `{{time}}` 只影响时间宏，不影响别处 |

### 3.15 世界书 v2：命中规则与掷点（`test/lorebook_v2_test.dart`，21 条）

| 用例位置 | 锁住的不变式 |
| --- | --- |
| `:100` | `secondary_keys` 非空时是 **AND**（只命中主键不入选） |
| `:156` / `:168` / `:179` / `:201` | `probability` 掷点的边界：0% 永不中、100% 必中、同一 `seedSeq` 结果稳定、换 seq 会变 |
| `:220-244` | `recursive` 只在有新增正文时继续下一轮，且条目不会被选中两次 |
| `:270` | 同优先级条目按标题/id 稳定排序，轮次间不换位 |
| `:283` | `scanDepth` 限定扫描窗口，窗口外的关键词不命中 |

### 3.16 结构化段落（`test/narrative_segments_test.dart`，21 条）

| 用例位置 | 锁住的不变式 |
| --- | --- |
| `:15` | 旁白 + 多角色台词混合时，分段顺序与说话人正确 |
| `:80` | 流被截断（最后一段没有 `</seg>`）仍能得到该段正文 |
| `:144` | `时间：1927年` 这类「键：值」**不**被误判成台词 |
| `:156` | `segmentsToJson` / `segmentsFromJson` 往返一致 |
| `:205-264` | `sanitizeProse` 与 `StreamSanitizer` 都不泄漏 ```state 围栏与 `<think>`，且半截标记不吐出 |

### 3.17 Swipe 与状态同步（`test/swipe_state_test.dart`，8 条）

| 用例位置 | 锁住的不变式 |
| --- | --- |
| `:222` | 首次提交自动登记槽 0（`active_swipe_index == 0`） |
| `:246` / `:279` | 切到槽 1 再切回 0：正文、分段、状态 revision 三者同时回到对应版本 |
| `:306` | 越界槽位被拒绝且不改变当前状态 |
| `:334` | 切到当前槽是 no-op（不产生新快照、不推进版本） |
| `:353` | 切换后 `invalidateRange` 生效：该消息之后的派生数据被标脏 |
| `:390` | 按块编辑就地改写当前槽的 `content` / `segments`，并写 `message_revisions` |

### 3.18 schema v2 迁移（`test/schema_migration_v2_test.dart`，4 条）

这组的做法是「用手写的 v1 语句建库、插旧行，再让 `AppDatabase.open` 触发迁移」，因此它验证的是
**真实升级路径**而不是「新库能不能用」：`:63` 旧行保留、`:106` 新表可读写、`:144` 重复 migrate 幂等、
`:162` 迁移后 FTS 仍能搜中文。

### 3.19 酒馆资产解析（`test/tavern_parsing_test.dart`，22 条）

覆盖 PNG 签名与 CRC、`tEXt` / `iTXt`、Base64 `chara` / `ccv3`、V1 / V2 / V3 卡形状、世界书五个位置
与 legacy 数字位置、预设 `prompt_order` 重排与往返、`mes_example` 切分，以及坏输入（截断 PNG、
非 Base64、缺字段）必须抛 `TavernParseException` 而不是崩溃。

### 3.20 多协议请求体（`test/anthropic_gemini_test.dart`，19 条）

不打网络，只构造请求体与喂 SSE 片段：

| 用例位置 | 锁住的不变式 |
| --- | --- |
| `:67` | Anthropic 的 `system` 顶层字段带 `cache_control` |
| `:125` | 转录以 assistant 结尾时用 prefill，不以空 assistant 起头 |
| `:178` | `thinking_delta` 映射到 `reasoningDelta` |
| `:187` | `cache_read_input_tokens` 映射到 `cachedTokens` |
| `:271` | Gemini 的 endpoint 不重复拼 `/v1beta` |
| `:288` | key 在 query 的旧写法仍可用（不覆盖用户填的 baseUrl） |
| `:368` | 四个采样字段全空时，请求体里**不出现**这些键 |

### 3.21 编码哨兵（`test/encoding_sentinel_test.dart`，1 条）

` :26` 遍历全仓文本文件，要求严格 UTF-8 且不含替换字符 U+FFFD。它防的是一次真实事故：
一个测试文件曾被 GBK 回写污染，导致 `flutter test` 直接以解码错误中止（见 architecture §13 收尾段）。
这条用例让「编码坏了」在本地就先失败，而不是等 CI 或别人 clone 之后。

### 3.22 免门槛授权（`test/privacy_default_allow_test.dart`，7 条）

| 用例位置 | 锁住的不变式 |
| --- | --- |
| `:106` | 无 grant + 接口已启用：`chat` 隐式放行，`assertAllowed` 不抛 |
| `:123` | 隐式放行**只覆盖 chat**：`memory` 仍拒绝，异常里带类别名 |
| `:152` | 显式 `allowed:false` 的 chat grant 必须压过隐式放行 |
| `:177` | DAO 的 `explicitGrant` 三态：无行 `null` / 允许 true / 拒绝 false |
| `:205` | 严格模式下即使接口启用，chat 也必须显式授权 |
| `:235` | 接口被停用后，chat 的隐式放行随之失效 |
| `:243` | 显式允许的 memory grant 不依赖严格模式也能生效 |

这组是第 5 章「免门槛判定链」的直接对照：任何一条顺序写反，都会有对应用例变红。

### 3.23 开场白与预设注入（`test/opening_and_preset_test.dart`，8 条）

开场白（`appendOpening`）与预设块（`presets`）都**直接改提示词**，因此它们的不变式是「要么完整生效，
要么完全不写」：

- `:167` / `:222`：写入 seq=1 并把 `head_version` 推到 1；连续两次得 seq 1、2 与 head 1、2；
- `:181` / `:195`：启发式与显式 `<seg>` 的优先级在开场白路径上同样成立；
- `:209`：空字符串被拒绝时**不写消息、不推进版本**（不留空开场）；
- `:235`：`characterId` 非空时开场白归属该角色；
- `:250`：预设只注入 `enabled` 块，`disabled` 与 marker 块不贡献任何文本；
- `:289`：作者注以「作者注：」出现，且排在预设块之后（顺序即优先级）。

### 3.24 重新生成候选（`test/swipe_regenerate_test.dart`，6 条）

3.17 测的是「切换」，这组测「生成候选」：

- `:203` / `:221`：候选逐个追加为 slot 1、2，**不自动激活**，也不推进分支版本；
- `:243`：候选的上下文是「这条回复之前」的转录，不含它自己、也不含它之后的玩家消息；
- `:270`：玩家消息没有候选版本，`regenerateSwipe` 抛 `badRequest`；
- `:285`：模型返回空正文抛 `invalidOutput`，且不新增候选；
- `:299`：合法补丁写成 `version 0` / `reason: 'swipe-candidate'` 的候选快照，`states.latest()` 不受影响。

### 3.25 端到端冒烟：一条链路串起 DoD（`test/e2e_smoke_test.dart`，4 条）

前面各组测的是「一个机制」。这一组把 0.2.0 的完整路径压进 4 个用例，用真实的 `AppRuntime`、
内存 SQLite 和一个按脚本吐字的假 adapter，验证「接起来还能用」：

- `:334` **PNG 角色卡 → V2 字段**：断言底图是合法 PNG、`chara` 载荷带 V2 spec 标记、角色名/`first_mes`/
  `alternate_greetings`/`mes_example`/内嵌世界书与关键词全部还原——这是导入链路的第一环，错了后面全错。
- `:361` **建世界/故事/多开场白/绑文风**：三条开场白一起落库且顺序稳定；故事记住 `styleProfileId`；
  角色口癖与主题色往返；`session.style` 解析到的正是绑定那条（回退链在真实装配下的行为）。
- `:391` **含 OOC 的一轮**：流式 deltas **不含** ``` 围栏、不含 `<seg`；落库 `segments.length == 2`
  （旁白 + 台词，带 speaker）；正文是纯文本；OOC 只注入一次且排在最后；绑定的文风确实进入系统文本；
  补丁落到状态上（`revision == 1`、`headVersion == 1`）。
- `:437` **两次刷卡 + 单块编辑**：候选落 slot 1/2 且不自动激活；`swipeTo` 各推进一次 head、最新快照
  revision 跟随 head、候选补丁生效且**不互相叠加**（切回时上一版独有字段消失）；派生记忆与摘要被标脏；
  单块编辑替换正文与分段、置 `edited`，并**恰好留下一条** `reason: 'segment edit'`、`editedBy: user`、
  内容为旧正文的修订记录。

这组用例是「流式泄漏标签」与「按块编辑不留修订」两个缺陷的回归锁（见 architecture §13.15、§13.16）：
它们在机制级测试里都是绿的，只有把链路接起来才会暴露。

## 4. 不做什么

- **UI 只测入口与回写，不测像素**：3 个 widget 测试文件共 8 条（首页冒烟 1、文风页 4、聊天背景 3），
  盯的是「真实入口能打开、控制器/DAO 状态被正确写回、渲染不抛异常」；不做 golden、不比对颜色间距，
  页面逻辑仍尽量下沉到 `PlayController`（`lib/features/play/play_controller.dart:95`）。
  0.2.0 新增的 AVG 阅读面、swipe 栏、专家面板都没有 widget 级测试。
- **不测真实网络与真实模型**：`OpenAiCompatibleAdapter` / `AnthropicAdapter` / `GeminiAdapter` /
  `ComfyUiAdapter` 的协议细节靠请求体构造测试（3.20）与手工集成测试覆盖；不在测试里打外网。
  0.2.0 也**没有**在真机上跑过完整回合（见第 9 节）。
- **不做快照/golden 测试**：主题与字体尚未定稿。
- **不承诺覆盖率数字**：没有接 `coverage` 门槛，避免为了数字测试无意义的 getter。

## 5. 当前测试清单与结果

> 结果取自本机最后一次 `flutter test --no-pub`（Flutter 3.50.1 / Dart 3.14.0）。
> 用例数**随 `test/` 演进**，本文只记录当次真实输出；请以你自己跑的输出为准。

<!-- RESULTS:BEGIN -->

最后一轮运行（2026-11-24 0.2.0，Flutter 3.50.1 / Dart 3.14.0，命令见第 2 节，JSON reporter 便于逐条计数）：

```
{"success":true,"type":"done","time":20336}   // 296 passed / 0 failed / 0 skipped / 31 files
```

| 指标 | 值 |
| --- | --- |
| 测试文件 | 31 |
| 用例 | 296（全部通过） |
| 跳过（~） | 0 |
| 失败（-） | 0 |
| 运行器计时 | 20 s（JSON reporter，本轮含 5 万条用例的一次性灌数） |

> 运行器计时随磁盘与并行调度浮动：0.1.0 末期那套 153 条用例在本机多次测得 7–16 s，在另一台机器上测得 39 s，
> 0.2.0 的 296 条在本机为 20–54 s；通过数不变。含 flutter 冷启动的墙钟时间另计，不要拿它做性能结论。

按文件分布（合计 296）：

| 文件 | 用例 | 覆盖对象 |
| --- | --- | --- |
| `test/context_compiler_v2_test.dart` | 22 | v2 三段形状、静态前缀与 Prompt Caching、11 槽顺序、lore 落槽、状态四分组（见 3.14） |
| `test/tavern_parsing_test.dart` | 22 | PNG tEXt/iTXt、`chara`/`ccv3`、V1/V2/V3 卡、世界书五位置、预设往返（见 3.19） |
| `test/lorebook_v2_test.dart` | 21 | secondary 键 AND、概率掷点确定性、recursive 上限、稳定排序、scanDepth（见 3.15） |
| `test/narrative_segments_test.dart` | 21 | `<seg>` 解析、启发式降级、`sanitizeProse`、流式不泄漏围栏（见 3.16） |
| `test/patch_engine_test.dart` | 20 | `PatchEngine` 校验与套用、`LockedFacts`、`parseModelBlock` |
| `test/anthropic_gemini_test.dart` | 19 | cache_control、prefill、`reasoningDelta`、`cachedTokens`、端点拼接（见 3.20） |
| `test/turn_precheck_test.dart` | 16 | `precheckCommit` 的 11 步判定顺序 |
| `test/text_and_ids_test.dart` | 12 | `TokenEstimator`、`truncateTail`、ULID 风格 id、keyset 分页、5 万条翻到底 |
| `test/sse_test.dart` | 11 | `SseDecoder`（多行 data、注释行、[DONE]、超长行、分片） |
| `test/regex_pipeline_test.dart` | 11 | 三阶段顺序、超时保护、非法正则、按故事取规则 |
| `test/context_compiler_test.dart` | 10 | v1 优先级排序、预算裁剪、playerInput 不可裁、trace 记账 |
| `test/search_and_window_test.dart` | 10 | FTS/LIKE 回退与排序、多词 AND、`around` 窗口、`pageBefore` |
| `test/backup_crypto_test.dart` | 9 | AES-256-GCM 往返、错误密码、篡改检测、随机 salt/nonce |
| `test/authorization_matrix_test.dart` | 9 | 缺省拒绝、三维矩阵、`revokeAll` 作用域、外发审计、destination 脱敏 |
| `test/opening_and_preset_test.dart` | 8 | `appendOpening` 的分段与版本推进、预设块/作者注注入（见 3.23） |
| `test/style_and_regex_dao_test.dart` | 8 | 两个 `upsert` 的 `created_at`、`Character.copyWith(clearAvatar)`（见 3.12） |
| `test/swipe_state_test.dart` | 8 | 首轮建槽、切换与回退、非法槽、派生标脏、就地改写（见 3.17） |
| `test/privacy_default_allow_test.dart` | 7 | 免门槛判定链的七种组合（见 3.22） |
| `test/group_chat_test.dart` | 6 | 点名/近期惩罚权重、连续发言规避、角色过滤、上限夹取 |
| `test/turn_cas_test.dart` | 6 | 真实 SQLite 上的 CAS 与冲突重试、迁移、不存在路径建库 |
| `test/style_guide_test.dart` | 6 | `buildStyleGuide` 渲染契约、往返逐字节一致（见 3.12） |
| `test/settings_roundtrip_test.dart` | 6 | 背景/采样/副模型等设置序列化、透明度 clamp、`copyWith` 语义（见 3.12） |
| `test/swipe_regenerate_test.dart` | 6 | 候选追加不激活、上下文取「之前」、空正文与玩家消息拒绝、候选快照 version 0（见 3.24） |
| `test/schema_migration_v2_test.dart` | 4 | v1→v2 保数据、新表可读写、重复 migrate 幂等、迁移后中文 FTS（见 3.18） |
| `test/session_regression_test.dart` | 4 | 撤销插图不误删留档、confirm 真挂起、预算超限不留消息、文风回退链（见 3.10） |
| `test/ui_style_editor_test.dart` | 4 | 文风页真实入口：当前标记、新建落库、预览用权威渲染、删除需确认（见 3.13） |
| `test/e2e_smoke_test.dart` | 4 | 全链路：PNG 卡导入 → 建世界/多开场白/绑文风 → 含 OOC 的一轮 → 两次刷卡 + 单块编辑（见 3.25） |
| `test/ui_background_sheet_test.dart` | 3 | 聊天背景 sheet 真实入口：滑杆/清除存在、浓度写回、清除置 null（见 3.13） |
| `test/app_smoke_test.dart` | 1 | 空库冷启动 + 种子数据，首页可见 |
| `test/undo_turn_test.dart` | 1 | 撤销整轮并回滚状态与快照 |
| `test/encoding_sentinel_test.dart` | 1 | 全仓严格 UTF-8、不含 U+FFFD（见 3.21） |

两点口径，避免误读：

1. **5 万条分页用例的 30 s 预算是「只算翻页阶段」的**。灌 5 万条消息是一次性固定成本（顺序跑约
   19–20 s；与其它文件并行时因磁盘竞争会到 33 s 左右），不计入该用例的耗时断言。
2. 运行器**并行**执行这 31 个文件，所以总计时（20–54 s）明显小于各用例耗时之和；单文件计时彼此不可直接相加。

> 用例数随 `test/` 演进（95 → 117 → 122 → 125 → 146 → 153 → 292 → 296），本文只记当次真实输出。
> 上表是 2026-11-24 0.2.0 最后一次全绿的结果，以你本地 `flutter test` 的输出为准。

<!-- RESULTS:END -->

## 6. 静态检查

```
flutter analyze --no-pub
```

**0 error、0 warning**。最近一次运行 `42 issues found`，按行尾 code 分组只有一类：

| 类别 | 条数 | 性质 |
| --- | --- | --- |
| `deprecated_member_use` | 42 | `package:flutter/material.dart`、`GlobalMaterialLocalizations`、`GlobalCupertinoLocalizations` 被 Flutter 3.50 标为弃用 |

这些全是 **info**，不是 error 也不是 warning。原因是 `package:material_ui/material_ui.dart`、
`package:cupertino_ui/cupertino_ui.dart` **未随 SDK 发布**、`pubspec.yaml` 也没有对应依赖（本机工具链已确认），
因此 UI 文件保留旧导入并接受提示——这是**已知并接受的偏离**，不是遗漏，等 SDK 提供该包后统一迁移。

> 0.1.0 末期是 26 条；0.2.0 变成 42 条，增量来自新增的 AVG/专家面板/导入/文风界面文件
> （每处 `import 'package:flutter/material.dart'` 计一条）。0.2.0 期间出现过的 4 条
> `unintended_html_in_doc_comment` 已修掉——`narrative_segments.dart` 的 `<seg …>` 示例改成了
> `text` 围栏代码块，所以现在只剩弃用提示一类。

> `flutter analyze` 只要发现 issue（包括 info）就返回**退出码 1**，所以脚本里不要用它判断构建成败，
> 应解析输出里的 `0 error` / `N issues found`。

详见 `docs/architecture.md` 的「已知限制」。

## 7. 性能基准

见 `tool/bench_50k.dart`（50000 条消息、内存 sqlite、单分支）。实测数字与解读记录在
`docs/architecture.md` 第 10.3 节，加回归时请连同宿主环境一起记，否则数字不可比。

## 8. 本地假接口自测（可选）

自动化用例全部跑在内存库与假 adapter 上，覆盖不到「Flutter → HTTP → SSE 解码 → 补丁解析 → 提交」这条真实链路。
仓库里带了一个可选的替身服务，用来在设备上手工跑通这条链路。

**本次交付没有在设备上完成该流程，也没有相应截图**：模拟器在这台机器上反复被 OOM 终止（31.6 GB 内存 + 软件渲染），
最后两次尝试都以 emulator 离线告终，已停止尝试。真机上确认过的是「干净安装 + 启动不崩溃 + 首屏渲染正确」
（截图见 `README.md`）；真实回合管线由 `tool/turn_smoke.dart` 与 `test/` 下的用例覆盖。

- 服务端：`tool/fake_openai_server.dart`，纯 `dart:io`、无第三方依赖。`dart run tool/fake_openai_server.dart`
  起在 8787，提供 `GET /v1/models` 与流式 `POST /v1/chat/completions`；回复内容是写死的，末尾附一个
  `state` 围栏块，每个请求追加到脚本同目录的 `server.log`。
- 客户端：模拟器内的 `10.0.2.2` 指向宿主机 loopback，因此接口 baseUrl 填 `http://10.0.2.2:8787/v1`，
  key 任意（假接口不校验）。
- 步骤（预期路径，本机未跑通）：① 设置 → 模型接口 → 新增「OpenAI 兼容」，填上面的地址；
  ② 直接进故事发一句即可（0.2.0 起默认放行 `chat`，见 3.22；只有开了「严格隐私」才需要逐类别勾选）；
  ③ 等流式结束；④ 播放页菜单 → 状态，看 `meta.revision` 是否 +1；
  ⑤ 想看记忆摘要需多轮，单轮触发不了滚动摘要。

> 它验证的是管线——流式逐段渲染、补丁解析、单事务提交、版本推进——不是模型质量；换真模型时管线不变。
> 这个脚本是给维护者复现用的，不随包发布，也不需要它来跑测试。

## 9. 已知缺口

- **0.2.0 没有跑过真机**：本轮所有验证都在 `flutter test`（内存库 + 假 adapter）与静态检查上完成，
  其中 `test/e2e_smoke_test.dart` 把 DoD 的主链路串起来跑了一遍（见 3.25），但仍是「本机内存库」而非设备。
  真机只验证过 0.1.0 的首屏（见 `README.md` 的三张截图，均为 0.1.0 实拍）。
  AVG 阅读面的滚动与字号、swipe 手势、酒馆卡导入的真机路径都还没有在设备上走过。
- UI 层只覆盖到入口与状态回写：文风页（4 条）与聊天背景 sheet（3 条）有 widget 测试；
  0.2.0 新增的 **AVG 阅读面、swipe 栏、专家面板、导入向导**都没有 widget 级测试，
  相册导入、角色头像面板、`play_page.dart` 的其余交互（预览、trace 面板、消息菜单）仍靠手测。
- 适配器没有自动化测试：SSE 的解码被覆盖了，但 HTTP 状态码映射（`openai_compatible.dart:270-305`）、
  重试、ComfyUI 轮询没有被测试保护；`AnthropicAdapter` / `GeminiAdapter` 只测了**请求体构造**
  （见 3.20），响应侧的 SSE 差异与错误映射未覆盖。
- 备份的加解密（`backup_service.dart:344-395`）由 `test/backup_crypto_test.dart` 的 9 个用例覆盖
  往返、错误密码、篡改与长度不足；但没有固定测试向量，换实现时只能保证自洽、不能证明与旧版本互通。
- 并发没有多进程/多 isolate 测试：CAS 的正确性靠单连接下的单元与冒烟测试，未做真实并发压测。
- **审计脱敏的边界**：`sanitizeDestination` 只保留 `scheme://host[:port]`，默认端口（80/443）会被省略，
  带 userinfo 的 URL 也按此规则处理（`test/authorization_matrix_test.dart:194` 已覆盖）。
  这是刻意收窄：审计行不保留路径与查询串，排查时看不到具体端点。
- `flutter test` 依赖环境变量重定向（第 2 节）；没有这些变量的裸环境会因缓存目录不可写而失败。

## 10. 0.3.0 改造后的实测记录（2026-11-26）

> 第 1–9 节保留 0.2.0 的历史结果。**判断当前状态请以本节为准**。

### 10.1 环境与命令

本轮在 Linux 沙箱内用 Flutter 3.50.1 / Dart 3.14.0 验证（与项目基准版本一致）。命令：

```bash
export PUB_CACHE=/workspace/.tools/pubcache
export HOME=/workspace/.tools/home
flutter pub get
flutter test --no-pub
flutter analyze --no-pub
```

没有使用 Android SDK / Gradle，因此**没有重新构建 APK**，也**没有真机运行**。

### 10.2 结果

| 项目 | 结果 |
| --- | --- |
| `flutter test --no-pub` | **353 个用例全部通过**，0 失败（改造前基线 296 个） |
| `flutter analyze --no-pub` | **0 error / 0 warning**；57 条 info 全部是 Flutter 3.50 对 `package:flutter/material.dart` 的弃用提示（改造前 42 条，新文件沿用同一导入方式） |
| UTF-8 哨兵 | `test/encoding_sentinel_test.dart` 通过：`lib/`、`test/` 全部是严格 UTF-8，无 U+FFFD |
| 真实设备 | **未执行** |
| 真实供应商 API | **未执行**（ComfyUI / OpenAI Images / Stability / 火山方舟均只用假适配器或纯函数验证） |

### 10.3 新增用例与需求对应

| 文件 | 覆盖内容 | 对应改造项 |
| --- | --- | --- |
| `test/shared_memory_test.dart`（7） | 跨故事共享、同名不同 ID、显式身份关联、排除/停用继承、分支变更只标待确认、删除来源故事、冲突不覆盖、序列化往返 | 1、2 |
| `test/context_compiler_test.dart`（新增 2） | 共享记忆先于故事记忆注入、trace 来源区分、预算裁剪 | 1、3 |
| `test/character_card_export_test.dart`（5） | V2/V3 导出再解析、备选开场/内嵌世界书/未知扩展、创建日期不伪造、PNG 嵌入不重复、能力 JSON 往返 | 4、12 |
| `test/world_navigation_test.dart`（5） | 世界故事归档/搜索/分页、真实消息数聚合、世界内消息搜索到 seq、无人格自动建「我」、迁移后仍可搜索 | 5、15 |
| `test/art_asset_test.dart`（7） | 原子落盘、哈希/宽高/MIME、去重、世界分类与移动不改文件、引用删除保护、缺文件标记、删故事保留资源 | 6、7 |
| `test/image_task_test.dart`（9） | 三模式请求差异、参考图字节与强度、未授权阻止、缺文件失败、取消丢弃迟到结果、重启中断恢复、默认适配器拒绝图生图、ComfyUI LoadImage/denoise、能力模型 | 10、11、12、13、14 |
| `test/plugin_manager_test.dart`（14） | 安装默认停用、路径穿越/绝对路径/过多文件、非法 manifest、不兼容可装不可启用、权限效果、未授权不注入、钩子超时隔离、存储上限、作用域、更新新增权限、卸载清理 | 8、9 |
| `test/backup_restore_test.dart`（3） | 包含图片的加密备份、路径/ID 重映射、共享记忆归属新角色、插件不自动安装、不包含图片时标记缺失、旧容器仍可解密、错误密码 | 16 |
| `test/schema_migration_v3_test.dart`（2） | 真实 v2 库升级、旧记忆保持私有、图片回填世界、新表可用、重复迁移幂等、删除故事 SET NULL | 1、6、16 |
| `test/l10n_consistency_test.dart`（2） | 中英键集合一致、无乱码/无英文残留中文、代码引用键均存在 | 17 |
| `test/image_download_test.dart`（2） | 远程结果仅允许 http(s)、不转发鉴权头、非 image 类型拒绝 | 13、14 |

### 10.4 仍未覆盖 / 未验证

- **真机与真实接口**：没有在 Android 设备上跑过新的世界详情、图库下载、提示词确认页、插件安装与
  图生图；也没有用真实 ComfyUI / OpenAI / Stability / 火山方舟密钥验证。相关能力只用假适配器、
  纯函数与内存库验证。
- **UI 级测试**：新页面（`WorldDetailPage`、`ImageStudioPage`、`CharacterCardPage`、`PluginsPage`）
  没有 widget 测试；首页/创建流程也只测了 `createStoryWithRuntime` 这一层，375px 与 1024px 的
  实际布局没有自动截图或 golden。
- **图片缩略图**：列表与网格已传 `cacheWidth`，但没有在千张级真实文件上做内存基准。
- **远程图片下载限制**：新增了协议/大小/Content-Type 检查与“不带鉴权头”，但没有对真实 CDN 响应
  做集成测试。
- **Android 构建**：本轮未运行 `flutter build apk`，因此不能声称打包通过。
