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

// MARK: - 排版渲染

enum EditorMode: Int, Hashable {
    case image
    case text
}

struct TextSpec {
    var text = "GU440\n¥ 99.00"
    var size: CGFloat = 26
    var bold = true
    var align = 1          // 0 左 1 中 2 右
    var red = false
    var invert = false
    var heightScale: CGFloat = 1.0   // 字高（纵向拉伸）
    var lineSpacing: CGFloat = 1.06  // 行距（相对字体行高）
}

struct EditSpec {
    var quarter = 0        // 顺时针 90° 的倍数
    var landscape = false
    var zoom: CGFloat = 1
    var offset = CGSize.zero

    var workSize: CGSize {
        CGSize(width: landscape ? 212 : 104, height: landscape ? 104 : 212)
    }
}

struct Placement {
    var display: CGSize    // 未旋转时在画布上的尺寸
    var visual: CGSize     // 旋转后的占位
    var limit: CGSize      // 平移上限（画布像素）
}

enum RenderMath {
    static func placement(imageSize: CGSize, quarter: Int, zoom: CGFloat, work: CGSize) -> Placement {
        let q = ((quarter % 4) + 4) % 4
        let rotated = q % 2 == 0 ? imageSize : CGSize(width: imageSize.height, height: imageSize.width)
        let base = max(work.width / max(rotated.width, 1), work.height / max(rotated.height, 1))
        let scale = base * min(max(zoom, 1), 5)
        let display = CGSize(width: max(imageSize.width * scale, 1),
                             height: max(imageSize.height * scale, 1))
        let visual = q % 2 == 0 ? display : CGSize(width: display.height, height: display.width)
        let limit = CGSize(width: max(0, (visual.width - work.width) / 2),
                           height: max(0, (visual.height - work.height) / 2))
        return Placement(display: display, visual: visual, limit: limit)
    }

    static func clamp(_ value: CGSize, _ limit: CGSize) -> CGSize {
        CGSize(width: min(max(value.width, -limit.width), limit.width),
               height: min(max(value.height, -limit.height), limit.height))
    }
}

/// 把编辑参数画成设计画布（竖屏 104×212 / 横屏 212×104），再转成物理方向。
enum Renderer {
    static func imageCanvas(_ image: UIImage, spec: EditSpec) -> UIImage? {
        guard image.cgImage != nil else { return nil }
        let work = spec.workSize
        let q = ((spec.quarter % 4) + 4) % 4
        // 用 image.size（已算入 EXIF 方向）而不是 cgImage 像素尺寸，
        // 否则竖拍照片的取景框和画布比例会对不上。
        let size = image.size
        let p = RenderMath.placement(imageSize: size, quarter: q, zoom: spec.zoom, work: work)
        let offset = RenderMath.clamp(spec.offset, p.limit)
        return canvas(size: work) { ctx in
            let cgCtx = ctx.cgContext
            cgCtx.interpolationQuality = .high
            cgCtx.setFillColor(UIColor.white.cgColor)
            cgCtx.fill(CGRect(origin: .zero, size: work))
            cgCtx.translateBy(x: work.width / 2 + offset.width, y: work.height / 2 + offset.height)
            cgCtx.rotate(by: CGFloat(q) * .pi / 2)
            image.draw(in: CGRect(x: -p.display.width / 2, y: -p.display.height / 2,
                                  width: p.display.width, height: p.display.height))
        }
    }

