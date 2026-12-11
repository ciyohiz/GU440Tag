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
    case clock
    case calendar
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

    /// 时钟：整屏大号 HH:MM，下面一行日期 + 星期。
    static func clockCanvas(_ time: Date, landscape: Bool) -> UIImage? {
        let work = CGSize(width: landscape ? 212 : 104, height: landscape ? 104 : 212)
        let comps = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .weekday], from: time)
        let hh = comps.hour ?? 0
        let mm = comps.minute ?? 0
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let weekday = comps.weekday ?? 1          // 1 = 周日
        let names = ["日", "一", "二", "三", "四", "五", "六"]
        let timeText = String(format: "%02d:%02d", hh, mm)
        let caption = String(format: "%02d-%02d 星期", month, day)
            + names[max(0, min(6, weekday - 1))]
        return canvas(size: work) { ctx in
            let cg = ctx.cgContext
            cg.setFillColor(UIColor.white.cgColor)
            cg.fill(CGRect(origin: .zero, size: work))
            let maxW = work.width - 10
            var point = work.height * 0.46
            var font = UIFont.monospacedDigitSystemFont(ofSize: point, weight: .bold)
            var tsize = (timeText as NSString).size(withAttributes: [.font: font])
            if tsize.width > maxW {
                point = max(point * maxW / tsize.width, 8)
                font = UIFont.monospacedDigitSystemFont(ofSize: point, weight: .bold)
                tsize = (timeText as NSString).size(withAttributes: [.font: font])
            }
            let captionFont = UIFont.systemFont(ofSize: max(9, min(work.width * 0.055, 14)),
                                                weight: .semibold)
            let capH = captionFont.lineHeight
            let gap: CGFloat = 3
            let blockH = tsize.height + gap + capH
            let top = max(2, (work.height - blockH) / 2)
            (timeText as NSString).draw(
                in: CGRect(x: (work.width - tsize.width) / 2, y: top,
                           width: tsize.width, height: tsize.height),
                withAttributes: [.font: font, .foregroundColor: UIColor.black])
            let csize = (caption as NSString).size(withAttributes: [.font: captionFont])
            (caption as NSString).draw(
                in: CGRect(x: (work.width - csize.width) / 2,
                           y: top + tsize.height + gap,
                           width: csize.width, height: capH),
                withAttributes: [.font: captionFont, .foregroundColor: UIColor.black])
        }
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
    private let preface: CalProto.Command?
    private var session: NFCTagReaderSession?
    private var finished = false
    private var started = Date()
    private var lines: [String] = []

    private var position = 0
    private var image: [UInt8] = []
    private var imageId: UInt16 = 0
    private var imageCrc: UInt32 = 0
    private var beginDone = false
    private var beginBusyRetries = 0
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
    private var prefaceDone = false
    private let prefaceOnly: Bool

    init(state: PushState, preface: CalProto.Command? = nil,
         prefaceOnly: Bool = false, _ emit: @escaping (String) -> Void) {
        self.state = state
        self.preface = preface
        self.prefaceOnly = prefaceOnly
        self.emit = emit
    }

    func start() {
        position = prefaceOnly ? 0 : state.position
        image = state.image
        beginBusyRetries = 0
        /* 固件 dispatch 对 id==0 的帧一律 BAD_ARGUMENT，纯命令模式也得给个非零 id。 */
        imageId = (prefaceOnly && state.id == 0) ? 1 : state.id
        imageCrc = state.crc
        guard !image.isEmpty || prefaceOnly else {
            emit("还没有图：先选一张")
            return
        }
        guard NFCTagReaderSession.readingAvailable else {
            emit("Core NFC 不可用：检查 NFC capability")
            return
        }
        state.setBusy(true)
        let msg = prefaceOnly ? "贴住价签，下发时钟（约 2 秒）"
            : (position > 0 ? "自动续传 \(position)/\(Proto.imageBytes) B"
                            : "贴住价签别动，整图约 40 秒")
        beginSession(msg)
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
            self.beginSession(self.prefaceOnly
                              ? "贴住价签，下发时钟（约 2 秒）"
                              : "自动续传 \(self.position)/\(Proto.imageBytes) B")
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
            session.alertMessage = self.prefaceOnly ? "已读到标签，正在下发时钟…" : "已读到标签"
            if self.lines.isEmpty {
                self.lines = ["UID \(mifare.identifier.map { String(format: "%02X", $0) }.joined(separator: " "))",
                              "id=\(self.imageId)  图 \(self.image.count) B  起点 \(self.position) B"]
            }
            self.show()
            if !self.prefaceDone, let pre = self.preface, self.position == 0 {
                let f = CalProto.frame(pre, id: self.imageId)
                /* 命令帧不需要等回执：固件收到就会刷屏，回执在刷屏期间常丢。
                   3 秒后无条件收尾，避免会话 60 秒超时后无限重开、弹窗反复出现。 */
                let g0 = self.generation
                Self.after(3.0) { [weak self] in
                    guard let self, g0 == self.generation, !self.finished else { return }
                    self.finished = true
                    self.lines.append("命令已发出，不再等回执；约 20 秒后看屏")
                    self.show()
                    session.alertMessage = "命令已发出"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        session.invalidate()
                    }
                }
                /* 固件在 5 s 深睡，第一次贴卡要等它醒，给足 12 s。 */
                let wait = self.firstFrame ? 12.0 : 6.0
                self.firstFrame = false
                self.exchange(mifare, f, timeout: wait) { result in
                    switch result {
                    case .success:
                        self.prefaceDone = true
                        if self.prefaceOnly {
                            self.lines.append("已下发时钟模式（mode=2），价签正在整屏刷新")
                            self.finished = true
                            self.show()
                            session.alertMessage = "时钟已下发，约 18 秒后刷新完成"
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                session.invalidate()
                            }
                            return
                        }
                        self.lines.append("已关闭日历自动刷新（mode=0）")
                        self.show()
                        self.startTransfer(mifare, session: session)
                    case .failure(let error):
                        if self.prefaceOnly {
                            /* 价签已经执行（屏会自己刷），回执丢了不该判失败。 */
                            self.lines.append("命令已发出，回执未收到（\(error.message)）")
                            self.lines.append("约 20 秒后看屏；没变就再贴一次")
                            self.finished = true
                            self.show()
                            session.alertMessage = "命令已发出，等待价签刷新"
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                session.invalidate()
                            }
                            return
                        }
                        self.fail(session, "\(self.prefaceOnly ? "下发时钟" : "关闭日历")失败：\(error.message)")
                    }
                }
                return
            }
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
                if error.code == 6 && self.beginBusyRetries < 20 {
                    self.beginBusyRetries += 1
                    self.lines.append("价签还在刷上一张（status 6），1.5 s 后重试 BEGIN（第 \(self.beginBusyRetries)/20 次）")
                    self.show()
                    Self.after(1.5) { self.sendBegin(mifare, session: session) }
                    return
                }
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
        if error.code == 6 && busyRetries < 12 {
            busyRetries += 1
            lines.append("价签忙（可能在刷屏），第 \(busyRetries)/12 次重试")
            show()
            Self.after(0.6) { self.sendNextData(mifare, session: session) }
            return
        }
        if error.code == 2 && !restartUsed {
            /* 价签重启/被人重传过：暂存没了，本机进度作废，从头重来。 */
            restartUsed = true
            lines.append("价签没有暂存图（已传 \(position) B 作废），从头传")
            show()
            position = 0
            state.setPosition(0)
            beginDone = false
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
        /* 失败后再点一次：重新走 BEGIN，让固件按新 id 重建暂存。 */
        beginDone = false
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
    @Published var clockTime: Date = Date() { didSet { rebuild() } }
    @Published private(set) var sourceImage: UIImage?

    let push = PushState()
    private var sourceName = ""
    private var payloadLandscape = false
    private var pusher: PushReader?
    private var prober: FrameReader?
    /// 批量改状态时抑制 didSet 连锁 rebuild，避免一次选图触发五六遍全量重渲染。
    private var updating = false
    private var pending = false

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
        // 相机原图动辄 4000×3000：先降到 1400 px 长边，后续每次取景/缩放
        // 都不用反复解码 48 MB 位图，主线程不再被几十秒的重排占住。
        let small = WriterModel.downscaled(image, maxSide: 1400)
        updating = true
        sourceImage = small
        sourceName = name
        mode = .image
        quarter = 0
        zoom = 1
        offset = .zero
        updating = false
        pending = false
        rebuild()
    }

    /// 长边超过 maxSide 时等比缩小（EXIF 方向已由 image.size 体现）。
    static func downscaled(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxSide, longest > 0 else { return image }
        let ratio = maxSide / longest
        let target = CGSize(width: max(floor(size.width * ratio), 1),
                            height: max(floor(size.height * ratio), 1))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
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
        if updating { pending = true; return }
        if mode == .calendar { return }
        if mode == .clock {
            let design = Renderer.clockCanvas(clockTime, landscape: landscape)
            finish(design, name: "时钟")
            return
        }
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

    /// 时钟页：只发一帧 CAL_SET(mode=2)，固件自己整屏画 HH:MM + 日期。
    /// 固件在收到这帧时刷一次，之后常驻，跨零点不会重绘。
    func syncClock() {
        let now = clockTime
        let epoch = UInt32(clamping: Int(now.timeIntervalSince1970))
        let rawTz = Double(TimeZone.current.secondsFromGMT(for: now)) / 3600.0
        let tz = max(-12, min(14, Int(rawTz.rounded())))
        let cmd = CalProto.setTime(epoch: epoch, tz: tz, mode: 2)
        pusher = PushReader(state: push, preface: cmd, prefaceOnly: true) { [weak self] text in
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
    @StateObject private var cal = CalendarModel()
    @State private var pickerItem: PhotosPickerItem?
    @State private var importing = false
    @State private var showPreview = false
    @State private var showCalPreview = false
    @State private var confirmErase = false
    @FocusState private var textFocused: Bool

    private var cropRatio: CGFloat {
        model.landscape ? 212.0 / 104.0 : 104.0 / 212.0
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    modePicker
                    if model.mode == .calendar {
                        calendarCard
                    } else if model.mode == .clock {
                        clockCard
                    } else if model.mode == .text {
                        textCard
                    } else if model.sourceImage != nil {
                        editorCard
                    } else {
                        pickCard
                    }
                    if model.mode != .calendar {
                        if model.mode != .clock {
                            optionsCard
                            pushCard
                        }
                        logCard
                        probeCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("GU440 价签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        FirmwareUpgradeView()
                    } label: {
                        Image(systemName: "arrow.up.doc")
                    }
                    .accessibilityLabel("固件升级")
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if model.mode == .calendar {
                    calendarHeader
                } else {
                    progressHeader
                }
            }
            .sheet(isPresented: $showPreview) { previewSheet }
            .sheet(isPresented: $showCalPreview) { calendarPreviewSheet }
            .alert("清除价签配置", isPresented: $confirmErase) {
                Button("清除", role: .destructive) { cal.eraseConfig() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将清空对时、周起始与自定义文字，屏幕停止自动更新。")
            }
        }
        .onChange(of: pickerItem) { item in
            guard let item else { return }
            Task {
                var loaded: UIImage?
                if let data = try? await item.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    // 解码与降采样都放后台，主线程只做一次排版编码。
                    loaded = await Task.detached(priority: .userInitiated) {
                        WriterModel.downscaled(image, maxSide: 1400)
                    }.value
                }
                await MainActor.run {
                    if let loaded { model.load(loaded, name: "相册图片") }
                    pickerItem = nil
                }
            }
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
                Text(model.busy
                     ? (model.mode == .clock ? "正在下发时钟命令，贴住价签" : "正在推送，贴住价签")
                     : (model.position > 0 ? "已暂停" : "推送进度"))
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 4)
                if model.mode == .clock {
                    Text("命令模式 · 不推图")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(model.position) / \(Proto.imageBytes) B · \(model.progressPercent)%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            if model.mode != .clock {
                ProgressView(value: Double(model.position), total: Double(Proto.imageBytes))
                    .tint(.accentColor)
            }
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
            Text("时钟").tag(EditorMode.clock)
            Text("日历").tag(EditorMode.calendar)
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

    // MARK: 时钟

    @State private var clockLandscapeInit = false

    private var clockCard: some View {
        VStack(spacing: 12) {
            HStack {
                Text("屏上效果 · \(model.landscape ? "212 × 104 横屏" : "104 × 212 竖屏")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("横屏", isOn: $model.landscape)
                    .font(.caption)
                    .fixedSize()
            }
            if let preview = model.preview {
                Image(uiImage: preview)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(preview.size.width / max(preview.size.height, 1), contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 230)
                    .background(Color(white: 0.97))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            HStack(spacing: 8) {
                Button {
                    model.clockTime = Date()
                } label: {
                    Label("用现在时间", systemImage: "clock.arrow.circlepath")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
                Text("只显示时分，日期自动带出")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            DatePicker("时间", selection: $model.clockTime, displayedComponents: .hourAndMinute)
                .datePickerStyle(.compact)
            Text("价签只能全刷（约 18.5 秒）：对时后固件每 5 分钟自己全刷一次更新 HH:MM，不用再贴卡；日期跨零点也会跟着走。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                model.syncClock()
            } label: {
                Label("同步到价签", systemImage: "dot.radiowaves.left.and.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.busy)

            Text(model.status)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .onAppear {
            // 这块屏默认横装，第一次进时钟页给横屏预览。
            if !clockLandscapeInit {
                clockLandscapeInit = true
                model.landscape = true
            }
        }
    }

    // MARK: 文字排版

    private var textCard: some View {
        VStack(spacing: 12) {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemBackground))
                TextEditor(text: $model.textSpec.text)
                    .font(.system(size: 15))
                    .foregroundStyle(.primary)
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
                Slider(value: $model.textSpec.size, in: 8...84)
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

    // MARK: 日历

    private var calendarHeader: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(cal.busy ? Color.accentColor : Color.gray.opacity(0.35))
                .frame(width: 7, height: 7)
            Text(cal.busy ? "正在同步，贴住价签别动" : "日历同步")
                .font(.caption.weight(.semibold))
            Spacer(minLength: 0)
            Text(cal.progressText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var calendarCard: some View {
        VStack(spacing: 14) {
            Button {
                showCalPreview = true
            } label: {
                VStack(spacing: 5) {
                    calendarPlate
                    Text("屏上效果 · 212 × 104 横屏")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .disabled(cal.preview == nil)

            VStack(spacing: 10) {
                Toggle("底栏文字", isOn: $cal.textEnabled)
                    .font(.footnote)
                    .onChange(of: cal.textEnabled) { _ in cal.rebuild() }

                HStack(spacing: 8) {
                    Text("内容")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("例如：元旦快乐", text: $cal.textValue)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: cal.textValue) { _ in cal.rebuild() }
                }

                Text("宋体 15 px，宽 ≤ 65 px，超宽自动缩字号")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                cal.sync()
            } label: {
                Label("同步到价签", systemImage: "wave.3.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(cal.busy)

            HStack(spacing: 8) {
                Button("读取价签状态") { cal.readStatus() }
                Button("立即刷新") { cal.redraw() }
                Button("清除配置") { confirmErase = true }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(cal.busy)

            Text(cal.status)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)

            if !cal.deviceText.isEmpty {
                Text(cal.deviceText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.black.opacity(0.04)))
            }

            if !cal.log.isEmpty {
                DisclosureGroup {
                    Text(cal.log)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                } label: {
                    Label("同步日志", systemImage: "text.alignleft")
                        .font(.subheadline)
                }
            }
        }
    }

    private var calendarPlate: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(white: 0.97))
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.black.opacity(0.12), lineWidth: 1)
            if let image = cal.preview {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.none)
                    .aspectRatio(212.0 / 104.0, contentMode: .fit)
                    .padding(6)
            } else {
                Image(systemName: "calendar")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
        .aspectRatio(212.0 / 104.0, contentMode: .fit)
    }

    private var calendarPreviewSheet: some View {
        NavigationStack {
            VStack(spacing: 14) {
                if let image = cal.preview {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.none)
                        .aspectRatio(212.0 / 104.0, contentMode: .fit)
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(white: 0.97)))
                        .padding(.horizontal, 20)
                }
                Text("212 × 104 横屏，写入面板时顺时针转 90°")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("预览为系统字体近似，屏上数字为 10×16 / 8×14 点阵")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.top, 16)
            .navigationTitle("日历效果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { showCalPreview = false }
                }
            }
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

// MARK: - 日历数据（与固件 calendar.c / 安卓 CalendarData 同源）

enum CalData {
    static let firstYear = 2020

    /// 农历正月一（1970-01-01 起的天数），2020–2036。
    static let lny: [Int] = [
        18286, 18670, 19024, 19379, 19763, 20117, 20501, 20855,
        21209, 21593, 21948, 22302, 22686, 23041, 23425, 23779, 24133,
    ]

    /// 每月大小：位 1 = 30 天，位 0 = 29 天。
    static let lmask: [Int] = [
        2718, 1366, 2741, 2778, 1746, 1893, 1829, 1611,
        1623, 3243, 1370, 1390, 2921, 3922, 2898, 2853,
    ]

    /// 低 4 位闰月序号（0 无闰），高位闰月大小。
    static let lleap: [Int] = [4, 0, 0, 2, 0, 6, 0, 0, 5, 0, 0, 3, 0, 11, 0, 0]

    static let red = UIColor(red: 200.0 / 255.0, green: 16.0 / 255.0,
                             blue: 46.0 / 255.0, alpha: 1)

    static let monthNames = ["正", "二", "三", "四", "五", "六",
                             "七", "八", "九", "十", "冬", "腊"]
    static let dayNames = ["一", "二", "三", "四", "五", "六",
                           "七", "八", "九", "十"]
    static let weekdayNames = ["日", "一", "二", "三", "四", "五", "六"]

    static func mod7(_ value: Int) -> Int {
        ((value % 7) + 7) % 7
    }

    static func isLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
    }

    static func monthDays(_ year: Int, _ month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        default: return isLeapYear(year) ? 29 : 28
        }
    }

    /// 日序号 → [年, 月, 日]。
    static func civilFromDays(_ days: Int) -> [Int] {
        var rest = days
        var year = 1970
        while true {
            let length = isLeapYear(year) ? 366 : 365
            if rest < length { break }
            rest -= length
            year += 1
        }
        var month = 1
        while month < 12 && rest >= monthDays(year, month) {
            rest -= monthDays(year, month)
            month += 1
        }
        return [year, month, rest + 1]
    }

    /// 本地日期 → 日序号（取本地年月日，按 UTC 零点折算）。
    static func dayNumber(_ date: Date) -> Int {
        let local = Calendar.current.dateComponents([.year, .month, .day], from: date)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        var parts = DateComponents()
        parts.year = local.year
        parts.month = local.month
        parts.day = local.day
        guard let base = utc.date(from: parts) else { return 0 }
        return Int((base.timeIntervalSince1970 / 86400).rounded(.down))
    }

    /// 日序号 → 本地中午的 Date，供 DatePicker 显示。
    static func localDate(fromDay day: Int) -> Date? {
        let ymd = civilFromDays(day)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        var parts = DateComponents()
        parts.year = ymd[0]
        parts.month = ymd[1]
        parts.day = ymd[2]
        parts.hour = 12
        return cal.date(from: parts)
    }

    static func lunar(_ day: Int) -> (month: Int, day: Int, leap: Bool) {
        var value = day
        if value < lny[0] { value = lny[0] }
        if value >= lny[lny.count - 1] { value = lny[lny.count - 1] - 1 }
        var index = 0
        while index + 1 < lny.count && value >= lny[index + 1] { index += 1 }
        var offset = value - lny[index]
        let mask = lmask[index]
        let leapMonth = lleap[index] & 0x0F
        let leapBig = (lleap[index] >> 4) & 0x01
        for month in 1...12 {
            let length = ((mask >> (month - 1)) & 1) == 1 ? 30 : 29
            if offset < length { return (month, offset + 1, false) }
            offset -= length
            if month == leapMonth {
                let leapLength = leapBig == 1 ? 30 : 29
                if offset < leapLength { return (month, offset + 1, true) }
                offset -= leapLength
            }
        }
        return (12, 30, false)
    }

    static func nextLunarNewYear(after day: Int) -> Int? {
        lny.first { $0 > day }
    }

    static func lunarMonthLabel(_ month: Int, leap: Bool) -> String {
        "农历" + (leap ? "闰" : "") + monthNames[max(0, min(11, month - 1))] + "月"
    }

    static func lunarDayLabel(_ day: Int) -> String {
        if day <= 10 { return "初" + dayNames[max(0, min(9, day - 1))] }
        if day <= 19 { return "十" + dayNames[max(0, min(9, day - 11))] }
        if day == 20 { return "二十" }
        if day <= 29 { return "廿" + dayNames[max(0, min(9, day - 21))] }
        return "三十"
    }

    // 节假日：低 12 位 (月 << 8) | 日，0x1000 = 调休上班。
    private static func restSpan(_ month: Int, _ from: Int, _ to: Int) -> [Int] {
        (from...to).map { (month << 8) | $0 }
    }

    private static func workDay(_ month: Int, _ day: Int) -> Int {
        ((month | 0x10) << 8) | day
    }

    /// 国办发明电〔2025〕7号（2026）与〔2026〕10号（2027）。
    static func holidays(_ year: Int) -> [Int]? {
        switch year {
        case 2026:
            var list: [Int] = []
            list += restSpan(1, 1, 3)
            list += restSpan(2, 15, 23)
            list += restSpan(4, 4, 6)
            list += restSpan(5, 1, 5)
            list += restSpan(6, 19, 21)
            list += restSpan(9, 25, 27)
            list += restSpan(10, 1, 7)
            list += [workDay(1, 4), workDay(2, 14), workDay(2, 28),
                     workDay(5, 9), workDay(9, 20), workDay(10, 10)]
            return list
        case 2027:
            var list: [Int] = []
            list += restSpan(1, 1, 3)
            list += restSpan(2, 5, 13)
            list += restSpan(4, 3, 5)
            list += restSpan(5, 1, 5)
            list += restSpan(6, 9, 9)
            list += restSpan(9, 15, 15)
            list += restSpan(10, 1, 7)
            list += [workDay(1, 31), workDay(2, 14), workDay(5, 8),
                     workDay(9, 26), workDay(10, 9)]
            return list
        default:
            return nil
        }
    }

    /// 命中的节假日：true = 休，false = 班，nil = 普通日。
    static func holidayMark(_ month: Int, _ day: Int, _ list: [Int]?) -> Bool? {
        guard let list else { return nil }
        let key = (month << 8) | day
        for entry in list where (entry & 0x0FFF) == key {
            return (entry & 0x1000) == 0
        }
        return nil
    }

    // MARK: 预览

    /// 212 × 104 横屏预览，坐标与固件版面常量一致（v1.2.11 版式）。
    static func previewImage(day: Int,
                             text: (w: Int, h: Int, data: [UInt8])? = nil) -> UIImage {
        let size = CGSize(width: 212, height: 104)
        return UIGraphicsImageRenderer(size: size).image { renderer in
            let cg = renderer.cgContext
            UIColor.white.setFill()
            cg.fill(CGRect(origin: .zero, size: size))

            func songti(_ point: CGFloat) -> UIFont {
                UIFont(name: "STSongti-SC-Bold", size: point)
                    ?? UIFont(name: "Songti SC", size: point)
                    ?? UIFont.systemFont(ofSize: point, weight: .bold)
            }

            func put(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat,
                     _ point: CGFloat, _ color: UIColor = .black,
                     _ align: NSTextAlignment = .center, lift: CGFloat = 0.18) {
                let style = NSMutableParagraphStyle()
                style.alignment = align
                style.lineBreakMode = .byClipping
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: songti(point),
                    .foregroundColor: color,
                    .paragraphStyle: style,
                ]
                (text as NSString).draw(
                    in: CGRect(x: x, y: y - point * lift, width: width, height: point * 1.4),
                    withAttributes: attrs)
            }

            let ymd = civilFromDays(day)
            let year = ymd[0]
            let month = ymd[1]
            let today = ymd[2]
            let dim = monthDays(year, month)
            let offset = mod7(day - (today - 1) + 4)

            // 左块：年 4 位黑（y2，16x26）/ 月 2 位红（y46，28x40）/ 自定义文字（y76）
            put(String(format: "%04d", year), 0, 2, 65, 16, .black, .left)
            put(String(format: "%02d", month), 0, 46, 65, 36, red, .center)

            if let text {
                let tx = (65 - CGFloat(text.w)) / 2
                cg.setFillColor(UIColor.black.cgColor)
                for col in 0..<text.w {
                    let bits = (UInt16(text.data[col * 2]) << 8) | UInt16(text.data[col * 2 + 1])
                    for yy in 0..<text.h where bits & (0x8000 >> UInt16(yy)) != 0 {
                        cg.fill(CGRect(x: tx + CGFloat(col), y: 76 + CGFloat(yy),
                                       width: 1, height: 1))
                    }
                }
            }

            cg.setFillColor(UIColor.black.cgColor)
            cg.fill(CGRect(x: 66, y: 2, width: 1, height: 102))

            // 右块：周行（周日首）/ 6×7 网格
            for i in 0..<7 {
                let color: UIColor = (i == 0 || i == 6) ? red : .black
                put(weekdayNames[i], 71 + CGFloat(i) * 20, 2, 20, 12, color)
            }

            for row in 0..<6 {
                for col in 0..<7 {
                    let value = row * 7 + col - offset + 1
                    guard value >= 1, value <= dim else { continue }
                    let cx = 71 + CGFloat(col) * 20
                    let cy = 14 + CGFloat(row) * 15
                    let weekday = col
                    if value == today {
                        cg.setFillColor(UIColor.black.cgColor)
                        cg.fill(CGRect(x: cx, y: cy, width: 20, height: 15))
                    }
                    let color: UIColor = value == today
                        ? .white
                        : ((weekday == 0 || weekday == 6) ? red : .black)
                    put(String(value), cx, cy, 20, 15, color)
                }
            }
        }
    }

    /// 底部自定义文字 → 1 bpp 列优先位图（w ≤ 65，h = 16，每列 2 B 高位对齐）。
    static func textBitmap(_ text: String) -> (w: Int, h: Int, data: [UInt8])? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let height = 16
        let songtiBold: (CGFloat) -> UIFont = { p in
            UIFont(name: "STSongti-SC-Bold", size: p)
                ?? UIFont(name: "Songti SC", size: p)
                ?? UIFont.systemFont(ofSize: p, weight: .bold)
        }
        var point: CGFloat = 15
        var width = (trimmed as NSString).size(withAttributes: [
            .font: songtiBold(point),
        ]).width
        if width > 63 {
            point = max(6, point * 63 / width)
            width = (trimmed as NSString).size(withAttributes: [
                .font: songtiBold(point),
            ]).width
        }
        let w = max(1, min(65, Int(ceil(width)) + 1))
        let font = songtiBold(point)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.black,
        ]
        let image = UIGraphicsImageRenderer(
            size: CGSize(width: CGFloat(w), height: CGFloat(height))).image { renderer in
            UIColor.white.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(height)))
            (trimmed as NSString).draw(
                in: CGRect(x: 0, y: (CGFloat(height) - font.lineHeight) / 2,
                           width: CGFloat(w), height: font.lineHeight),
                withAttributes: attrs)
        }
        guard let cg = image.cgImage else { return nil }
        var pixels = [UInt8](repeating: 255, count: w * height)
        pixels.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress,
                  let context = CGContext(data: base, width: w, height: height,
                                          bitsPerComponent: 8, bytesPerRow: w,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(height)))
        }
        var data = [UInt8](repeating: 0, count: w * 2)
        for col in 0..<w {
            var bits: UInt16 = 0
            for row in 0..<height where pixels[row * w + col] < 128 {
                bits |= UInt16(0x8000 >> UInt16(row))
            }
            data[col * 2] = UInt8(bits >> 8)
            data[col * 2 + 1] = UInt8(bits & 0xFF)
        }
        return (w, height, data)
    }
}

