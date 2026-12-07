import SwiftUI
import CoreNFC

// iPhone 推图：NTAG I²C 64 B SRAM 邮箱 + 32 B EPD1 帧。
// 已确认 iOS 的 sendMiFareCommand 会自己补 CRC，这里只发裸帧。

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
    @State private var log = "帧尾：不补 CRC。"
    @State private var reader: FrameReader?
    @State private var pusher: PushReader?
    @StateObject private var push = PushState()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(log)
                    .font(.system(size: 13, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button(push.position > 0 ? "继续推送（已传 \(push.position) B）" : "推整图 5512 B") {
                    push.prepare()
                    log = push.position > 0
                        ? "贴住价签别动，从 \(push.position) B 继续"
                        : "贴住价签别动，开始传 \(push.image.count) B"
                    pusher = PushReader(state: push) { log = $0 }
                    pusher?.start()
                }
                .buttonStyle(.borderedProminent)
                .disabled(push.busy)

                Button("换成变体图（右下角反色，验证刷新）") {
                    push.loadVariant()
                    log = "已换成变体图，CRC 变了；点上面按钮推送"
                }
                .buttonStyle(.bordered)
                .disabled(push.busy)

                ForEach(Probe.allCases) { probe in
                    Button(probe.title) {
                        reader = FrameReader(probe: probe) { log = $0 }
                        reader?.start()
                    }
                    .buttonStyle(.bordered)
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
}

// MARK: - 协议

enum Proto {
    static let imageBytes = 5512
    static let blockBytes = 48
    static let frameBytes = 60
    static let crcOffset = 58

    static func loadImage() -> [UInt8] {
        if let url = Bundle.main.url(forResource: "test-pattern", withExtension: "epd"),
           let data = try? Data(contentsOf: url), data.count == imageBytes {
            return [UInt8](data)
        }
        return fallbackImage()
    }

    static func fallbackImage() -> [UInt8] {
        var img = [UInt8](repeating: 0, count: imageBytes)
        for row in 0..<212 {
            for col in 0..<104 {
                let idx = row * 13 + col / 8
                let bit = UInt8(0x80 >> (col % 8))
                let edge = row < 4 || row >= 208 || col < 4 || col >= 100
                let diagonal = abs(row - col * 2) < 3
                if edge || diagonal { img[idx] |= bit }
            }
        }
        for row in 80..<130 {
            for col in 20..<84 {
                let idx = 2756 + row * 13 + col / 8
                img[idx] |= UInt8(0x80 >> (col % 8))
            }
        }
        return img
    }

    /// 右下角 8×12 反色，用来生成“不同图”验证刷新路径。
    static func variantImage(_ base: [UInt8]) -> [UInt8] {
        var img = base
        guard img.count == imageBytes else { return img }
        for row in 204..<212 {
            for col in 92..<104 {
                let idx = row * 13 + col / 8
                img[idx] ^= UInt8(0x80 >> (col % 8))
            }
        }
        return img
    }

    static func frame(op: UInt8, id: UInt16, position: UInt16, data: [UInt8], start: Int, count: Int) -> [UInt8] {
        var f = [UInt8](repeating: 0, count: frameBytes)
        f[0] = 0x45; f[1] = 0x50; f[2] = 0x44; f[3] = 0x31   // EPD1
        f[4] = op | 0x10                                      // 高半字节标记 48 B 块
        f[6] = UInt8(id & 0xFF); f[7] = UInt8(id >> 8)
        f[8] = UInt8(position & 0xFF); f[9] = UInt8(position >> 8)
        if count > 0 {
            for i in 0..<count { f[10 + i] = data[start + i] }
        }
        let crc = crc16(f, crcOffset)
        f[crcOffset] = UInt8(crc & 0xFF)
        f[crcOffset + 1] = UInt8(crc >> 8)
        return f
    }

    static func crc16(_ bytes: [UInt8], _ length: Int) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for i in 0..<min(length, bytes.count) {
            crc ^= UInt16(bytes[i]) << 8
            for _ in 0..<8 {
                crc = (crc << 1) ^ ((crc & 0x8000) != 0 ? 0x1021 : 0)
            }
        }
        return crc
    }

    static func crc32(_ bytes: [UInt8]) -> UInt32 {        var crc: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            crc ^= UInt32(b)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xEDB8_8320 : 0)
            }
        }
        return ~crc
    }

    static func u16(_ data: Data, _ i: Int) -> UInt16 {
        UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    static func valid(_ request: [UInt8], _ reply: Data) -> Bool {
        guard reply.count >= 64 else { return false }
        let r = [UInt8](reply)
        guard r[0] == 0x41, r[1] == 0x43, r[2] == 0x4B, r[3] == 0x31 else { return false }
        guard r[4] == request[4], r[6] == request[6], r[7] == request[7],
              r[8] == request[8], r[9] == request[9] else { return false }
        guard u16(reply, crcOffset) == crc16(r, crcOffset) else { return false }
        for i in (crcOffset + 2)..<64 where r[i] != 0 { return false }
        return true
    }
}

