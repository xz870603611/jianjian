# 剪见

macOS 本地视频切片工具。0.2.0 支持批量导入、素材切换、按入点和出点预览，以及带原声音轨的 MP4 导出。当前剪辑选区仅保存在本次会话。

## 在 Codex 安装剪见 MCP

在本机 Codex 聊天里粘贴这一行：

> 请安装这个仓库的剪见 MCP 插件，并检查可用工具：https://github.com/xz870603611/jianjian

适用于 Apple 芯片 Mac、macOS 13 或更新版本，以及支持插件市场的 Codex。插件包含编译好的本地服务，安装时无需 Xcode、Swift 或剪见桌面应用。

Codex 可按以下顺序执行安装。桌面端也可使用其自带的 Codex CLI。

```sh
codex plugin marketplace add https://github.com/xz870603611/jianjian.git
codex plugin add jianjian@jianjian-tools
```

如果市场已经添加，直接执行第二条。新开聊天后可以试试：“用剪见读取这个视频的时长”，并提供本机视频路径。可用工具为 `video_info` 和 `export_clip`。如需卸载，运行 `codex plugin remove jianjian@jianjian-tools`。

## 使用

将视频拖入窗口，或点击素材区的加号。点击或拖动时间线定位播放头，按 I 设置入点，按 O 设置出点，空格试听选区。点击“导出 MP4”选择保存位置。

## 开发时自动刷新

在仓库目录执行 `./scripts/dev.py`（Python 3.8+、Swift 5.9+）。保存 Swift 文件后会自动增量编译并重启独立的“剪见 · 开发版”窗口。编译失败可在终端查看错误，修正并保存后会继续刷新。导入或导出进行中时会等到操作结束。素材路径、入出点和播放位置保存在本机的 `.build/development/session.json`，刷新后以暂停状态恢复。终端按 Ctrl+C 停止监听。

## 开发

使用 macOS 13 或更新版本、Swift 5.9 工具链。用 Xcode 打开 Package.swift 运行 JianJian，也可以在仓库内执行：

```sh
swift run JianJian
```

执行 `scripts/package.sh` 将当前架构的本地试用安装包生成到 dist 目录。安装包使用临时签名。

## 手动连接已安装的桌面应用

把剪见安装到 /Applications 后，支持本地 stdio 的 MCP 客户端可直接启动应用包中的 JianJianMCP，无须打开编辑窗口。Codex CLI 配置命令如下。

```sh
codex mcp add jianjian -- "/Applications/剪见.app/Contents/MacOS/JianJianMCP"
```

`video_info` 接受本地视频绝对路径 `source`，返回时长、显示尺寸和音轨数量。`export_clip` 接受 `source`、起止秒数 `start` 和 `end`，以及新文件的绝对路径 `destination`。目标目录需要存在，输出扩展名为 .mp4。已有目标文件会返回错误。