// MARK: - 日历命令（op 13 / 14 / 15）

enum CalProto {
    static let opSet: UInt8 = 13
    static let opGet: UInt8 = 14
    static let opCtrl: UInt8 = 15

    struct Command {
        let op: UInt8
        let position: UInt16
        let payload: [UInt8]
        let block: UInt8
    }

    static func short(_ op: UInt8, _ payload: [UInt8]) -> Command {
        Command(op: op, position: 0, payload: payload, block: 20)
    }

    static func setTime(epoch: UInt32, tz: Int, mode: UInt8) -> Command {
        short(opSet, [
            0x20,
            UInt8((epoch >> 24) & 0xFF), UInt8((epoch >> 16) & 0xFF),
            UInt8((epoch >> 8) & 0xFF), UInt8(epoch & 0xFF),
            UInt8(bitPattern: Int8(clamping: tz)),
            mode,
        ])
    }

    /// 0x22 文字位图流：epoch(4, 固定 0) + w + h + 列优先 2B/列。
    static func textStream(_ text: (w: Int, h: Int, data: [UInt8])) -> [Command] {
        var stream: [UInt8] = [0, 0, 0, 0,
                               UInt8(text.w & 0xFF), UInt8(text.h & 0xFF)]
        stream += text.data
        return chunks(0x22, stream)
    }

