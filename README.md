# iOS NFC 帧通道测试

只回答一个问题：**iPhone 能不能对这颗 NTAG I²C 发出 `3A EC ED` 并读回 8 字节。**

## 构建（GitHub Actions）

推 `main` 自动跑 `macos-15-intel`，产物两处：

- Actions 页面的 Artifacts：`NFCFrameTest-ipa.zip`
- 自动发布的 Release：<https://github.com/ciyohiz/NFC-TEST/releases>，直接下 `.ipa`

iPhone 上打开 Release 页，下载 IPA，分享给 TrollStore 安装。

不碰屏幕、不碰固件逻辑，价签通着电、跑任意带 NFC 的固件都行。整个工程一个 Swift 文件，核心三行：

```swift
let command = FrameReader.crcA([0x3A, 0xEC, 0xED])   // FAST_READ 0xEC..0xED
mifare.sendMiFareCommand(commandPacket: command) { data, error in ... }
```

补完 CRC 的完整帧是 `3A EC ED 12 2C`（CRC 低字节在前）。`crcA()` 已用 CRC-16/X-25 的已知向量 `"123456789" → 0x906E` 交叉校验过，算法就是 ISO/IEC 14443-A 那一套：初值 `0x6363`、反射多项式 `0x8408`、无终值异或。

## 文件

| 文件 | 用途 |
| --- | --- |
| `NFCFrameTest.swift` | App + 会话 + CRC_A，全部逻辑 |
| `NFCFrameTest.entitlements` | `com.apple.developer.nfc.readersession.formats = [TAG]` |
| `project.yml` | XcodeGen 配置，可选 |

## 构建

需要在 Mac 上编。两条路，任选一条。

**A. 手动建项目（最快）**

1. Xcode → New Project → iOS App，名字 `NFCFrameTest`，Interface 选 SwiftUI。
2. 删掉模板的 `ContentView.swift`，把 `NFCFrameTest.swift` 拖进去，模板里自带的 `@main` 会被替换。
3. Signing & Capabilities → + Capability → **Near Field Communication Tag Reading**。
4. Info 里加 `NFCReaderUsageDescription`，值随便写一句中文。
5. 选真机（iPhone 7 及以上，iOS 16+）跑起来。

**B. XcodeGen**

```bash
brew install xcodegen
xcodegen generate
open NFCFrameTest.xcodeproj
```

`project.yml` 已经把 entitlement、Info.plist 和 bundle id 写好了。

**C. 一条命令出 IPA（macOS）**

```bash
bash build-ipa.sh
```

脚本会 `xcodegen` 生成工程、无签名编译 arm64、用 `codesign --entitlements` 注入 NFC 权限，打包成 `build/NFCFrameTest.ipa`。这个 IPA 直接丢给 TrollStore 装。

## 账号

NFC capability **不开放给免费个人账号**，必须付费开发者账号（99 美元）才能签名装机。不想买就走 TrollStore：直接装 `build-ipa.sh` 出的 IPA，entitlement 已经在里面了。TrollStore 只是跳过签名，不改 Core NFC 的能力边界。

IPA 里的 `.app` 必须是 arm64 的真二进制，Windows 和 Linux 都编不出来，只能在一台装 Xcode 的 Mac 上跑上面的脚本。

## 结果判读

| 现象 | 含义 |
| --- | --- |
| 收到 8 B，`NC_REG=0x?? NS_REG=0x??` | 帧通道成立，iPhone 能发能收，后面只剩速度和稳定性问题 |
| 8 B，且 `NC&0x41==0x41`、`NS&0x10==0` | 价签已经进 PTHRU 等请求，会话也活着 |
| 8 B，且 `NC&0x41==0x40`、`NS&0x08!=0` | SRAM 里有待读回复，可以直接接着读 `3A F0 FF` |
| `Tag Response Error` | 标签 NAK 了这帧：可能不是 NTAG I²C，或芯片没供电。先换 `30 EC` 试标准 READ |
| `Tag Not Connected` / `Connection Lost` | 就是 iOS 的稳定性短板，正是要验证的东西 |
| `Packet Too Long` | iOS 侧帧长限制，`A6` 那次 69 B 的写会更容易撞上 |

## 实测：Tag connection lost

连接建立了但命令阶段掉线，先按 `60` → `30 00` → `3A EC ED` 各打一次，把问题分层：

- **`60` 也掉线**：跟会话寄存器无关。要么 CRC 拼错，要么 iOS 和这颗标签的射频连接本身就稳不住。
- **`60` 回 8 B、`30 00` 回 16 B，只有 `3A EC ED` 掉线**：会话区被拒，或价签在供电切换的瞬间复位。
- **三个都回数据**：帧通道成立，剩下的是速度和稳定性。

再做一次对照：把价签电池断开，让 NTAG 纯靠手机射频供电，重试 `3A EC ED`。断电版能通、供电版掉线，说明 CC2510 检测到射频场后切换供电时把标签复位了，这是固件侧要改的点。

贴的位置也有讲究：iPhone 天线在顶部边缘（摄像头那一侧），把这条边压在标签中心，别用手机背面中间去贴。

## 通了之后的下一个测试

别急着推整图。把 `firmware/image-update/nfc` 编出来的 `build/nfc-bench.hex` 烧进价签，那是纯 SRAM 回环固件，不点屏、不碰 Flash。然后用 `A6 F0 FF` 写 32 B 的 STATUS 帧，等 `NC_REG & 0x41 == 0x40`，再 `3A F0 FF` 读回：

```text
45 50 44 31 04 00 01 00 00 00 50 49 4e 47 00 00
00 00 00 00 00 00 00 00 00 00 00 00 00 00 b8 57
```

期待前 32 B 是 `ACK1 04 00 01 00 00 00 50 49 4e 47 ...`。这一步过了，5,512 B 整图才值得试；过不了就说明帧长或时序卡死，直接转 BLE 网关。

## 两个坑

- **CRC 要自己补**。Android 的 `NfcA.transceive` 由 NFC 控制器加 CRC，移植到 iOS 必须手动算 CRC_A，低字节在前。Android 代码里看不到的东西，iOS 这里最容易漏。
- **会话 60 秒**。`NFCTagReaderSession` 从 `begin()` 起 60 秒强制失效，没有 API 可调。单帧测试无感，整图 44 秒的传输才是它的噩梦。

