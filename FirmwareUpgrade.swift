import SwiftUI
import CoreNFC
import CommonCrypto
import UniformTypeIdentifiers

// GU440 固件 OTA：把应用区镜像经 NTAG I²C SRAM 信箱推给价签，
// 由价签 boot 区的安装器校验 AES-CMAC 后搬到 0x0800。
// 帧格式与传图一致（48 B 块 / 60 B 帧，op 高半字节 0x10 是块标志），
// 只是 op 换成 9/10/11/12，应用区长度先由 FW_STATUS 问出来。

// MARK: - AES-CMAC（RFC 4493）

enum Cmac {
    static func tag(key: [UInt8], message: [UInt8]) -> [UInt8] {
        let zeros = [UInt8](repeating: 0, count: 16)
        let k1 = double(aes(key, zeros))
        let k2 = double(k1)
        var blocks: [[UInt8]] = []
        var offset = 0
        while offset + 16 <= message.count {
            blocks.append(Array(message[offset..<(offset + 16)]))
            offset += 16
        }
        var last: [UInt8]
        if offset < message.count {
            var tail = Array(message[offset...])
            tail.append(0x80)
            while tail.count < 16 { tail.append(0) }
            last = xor(tail, k2)
        } else if blocks.isEmpty {
            var pad = [UInt8](repeating: 0, count: 16)
            pad[0] = 0x80
            last = xor(pad, k2)
        } else {
            last = xor(blocks.removeLast(), k1)
        }
        var chain = zeros
        for block in blocks {
            chain = aes(key, xor(chain, block))
        }
        return aes(key, xor(chain, last))
    }

    private static func aes(_ key: [UInt8], _ block: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let status = out.withUnsafeMutableBytes { outBuffer in
            block.withUnsafeBytes { blockBuffer in
                key.withUnsafeBytes { keyBuffer in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode),
                            keyBuffer.baseAddress, kCCKeySizeAES128, nil,
                            blockBuffer.baseAddress, 16,
                            outBuffer.baseAddress, 16, &moved)
                }
            }
        }
        return status == kCCSuccess ? out : [UInt8](repeating: 0, count: 16)
    }

    private static func double(_ value: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        var carry: UInt8 = 0
        for i in stride(from: 15, through: 0, by: -1) {
            let byte = value[i]
            out[i] = (byte << 1) | carry
            carry = byte >> 7
        }
        if carry == 1 { out[15] ^= 0x87 }
        return out
    }

    private static func xor(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { out[i] = a[i] ^ b[i] }
        return out
    }
}

// MARK: - 固件文件

struct FirmwareError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum FirmwareFile {
    static let appStart = 0x0800
    static let appEnd = 0x8000
    static let appBytes = 0x7800
    static let legacyBytes = 0x5800

    static func load(_ data: Data, name: String) throws -> [UInt8] {
        guard !data.isEmpty else { throw FirmwareError(message: "固件文件为空。") }
        let lower = name.lowercased()
        if lower.hasSuffix(".hex") || looksLikeHex(data) {
            return try parseHex(data)
        }
        if data.count == legacyBytes || data.count == appBytes {
            let bytes = [UInt8](data)
            try validate(bytes)
            return bytes
        }
        if data.count == 0x8000 {
            var bytes = [UInt8](data[appStart..<appEnd])
            if bytes[legacyBytes...].allSatisfy({ $0 == 0xFF }) {
                bytes = Array(bytes[0..<legacyBytes])
            }
            try validate(bytes)
            return bytes
        }
        throw FirmwareError(message: "固件应为 22,528 B / 30,720 B 应用区 BIN、32 KiB 全片 BIN 或 Intel HEX。")
    }

    private static func looksLikeHex(_ data: Data) -> Bool {
        for byte in data {
            if byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A { continue }
            return byte == 0x3A
        }
        return false
    }

