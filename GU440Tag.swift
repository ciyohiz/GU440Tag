import SwiftUI
import CoreNFC
import UIKit
import PhotosUI
import UniformTypeIdentifiers

// GU440 电子价签写入器：选图 → 104 × 212 三色位图 → NFC 整图推送。
// 帧格式（48 B 块 / 60 B 帧）与价签固件 1.0.3 配套；op 高半字节 0x10 是块标志。
// iPhone 的 sendMiFareCommand 会自己补 CRC，这里只发裸帧。

@main
struct GU440TagApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

// MARK: - 协议

enum Proto {
    static let imageBytes = 5512
    static let blockBytes = 48
    static let frameBytes = 60
    static let crcOffset = 58

    static let beginOp: UInt8 = 1
    static let dataOp: UInt8 = 2
    static let commitOp: UInt8 = 3

    static func frame(op: UInt8, id: UInt16, position: UInt16,
                      data: [UInt8], start: Int, count: Int) -> [UInt8] {
        var f = [UInt8](repeating: 0, count: frameBytes)
        f[0] = 0x45; f[1] = 0x50; f[2] = 0x44; f[3] = 0x31   // EPD1
        f[4] = op | 0x10                                      // 48 B 块标志
        f[6] = UInt8(id & 0xFF); f[7] = UInt8(id >> 8)
        f[8] = UInt8(position & 0xFF); f[9] = UInt8(position >> 8)
        if count > 0, start >= 0, start + count <= data.count {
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

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            crc ^= UInt32(b)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xEDB8_8320 : 0)
            }
        }
        return ~crc
    }

    /// 图像 id 由 CRC32 折叠成 16 位；0 保留。
    static func imageId(_ crc: UInt32) -> UInt16 {
        let folded = UInt16(truncatingIfNeeded: crc ^ (crc >> 16))
        return folded == 0 ? 1 : folded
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

    static func loadTestPattern() -> [UInt8] {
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

    /// 右下角 8×12 反色，用于验证“换图才刷屏”的刷新路径。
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
}

// MARK: - 图像编码

enum Codec {
    static let width = 104
    static let height = 212
    static let rowBytes = 13
    static let planeBytes = 2756

    private static let inkBlack = (UInt8(25), UInt8(23), UInt8(22))
    private static let inkRed = (UInt8(184), UInt8(29), UInt8(36))
    private static let paper = (UInt8(250), UInt8(248), UInt8(243))
    private static let bayer: [[Double]] = [[0, 8, 2, 10], [12, 4, 14, 6], [3, 11, 1, 9], [15, 7, 13, 5]]

    /// 等比铺进 104 × 212（左右各留 2 px、上下各留 3 px），居中裁切。
    /// 位序：MSB 在前，index = y * 104 + x；1 = 该色有墨。
    static func encode(_ image: UIImage, rotate: Bool, tricolor: Bool, dither: Bool) -> [UInt8] {
        let w = width, h = height
        guard let cg = image.cgImage else { return [] }
        var rgba = [UInt8](repeating: 255, count: w * h * 4)

        let drawn = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .high
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            // 换成左上原点、y 向下的坐标系，画完行号就是从上到下。
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
            if rotate {
                ctx.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2)
                ctx.rotate(by: .pi)
                ctx.translateBy(x: -CGFloat(w) / 2, y: -CGFloat(h) / 2)
            }
            let boxW = CGFloat(w - 4), boxH = CGFloat(h - 6)
            let iw = CGFloat(cg.width), ih = CGFloat(cg.height)
            let scale = min(boxW / max(iw, 1), boxH / max(ih, 1))
            let dw = max(1, (iw * scale).rounded())
            let dh = max(1, (ih * scale).rounded())
            ctx.draw(cg, in: CGRect(x: (CGFloat(w) - dw) / 2, y: (CGFloat(h) - dh) / 2,
                                    width: dw, height: dh))
            return true
        }
        guard drawn else { return [] }

        var black = [UInt8](repeating: 0, count: planeBytes)
        var red = [UInt8](repeating: 0, count: planeBytes)

        for y in 0..<h {
            let rowBase = y * w * 4
            let planeBase = y * rowBytes
            for x in 0..<w {
                let p = rowBase + x * 4
                if rgba[p + 3] < 10 { continue }
                let r = Double(rgba[p]), g = Double(rgba[p + 1]), b = Double(rgba[p + 2])
                let bit = UInt8(0x80 >> (x % 8))
                let index = planeBase + x / 8
                if tricolor && isRed(r, g, b) {
                    red[index] |= bit
                    continue
                }
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                let threshold = dither ? (bayer[y % 4][x % 4] + 0.5) / 16 * 255 : 128
                if luma < threshold { black[index] |= bit }
            }
        }
        return black + red
    }

    /// 1:1 像素预览，交给 SwiftUI 做最近邻放大。
    static func preview(_ payload: [UInt8]) -> UIImage {
        guard payload.count == planeBytes * 2 else { return UIImage() }
        let w = width, h = height
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let index = y * rowBytes + x / 8
                let bit = UInt8(0x80 >> (x % 8))
                let color: (UInt8, UInt8, UInt8)
                if payload[index] & bit != 0 {
                    color = inkBlack
                } else if payload[planeBytes + index] & bit != 0 {
                    color = inkRed
                } else {
                    color = paper
                }
                let p = (y * w + x) * 4
                rgba[p] = color.0
                rgba[p + 1] = color.1
                rgba[p + 2] = color.2
                rgba[p + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                               bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false,
                               intent: .defaultIntent)
        else { return UIImage() }
        return UIImage(cgImage: cg)
    }

    private static func isRed(_ r: Double, _ g: Double, _ b: Double) -> Bool {
        let redness = r - max(g, b)
        return redness >= 27 && r - g >= 29 && redness > r * 0.24
    }
}

