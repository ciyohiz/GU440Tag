import SwiftUI
import CoreNFC

// 诊断矩阵：
//   帧尾三种拼法（CRC 低-高 / CRC 高-低 / 无 CRC）× 三个命令（60 / 30 00 / 3A EC ED）
//   外加一个「NDEF 状态」只读，不发自拼帧，用来证明连接本身稳不稳。
// Core NFC 把「帧格式不对、标签不应答」也报成 Tag connection lost，所以要这样拆。

@main
struct NFCFrameTestApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

enum Framing: String, CaseIterable, Identifiable {
    case crcLow = "CRC 低-高"
    case crcHigh = "CRC 高-低"
    case none = "无 CRC"

    var id: String { rawValue }
}

enum Probe: String, CaseIterable, Identifiable {
    case version = "60"
    case read = "30 00"
    case session = "3A EC ED"
    case ndef = "NDEF"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .version: return "60 GET_VERSION"
        case .read: return "30 00 READ 页 0"
        case .session: return "3A EC ED 读会话"
        case .ndef: return "NDEF 状态（对照）"
        }
    }

    var bytes: [UInt8] {
        switch self {
        case .version: return [0x60]
        case .read: return [0x30, 0x00]
        case .session: return [0x3A, 0xEC, 0xED]
        case .ndef: return []
        }
    }
}

struct ContentView: View {
    @State private var framing: Framing = .crcLow
    @State private var log = "先点「NDEF 状态」确认连接；再逐个试 60 / 30 00 / 3A EC ED。"
    @State private var reader: FrameReader?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(log)
                    .font(.system(size: 13, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text("帧尾拼法").font(.caption).foregroundStyle(.secondary)
                Picker("帧尾拼法", selection: $framing) {
                    ForEach(Framing.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                ForEach(Probe.allCases) { probe in
                    Button(probe.title) { run(probe) }
                        .buttonStyle(.borderedProminent)
                }

                Text(NFCTagReaderSession.readingAvailable
                     ? "Core NFC 可用"
                     : "Core NFC 不可用：缺 NFC entitlement")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding()
        }
    }

    private func run(_ probe: Probe) {
        reader = FrameReader(probe: probe, framing: framing) { log = $0 }
        reader?.start()
    }
}

final class FrameReader: NSObject, NFCTagReaderSessionDelegate {
    private let probe: Probe
    private let framing: Framing
    private let emit: (String) -> Void
    private var session: NFCTagReaderSession?
    private var finished = false
    private var lines: [String] = []

    init(probe: Probe, framing: Framing, _ emit: @escaping (String) -> Void) {
        self.probe = probe
        self.framing = framing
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
        s.alertMessage = "贴住价签别动：\(probe.title)"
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
            // 给 CC2510 一点时间在检测到场后稳住供电，再做第一次收发。
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                self.perform(mifare, session: session)
            }
        }
    }

    private func perform(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        if probe == .ndef {
            mifare.queryNDEFStatus { status, capacity, error in
                if let error {
                    self.fail(session, "NDEF 查询失败：\(error.localizedDescription)")
                    return
                }
                self.lines.append("NDEF status=\(status.rawValue) capacity=\(capacity) B")
                self.finish(session)
            }
            return
        }

        let frame = Self.frame(probe.bytes, framing: framing)
        lines.append("发 \(Self.hex(frame))")
        show()
        mifare.sendMiFareCommand(commandPacket: frame) { data, error in
            if let error {
                self.fail(session, "命令失败：\(error.localizedDescription)")
                return
            }
            self.lines.append("收 \(Self.hex(data))\(Self.note(probe: self.probe, data: data))")
            self.finish(session)
        }
    }

    private func finish(_ session: NFCTagReaderSession) {
        finished = true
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

    private static func frame(_ bytes: [UInt8], framing: Framing) -> Data {
        switch framing {
        case .none:
            return Data(bytes)
        case .crcLow:
            return crcA(bytes, swap: false)
        case .crcHigh:
            return crcA(bytes, swap: true)
        }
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

    /// ISO/IEC 14443-A CRC，初值 0x6363，反射多项式 0x8408。
    private static func crcA(_ bytes: [UInt8], swap: Bool) -> Data {
        var crc: UInt16 = 0x6363
        for byte in bytes {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (crc >> 1) ^ 0x8408 : crc >> 1
            }
        }
        let lo = UInt8(crc & 0xFF)
        let hi = UInt8(crc >> 8)
        return Data(bytes + (swap ? [hi, lo] : [lo, hi]))
    }
}
