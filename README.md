# WT-TACTICORE

TACTICORE 是面向 WarThunderOffline 0.9.5（客户端 2.61.0.11）的陆战 AI 模组。历史版本调整了机器人寻路、交战距离、目标选择及防空行为。该兼容版本来自本地发布记录。

当前源码快照对应 **v2.5b**（2026-11-23）。两份 daScript 文件均取自该版本的游戏归档。仓库包含源码和构建工具，运行仍需兼容的离线客户端及本地构建依赖。历史安装脚本保留供参考，克隆仓库后无法直接安装。

| 目录 | 内容 |
| --- | --- |
| [`src/game/es/`](src/game/es/) | 交战、生成和路线逻辑，以及随包附带的寻路模块 |
| [`tools/`](tools/) | VROMFS 归档成员替换工具 |
| [`packaging/windows/`](packaging/windows/) | v2.5b 的 Windows 安装与还原脚本 |

- [版本记录](CHANGELOG.md)
- [路线图](ROADMAP.md)
- [贡献指南](CONTRIBUTING.md)
- [构建与发布状态](docs/build-and-release.md)
- [来源与许可范围](ATTRIBUTION.md)

本仓库发布的 TACTICORE 项目内容采用 GNU GPL v3.0（`GPL-3.0-only`）。参见 [许可证全文](LICENSE)和[许可范围](ATTRIBUTION.md)。