    /// 扫描式解析：不依赖换行符。文件在传输中被去掉/改写换行也能读，
    /// 每条记录自己带长度和 CRC，遇到坏记录就跳过继续找下一个冒号。
    private static func parseHex(_ data: Data) throws -> [UInt8] {
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let chars = Array(text)
        var image = [UInt8](repeating: 0xFF, count: appBytes)
        var base = 0
        var top = appStart
        var sawData = false
        var records = 0
        var badRecords = 0
        var firstBad = ""
        var i = 0
        while i < chars.count {
            guard chars[i] == ":" else { i += 1; continue }
            guard i + 11 <= chars.count,
                  let length = hexByte(chars[i + 1], chars[i + 2]) else {
                i += 1
                continue
            }
            let total = 11 + 2 * Int(length)
            guard i + total <= chars.count else { i += 1; continue }
            var record: [UInt8] = []
            var ok = true
            var j = i + 1
            while j + 1 < i + total {
                guard let byte = hexByte(chars[j], chars[j + 1]) else { ok = false; break }
                record.append(byte)
                j += 2
            }
            guard ok, record.count == Int(length) + 5,
                  record.reduce(UInt8(0), { $0 &+ $1 }) == 0 else {
                badRecords += 1
                if firstBad.isEmpty { firstBad = String(chars[i..<min(i + 30, chars.count)]) }
                i += 1
                continue
            }
            records += 1
            let count = Int(length)
            let address = (Int(record[1]) << 8) | Int(record[2])
            let type = record[3]
            if type == 0x00 {
                sawData = true
                for k in 0..<count {
                    let absolute = base + address + k
                    if absolute >= appStart && absolute < appEnd {
                        image[absolute - appStart] = record[4 + k]
                        if absolute >= top { top = absolute + 1 }
                    } else if absolute >= 0x8000 {
                        throw FirmwareError(message: "记录地址超出 32 KiB Flash：0x\(String(absolute, radix: 16))")
                    }
                }
            } else if type == 0x01 {
                break
            } else if type == 0x02 && count == 2 {
                base = ((Int(record[4]) << 8) | Int(record[5])) << 4
            } else if type == 0x04 && count == 2 {
                base = ((Int(record[4]) << 8) | Int(record[5])) << 16
            }
            i += total
        }
        guard records > 0 else {
            throw FirmwareError(message: "没找到合法 HEX 记录（开头：\(String(String(decoding: data.prefix(32), as: UTF8.self)))）")
        }
        guard sawData else { throw FirmwareError(message: "HEX 里没有数据记录。") }
        if badRecords > 0 {
            throw FirmwareError(message: "有 \(badRecords) 条记录校验失败，第一条：\(firstBad)")
        }
        if top <= 0x6000 { image = Array(image[0..<legacyBytes]) }
        try validate(image)
        return image
    }

    private static func hexByte(_ high: Character, _ low: Character) -> UInt8? {
        guard let h = high.hexDigitValue, let l = low.hexDigitValue else { return nil }
        return UInt8((h << 4) | l)
    }

    static func summary(_ image: [UInt8]) -> String {
        var top = appStart
        for (index, byte) in image.enumerated() where byte != 0xFF {
            top = appStart + index + 1
        }
        return "\(image.count) B · 占用到 0x\(String(top, radix: 16, uppercase: true))"
    }

    static func validate(_ image: [UInt8]) throws {
        guard image.count == legacyBytes || image.count == appBytes else {
            throw FirmwareError(message: "应用区镜像应为 22,528 B 或 30,720 B。")
        }
        guard image.count > 3, image[0] == 0x02 else {
            throw FirmwareError(message: "固件开头没有有效的启动跳转。")
        }
        let entry = (Int(image[1]) << 8) | Int(image[2])
        guard entry >= appStart && entry < appStart + image.count else {
            throw FirmwareError(message: "固件入口地址不在应用区内。")
        }
    }
}

// MARK: - 传输模型

final class FirmwareModel: ObservableObject {
    @Published var firmware: [UInt8]?
    @Published var firmwareName: String?
    @Published var key: [UInt8]?
    @Published var keyName: String?
    @Published var status = "选择带 OTA 的 .hex 固件和 16 字节密钥。"
    @Published var log = ""
    @Published var busy = false
    @Published var position = 0
    @Published var length = FirmwareFile.appBytes

    private var reader: FirmwareReader?

    var ready: Bool { firmware != nil && key != nil }
    var percent: Int { length <= 0 ? 0 : position * 100 / length }

