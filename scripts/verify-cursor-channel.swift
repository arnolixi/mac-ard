// 独立光标通道可行性验证，仅手动运行，不编入 MacARD。
// 在两个本地 socket pair 上分别传输一次性图像资产与可丢弃的位置更新。
// 仅读取 AppKit 内置图像，不抓屏，不读取其他应用的指针，不投递系统事件。
import AppKit
import Darwin
import Foundation

struct Shape: Codable {
    let id: UInt8
    let png: Data
    let size: CGSize
    let hotspot: CGPoint

    init(_ id: UInt8, _ cursor: NSCursor) {
        self.id = id
        size = cursor.image.size
        hotspot = cursor.hotSpot
        guard let data = cursor.image.tiffRepresentation,
              let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]),
              png.count < 256 * 1024 else { fatalError("光标图像不可用") }
        self.png = png
    }
}

struct Position: Codable {
    let display: UInt32
    let sequence: UInt32
    let shape: UInt8
    let point: CGPoint
    let visible: Bool
}

struct Overlay {
    var display: UInt32
    var sequence: UInt32 = 0
    var cache: [UInt8: Shape] = [:]
    var last: Position?

    mutating func receive(_ position: Position) {
        guard position.display == display, position.sequence > sequence else { return }
        sequence = position.sequence
        last = position
    }

    // 坐标系均以左上角为原点，位置是归一化坐标，图像和热点的单位是远程逻辑点。
    func drawRect(viewport: CGRect, desktop: CGSize) -> CGRect? {
        guard let p = last, p.display == display, p.visible, let shape = cache[p.shape] else { return nil }
        let sx = viewport.width / desktop.width
        let sy = viewport.height / desktop.height
        return CGRect(x: viewport.minX + p.point.x * viewport.width - shape.hotspot.x * sx,
                      y: viewport.minY + p.point.y * viewport.height - shape.hotspot.y * sy,
                      width: shape.size.width * sx, height: shape.size.height * sy)
    }
}

final class LocalChannel {
    private let tx: FileHandle
    private let rx: FileHandle
    private(set) var bytes = 0
    private(set) var packets = 0
    init(_ type: Int32) {
        var pair = [Int32](repeating: -1, count: 2)
        precondition(socketpair(AF_UNIX, type, 0, &pair) == 0)
        tx = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        rx = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
    }
    func roundTrip<T: Codable>(_ value: T) throws -> T {
        let payload = try JSONEncoder().encode(value)
        // 每次只允许一个在途样本，按已知长度读取，验证不依赖网络时序。
        let sender = tx
        DispatchQueue.global().async { try! sender.write(contentsOf: payload) }
        var data = Data()
        while data.count < payload.count {
            guard let part = try rx.read(upToCount: payload.count - data.count), !part.isEmpty else {
                fatalError("测试通道提前结束")
            }
            data.append(part)
        }
        packets += 1
        bytes += data.count
        return try JSONDecoder().decode(T.self, from: data)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let assets = LocalChannel(SOCK_STREAM)
let positions = LocalChannel(SOCK_DGRAM)
let shapes: [NSCursor] = [.arrow, .iBeam, .pointingHand, .resizeLeftRight, .resizeUpDown]
let desktop = CGSize(width: 2560, height: 1440)
var overlay = Overlay(display: 7)
func move(_ seq: UInt32, _ shape: UInt8, visible: Bool = true, display: UInt32 = 7) throws {
    let p = Position(display: display, sequence: seq, shape: shape,
                     point: CGPoint(x: Double(seq % 150) / 150, y: 0.625), visible: visible)
    overlay.receive(try positions.roundTrip(p))
}

for (index, cursor) in shapes.enumerated() {
    let id = UInt8(index)
    let shape = Shape(id, cursor)
    let start = UInt32(index * 200 + 1)
    try move(start, id)
    precondition(overlay.drawRect(viewport: .zero, desktop: desktop) == nil)
    let copy = try assets.roundTrip(shape)
    precondition(copy.png == shape.png && copy.size == shape.size && copy.hotspot == shape.hotspot)
    precondition(NSImage(data: copy.png) != nil)
    overlay.cache[id] = copy
    for n in 0..<120 {
        try move(start + 1 + UInt32(n), id)
        for screen in [CGRect(x: 0, y: 0, width: 5120, height: 2880),
                       CGRect(x: 24, y: 31, width: 1280, height: 1000)] {
            let rect = overlay.drawRect(viewport: screen, desktop: desktop)!
            let point = overlay.last!.point
            let x = rect.minX + cursor.hotSpot.x * screen.width / desktop.width
            let y = rect.minY + cursor.hotSpot.y * screen.height / desktop.height
            precondition(abs(x - (screen.minX + point.x * screen.width)) < 0.001)
            precondition(abs(y - (screen.minY + point.y * screen.height)) < 0.001)
        }
    }
    try move(start + 124, id, visible: false)
    try move(start + 123, id)
    try move(start + 125, id, display: 6)
    precondition(overlay.last?.visible == false && overlay.sequence == start + 124)
    precondition(overlay.drawRect(viewport: CGRect(origin: .zero, size: desktop), desktop: desktop) == nil)
}
print("PASS shapes=\(assets.packets) shapeBytes=\(assets.bytes) positions=\(positions.packets) positionBytes=\(positions.bytes) hotspotChecks=1200")
