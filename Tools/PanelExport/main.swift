// Writes a comic's pages and their panels as training data for a panel-detection model.
//   swift run PanelExport <comic> <output-dir> [long-side] [panels.json]
// panels.json is a file made with File > Export Panels, for comics that can't hold their panels (PDF, CBR).
// Each page becomes <output-dir>/<book>-<page>.jpg, and <output-dir>/<book>.json lists, per page,
// its panels as [x, y, width, height] fractions of the page and where they came from: "hand"
// (set by the reader, saved in the comic) or "auto" (what the detector finds today).
// A page meant to be shown whole has no panels.
import AppKit
import ComicCore

let args = CommandLine.arguments
guard args.count >= 3 else { print("usage: PanelExport <comic> <output-dir> [long-side]"); exit(1) }
let url = URL(fileURLWithPath: args[1])
let book = try ComicBook(url: url)
let output = URL(fileURLWithPath: args[2])
let longSide = args.count > 3 ? Int(args[3]) ?? 1280 : 1280
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
let name = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: " ", with: "_")
var hand = book.storedPanels()
var readByClaude: Set<Int> = Set(book.storedPanelSources().filter { $0.value == .claude }.keys)
if args.count > 4 {
    let data = try Data(contentsOf: URL(fileURLWithPath: args[4]))
    let byName = PanelSidecar.decode(data), sources = PanelSidecar.decodeSources(data)
    for index in 0..<book.pageCount {
        if let panels = byName[book.pageName(at: index)] { hand[index] = panels }
        if sources[book.pageName(at: index)] == .claude { readByClaude.insert(index) }
    }
}

struct Page: Codable { var image: String; var page: Int; var source: String; var panels: [[Double]] }
var pages: [Page] = []
for index in 0..<book.pageCount {
    guard let full = try? book.image(at: index, maxPixelSize: 4096) else { continue }
    var panels: [CGRect]
    var source = "hand"
    if let set = hand[index] {
        panels = set
        if readByClaude.contains(index) { source = "claude" }
    } else {
        source = "auto"
        panels = PanelDetector.detect(in: full)
        if panels == [PanelDetector.wholePage] { panels = [] }
    }
    let scale = min(1, CGFloat(longSide) / CGFloat(max(full.width, full.height)))
    let width = Int((CGFloat(full.width) * scale).rounded()), height = Int((CGFloat(full.height) * scale).rounded())
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current!.cgContext.interpolationQuality = .high
    NSGraphicsContext.current!.cgContext.draw(full, in: CGRect(x: 0, y: 0, width: width, height: height))
    NSGraphicsContext.current = nil
    let file = String(format: "%@-%03d.jpg", name, index + 1)
    try rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])!.write(to: output.appendingPathComponent(file))
    pages.append(Page(image: file, page: index + 1, source: source,
                      panels: panels.map { [$0.minX, $0.minY, $0.width, $0.height].map { (Double($0) * 10_000).rounded() / 10_000 } }))
}
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys]
try encoder.encode(pages).write(to: output.appendingPathComponent(name + ".json"))
print("\(name): \(pages.count) pages, \(pages.filter { $0.source == "hand" }.count) set by hand")