    static func clearText() -> Command {
        short(opSet, [0x22, 0xFF])
    }

    static func redraw() -> Command { short(opCtrl, [1]) }
    static func erase() -> Command { short(opCtrl, [2]) }
    static func getStatus() -> Command { short(opGet, []) }

    /// 流式载荷按 47 B 一帧切，position 为流内偏移。
    private static func chunks(_ sub: UInt8, _ stream: [UInt8]) -> [Command] {
        var out: [Command] = []
        var position = 0
        while position < stream.count {
            let count = min(47, stream.count - position)
            var payload: [UInt8] = [sub]
            payload.append(contentsOf: stream[position..<(position + count)])
            out.append(Command(op: opSet, position: UInt16(position),
                               payload: payload, block: 48))
            position += count
        }
        return out
    }

    /// 帧长 12 + 块长：48 B 块 → 60 B 帧，20 B 块 → 32 B 帧。
    static func frame(_ command: Command, id: UInt16) -> [UInt8] {
        let total = 12 + Int(command.block)
        var f = [UInt8](repeating: 0, count: total)
        f[0] = 0x45; f[1] = 0x50; f[2] = 0x44; f[3] = 0x31
        f[4] = command.op | (command.block == 48 ? 0x10 : 0x00)
        f[6] = UInt8(id & 0xFF); f[7] = UInt8(id >> 8)
        f[8] = UInt8(command.position & 0xFF); f[9] = UInt8(command.position >> 8)
        for (i, value) in command.payload.enumerated() where 10 + i < total {
            f[10 + i] = value
        }
        let crc = Proto.crc16(f, total - 2)
        f[total - 2] = UInt8(crc & 0xFF)
        f[total - 1] = UInt8(crc >> 8)
        return f
    }