// MARK: - 探针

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
        guard let s = session("贴住价签别动：\(probe.title)") else { return }
        session = s
        s.begin()
    }

    private func session(_ message: String) -> NFCTagReaderSession? {
        guard NFCTagReaderSession.readingAvailable else {
            emit("Core NFC 不可用：检查 NFC capability 与 NFCReaderUsageDescription")
            return nil
        }
        guard let s = NFCTagReaderSession(pollingOption: [.iso14443], delegate: self, queue: nil) else {
            emit("会话创建失败：检查 entitlement")
            return nil
        }
        s.alertMessage = message
        return s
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
        let payload = [UInt8](repeating: 0, count: 64)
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
}

// MARK: - 整图推送

struct PushError: Error, CustomStringConvertible {
    let code: UInt8?
    let message: String

    init(code: UInt8?, message: String) {
        self.code = code
        self.message = message
    }

    var description: String { message }
}

/// 跨会话保留传输进度：断线重贴后从 staging_next 接着发。
final class PushState: ObservableObject {
    @Published var position = 0
    @Published var busy = false
    var image: [UInt8] = []
    var crc: UInt32 = 0
    var id: UInt16 = 0

    func prepare() {
        if image.isEmpty { image = Proto.loadImage() }
        if crc == 0 { crc = Proto.crc32(image) }
        if id == 0 {
            let folded = UInt16(truncatingIfNeeded: crc ^ (crc >> 16))
            id = folded == 0 ? 1 : folded
        }
    }

    func setPosition(_ value: Int) {
        DispatchQueue.main.async { self.position = value }
    }

    func setBusy(_ value: Bool) {
        DispatchQueue.main.async { self.busy = value }
    }

    /// 换一张 CRC 不同的图：固件才会真正暂存并刷新。
    func loadVariant() {
        prepare()
        image = Proto.variantImage(image)
        crc = Proto.crc32(image)
        let folded = UInt16(truncatingIfNeeded: crc ^ (crc >> 16))
        id = folded == 0 ? 1 : folded
        position = 0
    }
}

final class PushReader: NSObject, NFCTagReaderSessionDelegate {
    private let state: PushState
    private let emit: (String) -> Void
    private var session: NFCTagReaderSession?
    private var finished = false
    private var started = Date()
    private var lines: [String] = []

    private var position = 0
    private var image: [UInt8] = []
    private var imageId: UInt16 = 0
    private var imageCrc: UInt32 = 0
    private var beginDone = false
    private var restartUsed = false
    private var busyRetries = 0
    private var firstFrame = true
    private var restartCount = 0
    private var misses = 0
    private var connected = false
    private var generation = 0
    private var restartScheduled = false
    private var sessionCount = 0
    private var sessionStart = Date()
    private var progressAtStart = 0
    private var rotating = false
    private var busyChain = 0

    private static let beginOp: UInt8 = 1
    private static let dataOp: UInt8 = 2
    private static let commitOp: UInt8 = 3

    init(state: PushState, _ emit: @escaping (String) -> Void) {
        self.state = state
        self.emit = emit
    }

    func start() {
        state.prepare()
        position = state.position
        image = state.image
        imageId = state.id
        imageCrc = state.crc
        guard NFCTagReaderSession.readingAvailable else {
            emit("Core NFC 不可用：检查 NFC capability")
            return
        }
        state.setBusy(true)
        beginSession(position > 0 ? "自动续传 \(position)/\(Proto.imageBytes) B" : "贴住价签别动，整图约 45 秒")
    }

    private func beginSession(_ message: String) {
        guard !finished else { return }
        restartScheduled = false
        generation += 1
        sessionCount += 1
        sessionStart = Date()
        progressAtStart = position
        firstFrame = true
        guard let s = NFCTagReaderSession(pollingOption: [.iso14443], delegate: self, queue: nil) else {
            fail(nil, "会话创建失败：检查 entitlement")
            return
        }
        s.alertMessage = message
        session = s
        connected = false
        lines.append("会话 #\(sessionCount) 开始，起点 \(position) B")
        show()
        s.begin()
    }