// MARK: - 传输状态

/// 跨会话保留进度：iOS 单次会话约 40 s 就断，断点续传靠 staging_next 接着发。
final class PushState: ObservableObject {
    @Published var position = 0
    @Published var busy = false
    var image: [UInt8] = []
    var crc: UInt32 = 0
    var id: UInt16 = 0
    var onPosition: ((Int) -> Void)?
    var onBusy: ((Bool) -> Void)?

    func setPayload(_ bytes: [UInt8]) {
        image = bytes
        crc = Proto.crc32(bytes)
        id = Proto.imageId(crc)
        position = 0
        onPosition?(0)
    }

    func setPosition(_ value: Int) {
        DispatchQueue.main.async {
            self.position = value
            self.onPosition?(value)
        }
    }

    func setBusy(_ value: Bool) {
        DispatchQueue.main.async {
            self.busy = value
            self.onBusy?(value)
        }
    }
}

// MARK: - 探针

enum Probe: String, CaseIterable, Identifiable {
    case version = "60"
    case read = "30 00"
    case session = "3A EC ED"
    case write = "A6 F0 FF"
    case ndef = "NDEF"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .version: return "读版本（60）"
        case .read: return "读页 0（30 00）"
        case .session: return "读会话（3A EC ED）"
        case .write: return "SRAM 回环（A6）"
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
        s.alertMessage = probe.title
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
                self.lines.append("发 \(Self.hex(Data(self.probe.bytes)))\n收 \(Self.hex(d))")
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
            let state = String(format: "NC=0x%02X NS=0x%02X", d[0], d[6])
            if state != last { self.lines.append(state); self.show() }
            if (d[0] & 0x41) == 0x41 && (d[6] & 0x10) == 0 {
                self.writeSRAM(mifare, session: session)
            } else {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
                    self.waitReady(mifare, session: session, deadline: deadline, last: state)
                }
            }
        }
    }

    private func writeSRAM(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        let frame = [0xA6, 0xF0, 0xFF] + [UInt8](repeating: 0, count: 64)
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
            let state = String(format: "NC=0x%02X NS=0x%02X", d[0], d[6])
            if state != last { self.lines.append(state); self.show() }
            if (d[0] & 0x41) == 0x40 && (d[6] & 0x08) != 0 {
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
        session.alertMessage = "完成"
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

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

// MARK: - 推送

struct PushError: Error, CustomStringConvertible {
    let code: UInt8?
    let message: String
    var description: String { message }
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
    private var generation = 0
    private var restartScheduled = false
    private var sessionCount = 0
    private var sessionStart = Date()
    private var progressAtStart = 0
    private var rotating = false
    private var busyChain = 0

    init(state: PushState, _ emit: @escaping (String) -> Void) {
        self.state = state
        self.emit = emit
    }

    func start() {
        position = state.position
        image = state.image
        imageId = state.id
        imageCrc = state.crc
        guard !image.isEmpty else {
            emit("还没有图：先选一张")
            return
        }
        guard NFCTagReaderSession.readingAvailable else {
            emit("Core NFC 不可用：检查 NFC capability")
            return
        }
        state.setBusy(true)
        beginSession(position > 0 ? "自动续传 \(position)/\(Proto.imageBytes) B" : "贴住价签别动，整图约 40 秒")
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
            lines.append("连续 4 次没有进展，已停止；再点一次从 \(position) B 继续")
            show()
            return
        }
        guard restartCount < 60 else {
            finished = true
            state.setBusy(false)
            lines.append("自动续传次数过多，已停止；再点一次继续")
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
        let f = Proto.frame(op: Proto.beginOp, id: imageId, position: 0, data: info, start: 0, count: 6)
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
            lines.append("本会话满 40 s，主动换新会话")
            show()
            rotating = true
            session.invalidate()
            return
        }
        let count = min(Proto.blockBytes, image.count - position)
        let f = Proto.frame(op: Proto.dataOp, id: imageId,
                            position: UInt16(position), data: image, start: position, count: count)
        exchange(mifare, f, timeout: firstFrame ? 12 : 1.2) { result in
            self.firstFrame = false
            switch result {
            case .success:
                self.position += count
                self.busyRetries = 0
                self.state.setPosition(self.position)
                if self.position % 240 < Proto.blockBytes {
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
        let f = Proto.frame(op: Proto.commitOp, id: imageId,
                            position: UInt16(image.count), data: image, start: 0, count: 0)
        exchange(mifare, f, timeout: firstFrame ? 12 : 4) { result in
            self.firstFrame = false
            switch result {
            case .success:
                let cost = Date().timeIntervalSince(self.started)
                UserDefaults.standard.set(Int(self.imageCrc), forKey: "lastCommittedCrc")
                self.lines.append("COMMIT 已确认，本次用时 \(String(format: "%.1f", cost)) s")
                self.lines.append("价签开始刷屏，全屏约 18.5 s")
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
        session.alertMessage = "已写入，价签开始刷屏"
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

// MARK: - 视图模型

final class WriterModel: ObservableObject {
    @Published var preview: UIImage?
    @Published var status = "还没有图。选一张照片，或直接用内置测试图。"
    @Published var log = ""
    @Published var probeLog = ""
    @Published var busy = false
    @Published var position = 0
    @Published var showLog = false
    @Published var showProbe = false

    @Published var rotate = false { didSet { rebuild() } }
    @Published var tricolor = true { didSet { rebuild() } }
    @Published var dither = false { didSet { rebuild() } }

    let push = PushState()
    private var source: UIImage?
    private var sourceName = ""
    private var pusher: PushReader?
    private var prober: FrameReader?

    init() {
        push.onPosition = { [weak self] value in self?.position = value }
        push.onBusy = { [weak self] value in self?.busy = value }
    }

    var payloadSize: Int { push.image.count }
    var imageId: UInt16 { push.id }
    var imageCrc: UInt32 { push.crc }

    func load(_ image: UIImage, name: String) {
        source = image
        sourceName = name
        rebuild()
    }

    func loadEncoded(_ bytes: [UInt8], name: String) {
        guard bytes.count == Proto.imageBytes else {
            status = "EPD 文件长度不对：\(bytes.count) B，应为 \(Proto.imageBytes) B"
            return
        }
        source = nil
        sourceName = name
        apply(bytes)
    }

    func loadTestPattern() { loadEncoded(Proto.loadTestPattern(), name: "内置测试图") }

    func loadVariant() {
        let base = push.image.isEmpty ? Proto.loadTestPattern() : push.image
        source = nil
        sourceName = "测试图变体"
        apply(Proto.variantImage(base))
    }

    private func rebuild() {
        guard let source else { return }
        let bytes = Codec.encode(source, rotate: rotate, tricolor: tricolor, dither: dither)
        guard bytes.count == Proto.imageBytes else {
            status = "编码失败：图像数据 \(bytes.count) B"
            return
        }
        apply(bytes)
    }

    private func apply(_ bytes: [UInt8]) {
        push.setPayload(bytes)
        position = 0
        preview = Codec.preview(bytes)
        let crc = push.crc
        let last = UserDefaults.standard.integer(forKey: "lastCommittedCrc")
        let same = last != 0 && UInt32(truncatingIfNeeded: last) == crc
        var text = "\(sourceName) · 5,512 B · id \(push.id) · CRC \(String(format: "%08X", crc))"
        if same { text += "\n和上次推送的内容一样，价签不会重新刷屏" }
        status = text
    }

    func startPush() {
        guard !push.image.isEmpty else { return }
        if push.position >= push.image.count { push.setPosition(0) }
        pusher = PushReader(state: push) { [weak self] text in
            guard let self else { return }
            DispatchQueue.main.async { self.log = text }
        }
        pusher?.start()
    }

    func run(_ probe: Probe) {
        prober = FrameReader(probe: probe) { [weak self] text in
            guard let self else { return }
            DispatchQueue.main.async { self.probeLog = text }
        }
        prober?.start()
    }
}

// MARK: - 界面

struct ContentView: View {
    @StateObject private var model = WriterModel()
    @State private var pickerItem: PhotosPickerItem?
    @State private var importing = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    previewCard
                    sourceRow
                    optionsCard
                    pushCard
                    logCard
                    probeCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .navigationTitle("GU440 价签")
            .navigationBarTitleDisplayMode(.inline)
        }
        .onChange(of: pickerItem) { item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    await MainActor.run { model.load(image, name: "相册图片") }
                }
            }
            pickerItem = nil
        }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.image, UTType(filenameExtension: "epd") ?? .data],
                      allowsMultipleSelection: false) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if url.pathExtension.lowercased() == "epd", let data = try? Data(contentsOf: url) {
                model.loadEncoded([UInt8](data), name: url.lastPathComponent)
            } else if let image = UIImage(contentsOfFile: url.path) {
                model.load(image, name: url.lastPathComponent)
            } else {
                model.status = "这个文件读不出来：\(url.lastPathComponent)"
            }
        }
    }

    private var previewCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(white: 0.94))
            if let preview = model.preview {
                Image(uiImage: preview)
                    .resizable()
                    .interpolation(.none)
                    .aspectRatio(104.0 / 212.0, contentMode: .fit)
                    .padding(10)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "tag")
                        .font(.system(size: 40, weight: .light))
                    Text("104 × 212 · 黑白红")
                        .font(.footnote)
                }
                .foregroundStyle(.secondary)
            }
        }
        .frame(height: 330)
        .frame(maxWidth: .infinity)
    }

    private var sourceRow: some View {
        HStack(spacing: 10) {
            PhotosPicker(selection: $pickerItem, matching: .images) {
                Label("选图片", systemImage: "photo.on.rectangle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Button {
                importing = true
            } label: {
                Label("导入 EPD", systemImage: "doc")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .controlSize(.large)
    }

    private var optionsCard: some View {
        VStack(spacing: 12) {
            Picker("色彩", selection: $model.tricolor) {
                Text("黑白红").tag(true)
                Text("纯黑白").tag(false)
            }
            .pickerStyle(.segmented)

            HStack {
                Toggle("抖动", isOn: $model.dither)
                Spacer()
                Toggle("旋转 180°", isOn: $model.rotate)
            }
            .font(.subheadline)
        }
    }

    private var pushCard: some View {
        VStack(spacing: 12) {
            ProgressView(value: Double(model.position), total: Double(Proto.imageBytes))
                .tint(.accentColor)

            Button {
                model.startPush()
            } label: {
                Text(model.position > 0
                     ? "继续推送（已传 \(model.position) B）"
                     : "推送到价签")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.busy || model.payloadSize == 0)

            Text(model.status)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
    }

    private var logCard: some View {
        DisclosureGroup(isExpanded: $model.showLog) {
            Text(model.log.isEmpty ? "还没有记录。" : model.log)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
        } label: {
            Label("传输日志", systemImage: "text.alignleft")
                .font(.subheadline)
        }
    }

    private var probeCard: some View {
        DisclosureGroup(isExpanded: $model.showProbe) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Probe.allCases) { probe in
                    Button(probe.title) { model.run(probe) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                HStack(spacing: 8) {
                    Button("内置测试图") { model.loadTestPattern() }
                    Button("测试图变体") { model.loadVariant() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Text(model.probeLog.isEmpty ? "—" : model.probeLog)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(NFCTagReaderSession.readingAvailable ? "Core NFC 可用" : "Core NFC 不可用：缺 NFC entitlement")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("诊断与测试图", systemImage: "stethoscope")
                .font(.subheadline)
        }
    }
}