    func query() {
        guard !busy else { return }
        guard let key else {
            status = "先选 16 字节密钥文件。"
            return
        }
        log = ""
        position = 0
        let reader = FirmwareReader(model: self, key: key, statusOnly: true)
        self.reader = reader
        reader.start()
    }

    func upgrade() {
        guard !busy else { return }
        guard let firmware, let key else {
            status = "先选固件和密钥。"
            return
        }
        log = ""
        position = 0
        length = firmware.count
        let reader = FirmwareReader(model: self, key: key, firmware: firmware, statusOnly: false)
        self.reader = reader
        reader.start()
    }

    func cancel() {
        reader?.cancel()
        reader = nil
    }

    func append(_ line: String) {
        DispatchQueue.main.async {
            self.log = self.log.isEmpty ? line : self.log + "\n" + line
        }
    }

    func setBusy(_ value: Bool) {
        DispatchQueue.main.async { self.busy = value }
    }

    func setPosition(_ value: Int) {
        DispatchQueue.main.async { self.position = value }
    }

    func setLength(_ value: Int) {
        DispatchQueue.main.async { self.length = value }
    }

    func setStatus(_ value: String) {
        DispatchQueue.main.async { self.status = value }
    }
}

// MARK: - NFC 传输

final class FirmwareReader: NSObject, NFCTagReaderSessionDelegate {
    private static let beginOp: UInt8 = 9
    private static let dataOp: UInt8 = 10
    private static let commitOp: UInt8 = 11
    private static let statusOp: UInt8 = 12
    private static let blockBytes = 48

    private let model: FirmwareModel
    private let key: [UInt8]
    private let statusOnly: Bool
    private var image: [UInt8]
    private var transferId: UInt16 = 0
    private var crc: UInt32 = 0
    private var length = 0
    private var position = 0
    private var negotiated = false
    private var beginDone = false
    private var commitDone = false
    private var restartUsed = false

    private var session: NFCTagReaderSession?
    private var finished = false
    private var generation = 0
    private var rotating = false
    private var restartScheduled = false
    private var sessionStart = Date()
    private var sessionCount = 0
    private var progressAtStart = 0
    private var misses = 0
    private var restartCount = 0
    private var busyChain = 0
    private var firstFrame = true
    private var busyRetries = 0
    private var lastLogAt = 0

    init(model: FirmwareModel, key: [UInt8], firmware: [UInt8] = [], statusOnly: Bool) {
        self.model = model
        self.key = key
        self.image = firmware
        self.statusOnly = statusOnly
        self.length = firmware.count
        super.init()
    }

    func start() {
        guard NFCTagReaderSession.readingAvailable else {
            model.setStatus("Core NFC 不可用：检查 NFC capability")
            return
        }
        model.setBusy(true)
        model.setStatus(statusOnly ? "贴住价签，查询固件状态。" : "贴住价签别动，固件约 3–5 分钟。")
        beginSession(statusOnly ? "贴住价签，查询版本" : "贴住价签，开始升级")
    }

    func cancel() {
        finished = true
        model.setBusy(false)
        model.setStatus("已取消。")
        session?.invalidate()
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
        s.begin()
    }

