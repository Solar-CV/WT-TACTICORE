# 构建与发布状态

本地版本清单将 r20、v2.1a、v2.3b 和 v2.5b 的目标环境标为 WarThunderOffline 0.9.5 和客户端 2.61.0.11。

## 源码快照

`src/game/es/` 中的两个文件分别对应 v2.5b `game.vromfs.bin` 的同名成员。`offline_navigation.das` 与 r20 中的版本逐字节相同，`unit_spawn_and_route.das` 在 v2.5b 中有更新。v2.5b 的版本说明记录其启用了引擎原生导航网格。

## 本地归档工具

[`tools/build_archive.py`](../tools/build_archive.py) 来自项目交接材料，接受离线客户端目录、输入归档和要替换的归档成员。它会在临时目录构建归档，并回读替换后的成员比对字节。该脚本需要本地环境提供 `work/vromfs-tool/src`、`work/python-libs` 及其兼容的 Python 运行时。交接记录使用兼容客户端附带的 Python 3.14 和与之匹配的 `zstandard` 扩展。

从仓库根目录运行工具可以查看参数。`<Python 解释器>` 代表上述本地运行时的完整路径。

```powershell
& '<Python 解释器>' .\tools\build_archive.py --help
```

## 历史 Windows 发布

[`packaging/windows/`](../packaging/windows/) 保存了 v2.5b 的安装与还原脚本。安装器要求配套目录 `archives/` 中的三个归档都通过硬编码的 SHA-256 校验。使用本地工具重新生成的归档可能有不同的校验值。

旧安装包包含 `game.vromfs.bin`、`gui.vromfs.bin` 和 `aces.vromfs.bin`。三份本地文件均已与 v2.5b 清单中的哈希核对。游戏归档及客户端运行时需由使用者自行准备。此次已核对源码快照，完整 v2.5b 安装包的可复现构建和游戏内验证尚未完成。
