import CoreGraphics
import CoreML
import CoreVideo
import Foundation

/// Finds panels with a small neural network trained on comic pages, instead of by looking for gutters.
///
/// The network looks at the whole page shrunk to 512 × 768 and answers three things for every cell of a
/// 64 × 96 grid laid over it: how likely the cell is the middle of a panel, how far that panel's four sides
/// are from the cell, and, once for the page, whether it should be shown whole (a splash page, a cover, an
/// advertisement). It is trained by `Tools/PanelTraining`; the compiled model is `Resources/PanelModel.mlmodelc`.
final class PanelModel: @unchecked Sendable {
    /// The model that ships with the app, or nil where it is missing or won't load.
    static let shared: PanelModel? = locate().flatMap(PanelModel.init)

    private static let width = 512, height = 768, columns = 64, rows = 96
    private let model: MLModel
    private let lock = NSLock()

    private init?(url: URL) {
        guard let model = try? MLModel(contentsOf: url) else { return nil }
        self.model = model
    }

    /// In the app's resources; for the command-line tools and the tests, in the checkout they are run from.
    private static func locate() -> URL? {
        let name = "PanelModel", type = "mlmodelc"
        if let url = Bundle.main.url(forResource: name, withExtension: type) { return url }
        let files = FileManager.default
        if let path = ProcessInfo.processInfo.environment["COMIC_PANEL_MODEL"], files.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        var folder = URL(fileURLWithPath: files.currentDirectoryPath)
        for _ in 0..<6 {
            let url = folder.appendingPathComponent("Resources/\(name).\(type)")
            if files.fileExists(atPath: url.path) { return url }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    /// The panels on a page in unit coordinates, in no particular order; empty when the page is to be
    /// shown whole. Nil when the model could not be run.
    func panels(in image: CGImage) -> [(box: CGRect, score: Float)]? {
        guard let page = Self.pixels(of: image),
              let input = try? MLDictionaryFeatureProvider(dictionary: ["page": MLFeatureValue(pixelBuffer: page)]) else { return nil }
        lock.lock()
        let output = try? model.prediction(from: input)
        lock.unlock()
        guard let output, let whole = output.featureValue(for: "whole")?.multiArrayValue,
              let peaks = output.featureValue(for: "peaks")?.multiArrayValue,
              let sides = output.featureValue(for: "sides")?.multiArrayValue,
              peaks.count == Self.columns * Self.rows, sides.count == 4 * peaks.count else { return nil }
        if whole[0].floatValue > 0.5 { return [] }

        let cells = Self.columns * Self.rows
        let score = Self.floats(peaks), side = Self.floats(sides)
        var found: [(box: CGRect, score: Float)] = []
        for cell in 0..<cells where score[cell] > 0.06 {
            let x = (Double(cell % Self.columns) + 0.5) / Double(Self.columns), y = (Double(cell / Self.columns) + 0.5) / Double(Self.rows)
            let x0 = max(0, x - Double(side[cell])), y0 = max(0, y - Double(side[cells + cell]))
            let x1 = min(1, x + Double(side[2 * cells + cell])), y1 = min(1, y + Double(side[3 * cells + cell]))
            guard x1 - x0 > 0.02, y1 - y0 > 0.02 else { continue }
            found.append((CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0), score[cell]))
        }
        found.sort { $0.score > $1.score }
        // A big panel has no obvious middle, so several cells each answer for it half-heartedly.
        // Answers that describe the same box count together; the surest of them gives the box.
        var pooled: [(box: CGRect, score: Float)] = []
        for candidate in found {
            if let same = pooled.firstIndex(where: { Self.overlap($0.box, candidate.box) >= 0.6 }) {
                pooled[same].score += candidate.score
            } else {
                pooled.append(candidate)
            }
        }
        var kept: [(box: CGRect, score: Float)] = []
        for candidate in pooled.sorted(by: { $0.score > $1.score }) where candidate.score >= 0.5 && kept.allSatisfy({ Self.overlap($0.box, candidate.box) < 0.5 }) {
            kept.append((candidate.box, min(1, candidate.score)))
        }
        return kept
    }

    /// Intersection over union.
    static func overlap(_ a: CGRect, _ b: CGRect) -> Double {
        let both = a.intersection(b)
        guard !both.isNull else { return 0 }
        let shared = both.width * both.height, total = a.width * a.height + b.width * b.height - shared
        return total > 0 ? shared / total : 0
    }

    private static func floats(_ array: MLMultiArray) -> [Float] {
        if array.dataType == .float32 {
            return array.withUnsafeBufferPointer(ofType: Float.self) { Array($0) }
        }
        return (0..<array.count).map { array[$0].floatValue }
    }

    /// The page stretched to the size the network was trained on.
    private static func pixels(of image: CGImage) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }
}

