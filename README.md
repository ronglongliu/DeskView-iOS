# DeskView-iOS

一个原生 iOS App，用于查看同一局域网内 Windows 电脑的实时桌面。

> 本项目使用 OpenAI 辅助完成需求分析、代码设计、调试排查、文档整理和测试流程设计。视频采集、编码、传输和解码代码均为本项目源码，依赖 Apple、FFmpeg 和 AMD 硬件编码能力。

## 当前能力

- Windows DXGI Desktop Duplication（FFmpeg `ddagrab`）抓取桌面
- AMD AMF 硬件编码：H.264 / HEVC
- HTTP chunked 裸 Annex-B 视频流
- iOS VideoToolbox 硬件解码
- HEVC 与 H.264 运行时切换
- 30 FPS 默认配置与可选画质档位
- 前后台切换时清空旧缓存并从关键帧重新同步
- 有界渲染队列，避免积压导致花屏
- 手动旋转画面
- `DeskView://` URL Scheme
- TrollStore 安装包构建脚本

## 目录

```text
src/
  AppDelegate.h/.m
  RootViewController.h/.m
  VideoStreamClient.h/.m
  DVLog.h/.m
  main.m
resources/
  Info.plist
  AppIcon60x60@2x.png
  AppIcon60x60@3x.png
icons/
server/
  deskserver2.py
  run.bat
build.sh
package_trollstore.sh
entitlements_trollstore.plist
```

## Windows 服务端

需要：

1. Windows 10/11
2. Python 3
3. FFmpeg，且包含 `ddagrab`、`hevc_amf` 和/或 `h264_amf`
4. 正常工作的 AMD 显卡驱动
5. 在已登录的 Windows 交互桌面会话中运行

把 `server/deskserver2.py` 和 `server/run.bat` 放在同一个目录，双击 `run.bat`。默认启动：

```bat
python deskserver2.py --port 8088 --fps 30 --bitrate 8M --encoder hevc
```

H.264：

```bat
python deskserver2.py --port 8088 --fps 30 --bitrate 8M --encoder h264
```

服务端接口：

```text
GET /stream
GET /info
GET /health
GET /switch?encoder=hevc
GET /switch?encoder=h264
GET /switch?encoder=hevc&bitrate=16M&fps=30
```

服务端需要允许 TCP 8088。`ddagrab` 必须运行在交互桌面会话中；SSH session 0 无法抓取真实桌面。

## iOS 编译

需要：

- iPhoneOS SDK
- clang / lld
- 可用的 `ldid`
- iSH 或其他 ARM64 Linux 构建环境

```sh
export SDK=/path/to/iPhoneOS16.5.sdk
sh build.sh
```

默认最低系统版本为 iOS 15.0，目标架构为 arm64。生成：

```text
build/DeskView.app
```

打包：

```sh
LDID=/path/to/ldid sh package_trollstore.sh
```

生成的 `.tipa` 可以用 TrollStore 安装。TrollStore 会重新签名，并保留包内 entitlement。

## TrollStore 说明

`entitlements_trollstore.plist` 是示例配置，不包含任何账号密钥。TrollStore 支持保留自定义 entitlement，但 iOS 仍会禁止部分与未签名代码相关的 entitlement。

视频硬解由 VideoToolbox 和设备硬件能力提供，不需要额外的私有 GPU 解码 entitlement。公开版本的日志只写入 App 沙盒，不依赖越狱路径。

## App 操作

- 点击屏幕：显示或隐藏控制按钮
- 旋转按钮：顺时针旋转 90°
- 齿轮：服务器地址、编码格式、画质档位、重新连接、电脑端配置
- 画质档位：流畅 4M、高清 8M、超清 16M
- 编码格式：自动、H.264、HEVC

URL Scheme 示例：

```text
DeskView://
DeskView://reconnect
DeskView://set?url=http://<WINDOWS_PC_IP>:8088/stream
DeskView://set?codec=hevc
```

## 重要限制

- Windows 服务必须在交互桌面会话运行。
- 网络或解码严重落后时，客户端会丢弃积压并等待下一个关键帧，优先保持画面完整。
- 服务端和客户端的编码格式通过 `X-DeskView-Codec` 响应头协商。
- 本项目面向局域网使用，未包含公网鉴权、TLS 或远程控制功能。

## 许可

当前仓库未附加特定开源许可证。除本项目代码外，FFmpeg、Apple SDK、VideoToolbox 和 AMF 均受各自许可证及使用条款约束。若要在公开项目中继续分发，请先补充适合的 LICENSE 文件并确认第三方许可要求。
