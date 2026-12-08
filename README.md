# GU440 价签 · iPhone 写入器

把手机里的图片（或现成的 `.epd`）转成 104 × 212 黑白红位图，通过 NFC 写进 GU440 电子价签，价签提交后自己刷屏。

- 目标机型：iPhone（iOS 16+），需要 NFC。
- 配套固件：**GU440 价签 1.0.3 及以上**（48 B 块 / 60 B 帧）。1.0.2 有个 `last_stage` 比较 bug，推图中途会被 8 s 空闲保护清掉暂存状态，表现为随机 `status 2`。
- 老固件/老 App 仍走 20 B 块兼容分支，不影响。

## 用法

1. 打开 App，选图片（相册）或导入 `.epd`。图像会等比铺进 104 × 212，左右各留 2 px、上下各留 3 px。
2. 选色彩：**黑白红**（红色按 `r-max(g,b)≥27 且 r-g≥29` 判定）或**纯黑白**；可开抖动（Bayer 4×4）和旋转 180°。
3. 点「推送到价签」，把手机贴住价签别动。iOS 单次会话约 40 s 就会断，App 会自动重开会话并从 `staging_next` 续传，通常 4 个会话、35 s 传完 5,512 B。
4. `COMMIT` 回 OK 后价签开始全屏刷新（约 18.5 s）。

同一个图像 id（CRC32 折叠的 16 位）重复推进会逐块比对而不刷屏——想验证刷新就改图，App 里也有「测试图变体」。

## 构建与安装

推 `main` 自动跑 `macos-15-intel` 出包：

- Release：<https://github.com/ciyohiz/NFC-TEST/releases>（tag `build-N`）
- Actions Artifacts：`GU440Tag-ipa.zip`

iPhone 打开 Release 页下载 IPA，分享给 TrollStore 安装。仓库私有，未登录下不了资产。
本地 macOS 也可 `bash build-ipa.sh`，产物 `build/GU440Tag.ipa`（未签名，已注入 NFC entitlement）。

## 协议（与固件 `dispatch.c` / Android `TagImageTransfer.java` 一致）

单帧 60 B，写进 64 B SRAM 邮箱：

| 偏移 | 内容 |
| --- | --- |
| 0–3 | `EPD1`（`45 50 44 31`） |
| 4 | op：1 BEGIN / 2 DATA / 3 COMMIT，再或上 `0x10` 表示 48 B 块 |
| 6–7 | image id（LE16，由 CRC32 折叠，0 保留） |
| 8–9 | position（LE16） |
| 10–57 | 数据（DATA 每块 48 B） |
| 58–59 | CRC16（init `0xFFFF`、poly `0x1021`、覆盖前 58 B，低字节在前） |
| 60–63 | 必须为零 |

旧格式（操作码高半字节为 0）：32 B 帧、数据 10–29 每块 20 B、CRC 在 30–31。

- BEGIN 负载：CRC32(整图) LE32 + 5512 LE16。
- COMMIT：position=5512，无数据，等 4 s。
- 传输命令 `A6 F0 FF` + 60 B 帧 + 4 B 零 = 67 B；标签回 `0A` 表示收到。
- 回帧以 `ACK1` 开头，op/id/position 与请求一致、CRC 一致、`60–63` 全零；status 在 `reply[5]`，非 0 即拒绝。
- 会话寄存器 `3A EC ED`：`NC&0x41==0x41 && NS&0x10==0` 可写；`NC&0x41==0x40 && NS&0x08!=0` 有回复，读 `3A F0 FF`。
- 整图 5,512 B = 1 BEGIN + 115 DATA + 1 COMMIT。

**唯一必须记住的一条**：iOS 的 `sendMiFareCommand` 会自己补 CRC_A，App 只能发裸帧。自己补一次 CRC，命令全部回 `Tag connection lost`——这个错既表示真断线，也表示“帧不合法/标签不应答”。

## 位图格式

`2756 B 黑平面 + 2756 B 红平面`，逐行从上到下，`index = y*104 + x`，`bit = 0x80 >> (x % 8)`，该位为 1 表示这一色有墨；同一像素不能同时置黑和置红。

## 目录

- `GU440Tag.swift`：App 全部代码（编码、传输、界面、诊断）
- `Resources/test-pattern.epd`：内置测试图（5,512 B，CRC32 `E24BA28A`）
- `Assets.xcassets`：图标
- `project.yml` / `build-ipa.sh` / `.github/workflows/build-ipa.yml`：xcodegen + CI

诊断区保留了 `60` / `30 00` / `3A EC ED` / `A6` 回环 / NDEF 状态五条探针，排障用。
