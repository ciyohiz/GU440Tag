import SwiftUI
import CoreNFC

// 一个按钮：向 NTAG I²C 发 FAST_READ 3A EC ED，读回 NC_REG / NS_REG。
// 能收到 8 字节回复，就说明 iPhone 的 NFC 帧通道对这颗标签是通的。
// 核心只有三行：crcA([0x3A, 0xEC, 0xED]) → sendMiFareCommand → 读 data[0] / data[6]。

@main
struct NFCFrameTestApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
    @State private var log = "点按钮，把 iPhone 顶部贴到价签 NFC 区域"
    @State private var reader: FrameReader?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(log)
                .font(.system(size: 14, design: .monospaced))
                .textSelection(.enabled)
            Button("读 NC_REG / NS_REG") {
                reader = FrameReader { log = $0 }
                reader?.start()
            }
            .buttonStyle(.borderedProminent)
            Text(NFCTagReaderSession.readingAvailable
                 ? "Core NFC 可用"
                 : "Core NFC 不可用：缺 NFC Tag Reading entitlement")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding()
    }
}

final class FrameReader: NSObject, NFCTagReaderSessionDelegate {
    private let emit: (String) -> Void
    private var session: NFCTagReaderSession?
    private var finished = false

    init(_ emit: @escaping (String) -> Void) { self.emit = emit }

    func start() {
        guard NFCTagReaderSession.readingAvailable else {
            emit("Core NFC 不可用：检查 NFC capability 与 Info.plist 里的 NFCReaderUsageDescription")
            return
        }
        guard let s = NFCTagReaderSession(pollingOption: [.iso14443], delegate: self, queue: nil) else {
            emit("会话创建失败：检查 NFC entitlement 是否生效")
            return
        }
        s.alertMessage = "贴住价签，别动"
        session = s
        s.begin()
    }

    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        guard !finished else { return }
        show("会话结束：\(error.localizedDescription)")
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard let tag = tags.first, case let .miFare(mifare) = tag else {
            fail(session, "不是 MIFARE / Type 2 标签")
            return
        }
        session.connect(to: tag) { error in
            if let error {
                self.fail(session, "连接失败：\(error.localizedDescription)")
                return
            }
            // iOS 要自己补 CRC_A；Android 的 NfcA.transceive 由 NFC 控制器代劳。
            let command = FrameReader.crcA([0x3A, 0xEC, 0xED])
            mifare.sendMiFareCommand(commandPacket: command) { data, error in
                if let error {
                    self.fail(session, "命令失败：\(error.localizedDescription)")
                    return
                }
                self.finish(session, text: FrameReader.describe(data, family: mifare.mifareFamily))
            }
        }
    }

    private func fail(_ session: NFCTagReaderSession, _ message: String) {
        finished = true
        show(message)
        session.invalidate(errorMessage: message)
    }

    private func finish(_ session: NFCTagReaderSession, text: String) {
        finished = true
        show(text)
        session.alertMessage = "读完，看 App 里的结果"
        session.invalidate()
    }

    private func show(_ text: String) { DispatchQueue.main.async { self.emit(text) } }

    /// ISO/IEC 14443-A CRC，初值 0x6363，反射多项式 0x8408，低字节在前。
    private static func crcA(_ bytes: [UInt8]) -> Data {
        var crc: UInt16 = 0x6363
        for byte in bytes {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (crc >> 1) ^ 0x8408 : crc >> 1
            }
        }
        return Data(bytes + [UInt8(crc & 0xFF), UInt8(crc >> 8)])
    }

    private static func describe(_ data: Data, family: NFCMiFareFamily) -> String {
        let hex = data.map { String(format: "%02X", $0) }.joined(separator: " ")
        guard data.count >= 8 else {
            return "回复 \(data.count) B：\(hex)\n不是 8 B，先确认这是 NTAG I²C（family \(family.rawValue)）"
        }
        let nc = data[0]
        let ns = data[6]
        var lines = ["帧通道成立，收到 \(data.count) B"]
        if (nc & 0x41) == 0x41 && (ns & 0x10) == 0 { lines.append("价签已在 PTHRU 等请求") }
        if (nc & 0x41) == 0x40 && (ns & 0x08) != 0 { lines.append("SRAM 里有待读回复") }
        lines.append(String(format: "NC_REG=0x%02X  NS_REG=0x%02X", nc, ns))
        lines.append("原始：\(hex)")
        return lines.joined(separator: "\n")
    }
}