    private func scheduleRestart(_ delay: TimeInterval) {
        guard !finished, !restartScheduled else { return }
        restartScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard !self.finished else { return }
            self.beginSession(self.statusOnly ? "贴住价签，查询版本"
                                              : "续传 \(self.position)/\(self.length) B")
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
                model.setBusy(false)
                model.append("会话已取消")
                return
            }
            if nfcError.code == .readerSessionInvalidationErrorSystemIsBusy {
                busyChain += 1
                let delay = min(3.0, 1.0 + 0.5 * Double(busyChain))
                model.append("系统忙，\(String(format: "%.1f", delay)) s 后重开")
                scheduleRestart(delay)
                return
            }
        }
        busyChain = 0
        if position > progressAtStart { misses = 0 } else { misses += 1 }
        model.append("会话 #\(sessionCount) 断（已传 \(position) B）")
        if misses >= 4 || restartCount >= 40 {
            finished = true
            model.setBusy(false)
            model.setStatus("连续中断，已停止；再点一次从 \(position) B 重来。")
            return
        }
        restartCount += 1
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
            if self.statusOnly {
                self.sendStatus(mifare, session: session)
            } else {
                self.model.setStatus("已读到标签，正在传输固件…")
                if self.negotiated {
                    self.continueTransfer(mifare, session: session)
                } else {
                    self.negotiate(mifare, session: session)
                }
            }
        }
    }

    // MARK: 状态

    private func sendStatus(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        let frame = Proto.frame(op: Self.statusOp, id: 1, position: 0, data: [], start: 0, count: 0)
        exchange(mifare, frame, timeout: firstFrame ? 12 : 4) { result in
            self.firstFrame = false
            switch result {
            case .success(let reply):
                let text = self.describe(reply)
                self.model.append(text)
                self.model.setStatus(text)
                self.finish(session)
            case .failure(let error):
                self.fail(session, "查询失败：\(error.message)")
            }
        }
    }

    private func describe(_ reply: Data) -> String {
        let r = [UInt8](reply)
        let state = r.count > 10 ? r[10] : 0
        let version = r.count > 11 ? r[11] : 0
        let patch = r.count > 20 ? r[20] : 0
        let received = r.count > 19 ? (Int(r[18]) | Int(r[19]) << 8) : 0
        let size = r.count > 22 ? (Int(r[21]) << 8 | Int(r[22])) : 0
        let names = ["空闲", "接收中", "待安装", "已安装", "已回滚", "失败"]
        let label = state < names.count ? names[Int(state)] : "未知(\(state))"
        let zone = size == FirmwareFile.appBytes ? "30,720 B 日历版"
            : (size == FirmwareFile.legacyBytes ? "22,528 B 非日历版" : "未上报")
        return "state=\(state) \(label) · 版本 \(version >> 4).\(version & 0x0F).\(patch)"
            + " · 已收 \(received) B · 应用区 \(zone)"
    }

    /// 先问应用区长度，短镜像补 0xFF，长镜像直接拒绝。
    private func negotiate(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        let frame = Proto.frame(op: Self.statusOp, id: 1, position: 0, data: [], start: 0, count: 0)
        exchange(mifare, frame, timeout: firstFrame ? 12 : 4) { result in
            self.firstFrame = false
            switch result {
            case .success(let reply):
                let r = [UInt8](reply)
                let reported = r.count > 22 ? (Int(r[21]) << 8 | Int(r[22])) : 0
                let size = (reported == FirmwareFile.legacyBytes || reported == FirmwareFile.appBytes)
                    ? reported : self.image.count
                if self.image.count > size {
                    self.fail(session, "固件 \(self.image.count) B 超出价签应用区 \(size) B"
                        + (size <= FirmwareFile.legacyBytes
                           ? "：这块价签还是 22.5 KB 非日历版，请刷非日历固件。" : "。"))
                    return
                }
                if self.image.count < size {
                    self.image += [UInt8](repeating: 0xFF, count: size - self.image.count)
                }
                self.length = size
                self.crc = Proto.crc32(self.image)
                self.transferId = UInt16.random(in: 1...0xFFFF)
                self.negotiated = true
                self.model.setLength(size)
                self.model.append("应用区 \(size) B，镜像 \(self.image.count) B，id \(self.transferId)")
                self.continueTransfer(mifare, session: session)
            case .failure(let error):
                self.fail(session, "读取价签长度失败：\(error.message)")
            }
        }
    }

    // MARK: 传输

    private func continueTransfer(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        if finished { return }
        if position <= 0 {
            sendBegin(mifare, session: session)
        } else if position >= length {
            if commitDone { finish(session) } else { sendCommit(mifare, session: session) }
        } else if beginDone {
            sendData(mifare, session: session)
        } else {
            sendBegin(mifare, session: session)
        }
    }

    private func sendBegin(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        var identity = [UInt8](repeating: 0, count: 8)
        identity[0] = UInt8(transferId & 0xFF)
        identity[1] = UInt8(transferId >> 8)
        identity[4] = UInt8(crc & 0xFF)
        identity[5] = UInt8((crc >> 8) & 0xFF)
        identity[6] = UInt8((crc >> 16) & 0xFF)
        identity[7] = UInt8((crc >> 24) & 0xFF)
        let mac = Cmac.tag(key: key, message: [UInt8]("G440BEG1".utf8) + identity)
        var payload = [UInt8](repeating: 0, count: 4)
        payload[0] = UInt8(crc & 0xFF)
        payload[1] = UInt8((crc >> 8) & 0xFF)
        payload[2] = UInt8((crc >> 16) & 0xFF)
        payload[3] = UInt8((crc >> 24) & 0xFF)
        payload += mac
        let frame = Proto.frame(op: Self.beginOp, id: transferId, position: 0,
                                data: payload, start: 0, count: payload.count)
        exchange(mifare, frame, timeout: firstFrame ? 12 : 6) { result in
            self.firstFrame = false
            switch result {
            case .success:
                self.beginDone = true
                self.model.append("BEGIN 已确认（id \(self.transferId)）")
                self.sendData(mifare, session: session)
            case .failure(let error):
                if error.code == 6 && self.busyRetries < 8 {
                    self.busyRetries += 1
                    Self.after(1.5) { self.sendBegin(mifare, session: session) }
                    return
                }
                self.fail(session, "BEGIN 失败：\(error.message)")
            }
        }
    }

    private func sendData(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        if finished { return }
        if position >= length {
            sendCommit(mifare, session: session)
            return
        }
        if Date().timeIntervalSince(sessionStart) > 40 {
            self.model.append("本会话满 40 s，换新会话继续")
            rotating = true
            session.invalidate()
            return
        }
        let count = min(Self.blockBytes, length - position)
        let frame = Proto.frame(op: Self.dataOp, id: transferId, position: UInt16(position),
                                data: image, start: position, count: count)
        exchange(mifare, frame, timeout: firstFrame ? 12 : 1.6) { result in
            self.firstFrame = false
            switch result {
            case .success:
                self.position += count
                self.busyRetries = 0
                self.model.setPosition(self.position)
                if self.position - self.lastLogAt >= 960 || self.position >= self.length {
                    self.lastLogAt = self.position
                    let cost = Date().timeIntervalSince(self.sessionStart)
                    self.model.append("DATA \(self.position)/\(self.length)  \(String(format: "%.0f", cost)) s")
                }
                self.sendData(mifare, session: session)
            case .failure(let error):
                self.recover(error, mifare: mifare, session: session)
            }
        }
    }

    private func recover(_ error: PushError, mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        if finished { return }
        if !session.isReady {
            model.append("链路中断（已传 \(position) B），等自动续传")
            return
        }
        if error.code == 6 && busyRetries < 12 {
            busyRetries += 1
            Self.after(0.6) { self.sendData(mifare, session: session) }
            return
        }
        if (error.code == 2 || error.code == 3) && !restartUsed {
            restartUsed = true
            model.append("价签丢了暂存（\(error.message)），从头重来")
            position = 0
            beginDone = false
            commitDone = false
            transferId = UInt16.random(in: 1...0xFFFF)
            model.setPosition(0)
            sendBegin(mifare, session: session)
            return
        }
        fail(session, "\(error.message)（已传 \(position) B，再点一次从头重来）")
    }

    private func sendCommit(_ mifare: NFCMiFareTag, session: NFCTagReaderSession) {
        var identity = [UInt8](repeating: 0, count: 8)
        identity[0] = UInt8(transferId & 0xFF)
        identity[1] = UInt8(transferId >> 8)
        identity[4] = UInt8(crc & 0xFF)
        identity[5] = UInt8((crc >> 8) & 0xFF)
        identity[6] = UInt8((crc >> 16) & 0xFF)
        identity[7] = UInt8((crc >> 24) & 0xFF)
        model.append("正在校验镜像签名（约 10 s）…")
        let mac = Cmac.tag(key: key, message: [UInt8]("G440IMG1".utf8) + identity + image)
        let frame = Proto.frame(op: Self.commitOp, id: transferId, position: UInt16(length),
                                data: mac, start: 0, count: mac.count)
        exchange(mifare, frame, timeout: 45) { result in
            switch result {
            case .success:
                self.commitDone = true
                self.model.append("COMMIT 已确认，价签重启并安装新固件")
                self.model.setStatus("升级包已提交，价签将重启；贴回可查 state=3。")
                self.finish(session)
            case .failure(let error):
                self.fail(session, "COMMIT 失败：\(error.message)")
            }
        }
    }

    // MARK: 底层交换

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
                if attempt + 1 >= 2 {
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
                                    done(.failure(PushError(code: status,
                                                            message: "价签拒绝：status \(status)")))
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

    private func transceive(_ mifare: NFCMiFareTag, _ bytes: [UInt8],
                            _ done: @escaping (Data?, String?) -> Void) {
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
        model.setBusy(false)
        session.alertMessage = statusOnly ? "已读取状态" : "升级包已提交"
        session.invalidate()
    }

    private func fail(_ session: NFCTagReaderSession?, _ message: String) {
        if let s = session, !s.isReady {
            model.append("\(message)（会话已断，等自动续传）")
            return
        }
        finished = true
        beginDone = false
        model.setBusy(false)
        model.setStatus(message)
        model.append(message)
        session?.invalidate(errorMessage: message)
    }

    private static func after(_ seconds: TimeInterval, _ block: @escaping () -> Void) {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: block)
    }
}