    private func scheduleRestart(_ delay: TimeInterval) {
        guard !finished, !restartScheduled else { return }
        restartScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard !self.finished else { return }
            self.beginSession("自动续传 \(self.position)/\(Proto.imageBytes) B")
        }
    }

    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        guard !finished else { return }
        if let nfcError = error as? NFCReaderError {
            if nfcError.code == .readerSessionInvalidationErrorUserCanceled {
                if rotating {
                    rotating = false
                    scheduleRestart(0.4)
                    return
                }
                finished = true
                state.setBusy(false)
                lines.append("会话已取消")
                show()
                return
            }
            if nfcError.code == .readerSessionInvalidationErrorSystemIsBusy {
                busyChain += 1
                let delay = min(3.0, 1.0 + 0.5 * Double(busyChain))
                lines.append("系统忙，\(String(format: "%.1f", delay)) s 后重开")
                show()
                scheduleRestart(delay)
                return
            }
        }
        busyChain = 0
        if position > progressAtStart {
            misses = 0
        } else {
            misses += 1
        }
        lines.append("会话 #\(sessionCount) 断（已传 \(position) B）：\(error.localizedDescription)")
        if misses >= 4 {
            finished = true
            state.setBusy(false)
            lines.append("连续 4 次没有进展，已停止；再点按钮从 \(position) B 继续")
            show()
            return
        }
        guard restartCount < 60 else {
            finished = true
            state.setBusy(false)
            lines.append("自动续传次数过多，已停止；再点按钮继续")
            show()
            return
        }
        restartCount += 1
        show()
        scheduleRestart(0.5)
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard let tag = tags.first, case let .miFare(mifare) = tag else {
            fail(session, "不是 MIFARE / Type 2 标签")
            return
        }
        let gen = generation
        session.connect(to: tag) { error in
            guard gen == self.generation else { return }
            if let error {
                self.fail(session, "连接失败：\(error.localizedDescription)")
                return
            }
            self.connected = true
            self.busyChain = 0
            if self.lines.isEmpty {
                self.lines = ["UID \(mifare.identifier.map { String(format: "%02X", $0) }.joined(separator: " "))",
                              "id=\(self.imageId)  图 \(self.image.count) B  起点 \(self.position) B"]
            }
            self.show()
            self.startTransfer(mifare, session: session)
        }
    }

    private func startTransfer(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        if position <= 0 {
            sendBegin(mifare, session: session)
        } else if position >= image.count {
            sendCommit(mifare, session: session)
        } else {
            if !beginDone {
                lines.append("续传：从 \(position) B 接着发")
                show()
            }
            sendNextData(mifare, session: session)
        }
    }

    private func sendBegin(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        var info = [UInt8](repeating: 0, count: 6)
        info[0] = UInt8(imageCrc & 0xFF)
        info[1] = UInt8((imageCrc >> 8) & 0xFF)
        info[2] = UInt8((imageCrc >> 16) & 0xFF)
        info[3] = UInt8((imageCrc >> 24) & 0xFF)
        info[4] = UInt8(Proto.imageBytes & 0xFF)
        info[5] = UInt8(Proto.imageBytes >> 8)
        let f = Proto.frame(op: Self.beginOp, id: imageId, position: 0, data: info, start: 0, count: 6)
        exchange(mifare, f, timeout: firstFrame ? 12 : 4) { result in
            self.firstFrame = false
            switch result {
            case .success:
                self.beginDone = true
                self.lines.append("BEGIN 已确认")
                self.show()
                self.sendNextData(mifare, session: session)
            case .failure(let error):
                self.fail(session, "BEGIN 失败：\(error.message)")
            }
        }
    }

    private func sendNextData(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        if finished { return }
        if position >= image.count {
            sendCommit(mifare, session: session)
            return
        }
        if !beginDone && position == 0 {
            sendBegin(mifare, session: session)
            return
        }
        if Date().timeIntervalSince(sessionStart) > 40 {
            lines.append("本会话到 40 s，主动换新会话")
            show()
            rotating = true
            session.invalidate()
            return
        }
        let count = min(Proto.blockBytes, image.count - position)
        let f = Proto.frame(op: Self.dataOp, id: imageId,
                            position: UInt16(position), data: image, start: position, count: count)
        exchange(mifare, f, timeout: firstFrame ? 12 : 1.2) { result in
            self.firstFrame = false
            switch result {
            case .success:
                self.position += count
                self.busyRetries = 0
                self.state.setPosition(self.position)
                if self.position % 200 < Proto.blockBytes {
                    let cost = Date().timeIntervalSince(self.started)
                    self.lines.append("DATA \(self.position)/\(Proto.imageBytes)  \(String(format: "%.1f", cost)) s")
                    self.show()
                }
                self.sendNextData(mifare, session: session)
            case .failure(let error):
                self.recover(error, mifare: mifare, session: session)
            }
        }
    }

    private func recover(_ error: PushError, mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        if finished { return }
        if Self.sessionDead(session, error.message) {
            lines.append("链路中断（已传 \(position) B），等自动续传")
            show()
            return
        }
        if error.code == 6 && busyRetries < 4 {
            busyRetries += 1
            lines.append("价签忙，120 ms 后重试")
            show()
            Self.after(0.12) { self.sendNextData(mifare, session: session) }
            return
        }
        if error.code == 2 && !beginDone {
            lines.append("价签没有暂存图，先 BEGIN")
            show()
            sendBegin(mifare, session: session)
            return
        }
        if error.code == 3 && !restartUsed {
            restartUsed = true
            lines.append("位置不匹配，改新编号从头传")
            show()
            position = 0
            state.setPosition(0)
            imageId = UInt16.random(in: 1...0xFFFF)
            beginDone = false
            sendBegin(mifare, session: session)
            return
        }
        fail(session, "\(error.message)（已传 \(position) B，再点一次可续传）")
    }

    private func sendCommit(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        let f = Proto.frame(op: Self.commitOp, id: imageId, position: UInt16(image.count), data: image, start: 0, count: 0)
        exchange(mifare, f, timeout: firstFrame ? 12 : 4) { result in
            self.firstFrame = false
            switch result {
            case .success:
                let cost = Date().timeIntervalSince(self.started)
                self.lines.append("COMMIT 已确认，本次用时 \(String(format: "%.1f", cost)) s")
                self.lines.append("价签开始刷屏，约 24.5 s")
                self.position = self.image.count
                self.state.setPosition(0)
                self.finish(session)
            case .failure(let error):
                self.fail(session, "COMMIT 失败：\(error.message)（已传满 \(self.image.count) B，再点一次只补提交）")
            }
        }
    }

    /// 一次完整交换：轮询会话寄存器 → 写 64 B SRAM → 等 ACK1 → 读回 64 B。
    private func exchange(_ mifare: NFCMiFareTag, _ frame: [UInt8], timeout: TimeInterval,
                          attempt: Int = 0, done: @escaping (Result<Data, PushError>) -> Void) {
        let gen = generation
        var sent = false
        var lastError = "等待回应超时"
        let deadline = Date().addingTimeInterval(timeout)

        func step(_ delay: TimeInterval) {
            if delay > 0 {
                Self.after(delay) { step(0) }
                return
            }
            guard gen == self.generation, !self.finished else { return }
            if Date() > deadline {
                if attempt + 1 >= 3 {
                    done(.failure(PushError(code: nil, message: lastError)))
                } else {
                    exchange(mifare, frame, timeout: timeout, attempt: attempt + 1, done: done)
                }
                return
            }
            transceive(mifare, [0x3A, 0xEC, 0xED]) { regs, error in
                if let error { lastError = error }
                if let regs, regs.count >= 8 {
                    let mode = regs[0] & 0x41
                    let ns = regs[6]
                    if mode == 0x40 && (ns & 0x08) != 0 {
                        self.transceive(mifare, [0x3A, 0xF0, 0xFF]) { reply, error2 in
                            if let error2 { lastError = error2 }
                            if let reply, Proto.valid(frame, reply) {
                                let status = reply[5]
                                if status != 0 {
                                    done(.failure(PushError(code: status, message: "价签拒绝：status \(status)")))
                                } else {
                                    done(.success(reply))
                                }
                            } else {
                                step(0.002)
                            }
                        }
                        return
                    }
                    if !sent && mode == 0x41 && (ns & 0x10) == 0 {
                        sent = true
                        let command = [0xA6, 0xF0, 0xFF] + frame
                            + [UInt8](repeating: 0, count: 64 - frame.count)
                        self.transceive(mifare, command) { ack, error3 in
                            if let error3 { lastError = error3 }
                            if let ack, ack.count == 1, (ack[0] & 0x0F) != 0x0A {
                                lastError = "SRAM 写入未确认"
                            }
                            step(0.002)
                        }
                        return
                    }
                }
                step(0.002)
            }
        }

        step(0)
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

    private static func sessionDead(_ session: NFCTagReaderSession, _ message: String) -> Bool {
        if !session.isReady { return true }
        return message.localizedCaseInsensitiveContains("session")
            || message.localizedCaseInsensitiveContains("connection")
            || message.localizedCaseInsensitiveContains("tag")
    }

    private static func after(_ seconds: TimeInterval, _ block: @escaping () -> Void) {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: block)
    }

    private func finish(_ session: NFCTagReaderSession) {
        finished = true
        state.setBusy(false)
        show()
        session.alertMessage = "传输完成"
        session.invalidate()
    }

    private func fail(_ session: NFCTagReaderSession?, _ message: String) {
        if let s = session, Self.sessionDead(s, message) {
            lines.append("\(message)（会话已断，等自动续传）")
            show()
            return
        }
        finished = true
        state.setBusy(false)
        lines.append(message)
        show()
        session?.invalidate(errorMessage: message)
    }

    private func show() {
        let text = lines.joined(separator: "\n")
        DispatchQueue.main.async { self.emit(text) }
    }
}
