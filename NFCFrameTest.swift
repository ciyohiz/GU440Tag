import SwiftUI
import CoreNFC

// 已确认：iOS 的 sendMiFareCommand 会自己补 CRC，App 只发裸帧。
// 本轮加 A6 回环：轮询会话寄存器等 PTHRU 就绪 → 写 64 B SRAM → 等回复 → 3A F0 FF 读回。

@main
struct NFCFrameTestApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

enum Probe: String, CaseIterable, Identifiable {
    case version = "60"
    case read = "30 00"
    case session = "3A EC ED"
    case write = "A6 F0 FF"
    case ndef = "NDEF"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .version: return "60 GET_VERSION"
        case .read: return "30 00 READ 页 0"
        case .session: return "3A EC ED 读会话"
        case .write: return "A6 写 SRAM 回环"
        case .ndef: return "NDEF 状态（对照）"
        }
    }

    var bytes: [UInt8] {
        switch self {
        case .version: return [0x60]
        case .read: return [0x30, 0x00]
        case .session: return [0x3A, 0xEC, 0xED]
        case .write, .ndef: return []
        }
    }
}

struct ContentView: View {
    @State private var log = "帧尾：不补 CRC。先「读会话」看 NC/NS，再跑「A6 回环」。"
    @State private var reader: FrameReader?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(log)
                    .font(.system(size: 13, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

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
        reader = FrameReader(probe: probe) { log = $0 }
        reader?.start()
    }
}

final class FrameReader: NSObject, NFCTagReaderSessionDelegate {
    private let probe: Probe
    private let emit: (String) -> Void
    private var session: NFCTagReaderSession?
    private var finished = false
    private var lines: [String] = []

    init(probe: Probe, _ emit: @escaping (String) -> Void) {
        self.probe = probe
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
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                self.perform(mifare, session: session)
            }
        }
    }

    private func perform(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        switch probe {
        case .ndef:
            mifare.queryNDEFStatus { status, capacity, error in
                if let error {
                    self.fail(session, "NDEF 查询失败：\(error.localizedDescription)")
                    return
                }
                self.lines.append("NDEF status=\(status.rawValue) capacity=\(capacity) B")
                self.finish(session)
            }
        case .write:
            lines.append("等 PTHRU 就绪（最多 10 s）")
            show()
            waitReady(mifare, session: session, deadline: Date().addingTimeInterval(10), last: "")
        default:
            transceive(mifare, probe.bytes) { data, error in
                if let error {
                    self.fail(session, "命令失败：\(error)")
                    return
                }
                let d = data ?? Data()
                self.lines.append("发 \(Self.hex(Data(self.probe.bytes)))\n收 \(Self.hex(d))\(Self.note(probe: self.probe, data: d))")
                self.finish(session)
            }
        }
    }

    // 轮询会话寄存器，等价签把 0x41 / 0x10 这一组状态摆出来。
    private func waitReady(_ mifare: NFCMiFareTag, session: NFCTagReaderSession, deadline: Date, last: String) {
        guard Date() < deadline else {
            fail(session, "10 s 内没等到 PTHRU 就绪（最后 \(last)）")
            return
        }
        transceive(mifare, [0x3A, 0xEC, 0xED]) { data, error in
            if let error {
                self.fail(session, "读会话失败：\(error)")
                return
            }
            guard let d = data, d.count >= 8 else {
                self.fail(session, "会话寄存器长度 \(data?.count ?? 0)")
                return
            }
            let nc = d[0]
            let ns = d[6]
            let state = String(format: "NC=0x%02X NS=0x%02X", nc, ns)
            if state != last {
                self.lines.append(state)
                self.show()
            }
            if (nc & 0x41) == 0x41 && (ns & 0x10) == 0 {
                self.lines.append("PTHRU 就绪，写 SRAM")
                self.show()
                self.writeSRAM(mifare, session: session)
            } else {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
                    self.waitReady(mifare, session: session, deadline: deadline, last: state)
                }
            }
        }
    }

    private func writeSRAM(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        let payload = Self.statusFrame + [UInt8](repeating: 0, count: 32)
        let frame = [0xA6, 0xF0, 0xFF] + payload
        lines.append("发 A6 F0 FF + 64 B")
        show()
        transceive(mifare, frame) { data, error in
            if let error {
                self.fail(session, "写 SRAM 失败：\(error)")
                return
            }
            self.lines.append("写回 \(Self.hex(data ?? Data()))")
            self.show()
            self.waitReply(mifare, session: session, deadline: Date().addingTimeInterval(10), last: "")
        }
    }

    // 写完后等 NC&0x41==0x40 且 NS&0x08!=0，再 3A F0 FF 读 64 B。
    private func waitReply(_ mifare: NFCMiFareTag, session: NFCTagReaderSession, deadline: Date, last: String) {
        guard Date() < deadline else {
            fail(session, "10 s 内没等到 SRAM 回复（最后 \(last)）")
            return
        }
        transceive(mifare, [0x3A, 0xEC, 0xED]) { data, error in
            if let error {
                self.fail(session, "等回复时读会话失败：\(error)")
                return
            }
            guard let d = data, d.count >= 8 else {
                self.fail(session, "会话寄存器长度 \(data?.count ?? 0)")
                return
            }
            let nc = d[0]
            let ns = d[6]
            let state = String(format: "NC=0x%02X NS=0x%02X", nc, ns)
            if state != last {
                self.lines.append(state)
                self.show()
            }
            if (nc & 0x41) == 0x40 && (ns & 0x08) != 0 {
                self.readSRAM(mifare, session: session)
            } else {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
                    self.waitReply(mifare, session: session, deadline: deadline, last: state)
                }
            }
        }
    }

    private func readSRAM(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        transceive(mifare, [0x3A, 0xF0, 0xFF]) { data, error in
            if let error {
                self.fail(session, "读 SRAM 失败：\(error)")
                return
            }
            let d = data ?? Data()
            self.lines.append("SRAM \(d.count) B：\(Self.hex(d))")
            if let head = String(data: d.prefix(4), encoding: .ascii) {
                self.lines.append("头 4 B：\(head)")
            }
            self.finish(session)
        }
    }

    private func transceive(_ mifare: NFCMiFareTag, _ bytes: [UInt8], _ done: @escaping (Data?, String?) -> Void) {
        mifare.sendMiFareCommand(commandPacket: Data(bytes)) { data, error in
            if let error {
                done(nil, error.localizedDescription)
            } else {
                done(data, nil)
            }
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

    private static let statusFrame: [UInt8] = [
        0x45, 0x50, 0x44, 0x31, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x50, 0x49, 0x4E, 0x47, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xB8, 0x57
    ]
}
