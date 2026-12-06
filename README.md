# SideStore

> SideStore is an *untethered, community driven* alternative app store for non-jailbroken iOS devices 

[![License: AGPL v3](https://img.shields.io/badge/License-AGPL%20v3-blue.svg)](https://www.gnu.org/licenses/agpl-3.0)
[![PRs Welcome](https://img.shields.io/badge/PRs-welcome-brightgreen.svg)](https://makeapullrequest.com)
[![Nightly SideStore build](https://github.com/SideStore/SideStore/actions/workflows/nightly.yml/badge.svg)](https://github.com/SideStore/SideStore/actions/workflows/nightly.yml)
[![.github/workflows/beta.yml](https://github.com/SideStore/SideStore/actions/workflows/beta.yml/badge.svg)](https://github.com/SideStore/SideStore/actions/workflows/beta.yml)
[![Discord](https://img.shields.io/discord/949183273383395328?label=Discord)](https://dis.sidestore.io)

![Alt](https://repobeats.axiom.co/api/embed/3a329ce95955690b9a9366f8d5598626a847d96c.svg "Repobeats analytics image")

# 关于这个分支

这是 **vaeann** 基于 [SideStore](https://github.com/SideStore/SideStore) 的个人分支（fork），重点在续签——尤其是蜂窝网络下的续签——和中文使用体验。上游的通用说明仍然适用（见下方英文原文）。

**与上游的主要区别**

- **蜂窝续签**：蜂窝网络下也能续签（已在 iOS 27.0.1 实测可用；做法是续签时由快捷指令临时关开数据，绕开系统的配对限制）。配套一整套快捷指令动作：「检查续签网络」「开始蜂窝续签」「开始 Wi-Fi 续签」等，以及原有的「刷新所有应用」。在 LiveContainer 二合一里由宿主接应投递，冷启动可用。
- **续签通知**：工作流续签结束发本地通知（成功个数与新到期日、失败原因），并有三档开关：关闭通知 / 开启通知 / 仅通知失败。
- **刷新记录**：新增刷新记录页，按「结果 · 方式（Wi-Fi 续签（后台）/ 蜂窝续签（后台））· 数量 · 续到日」记录软件外刷新，可单条删除或清空。
- **健康检查与连通性自愈**：健康检查页各行照实显示量到的状态；应用页右上角有四态健康指示，只看 VPN 隧道（utun）在不在，一眼判断能不能续签；回环的可达记录卡死时，会在打开健康页、应用页和续签前自动重绑恢复。
- **应用页进度**：安装 / 续签进度直接画在应用行上（阶段文字 + 百分比 + 主题色填充，失败整行标红）；新装应用在列表底部有临时卡片占位，装完原地变成正式行；本地 IPA 的第一步显示「正在解包」。
- **更新体验**：自身更新改为弹窗提醒（不限页面）；其他应用的更新在应用名旁以红点 +「可更新到 X」标记，可逐个忽略。
- **设置页重做**：设置页换成新的 SwiftUI 页面（删掉「支持我们」与 Patreon 入口、致谢置底），带检查更新入口、续签通知开关、启动默认页设置；子页面适配了浅色模式。
- **中文界面**：内置翻译模块，本分支新增的界面与快捷指令动作直接用中文。
- **自有发版频道**：独立版内置自己的源；版本号为四段，带测试版频道开关（开跟 nightly、关跟正式版）。

**安装（本分支）**

- 独立版源：https://github.com/vaeann/SideStore/releases/download/nightly/apps_sidestore.json
- 独立版 IPA：https://github.com/vaeann/SideStore/releases/download/nightly/SideStore.ipa
- 二合一版（内置于 LiveContainer）：见 [vaeann/LiveContainer](https://github.com/vaeann/LiveContainer)

**说明**

- 个人自用分支，不提供支持；本分支的问题与上游无关，请勿向上游反馈。
- 构建由 GitHub Actions 自动完成，产物只发 nightly。
- 许可证与致谢见文末（与上游一致）。

SideStore is an iOS application that allows you to sideload apps onto your iOS device with just your Apple ID. SideStore resigns apps with your personal development certificate, and then uses a [specially designed VPN](https://github.com/jkcoxson/em_proxy) in order to trick iOS into installing them. SideStore will periodically "refresh" your apps in the background, to keep their normal 7-day development period from expiring.

SideStore's goal is to provide an untethered sideloading experience. It's a community driven fork of [AltStore](https://github.com/rileytestut/AltStore), and has already implemented some of the community's most-requested features.

(Contributions are welcome! 🙂)

## Requirements
- Xcode 15
- iOS 14+
- Rustup (`brew install rustup`)

Why iOS 14? Targeting such a recent version of iOS allows us to accelerate development, especially since not many developers have older devices to test on. This is corrobated by the fact that SwiftUI support is much better, allowing us to transistion to a more modern UI codebase.
## Project Overview

### SideStore
SideStore is a just regular, sandboxed iOS application. The AltStore app target contains the vast majority of SideStore's functionality, including all the logic for downloading and updating apps through SideStore. SideStore makes heavy use of standard iOS frameworks and technologies most iOS developers are familiar with.

### EM Proxy
[EM Proxy](https://github.com/jkcoxson/em_proxy) powers the defining feature of SideStore: untethered app installation. By leveraging a custom-built App Store app with additional entitlements ([LocalDevVPN](https://github.com/jkcoxson/LocalDevVPN)) to create the VPN tunnel for us, it allows SideStore to take advantage of [Jitterbug](https://github.com/osy/Jitterbug)'s loopback method without requiring a paid developer account.

### Minimuxer
[Minimuxer](https://github.com/jkcoxson/minimuxer) is a lockdown muxer that can run inside iOS’s sandbox. It replicates Apple’s usbmuxd protocol on macOS to “discover” devices to interface with LocalDevVPN on-device.

### Roxas
[Roxas](https://github.com/rileytestut/roxas) is Riley Testut's internal framework from AltStore used across many of their iOS projects, developed to simplify a variety of common tasks used in iOS development.

We're hoping to eventually eliminate our dependency on it, as it increases the amount of unnecessary Objective-C in the project.

## Contributing/Compilation Instructions

Please see [CONTRIBUTING.md](./CONTRIBUTING.md)

## Licensing

This project is licensed under the **AGPLv3 license**.
