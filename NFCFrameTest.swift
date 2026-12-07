import SwiftUI
import CoreNFC

// 三个探针，按顺序试：

// 1. 60 GET_VERSION      —— 只验证 CRC 和帧通道
// 2. 30 00 READ 页 0     —— 验证标准 READ
// 3. 3A EC ED FAST_READ  —— 读 NC_REG / NS_REG
// 连读 5 次用来观察同一会话内的稳定性。

@main
struct NFCFrameTestApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

enum Probe: String, CaseIterable, Identifiable {
    case version = "60"
    case read = "30 00"
    case session = "3A EC ED"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .version: return "60 GET_VERSION"
        case .read: return "30 00 READ 页 0"
        case .session: return "3A EC ED 读会话"
        }
    }

    var bytes: [UInt8] {
        switch self {
        case .version: return [0x60]
        case .read: return [0x30, 0x00]
        case .session: return [0x3A, 0xEC, 0xED]
        }
    }
}

struct ContentView: View {
    @State private var log = "顺序：60 → 30 00 → 3A EC ED"
    @State private var reader: FrameReader?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(log)
                    .font(.system(size: 13, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ForEach(Probe.allCases) { probe in
                    Button(probe.title) { run(probe, times: 1) }
                        .buttonStyle(.borderedProminent)
                }
                Button("3A EC ED 连读 5 次") { run(.session, times: 5) }
                Text(NFCTagReaderSession.readingAvailable
                     ? "Core NFC 可用"
                     : "Core NFC 不可用：缺 NFC entitlement")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding()
        }
    }

    private func run(_ probe: Probe, times: Int) {
        reader = FrameReader(probe: probe, times: times) { log = $0 }
        reader?.start()
    }
}

final class FrameReader: NSObject, NFCTagReaderSessionDelegate {
    private let probe: Probe
    private let times: Int
    private let emit: (String) -> Void
    private var session: NFCTagReaderSession?
    private var finished = false
    private var lines: [String] = []
    private var sent = 0

    init(probe: Probe, times: Int, _ emit: @escaping (String) -> Void) {
        self.probe = probe
        self.times = times
        self.emit = emit
    }

    func start() {
        guard NFCTagReaderSession.readingAvailable else {
            emit("Core NFC 不可用：检查 NFC capability 与 NFCReaderUsageDescription")
            return
        }
        guard let s = NFCTagReaderSession(pollingOption: [.iso14443], delegate: self, queue: nil) else {
            emit("会话创建失败：检查 entitlement")
            return
        }
        s.alertMessage = "贴住价签别动，\(probe.rawValue) × \(times)"
        session = s
        s.begin()
    }

    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        guard !finished else { return }
        var out = lines
        out.append("会话结束：\(error.localizedDescription)")
        emit(out.joined(separator: "\n"))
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
            self.lines = ["UID \(Self.hex(mifare.identifier))  family \(mifare.mifareFamily.rawValue)"]
            self.show()
            self.send(mifare, session: session)
        }
    }

    private func send(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        guard sent < times else {
            finish(session)
            return
        }
        // Android 的 NfcA.transceive 由 NFC 控制器补 CRC；iOS 要自己算，低字节在前。
        let command = Self.crcA(probe.bytes)
        mifare.sendMiFareCommand(commandPacket: command) { data, error in
            if let error {
                self.fail(session, "第 \(self.sent + 1) 次失败：\(error.localizedDescription)")
                return
            }
            self.sent += 1
            self.lines.append("第 \(self.sent) 次 \(Self.hex(data))\(Self.note(probe: self.probe, data: data))")
            self.show()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                self.send(mifare, session: session)
            }
        }
    }

    private func finish(_ session: NFCTagReaderSession) {
        finished = true
        lines.append("完成 \(sent)/\(times)")
        show()
        session.alertMessage = "读完，看 App 里的结果"
        session.invalidate()
    }

    private func fail(_ session: NFCTagReaderSession, _ message: String) {
        finished = true
        lines.append(message)
        show()
        session.invalidate(errorMessage: message)
    }

    private func show() {
        let text = lines.joined(separator: "\n")
        DispatchQueue.main.async { self.emit(text) }
    }

    private static func note(probe: Probe, data: Data) -> String {
        guard probe == .session, data.count >= 8 else { return "" }
        let nc = data[0]
        let ns = data[6]
        var bits = String(format: " NC=0x%02X NS=0x%02X", nc, ns)
        if (nc & 0x41) == 0x41 && (ns & 0x10) == 0 { bits += " 已在 PTHRU" }
        if (nc & 0x41) == 0x40 && (ns & 0x08) != 0 { bits += " SRAM 有回复" }
        return bits
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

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
}