extension PanelDetector {
    /// Which way panels are found.
    public enum Method: String, Sendable, CaseIterable {
        /// By the gutters between panels and the frames drawn around them.
        case gutters
        /// By a network trained on comic pages. Falls back on `gutters` where the model is missing.
        case learned
    }

    public static func detect(in image: CGImage, direction: ReadingDirection = .leftToRight, method: Method) -> [Panel] {
        guard method == .learned, let model = PanelModel.shared, let found = model.panels(in: image) else {
            return detect(in: image, direction: direction)
        }
        // A box inside a bigger one is a real inset panel when the network is sure of it; otherwise it is
        // usually a caption or a speech balloon.
        var boxes = found.filter { inner in
            inner.score >= 0.6 || !found.contains { outer in
                let shared = inner.box.intersection(outer.box)
                let area = inner.box.width * inner.box.height
                return area < outer.box.width * outer.box.height && !shared.isNull && shared.width * shared.height > 0.8 * area
            }
        }.map(\.box)
        // The network overlooks a panel now and then, most often one with little drawn in it. Where the
        // gutters plainly mark off a panel-sized piece of the page that it left empty, take that piece too.
        if !boxes.isEmpty {
            for piece in detect(in: image, direction: direction) where piece != wholePage && piece.width > 0.08 && piece.height > 0.08 {
                let covered = boxes.reduce(0) { sum, box in
                    let shared = piece.intersection(box)
                    return shared.isNull ? sum : sum + shared.width * shared.height
                }
                if covered < 0.25 * piece.width * piece.height { boxes.append(piece) }
            }
        }
        // One panel is the page itself.
        guard boxes.count >= 2 else { return [wholePage] }
        if let page = GrayPage(image: image, longSide: 900) {
            let rough = boxes
            boxes = rough.map { snapped($0, among: rough, on: page) }
        }
        return inReadingOrder(boxes, direction: direction)
    }

    /// The network places a panel's sides to within a couple of percent of the page. Where a straight
    /// line is drawn along most of a side close by (the panel's border, or the end of its artwork against
    /// the gutter), the side moves onto it; the outermost such line, so the border stays in the picture.
    ///
    /// A side with no such line nearby was put somewhere inside the artwork: the network took a caption
    /// strip or a big balloon for the end of the panel. That side moves outwards to the first line it meets,
    /// as long as no other panel lies in between.
    private static func snapped(_ box: CGRect, among others: [CGRect], on page: GrayPage) -> CGRect {
        var sides = [box.minX, box.minY, box.maxX, box.maxY]
        for side in 0..<4 {
            let upright = side % 2 == 0                         // a left or right side
            let outwards = side < 2 ? -1 : 1
            let size = upright ? page.width : page.height, along = upright ? page.height : page.width
            let position = Int((sides[side] * CGFloat(size)).rounded()), reach = max(2, size * 25 / 1000)
            let from = upright ? sides[1] : sides[0], to = upright ? sides[3] : sides[2]
            let start = Int((from + (to - from) * 0.1) * CGFloat(along)), end = min(along, Int((from + (to - from) * 0.9) * CGFloat(along)))
            guard end - start >= 8 else { continue }
            /// How much of a line across the panel is a sharp step in brightness.
            func strength(_ line: Int) -> Int {
                page.pixels.withUnsafeBufferPointer { pixels in
                    var steps = 0
                    for step in start..<end {
                        let here = upright ? step * page.width + line : line * page.width + step
                        let before = upright ? here - 1 : here - page.width
                        if abs(Int(pixels[here]) - Int(pixels[before])) > 24 { steps += 1 }
                    }
                    return steps
                }
            }
            let low = max(1, position - reach), high = min(size - 1, position + reach)
            guard high > low else { continue }
            let near = (low...high).map(strength)
            if let best = near.max(), best * 10 >= (end - start) * 6 {
                let strong = near.indices.filter { near[$0] * 10 >= best * 9 }
                if let pick = side < 2 ? strong.first : strong.last { sides[side] = CGFloat(low + pick) / CGFloat(size) }
                continue
            }
            // Nothing close. How far out is there room: up to the next panel that way, or the edge of the page.
            var limit: CGFloat = side < 2 ? 0 : 1
            for other in others where other != box {
                let shared = upright ? min(other.maxY, box.maxY) - max(other.minY, box.minY) : min(other.maxX, box.maxX) - max(other.minX, box.minX)
                guard shared > 0.2 * (to - from) else { continue }
                switch side {
                case 0: if other.maxX <= box.minX + 0.03 { limit = max(limit, other.maxX) } else if other.minX < box.minX { limit = box.minX }
                case 1: if other.maxY <= box.minY + 0.03 { limit = max(limit, other.maxY) } else if other.minY < box.minY { limit = box.minY }
                case 2: if other.minX >= box.maxX - 0.03 { limit = min(limit, other.minX) } else if other.maxX > box.maxX { limit = box.maxX }
                default: if other.minY >= box.maxY - 0.03 { limit = min(limit, other.minY) } else if other.maxY > box.maxY { limit = box.maxY }
                }
            }
            let last = min(size - 1, max(1, Int(limit * CGFloat(size)) + outwards * reach))
            var line = position + outwards * (reach + 1)
            while outwards < 0 ? line >= last : line <= last {
                if strength(line) * 10 >= (end - start) * 6 {
                    // Carry on to the far side of the border's ink.
                    var edge = line
                    while edge + outwards >= 1, edge + outwards <= size - 1, abs(edge + outwards - line) <= 4,
                          strength(edge + outwards) * 10 >= (end - start) * 6 { edge += outwards }
                    sides[side] = CGFloat(edge) / CGFloat(size)
                    break
                }
                line += outwards
            }
        }
        guard sides[2] - sides[0] > 0.02, sides[3] - sides[1] > 0.02 else { return box }
        return CGRect(x: sides[0], y: sides[1], width: sides[2] - sides[0], height: sides[3] - sides[1])
    }