    static func valid(_ request: [UInt8], _ reply: Data) -> Bool {
        let total = request.count
        guard reply.count >= 64, total >= 12 else { return false }
        let r = [UInt8](reply)
        guard r[0] == 0x41, r[1] == 0x43, r[2] == 0x4B, r[3] == 0x31 else { return false }
        guard r[4] == request[4], r[6] == request[6], r[7] == request[7],
              r[8] == request[8], r[9] == request[9] else { return false }
        guard Proto.u16(reply, total - 2) == Proto.crc16(r, total - 2) else { return false }
        for i in total..<64 where r[i] != 0 { return false }
        return true
    }

    static func message(_ status: UInt8) -> String {
        switch status {
        case 1: return "价签拒绝这条日历命令（参数无效，或固件不是日历版）。"
        case 2: return "价签日历状态不匹配：尚未对时或传输状态已过期。"
        case 3: return "价签收到的流分块位置不匹配，请重新同步。"
        case 4: return "价签保存日历配置失败。"
        case 6: return "价签正在刷新屏幕，请稍后再试。"
        default: return "价签报告未知状态 \(status)。"
        }
    }
}

// MARK: - 日历状态

struct CalStatus {
    var mode = 0
    var tz = 0
    var timeValid = false
    var day = 0
    var sod = 0
    var holYear = 0
    var holCount = 0
    var cdDay = 0xFFFF
    var cdW = 0
    var cdH = 0
    var lastDay = 0
    var patch = 0
    var flags = 0