    /// 文字排版：不自动换行、不自动缩字号。按 \n 分行，超宽直接裁到画布边缘，
    /// 超高的从顶部留 7 px 开始往下排，多出来的部分裁掉。
    static func textCanvas(_ spec: TextSpec, landscape: Bool) -> UIImage? {
        let work = CGSize(width: landscape ? 212 : 104, height: landscape ? 104 : 212)
        let padX: CGFloat = 7
        let vScale = min(max(spec.heightScale, 1.0), 5.0)
        let spacing = max(spec.lineSpacing, 0.7)
        let font = UIFont.systemFont(ofSize: max(spec.size, 6), weight: spec.bold ? .bold : .regular)
        let lineHeight = font.lineHeight * spacing
        let paragraphs = spec.text.components(separatedBy: "\n")
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byClipping
        let color: UIColor = spec.red
            ? UIColor(red: 0.72, green: 0.11, blue: 0.14, alpha: 1)
            : (spec.invert ? .white : .black)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
        // 字高拉伸必须在栅格化之前完成：把 CTM 纵向缩放后以 4× 分辨率画字，
        // 再 1:1 降采样。之前是先画好再拉伸位图，拉得越高纵向采样越稀，边缘就发糙。
        // 块高按「墨迹高度」算，不含最后一行行高里多余的 descender/leading，
        // 否则居中会把整块往上偏，倍数越高偏得越明显。
        let inkH = CGFloat(max(paragraphs.count - 1, 0)) * lineHeight
            + (font.ascender - font.descender)
        let maxBlockH = work.height / max(vScale, 0.01) + lineHeight * 2
        let blockH = max(min(inkH, maxBlockH), 1)
        let blockImage = canvas(size: CGSize(width: work.width, height: blockH * vScale),
                                opaque: false, scale: 4) { ctx in
            ctx.cgContext.scaleBy(x: 1, y: vScale)
            var y: CGFloat = 0
            for para in paragraphs {
                if y >= blockH { break }
                let width = (para as NSString).size(withAttributes: [.font: font]).width
                var x: CGFloat = padX
                if spec.align == 1 { x = (work.width - width) / 2 }
                if spec.align == 2 { x = work.width - padX - width }
                (para as NSString).draw(in: CGRect(x: x, y: y,
                                                   width: max(width, 1) + 2,
                                                   height: lineHeight),
                                        withAttributes: attrs)
                y += lineHeight
            }
        }
        return canvas(size: work) { ctx in
            let bg: UIColor = spec.invert ? .black : .white
            ctx.cgContext.setFillColor(bg.cgColor)
            ctx.cgContext.fill(CGRect(origin: .zero, size: work))
            // 始终垂直居中；字高拉得比屏高还高时上下对称裁掉。
            let top = (work.height - blockH * vScale) / 2
            ctx.cgContext.interpolationQuality = .high
            blockImage.draw(in: CGRect(x: 0, y: top,
                                       width: work.width, height: blockH * vScale))
        }
    }

    /// 设计画布 → 面板物理方向；横屏整体顺时针转 90°。
    static func physical(_ design: UIImage, landscape: Bool) -> UIImage? {
        guard landscape else { return design }
        let w = CGFloat(Codec.width), h = CGFloat(Codec.height)
        return canvas(size: CGSize(width: w, height: h)) { ctx in
            let cgCtx = ctx.cgContext
            cgCtx.interpolationQuality = .high
            cgCtx.translateBy(x: w / 2, y: h / 2)
            cgCtx.rotate(by: .pi / 2)
            design.draw(in: CGRect(x: -design.size.width / 2, y: -design.size.height / 2,
                                   width: design.size.width, height: design.size.height))
        }
    }

    /// 把物理方向的屏上画面转回排版方向（横屏逆时针 90°），只用于界面预览。
    static func designOrientation(_ physicalImage: UIImage, landscape: Bool) -> UIImage? {
        guard landscape else { return physicalImage }
        let w: CGFloat = 212, h: CGFloat = 104
        return canvas(size: CGSize(width: w, height: h)) { ctx in
            let cgCtx = ctx.cgContext
            cgCtx.interpolationQuality = .high
            cgCtx.translateBy(x: w / 2, y: h / 2)
            cgCtx.rotate(by: -.pi / 2)
            physicalImage.draw(in: CGRect(x: -physicalImage.size.width / 2,
                                          y: -physicalImage.size.height / 2,
                                          width: physicalImage.size.width,
                                          height: physicalImage.size.height))
        }
    }

