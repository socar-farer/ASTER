# Aster 插件开发说明（最小版）

插件是 `.asterplugin`（ZIP）包，只使用声明式能力，不会执行 Dart 或原生代码。
宿主在每次调用时校验路径、体积、权限、输入长度、输出长度与执行时间。

## 1. 包结构

```
my-plugin.asterplugin
├── manifest.json        # 必需，必须在根目录
├── README.md            # 可选
└── workflows/xxx.json   # 可选，ComfyUI 工作流
```

安装规则（`PluginManager.parsePackage`）：

- 解压后总计 ≤ 8MB，单文件 ≤ 4MB，文件数 ≤ 200；
- 拒绝绝对路径、`..` 路径穿越、重复文件名；
- 必须含 `manifest.json`（也接受 `plugin.json`），且 id/name/version 合法；
- `apiVersion` 高于宿主或 `minAppVersion` 高于当前版本时，可安装/查看/卸载，但保持停用。

## 2. manifest

```json
{
  "id": "aster.example.rain-tone",
  "name": "雨声旁白",
  "version": "1.0.0",
  "apiVersion": 1,
  "minAppVersion": "0.3.0",
  "author": "you",
  "description": "一句话说明",
  "permissions": ["modifyPrompt", "modifyDisplay", "pluginStorage"],
  "networkDomains": [],
  "supportedHooks": ["beforeCompile", "afterReply"],
  "promptBlocks": [
    { "id": "rain.sensory", "title": "雨夜感官", "text": "……", "maxChars": 600 }
  ],
  "regex": [
    { "name": "省略号", "pattern": "\\.\\.\\.", "replacement": "……", "stage": "display" }
  ],
  "hooks": [
    { "event": "beforeCompile", "ifContains": "雨", "appendPrompt": "……", "maxChars": 400 },
    { "event": "afterReply", "ifContains": "雨", "setVariable": "rain.replies",
      "variableValue": "seen", "logMessage": "雨声钩子触发" }
  ]
}
```

### 权限（默认全部拒绝）

| 权限 | 含义 |
| --- | --- |
| `readStory` | 读取当前故事的标题/简介/角色名 |
| `readTranscript` | 读取对话窗口 |
| `readSharedMemory` | 读取共享角色记忆 |
| `modifyPrompt` | 注入提示词块 / `beforeCompile` 钩子 |
| `modifyDisplay` | 提供 display 阶段的显示期正则（不改写正文） |
| `pluginStorage` | 读写插件自己的键值存储（≤200 键，值 ≤8000 字符） |
| `network` | 声明网络域名白名单（当前版本没有可用的网络 API） |
| `pickFiles` | 读取用户明确选择的文件 |

密钥库、其他插件存储、任意原生通道永不开放。

### 钩子

当前版本实际支持两个事件，其余事件即使在 `supportedHooks` 中声明，UI 也会标记为
“不受支持”且不会执行：

- `beforeCompile`：当输入包含 `ifContains` 时，把 `appendPrompt` 追加到系统提示词；
  单次插件预算 100ms，输出总上限 8000 字符，输入扫描窗口 20000 字符。
- `afterReply`：回复提交后匹配 `ifContains`，可写入自己的 KV 并记日志；永远不会改写正文。

`beforeDisplay` 不在当前支持列表；显示期效果请用 `regex` 且 `stage: "display"`。

## 3. 安装与调试

1. 设置 → 插件 → 安装插件（或“安装示例插件”）；
2. 安装前会列出作者、版本、来源、权限、新增权限与文件清单；
3. 新装插件默认停用；启用后可设置全局 / 单个世界 / 单个故事作用域；
4. “日志”展示安装、启用、钩子错误与超时；错误只隔离当前插件调用；
5. 卸载会删除插件目录、注册表、键值和日志，不留下孤立资源。

示例包位于 `assets/plugins/example_rain_tone.asterplugin`，源码清单见包内 `manifest.json`。

## 4. 明确不支持

- 执行任意 Dart/原生代码、常驻后台、监听系统事件；
- 直接访问 SQLite、密钥库或其他插件存储；
- 改写已提交的故事正文（只能提供显示期变换或提示词注入）；
- 无限制网络访问（当前版本无网络 API）。