    /// CAL_GET 的 19 B 状态在回帧 reply[10..28]。
    init(reply: Data) {
        let p = [UInt8](reply)
        func byte(_ i: Int) -> Int { i < p.count ? Int(p[i]) : 0 }
        func be(_ i: Int) -> Int {
            i + 1 < p.count ? (Int(p[i]) << 8) | Int(p[i + 1]) : 0
        }
        mode = byte(10)
        tz = Int(Int8(truncatingIfNeeded: byte(11)))
        timeValid = byte(13) != 0
        day = be(14)
        sod = be(16)
        holYear = be(18)
        holCount = byte(20)
        cdDay = be(21)
        cdW = byte(23)
        cdH = byte(24)
        lastDay = be(25)
        patch = byte(27)
        flags = byte(28)
    }

    func describe() -> String {
        var text = "固件补丁 \(patch) · "
        guard timeValid else { return text + "尚未对时" }
        let ymd = CalData.civilFromDays(day)
        text += String(format: "设备时间 %04d-%02d-%02d %02d:%02d:%02d",
                       ymd[0], ymd[1], ymd[2], sod / 3600, sod / 60 % 60, sod % 60)
        text += " · 时区 \(tz >= 0 ? "+" : "")\(tz)"
        text += mode == 1 ? " · 日历模式" : " · 图片模式"
        if flags & 1 != 0 { text += " · 待刷新" }
        if flags & 2 != 0 {
            let e = (flags >> 3) & 0x0F
            text += e != 0 ? " · 上次面板刷新失败(E\(e))" : " · 上次面板刷新失败"
        }
        return text
    }
}