    private static func canvas(size: CGSize, opaque: Bool = true, scale: CGFloat = 1,
                               _ draw: @escaping (UIGraphicsImageRendererContext) -> Void) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = scale
        format.opaque = opaque
        return UIGraphicsImageRenderer(size: size, format: format).image(actions: draw)
    }

    /// 自检：画一张左上黑、右下红的画布，编码后检查载荷行序是否一致。
    static func orientationCheck() -> String {
        let w = CGFloat(Codec.width), h = CGFloat(Codec.height)
        let test = canvas(size: CGSize(width: w, height: h)) { ctx in
            let cg = ctx.cgContext
            cg.setFillColor(UIColor.white.cgColor)
            cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
            cg.setFillColor(UIColor.black.cgColor)
            cg.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
            cg.setFillColor(UIColor(red: 0.72, green: 0.11, blue: 0.14, alpha: 1).cgColor)
            cg.fill(CGRect(x: w - 10, y: h - 10, width: 10, height: 10))
        }
        guard let cg = test.cgImage else { return "方向自检失败：画不出位图" }
        let bytes = Codec.encode(cg, tricolor: true, dither: false)
        guard bytes.count == Proto.imageBytes else { return "方向自检失败：载荷 \(bytes.count) B" }
        func ink(_ plane: Int, _ x: Int, _ y: Int) -> Bool {
            let index = y * Codec.rowBytes + x / 8
            return bytes[plane * Codec.planeBytes + index] & UInt8(0x80 >> (x % 8)) != 0
        }
        let topLeftBlack = ink(0, 2, 2)
        let bottomLeftBlack = ink(0, 2, 209)
        let bottomRightRed = ink(1, 101, 209)
        let topRightRed = ink(1, 101, 2)
        if topLeftBlack && bottomRightRed && !bottomLeftBlack && !topRightRed {
            return "方向自检通过：左上黑、右下红，行序自上而下"
        }
        return "方向自检不对：左上黑 \(topLeftBlack) / 左下黑 \(bottomLeftBlack) / 右下红 \(bottomRightRed) / 右上红 \(topRightRed)"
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

    /// 输入已经是 104 × 212 物理方向的画面，这里只做三色量化。
    /// 位序：MSB 在前，index = y * 104 + x；1 = 该色有墨。
    /// redGain：红色浓度，越大红点越密（0.8 = 稀疏网点，2.0 = 近乎实心）。
    static func encode(_ canvas: CGImage, tricolor: Bool, dither: Bool, redGain: Double = 1.0) -> [UInt8] {
        let w = width, h = height
        var rgba = [UInt8](repeating: 255, count: w * h * 4)

        let drawn = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .high
            // 不能再翻转：CGContext 默认左下原点，图像顶行落在缓冲第 0 行，正是载荷要的行序。
            // 之前多加一次 translate/scale 会把整幅图上下颠倒。
            ctx.draw(canvas, in: CGRect(x: 0, y: 0, width: w, height: h))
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
                if tricolor {
                    let score = redScore(r, g, b)
                    if score > 0 {
                        // 红区做网点：置信度越高点越密，避免肤色、木色整片糊成红块；
                        // 红区里不再打黑点，否则红黑相叠会发脏。
                        let threshold = dither ? (bayer[y % 4][x % 4] + 0.5) / 16 : 0.5
                        if score * redGain >= threshold { red[index] |= bit }
                        continue
                    }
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

    /// 0…1 的红色置信度（0 = 不算红）。
    /// 用饱和度比 (r - max(g,b)) / r，而不是绝对差：肤色、木头这类 r 略高于 g/b 的颜色不会被判成红。
    private static func redScore(_ r: Double, _ g: Double, _ b: Double) -> Double {
        let chroma = (r - max(g, b)) / max(r, 1)
        return min(max((chroma - 0.46) / 0.34, 0), 1)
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
    @Published var mode: EditorMode = .image { didSet { rebuild() } }
    @Published var preview: UIImage?
    @Published var status = "还没有画面。选一张照片，或切到「文字」直接排版。"
    @Published var log = ""
    @Published var probeLog = ""
    @Published var busy = false
    @Published var position = 0
    @Published var showLog = false
    @Published var showProbe = false

    @Published var quarter = 0 { didSet { rebuild() } }
    @Published var landscape = false { didSet { rebuild() } }
    @Published var zoom: CGFloat = 1 { didSet { rebuild() } }
    @Published var offset: CGSize = .zero { didSet { rebuild() } }
    @Published var tricolor = true { didSet { rebuild() } }
    @Published var dither = false { didSet { rebuild() } }
    @Published var redLevel: CGFloat = 0.5 { didSet { rebuild() } }

    @Published var textSpec = TextSpec() { didSet { rebuild() } }
    @Published private(set) var sourceImage: UIImage?

    let push = PushState()
    private var sourceName = ""
    private var payloadLandscape = false
    private var pusher: PushReader?
    private var prober: FrameReader?

    init() {
        push.onPosition = { [weak self] value in self?.position = value }
        push.onBusy = { [weak self] value in self?.busy = value }
    }

    var payloadSize: Int { push.image.count }
    var imageId: UInt16 { push.id }
    var imageCrc: UInt32 { push.crc }
    var progressPercent: Int {
        min(100, Int(Double(position) / Double(Proto.imageBytes) * 100))
    }
    var redGain: Double { 0.8 + 1.2 * Double(redLevel) }

    func load(_ image: UIImage, name: String) {
        sourceImage = image
        sourceName = name
        mode = .image
        quarter = 0
        zoom = 1
        offset = .zero
        rebuild()
    }

    func loadEncoded(_ bytes: [UInt8], name: String) {
        guard bytes.count == Proto.imageBytes else {
            status = "EPD 文件长度不对：\(bytes.count) B，应为 \(Proto.imageBytes) B"
            return
        }
        sourceImage = nil
        sourceName = name
        payloadLandscape = false
        if mode != .image { mode = .image }
        apply(bytes, name: name)
    }

    func loadTestPattern() { loadEncoded(Proto.loadTestPattern(), name: "内置测试图") }

    func loadVariant() {
        let base = push.image.isEmpty ? Proto.loadTestPattern() : push.image
        sourceImage = nil
        sourceName = "测试图变体"
        payloadLandscape = false
        if mode != .image { mode = .image }
        apply(Proto.variantImage(base), name: "测试图变体")
    }

    func rotate90() {
        quarter = (quarter + 1) % 4
    }

    func resetFraming() {
        zoom = 1
        offset = .zero
    }

    func checkOrientation() {
        probeLog = Renderer.orientationCheck()
    }

    func applyTemplate(_ template: TextTemplate) {
        var spec = textSpec
        switch template {
        case .price:
            spec.text = "¥ 99.00"
            spec.size = 44
            spec.bold = true
            spec.align = 1
            spec.red = true
        case .name:
            spec.text = "GU440\n电子价签"
            spec.size = 20
            spec.bold = true
            spec.align = 1
            spec.red = false
        case .promo:
            spec.text = "限时特价\n原价 ¥129\n现价 ¥99"
            spec.size = 18
            spec.bold = true
            spec.align = 1
            spec.red = true
        }
        mode = .text
        textSpec = spec
    }

    private func rebuild() {
        if mode == .text {
            let spec = textSpec
            let design = Renderer.textCanvas(spec, landscape: landscape)
            finish(design, name: "文字")
            return
        }
        // 图片模式没有源图时（导入了 .epd），保留已载入的像素不动。
        guard let sourceImage else { return }
        let spec = EditSpec(quarter: quarter, landscape: landscape, zoom: zoom, offset: offset)
        let design = Renderer.imageCanvas(sourceImage, spec: spec)
        finish(design, name: sourceName.isEmpty ? "图片" : sourceName)
    }

    private func finish(_ design: UIImage?, name: String) {
        guard let design,
              let physical = Renderer.physical(design, landscape: landscape),
              let cg = physical.cgImage else {
            status = "渲染失败：画不出 104 × 212 的位图。"
            return
        }
        let bytes = Codec.encode(cg, tricolor: tricolor, dither: dither, redGain: redGain)
        guard bytes.count == Proto.imageBytes else {
            status = "编码失败：图像数据 \(bytes.count) B"
            return
        }
        payloadLandscape = landscape
        apply(bytes, name: name)
    }

    private func apply(_ bytes: [UInt8], name: String) {
        push.setPayload(bytes)
        position = 0
        let physical = Codec.preview(bytes)
        preview = Renderer.designOrientation(physical, landscape: payloadLandscape)
        let crc = push.crc
        let last = UserDefaults.standard.integer(forKey: "lastCommittedCrc")
        let same = last != 0 && UInt32(truncatingIfNeeded: last) == crc
        var text = "\(name) · 5,512 B · id \(push.id) · CRC \(String(format: "%08X", crc))"
        if payloadLandscape { text += "\n横屏排版，输出顺时针旋转 90°" }
        if same { text += "\n和上次推送的一样，价签不会重新刷屏" }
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
    @State private var showPreview = false
    @FocusState private var textFocused: Bool

    private var cropRatio: CGFloat {
        model.landscape ? 212.0 / 104.0 : 104.0 / 212.0
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    modePicker
                    if model.mode == .text {
                        textCard
                    } else if model.sourceImage != nil {
                        editorCard
                    } else {
                        pickCard
                    }
                    optionsCard
                    pushCard
                    logCard
                    probeCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("GU440 价签")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .top, spacing: 0) { progressHeader }
            .sheet(isPresented: $showPreview) { previewSheet }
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

    // MARK: 顶部进度（NFC 弹窗只挡下面，顶部始终可见）

    private var progressHeader: some View {
        VStack(spacing: 6) {
            HStack(spacing: 7) {
                Circle()
                    .fill(model.busy ? Color.accentColor : Color.gray.opacity(0.3))
                    .frame(width: 7, height: 7)
                Text(model.busy ? "正在推送，贴住价签" : (model.position > 0 ? "已暂停" : "推送进度"))
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 4)
                Text("\(model.position) / \(Proto.imageBytes) B · \(model.progressPercent)%")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: Double(model.position), total: Double(Proto.imageBytes))
                .tint(.accentColor)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var modePicker: some View {
        Picker("模式", selection: $model.mode) {
            Text("图片").tag(EditorMode.image)
            Text("文字").tag(EditorMode.text)
        }
        .pickerStyle(.segmented)
    }

    // MARK: 入口

    private var pickCard: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(white: 0.95))
                VStack(spacing: 10) {
                    Image(systemName: "photo.badge.plus")
                        .font(.system(size: 36, weight: .light))
                    Text("104 × 212 · 黑白红")
                        .font(.footnote)
                }
                .foregroundStyle(.secondary)
            }
            .frame(height: 170)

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
    }

    // MARK: 图片取景

    private var editorCard: some View {
        VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(white: 0.95))
                if let image = model.sourceImage {
                    CropCanvas(image: image,
                               quarter: model.quarter,
                               landscape: model.landscape,
                               zoom: $model.zoom,
                               offset: $model.offset)
                        .aspectRatio(cropRatio, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(8)
                }
            }
            .frame(height: model.landscape ? 186 : 336)

            HStack(spacing: 8) {
                Button {
                    model.rotate90()
                } label: {
                    Label("旋转 90°", systemImage: "rotate.right")
                }
                .buttonStyle(.bordered)

                Text("\(model.quarter * 90)°")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 34)

                Spacer()

                Button {
                    model.resetFraming()
                } label: {
                    Label("重置", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)

                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Image(systemName: "photo.on.rectangle")
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.small)

            HStack(spacing: 10) {
                Image(systemName: "minus.magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(value: $model.zoom, in: 1...5)
                Image(systemName: "plus.magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(String(format: "%.1fx", Double(model.zoom)))
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 36)
            }

            Text("拖动画面调整取景，双指或滑块缩放，框内就是价签上看到的内容。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: 文字排版

    private var textCard: some View {
        VStack(spacing: 12) {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(white: 0.97))
                TextEditor(text: $model.textSpec.text)
                    .font(.system(size: 15))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(height: 100)
                    .focused($textFocused)
            }
            .frame(height: 112)

            HStack(spacing: 8) {
                ForEach(TextTemplate.allCases) { template in
                    Button(template.title) { model.applyTemplate(template) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Text("字号")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(value: $model.textSpec.size, in: 8...60)
                Text("\(Int(model.textSpec.size))")
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 24)
            }

            HStack(spacing: 8) {
                Text("字高")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(value: $model.textSpec.heightScale, in: 1.0...5.0)
                Text(String(format: "%.2fx", Double(model.textSpec.heightScale)))
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 44)
            }

            HStack(spacing: 8) {
                Text("行距")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(value: $model.textSpec.lineSpacing, in: 0.8...2.2)
                Text(String(format: "%.2fx", Double(model.textSpec.lineSpacing)))
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 44)
            }

            HStack(spacing: 10) {
                Picker("对齐", selection: $model.textSpec.align) {
                    Image(systemName: "text.alignleft").tag(0)
                    Image(systemName: "text.aligncenter").tag(1)
                    Image(systemName: "text.alignright").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 150)

                Toggle("加粗", isOn: $model.textSpec.bold)
                    .font(.caption)

                Spacer(minLength: 0)
            }

            HStack(spacing: 18) {
                Toggle("红字", isOn: $model.textSpec.red)
                Toggle("反色（黑底白字）", isOn: $model.textSpec.invert)
                Spacer()
            }
            .font(.caption)
        }
    }

    // MARK: 输出选项

    private var optionsCard: some View {
        Group {
            if model.landscape {
                VStack(spacing: 12) {
                    resultThumb
                    controls
                }
            } else {
                HStack(alignment: .top, spacing: 14) {
                    resultThumb
                    controls
                }
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            Picker("色彩", selection: $model.tricolor) {
                Text("黑白红").tag(true)
                Text("纯黑白").tag(false)
            }
            .pickerStyle(.segmented)

            Picker("方向", selection: $model.landscape) {
                Text("竖屏").tag(false)
                Text("横屏").tag(true)
            }
            .pickerStyle(.segmented)

            HStack(spacing: 6) {
                Toggle("抖动", isOn: $model.dither)
                    .font(.footnote)
                Spacer()
                Text(model.landscape ? "212 × 104 排版" : "104 × 212 排版")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if model.tricolor {
                HStack(spacing: 8) {
                    Text("红色")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Slider(value: $model.redLevel, in: 0...1)
                    Text("\(Int(model.redLevel * 100))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 34)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var resultThumb: some View {
        Button {
            showPreview = true
        } label: {
            VStack(spacing: 5) {
                if model.landscape {
                    previewSurface
                        .aspectRatio(212.0 / 104.0, contentMode: .fit)
                        .frame(maxWidth: .infinity)
                } else {
                    previewSurface
                        .frame(width: 84, height: 168)
                }
                Text(model.landscape ? "屏上效果 · 212 × 104" : "屏上效果 · 104 × 212")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .disabled(model.preview == nil)
    }

    private var previewSurface: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(white: 0.97))
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.black.opacity(0.12), lineWidth: 1)
            if let preview = model.preview {
                Image(uiImage: preview)
                    .resizable()
                    .interpolation(.none)
                    .aspectRatio(preview.size.width / max(preview.size.height, 1), contentMode: .fit)
                    .padding(6)
            } else {
                Image(systemName: "photo")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var previewSheet: some View {
        NavigationStack {
            VStack(spacing: 14) {
                if let preview = model.preview {
                    Image(uiImage: preview)
                        .resizable()
                        .interpolation(.none)
                        .aspectRatio(preview.size.width / max(preview.size.height, 1), contentMode: .fit)
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(white: 0.97)))
                        .padding(.horizontal, 20)
                }
                Text(model.landscape
                     ? "212 × 104 排版，写入面板时顺时针转 90°"
                     : "104 × 212 · 5,512 B · 黑白红")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Spacer(minLength: 0)
            }
            .padding(.top, 16)
            .navigationTitle("屏上效果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { showPreview = false }
                }
            }
        }
    }

    // MARK: 推送

    private var pushCard: some View {
        VStack(spacing: 12) {
            Button {
                model.startPush()
            } label: {
                Label(model.position > 0 ? "继续推送（已传 \(model.position) B）" : "推送到价签",
                      systemImage: "wave.3.right")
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
                    Button("方向自检") { model.checkOrientation() }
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

// MARK: - 文字模板

enum TextTemplate: String, CaseIterable, Identifiable {
    case price
    case name
    case promo

    var id: String { rawValue }

    var title: String {
        switch self {
        case .price: return "价格"
        case .name: return "品名"
        case .promo: return "促销"
        }
    }
}

// MARK: - 取景画布

struct CropCanvas: View {
    let image: UIImage
    let quarter: Int
    let landscape: Bool
    @Binding var zoom: CGFloat
    @Binding var offset: CGSize

    @State private var liveZoom: CGFloat = 1
    @State private var liveOffset = CGSize.zero
    @State private var liveActive = false
    @State private var dragBase = CGSize.zero
    @State private var pinchBase: CGFloat = 1

    private var work: CGSize {
        CGSize(width: landscape ? 212 : 104, height: landscape ? 104 : 212)
    }

    var body: some View {
        GeometryReader { geo in
            let box = geo.size
            let s = box.width / max(work.width, 1)
            let p = RenderMath.placement(imageSize: image.size, quarter: quarter,
                                         zoom: liveActive ? liveZoom : zoom, work: work)
            let limit = CGSize(width: p.limit.width * s, height: p.limit.height * s)
            let base = liveActive
                ? liveOffset
                : CGSize(width: offset.width * s, height: offset.height * s)
            let placed = RenderMath.clamp(base, limit)

            ZStack {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: p.display.width * s, height: p.display.height * s)
                    .rotationEffect(.degrees(Double(quarter) * 90))
                    .offset(x: placed.width, y: placed.height)
            }
            .frame(width: box.width, height: box.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(drag(s: s, limit: limit))
            .simultaneousGesture(pinch(s: s, limit: limit))
        }
    }

    private func drag(s: CGFloat, limit: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                if !liveActive {
                    liveActive = true
                    liveZoom = zoom
                    dragBase = CGSize(width: offset.width * s, height: offset.height * s)
                    liveOffset = dragBase
                }
                liveOffset = RenderMath.clamp(
                    CGSize(width: dragBase.width + value.translation.width,
                           height: dragBase.height + value.translation.height),
                    limit)
            }
            .onEnded { _ in
                commit(s: s)
            }
    }

    private func pinch(s: CGFloat, limit: CGSize) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
                if !liveActive {
                    liveActive = true
                    pinchBase = zoom
                    liveZoom = zoom
                    liveOffset = CGSize(width: offset.width * s, height: offset.height * s)
                }
                liveZoom = min(max(pinchBase * value, 1), 5)
            }
            .onEnded { _ in
                commit(s: s)
            }
    }

    private func commit(s: CGFloat) {
        let p = RenderMath.placement(imageSize: image.size, quarter: quarter,
                                     zoom: liveZoom, work: work)
        let limit = CGSize(width: p.limit.width * s, height: p.limit.height * s)
        let value = RenderMath.clamp(liveOffset, limit)
        liveActive = false
        if abs(liveZoom - zoom) > 0.001 { zoom = liveZoom }
        offset = CGSize(width: value.width / max(s, 0.001),
                        height: value.height / max(s, 0.001))
    }
}
