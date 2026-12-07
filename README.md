# iPhone 直推 GU440 价签整图

结论先说：**iPhone 可以推。** `60`、`30 00`、`3A EC ED`、`A6` 写 SRAM 全部实测通过，整图 5,512 B 按 `EPD1` 帧协议走 64 B SRAM 邮箱。

唯一必须记住的一条：**iOS 的 `sendMiFareCommand` 会自己补 CRC_A，App 只能发裸帧。**
Apple 文档写的是“Ultralight 要自己追加 2 字节 CRC”，实际相反。自己补一次 CRC，四个命令全部回 `Tag connection lost`——这个错既表示真断线，也表示“帧不合法/标签不应答”，很容易误判成硬件问题。

## 构建与安装

推 `main` 自动跑 `macos-15-intel`（Xcode 16.4），产物：

- Release：<https://github.com/ciyohiz/NFC-TEST/releases>（tag `build-N`）
- Actions Artifacts：`NFCFrameTest-ipa.zip`

iPhone 打开 Release 页下载 IPA，分享给 TrollStore 安装。仓库私有，未登录下不了资产。

## 协议（与 Android `TagImageTransfer.java` 一致）

build-18 起用 48 B 块、60 B 帧（固件需 1.0.2）；不带标记时固件仍按 20 B 块收帧。

单帧 60 B，写进 64 B 邮箱：

| 偏移 | 内容 |
| --- | --- |
| 0–3 | `EPD1`（`45 50 44 31`） |
| 4 | op：1 BEGIN / 2 DATA / 3 COMMIT，再或上 `0x10` 表示 48 B 块 |
| 6–7 | image id（LE16，随机 1–65535） |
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
- 整图 5,512 B = 1 BEGIN + 115 DATA + 1 COMMIT（20 B 块时是 276 个 DATA）。

状态码：1 不支持、2 状态不对/无图、3 位置不匹配、4 拒绝存储、5 整图校验失败、6 忙。

## 会话中断与自动续传

`NFCTagReaderSession` 从 `begin()` 起 60 s 强制失效，无 API 可调；实测在 iPhone + TrollStore 环境里，一次会话常常 10 s 左右就被系统提前判掉，所以不能指望一次贴完。

固件侧天然支持续传：`image_store.c` 用 `staging_next` 记录已收位置，DATA 的 offset 等于它才继续，重发上一块只做字节比对，不倒退。App 因此把进度留在 `PushState`，会话一断就自动重开新会话、跳过 BEGIN 直接从 `staging_next` 续发，用户只需要贴着不动。

- 单会话软停 52 s，主动换会话，避免撞系统上限。
- 连续 3 次没检测到价签才停手，最多自动重开 40 次。
- 第一次跑整图约 4–5 个会话，优化轮询后目标 3 个以内。

## 结果判读

| 现象 | 含义 |
| --- | --- |
| `BEGIN 已确认` 后 DATA 递增 | 链路正常，看最终用时 |
| `BEGIN 失败：价签拒绝：status 2` | 固件没进收图状态，或上一张图已失效 |
| `status 6` | 固件忙，稍等重贴 |
| `DATA n 失败：等待回应超时` | 手移开了，或标签掉电复位 |
| `Tag connection lost` | 帧不合法或真断线；先确认没补 CRC |
| `接近 60 s 会话上限` | 速度不够，需要压缩轮询或改网关方案 |

贴的位置：iPhone 天线在顶部边缘（摄像头一侧），用这条边压住标签中心，别用背面中间。

## 文件

| 文件 | 用途 |
| --- | --- |
| `NFCFrameTest.swift` | App：探针 + 整图推送（`PushReader`） |
| `Resources/test-pattern.epd` | 5,512 B 测试图，随 App 打包 |
| `NFCFrameTest.entitlements` | `com.apple.developer.nfc.readersession.formats = [TAG]` |
| `project.yml` | XcodeGen：iOS 16.0，bundle `com.gu440.nfcframetest` |
| `build-ipa.sh` | 一条命令出 IPA（macOS） |

## 备注

- **同图不刷新**：`image_commit` 在 `active.id == id` 时直接返回 OK，`image_begin` 也有 `active.id + crc` 的提前返回。App 的 id 由图片 CRC32 折叠而来，所以重复推同一张图只做逐块比对，不写 Flash、不刷屏；换一张 CRC 不同的图才会真正走 staging → promote → 刷屏。
- NFC capability 不开放给免费个人账号；TrollStore 只是跳过签名，不改 Core NFC 能力边界。
- IPA 必须是 arm64 真二进制，Windows / Linux 编不出来，只能走 Mac 或 Actions。
- 价签侧固件需为 NFC 收图版；`nfc-bench` 只做 SRAM 回环，不落 Flash、不刷屏。
- 实测 5,512 B 在 iPhone 上约 5 个会话传完（每个会话 10–18 s 被系统判掉），靠自动续传衔接，无需手动操作。