// MARK: - 界面

struct FirmwareUpgradeView: View {
    @StateObject private var model = FirmwareModel()
    // 用独立的 bool 控制选择器：直接在 isPresented 的 setter 里清空目标，
    // 会在 onCompletion 之前把 pickTarget 抹成 nil，导致选密钥也走固件分支。
    @State private var importing = false
    @State private var target: PickTarget = .firmware

    private enum PickTarget { case firmware, key }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("固件：\(model.firmwareName ?? "未选择")"
                        + (model.firmware == nil ? "" : " · \(model.firmware!.count) B"))
                        .font(.footnote)
                    Text("密钥：\(model.keyName ?? "未选择")")
                        .font(.footnote)
                    HStack(spacing: 10) {
                        Button {
                            target = .firmware
                            importing = true
                        } label: {
                            Label("选固件", systemImage: "doc.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        Button {
                            target = .key
                            importing = true
                        } label: {
                            Label("选密钥", systemImage: "key")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .controlSize(.large)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(white: 0.96), in: RoundedRectangle(cornerRadius: 14))

                Button {
                    model.query()
                } label: {
                    Label("查询价签版本", systemImage: "info.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(model.busy || model.key == nil)

                Button {
                    model.upgrade()
                } label: {
                    Label(model.busy ? "正在传输…" : "开始升级", systemImage: "arrow.up.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.busy || !model.ready)

                if model.busy {
                    Button(role: .cancel) { model.cancel() } label: {
                        Text("取消").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }

                VStack(spacing: 6) {
                    ProgressView(value: Double(model.position), total: Double(max(model.length, 1)))
                    Text("\(model.position) / \(model.length) B · \(model.percent)%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Text(model.status)
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !model.log.isEmpty {
                    Text(model.log)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color(white: 0.96), in: RoundedRectangle(cornerRadius: 10))
                }

                Text("升级过程中保持贴住价签；手机与价签断开后重新贴上即可继续。全程约 640 帧、3–5 分钟，每 40 秒会自动换一次 NFC 会话。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 28)
        }
        .navigationTitle("固件升级")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.data],
                      allowsMultipleSelection: false) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                model.status = "读不到文件：\(url.lastPathComponent)"
                return
            }
            if target == .key {
                guard data.count == 16 else {
                    model.status = "密钥必须正好 16 字节，当前 \(data.count) B。"
                    return
                }
                model.key = [UInt8](data)
                model.keyName = url.lastPathComponent
                model.status = "密钥已就绪。"
            } else {
                do {
                    let image = try FirmwareFile.load(data, name: url.lastPathComponent)
                    model.firmware = image
                    model.firmwareName = url.lastPathComponent
                    model.length = image.count
                    model.status = "固件已就绪：" + FirmwareFile.summary(image)
                } catch {
                    model.status = error.localizedDescription
                }
            }
        }
    }
}