    /// Moves the sides of roughly placed panels onto the borders drawn on the page, keeping their order.
    public static func fitted(_ boxes: [CGRect], to image: CGImage) -> [CGRect] {
        guard let page = GrayPage(image: image, longSide: 900) else { return boxes }
        return boxes.map { snapped($0, among: boxes, on: page) }
    }

    /// Reads boxes the way a page is read: split them into rows wherever a clean horizontal break
    /// runs between them, each row into columns, and so on down.
    public static func inReadingOrder(_ boxes: [CGRect], direction: ReadingDirection) -> [CGRect] {
        order(boxes, rightToLeft: direction == .rightToLeft, rowsFirst: true)
    }

    private static func order(_ boxes: [CGRect], rightToLeft: Bool, rowsFirst: Bool) -> [CGRect] {
        guard boxes.count > 1 else { return boxes }
        for rows in rowsFirst ? [true, false] : [false, true] {
            let groups = bands(boxes, rows: rows)
            guard groups.count > 1 else { continue }
            let inOrder = !rows && rightToLeft ? Array(groups.reversed()) : groups
            return inOrder.flatMap { order($0, rightToLeft: rightToLeft, rowsFirst: !rows) }
        }
        // Tangled (overlapping panels, a staircase): top to bottom, and along the reading direction within a level.
        return boxes.sorted { a, b in
            if abs(a.midY - b.midY) > min(a.height, b.height) / 2 { return a.midY < b.midY }
            return rightToLeft ? a.midX > b.midX : a.midX < b.midX
        }
    }

    /// Groups boxes into rows (or columns) that don't reach into each other by more than a sliver.
    private static func bands(_ boxes: [CGRect], rows: Bool) -> [[CGRect]] {
        func start(_ box: CGRect) -> CGFloat { rows ? box.minY : box.minX }
        func end(_ box: CGRect) -> CGFloat { rows ? box.maxY : box.maxX }
        var groups: [[CGRect]] = [], reach: CGFloat = 0
        for box in boxes.sorted(by: { start($0) < start($1) }) {
            let slack = min(end(box) - start(box), groups.last?.map { end($0) - start($0) }.min() ?? 1) * 0.2
            if groups.isEmpty || start(box) >= reach - slack {
                groups.append([box]); reach = end(box)
            } else {
                groups[groups.count - 1].append(box); reach = max(reach, end(box))
            }
        }
        return groups
    }
}
