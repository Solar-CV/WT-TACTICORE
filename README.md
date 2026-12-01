# WT-TACTICORE

## 归档说明

**TACTICORE 将停止为 WarThunderOffline（WOP）更新。本仓库仅作为源码备份。**

据作者在项目中的经历和交流记录，WOP 开发团队整合了多个模组，部分整合内容和相关视频没有注明原作者。作者认为，这违背了开源协作中尊重并保留作者署名的原则。以下情况也影响了停止维护的决定。

- 多名活跃开发者被移出项目群。
- 一名曾因项目工作负荷过高而住院的开发者也被移出项目群。
- 跨项目技术交流变得更困难。
- 反馈渠道被关闭。

## 模组简介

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