// MARK: - 日历 NFC 会话

final class CalendarReader: NSObject, NFCTagReaderSessionDelegate {
    private enum Failure: Error {
        case busy
        case wrongState
        case other(String)
    }

    private let commands: [CalProto.Command]
    private let sessionId = UInt16.random(in: 1...0xFFFF)
    private let onLog: (String) -> Void
    private let onProgress: (Int) -> Void
    private let onFinish: (CalStatus?, String?) -> Void

    private var session: NFCTagReaderSession?
    private var finished = false
    private var index = 0
    private var restarted = false
    private var busyRetries = 0
    private var waitingForWake = true
    private var status: CalStatus?

    init(commands: [CalProto.Command],
         onLog: @escaping (String) -> Void,
         onProgress: @escaping (Int) -> Void,
         onFinish: @escaping (CalStatus?, String?) -> Void) {
        self.commands = commands
        self.onLog = onLog
        self.onProgress = onProgress
        self.onFinish = onFinish
    }

    func start() {
        guard NFCTagReaderSession.readingAvailable else {
            finishEarly("Core NFC 不可用：检查 NFC capability 与 entitlement。")
            return
        }
        guard let created = NFCTagReaderSession(pollingOption: [.iso14443],
                                                delegate: self, queue: nil) else {
            finishEarly("NFC 会话创建失败。")
            return
        }
        created.alertMessage = "把手机贴在已供电的价签上，保持不动。"
        session = created
        created.begin()
    }

    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        guard !finished else { return }
        finished = true
        let text: String
        if let nfcError = error as? NFCReaderError,
           nfcError.code == .readerSessionInvalidationErrorUserCanceled {
            text = "已取消。"
        } else {
            text = "NFC 中断：\(error.localizedDescription)"
        }
        emitFinish(status, text)
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard !finished else { return }
        guard let first = tags.first, case let .miFare(tag) = first else {
            session.invalidate(errorMessage: "请贴 GU440 价签。")
            return
        }
        session.connect(to: first) { [weak self] error in
            guard let self, !self.finished else { return }
            if let error {
                self.stop(session, message: "连接失败：\(error.localizedDescription)")
                return
            }
            self.emitLog("已连接，共 \(self.commands.count) 条命令")
            self.send(tag, session: session)
        }
    }

    private func send(_ tag: NFCMiFareTag, session: NFCTagReaderSession) {
        guard !finished else { return }
        guard index < commands.count else {
            finished = true
            session.alertMessage = "完成"
            session.invalidate()
            emitFinish(status, nil)
            return
        }
        let command = commands[index]
        exchange(tag, command, attempt: 0) { [weak self] result in
            guard let self, !self.finished else { return }
            switch result {
            case .success(let reply):
                self.waitingForWake = false
                self.busyRetries = 0
                if command.op == CalProto.opGet, reply.count >= 29 {
                    let value = CalStatus(reply: reply)
                    self.status = value
                    self.emitLog("状态：\(value.describe())")
                }
                self.index += 1
                self.emitProgress(self.index)
                self.send(tag, session: session)
            case .failure(.busy):
                self.busyRetries += 1
                if self.busyRetries > 4 {
                    self.stop(session, message: CalProto.message(6))
                } else {
                    self.emitLog("价签忙，120 ms 后重试")
                    Self.after(0.12) { self.send(tag, session: session) }
                }
            case .failure(.wrongState):
                if self.restarted {
                    self.stop(session, message: "价签状态不匹配，请重新点一次同步。")
                } else {
                    self.restarted = true
                    self.index = 0
                    self.emitLog("价签传输状态过期，整段重发一次")
                    self.send(tag, session: session)
                }
            case .failure(.other(let message)):
                self.stop(session, message: message)
            }
        }
    }

    /// 轮询会话寄存器 → 写 64 B SRAM → 等 ACK1 → 读回邮箱。
    private func exchange(_ tag: NFCMiFareTag, _ command: CalProto.Command, attempt: Int,
                          done: @escaping (Result<Data, Failure>) -> Void) {
        let frame = CalProto.frame(command, id: sessionId)
        let baseTimeout: TimeInterval = command.op == CalProto.opCtrl ? 4.0
            : (command.op == CalProto.opSet ? 2.5 : 1.2)
        let timeout = waitingForWake ? 12.0 : baseTimeout
        var sent = false
        var lastError = "没有收到价签固件的有效回应。"
        let deadline = Date().addingTimeInterval(timeout)

        func step(_ delay: TimeInterval) {
            if delay > 0 {
                Self.after(delay) { step(0) }
                return
            }
            guard !self.finished else { return }
            if Date() > deadline {
                if self.waitingForWake {
                    done(.failure(.other("等待价签唤醒超时，请保持贴近已供电的价签。")))
                } else if attempt + 1 < 3 {
                    self.exchange(tag, command, attempt: attempt + 1, done: done)
                } else {
                    done(.failure(.other(lastError)))
                }
                return
            }
            self.transceive(tag, [0x3A, 0xEC, 0xED]) { regs, error in
                if let error { lastError = error }
                if let regs, regs.count >= 8 {
                    let mode = regs[0] & 0x41
                    let ns = regs[6]
                    if mode == 0x40 && (ns & 0x08) != 0 {
                        self.transceive(tag, [0x3A, 0xF0, 0xFF]) { reply, error2 in
                            if let error2 { lastError = error2 }
                            if let reply, CalProto.valid(frame, reply) {
                                let code = reply[5]
                                if code == 0 {
                                    done(.success(reply))
                                } else if code == 6 {
                                    done(.failure(.busy))
                                } else if code == 2 {
                                    done(.failure(.wrongState))
                                } else {
                                    done(.failure(.other(CalProto.message(code))))
                                }
                            } else {
                                step(0.002)
                            }
                        }
                        return
                    }
                    if !sent && mode == 0x41 && (ns & 0x10) == 0 {
                        sent = true
                        let packet = [0xA6, 0xF0, 0xFF] + frame
                            + [UInt8](repeating: 0, count: 64 - frame.count)
                        self.transceive(tag, packet) { ack, error3 in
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

    private func transceive(_ tag: NFCMiFareTag, _ bytes: [UInt8],
                           _ done: @escaping (Data?, String?) -> Void) {
        tag.sendMiFareCommand(commandPacket: Data(bytes)) { data, error in
            if let error {
                done(nil, error.localizedDescription)
            } else {
                done(data, nil)
            }
        }
    }

    private func stop(_ session: NFCTagReaderSession, message: String) {
        guard !finished else { return }
        finished = true
        emitLog(message)
        session.invalidate(errorMessage: message)
        emitFinish(status, message)
    }

    private func finishEarly(_ message: String) {
        finished = true
        emitFinish(nil, message)
    }

    private func emitLog(_ text: String) {
        DispatchQueue.main.async { self.onLog(text) }
    }

    private func emitProgress(_ value: Int) {
        DispatchQueue.main.async { self.onProgress(value) }
    }

    private func emitFinish(_ status: CalStatus?, _ error: String?) {
        DispatchQueue.main.async { self.onFinish(status, error) }
    }

    private static func after(_ seconds: TimeInterval, _ block: @escaping () -> Void) {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: block)
    }
}

// MARK: - 日历视图模型

final class CalendarModel: ObservableObject {
    @Published var textEnabled = true
    @Published var textValue = "元旦快乐"
    @Published var preview: UIImage?
    @Published var status = "贴住价签后点「同步到价签」，约 2 秒写完。"
    @Published var progressText = "—"
    @Published var deviceText = ""
    @Published var log = ""
    @Published private(set) var busy = false

    private var reader: CalendarReader?
    private var successText = ""

    init() {
        rebuild()
    }

    func rebuild() {
        let day = CalData.dayNumber(Date())
        var text: (w: Int, h: Int, data: [UInt8])?
        if textEnabled {
            let value = textValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                text = CalData.textBitmap(value)
            }
        }
        preview = CalData.previewImage(day: day, text: text)
    }

    func sync() {
        guard !busy else { return }
        let now = Date()
        let epoch = UInt32(clamping: Int(now.timeIntervalSince1970))
        let rawTz = Double(TimeZone.current.secondsFromGMT(for: now)) / 3600.0
        let tz = max(-12, min(14, Int(rawTz.rounded())))
        var commands: [CalProto.Command] = [
            CalProto.setTime(epoch: epoch, tz: tz, mode: 1),
        ]
        let value = textValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if textEnabled, !value.isEmpty, let bitmap = CalData.textBitmap(value) {
            commands += CalProto.textStream(bitmap)
        } else {
            commands.append(CalProto.clearText())
        }
        commands.append(CalProto.getStatus())
        run(commands, success: "同步完成，价签开始渲染并全刷（约 18 秒）。")
    }

    func readStatus() {
        guard !busy else { return }
        run([CalProto.getStatus()], success: "读取完成。")
    }

    func redraw() {
        guard !busy else { return }
        run([CalProto.redraw()], success: "已收到重绘指令，可移开手机等全刷（约 18 秒）。")
    }

    func eraseConfig() {
        guard !busy else { return }
        run([CalProto.erase()], success: "价签配置已清除，屏幕停止自动更新。")
    }

    private func run(_ commands: [CalProto.Command], success: String) {
        busy = true
        successText = success
        log = ""
        deviceText = ""
        progressText = "0/\(commands.count)"
        status = "把手机贴在已供电的价签上并保持不动。"
        let reader = CalendarReader(
            commands: commands,
            onLog: { [weak self] text in
                guard let self else { return }
                self.log = self.log.isEmpty ? text : self.log + "\n" + text
            },
            onProgress: { [weak self] done in
                self?.progressText = "\(done)/\(commands.count)"
            },
            onFinish: { [weak self] status, error in
                self?.finish(status, error)
            }
        )
        self.reader = reader
        reader.start()
    }

    private func finish(_ status: CalStatus?, _ error: String?) {
        busy = false
        reader = nil
        if let error {
            self.status = error
        } else {
            self.status = successText
        }
        if let status {
            deviceText = status.describe()
        }
    }
}
