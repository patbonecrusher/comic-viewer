import AppKit
import ComicCore
import Observation

/// What the canvas should show: the current spread's pages, already in left-to-right screen order.
struct SpreadDisplay {
    let id: Int
    let images: [CGImage]
}

/// The panel to zoom in on, as a unit rectangle within the spread (origin top left).
struct PanelFocus: Equatable {
    let id: Int
    let rect: CGRect
}

/// State of one reader window.
@MainActor
@Observable
final class ReaderModel {
    let book: ComicBook

    var layout: PageLayout { didSet { if layout != oldValue { layoutChanged() } } }
    var direction: ReadingDirection { didSet { if direction != oldValue { directionChanged() } } }
    var fit: FitMode
    /// Panel-by-panel reading: step through each page's panels instead of whole pages.
    var panelMode: Bool { didSet { if panelMode != oldValue { panelModeChanged() } } }
    private(set) var panels: [CGRect] = []
    private(set) var panelIndex = 0
    private(set) var focus: PanelFocus?

    /// Panel editing: the page is shown whole with its panels drawn over it, to fix what detection got wrong.
    private(set) var isEditingPanels = false
    /// The panels being edited, in reading order, in the spread's unit coordinates.
    private(set) var editPanels: [CGRect] = []
    var editSelection: Int?
    private(set) var spreads: [Spread]
    private(set) var spreadIndex = 0
    private(set) var display: SpreadDisplay?
    private(set) var pageError: String?

    @ObservationIgnored weak var canvas: ReaderScrollView?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var focusCounter = 0
    @ObservationIgnored private var enterAtLastPanel = false
    @ObservationIgnored private var panelCache: [Int: [CGRect]] = [:]
    /// Pages whose panels were drawn by hand (page unit coordinates); these win over detection.
    private var customPanels: [Int: [CGRect]] = [:]
    /// Who set each of those pages: the reader, or Claude.
    private var customSources: [Int: PanelSource] = [:]
    /// Pages whose panels come from the comic file, where an earlier session's edits were saved, and who set them.
    private var embeddedSources: [Int: PanelSource] = [:]
    @ObservationIgnored private var panelTasks: [Int: Task<[CGRect], Never>] = [:]
    /// How the reader asked for a page's panels to be found again.
    enum Detector { case onDevice, claude }
    /// Pages the reader asked to have detected again, and how. Only pages asked for with `.claude` are ever
    /// sent to Anthropic, never a page just turned to.
    @ObservationIgnored private var requested: [Int: Detector] = [:]
    /// Set when Anthropic turns the key down, so the rest of the comic isn't sent for nothing.
    @ObservationIgnored private var claudeUnavailable = false
    /// How many pages are with Claude right now.
    private(set) var pagesBeingRead = 0
    /// Why Claude's panels are missing for the page on screen, when they are.
    private(set) var panelNotice: String?
    private var editDirty = false
    @ObservationIgnored private var panelsWatch: NSObjectProtocol?
    /// Pages whose panels from the file were discarded this session ("Detect Again").
    @ObservationIgnored private var ignoredEmbedded: Set<Int> = []
    @ObservationIgnored private var fileSavePending = false
    /// Where each page of the current spread sits across its width: (page, left edge, share), left to right.
    @ObservationIgnored private var spreadGeometry: [(page: Int, offset: CGFloat, share: CGFloat)] = []
    @ObservationIgnored private var sizesScanned = false
    @ObservationIgnored private var inFlight: [Int: Task<CGImage?, Never>] = [:]
    @ObservationIgnored private let pageCache = NSCache<NSNumber, ImageBox>()
    @ObservationIgnored private let thumbnailCache = NSCache<NSNumber, ImageBox>()

    /// Longest side pages are decoded at. Enough for a 5K display; keeps huge scans from eating memory.
    private nonisolated static let maxPagePixels = 4096

    let title: String
    /// The comic's entry in the library database, where reading position and settings are kept.
    @ObservationIgnored private let recordID: Int64?

    init(book: ComicBook, record saved: LibraryBook?) {
        self.book = book
        recordID = saved?.id
        title = saved.map { book in
            [book.series == book.title ? "" : book.series, book.issueLabel ?? "", book.title].filter { !$0.isEmpty }.joined(separator: " — ")
        } ?? book.title
        layout = saved?.layout.flatMap(PageLayout.init(rawValue:)) ?? Prefs.defaultLayout
        direction = saved?.direction.flatMap(ReadingDirection.init(rawValue:)) ?? Prefs.defaultDirection
        fit = Prefs.defaultFit
        panelMode = saved?.panelMode ?? false
        if let id = saved?.id, let store = Library.shared.store {
            customPanels = store.panelOverrides(bookID: id)
            customSources = store.panelSources(bookID: id)
        }
        pageCache.countLimit = 10
        thumbnailCache.countLimit = 600
        spreads = SpreadBuilder.spreads(pageCount: book.pageCount, layout: .single) { _ in false }
        // A finished comic starts over.
        rebuildSpreads(keeping: saved?.finished == true ? 0 : min(saved?.page ?? 0, book.pageCount - 1))
        showCurrent()
        Task { [weak self] in
            let pages = await Task.detached(priority: .utility) { book.storedPanelSources() }.value
            guard let self else { return }
            embeddedSources = pages.filter { !self.ignoredEmbedded.contains($0.key) }
        }
        // Panels arranged on another device arrive through iCloud while the comic is open.
        panelsWatch = NotificationCenter.default.addObserver(forName: CloudSync.panelsArrived, object: nil, queue: .main) { [weak self] note in
            let books = note.object as? Set<Int64> ?? []
            MainActor.assumeIsolated { self?.panelsArrived(for: books) }
        }
        if layout == .double { scanSizes() }
        saveProgress()
    }

    // MARK: - Position

    var currentPages: [Int] { spreads.isEmpty ? [] : spreads[spreadIndex].pages }
    var currentPage: Int { currentPages.first ?? 0 }
    var canGoForward: Bool { spreadIndex + 1 < spreads.count }
    var canGoBack: Bool { spreadIndex > 0 }

    var positionLabel: String {
        let pages = currentPages
        guard let first = pages.first, let last = pages.last else { return "" }
        let page = first == last ? "Page \(first + 1) of \(book.pageCount)" : "Pages \(first + 1)–\(last + 1) of \(book.pageCount)"
        if isEditingPanels { return "\(page) · Editing \(editPanels.count) panel\(editPanels.count == 1 ? "" : "s")" }
        guard panelMode, hasPanelSteps, panels.indices.contains(panelIndex) else { return page }
        // The whole-page views before and after the panels are not panels and are not counted as such.
        if isWholeSpread(panels[panelIndex]) { return "\(page) · Whole page" }
        let real = panels.filter { !isWholeSpread($0) }.count
        let number = panels[...panelIndex].filter { !isWholeSpread($0) }.count
        return "\(page) · Panel \(number) of \(real)"
    }

    func goToSpread(_ index: Int) {
        let clamped = max(0, min(spreads.count - 1, index))
        guard clamped != spreadIndex else { return }
        commitPanelEdits()      // turning the page while editing keeps the work and carries on with the next page
        spreadIndex = clamped
        showCurrent()
        saveProgress()
    }

    /// Forward one step: the next panel in panel mode, otherwise the next page.
    func next() {
        if panelMode, !isEditingPanels, panelIndex + 1 < panels.count { return showPanel(panelIndex + 1) }
        goToSpread(spreadIndex + 1)
    }

    func previous() {
        if panelMode, !isEditingPanels, panelIndex > 0 { return showPanel(panelIndex - 1) }
        enterAtLastPanel = panelMode && !isEditingPanels && canGoBack
        goToSpread(spreadIndex - 1)
    }
    func first() { goToSpread(0) }
    func last() { goToSpread(spreads.count - 1) }
    func goToPage(_ page: Int) { goToSpread(SpreadBuilder.index(of: page, in: spreads)) }

    /// Turns toward the left (-1) or right (+1) edge of the screen, whichever way the book reads.
    func turn(visual delta: Int) {
        (delta > 0) == (direction == .leftToRight) ? next() : previous()
    }

    func saveProgress() {
        guard let recordID else { return }
        let page = currentPage, layout = layout.rawValue, direction = direction.rawValue, panelMode = panelMode
        // Reaching the last page finishes the comic (a one-page comic is finished by opening it).
        let atEnd = !canGoForward
        Library.shared.update(recordID) {
            $0.page = page; $0.layout = layout; $0.direction = direction; $0.panelMode = panelMode
            $0.lastReadAt = Date()
            if atEnd { $0.finished = true } else if page > 0 { $0.finished = false }
        }
    }

    // MARK: - Layout

    private func rebuildSpreads(keeping page: Int) {
        let book = book, scanned = sizesScanned
        spreads = SpreadBuilder.spreads(pageCount: book.pageCount, layout: layout) { index in
            guard scanned, let size = book.pageSize(at: index) else { return false }
            return size.width > size.height
        }
        spreadIndex = SpreadBuilder.index(of: page, in: spreads)
    }

    private func layoutChanged() {
        commitPanelEdits()
        rebuildSpreads(keeping: currentPage)
        showCurrent()
        saveProgress()
        if layout == .double { scanSizes() }
    }

    /// The way panels are found was switched: find them again.
    func panelMethodChanged() {
        panelCache.removeAll()
        claudeUnavailable = false
        panelNotice = nil
        showCurrent()
    }

    private func directionChanged() {
        commitPanelEdits()
        panelCache.removeAll()      // panel order depends on the reading direction
        showCurrent()
        saveProgress()
    }

    /// Double-page layout needs every page's proportions to keep landscape pages on their own.
    /// Reading them means touching the whole file, so it happens once, in the background.
    private func scanSizes() {
        guard !sizesScanned else { return }
        let book = book
        Task {
            await Task.detached(priority: .utility) {
                for index in 0..<book.pageCount { _ = book.pageSize(at: index) }
            }.value
            sizesScanned = true
            guard layout == .double else { return }
            let before = spreads
            rebuildSpreads(keeping: currentPage)
            if spreads != before { showCurrent() }
        }
    }

    // MARK: - Images

    private func showCurrent() {
        generation += 1
        let token = generation
        let pages = currentPages
        let ordered = direction == .rightToLeft ? Array(pages.reversed()) : pages
        Task {
            var images: [CGImage] = []
            for page in ordered {
                guard let image = await image(for: page) else {
                    if token == generation { pageError = ComicError.unreadablePage(page).localizedDescription; display = nil }
                    return
                }
                images.append(image)
            }
            guard token == generation else { return }
            // Claude takes seconds, not milliseconds: show the page whole while it reads, then go to the first panel.
            if panelMode || isEditingPanels, willAskClaude(about: ordered) {
                pageError = nil
                panels = []
                panelIndex = 0
                updateFocus()
                display = SpreadDisplay(id: token, images: images)
            }
            // In panel mode the page and its first panel appear together, so find the panels first.
            let found = panelMode || isEditingPanels ? await spreadPanels(pages: ordered, images: images) : []
            guard token == generation else { return }
            pageError = nil
            panels = isEditingPanels ? found : readingSteps(for: found)
            if isEditingPanels {
                // A page shown whole has nothing to adjust: start it with no panels rather than one giant one.
                editPanels = found.count == 1 && isWholeSpread(found[0]) ? [] : found
                editSelection = nil
                editDirty = false
            }
            panelIndex = enterAtLastPanel ? max(0, panels.count - 1) : 0
            enterAtLastPanel = false
            updateFocus()
            display = SpreadDisplay(id: token, images: images)
            preloadNeighbours()
        }
    }

    private func preloadNeighbours() {
        for index in [spreadIndex + 1, spreadIndex - 1] where spreads.indices.contains(index) {
            for page in spreads[index].pages { Task { _ = await image(for: page) } }
        }
    }

    private func image(for page: Int) async -> CGImage? {
        if let cached = pageCache.object(forKey: page as NSNumber) { return cached.image }
        if let running = inFlight[page] { return await running.value }
        let book = book
        let task = Task.detached(priority: .userInitiated) { try? book.image(at: page, maxPixelSize: Self.maxPagePixels) }
        inFlight[page] = task
        let image = await task.value
        inFlight[page] = nil
        if let image { pageCache.setObject(ImageBox(image), forKey: page as NSNumber) }
        return image
    }

    func thumbnail(for page: Int) async -> CGImage? {
        if let cached = thumbnailCache.object(forKey: page as NSNumber) { return cached.image }
        let book = book
        let image = await Task.detached(priority: .utility) { try? book.image(at: page, maxPixelSize: 320) }.value
        if let image { thumbnailCache.setObject(ImageBox(image), forKey: page as NSNumber) }
        return image
    }

    // MARK: - Panels

    private func panelModeChanged() {
        enterAtLastPanel = false
        showCurrent()
        saveProgress()
    }

    /// What panel-by-panel reading stops at on a page: its panels, with the whole page shown first
    /// and/or last when the reader asked for that in Settings. A page that is one picture is left alone,
    /// and so is an end that already shows the whole page.
    private func readingSteps(for found: [CGRect]) -> [CGRect] {
        guard !found.isEmpty, !(found.count == 1 && isWholeSpread(found[0])) else { return found }
        var steps = found
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        if Prefs.wholePageBeforePanels, let first = steps.first, !isWholeSpread(first) { steps.insert(whole, at: 0) }
        if Prefs.wholePageAfterPanels, let last = steps.last, !isWholeSpread(last) { steps.append(whole) }
        return steps
    }

    private func showPanel(_ index: Int) {
        panelIndex = index
        updateFocus()
    }

    private func updateFocus() {
        // A page that is one big picture is simply shown whole.
        guard panelMode, !isEditingPanels, hasPanelSteps, panels.indices.contains(panelIndex) else { return focus = nil }
        focusCounter += 1
        focus = PanelFocus(id: focusCounter, rect: panels[panelIndex])
    }

    /// One page's panels in reading order, in page unit coordinates: drawn by hand, else found once and remembered.
    private func pagePanels(_ page: Int, image: CGImage) async -> [CGRect] {
        if let custom = customPanels[page] { return custom.isEmpty ? [PanelDetector.wholePage] : custom }
        if let cached = panelCache[page] { return cached }
        if let running = panelTasks[page] { return await running.value }
        let task = Task { await findPanels(page, image: image) }
        panelTasks[page] = task
        let found = await task.value
        panelTasks[page] = nil
        return found
    }

    private func findPanels(_ page: Int, image: CGImage) async -> [CGRect] {
        let direction = direction, book = book
        // Panels that came inside the file (saved by Comic Viewer elsewhere, or ACBF frames) beat detection.
        if !ignoredEmbedded.contains(page),
           let embedded = await Task.detached(priority: .userInitiated, operation: { book.embeddedPanels(forPage: page) }).value {
            let panels = embedded.isEmpty ? [PanelDetector.wholePage] : embedded
            panelCache[page] = panels
            return panels
        }
        // Claude is only asked when the reader presses "Ask Claude" on a page, and once per press.
        let asked = requested.removeValue(forKey: page)
        if asked == .claude {
            if !claudeUnavailable, let key = ClaudeKey.stored {
                let model = Prefs.claudePanelModel
                pagesBeingRead += 1
                defer { pagesBeingRead -= 1 }
                do {
                    let panels = try await ClaudePanelReader(apiKey: key, model: model).panels(in: image, direction: direction)
                    // Kept exactly like panels set by hand: in the library, and in the comic file when the reader
                    // saves edits there. So the page is asked about once, and the answer travels with the comic.
                    let kept = panels == [PanelDetector.wholePage] ? [] : panels
                    customPanels[page] = kept
                    customSources[page] = .claude
                    if let recordID { Library.shared.store?.setPanelOverride(kept, bookID: recordID, page: page, source: .claude) }
                    Library.shared.scheduleCloudSync()
                    fileSavePending = true
                    if currentPages.contains(page) { panelNotice = nil }
                    return panels
                } catch {
                    if case ClaudePanelReader.Failure.keyRejected = error { claudeUnavailable = true }
                    if currentPages.contains(page) || claudeUnavailable { panelNotice = error.localizedDescription }
                    // Carry on with what the app can find by itself.
                }
            }
        }
        // "Detect" in the editor uses the trained model; pages just turned to use whichever detector is switched on.
        let method = asked != nil ? PanelDetector.Method.learned : Prefs.panelMethod
        let found = await Task.detached(priority: .userInitiated) { PanelDetector.detect(in: image, direction: direction, method: method) }.value
        panelCache[page] = found
        return found
    }

    private func willAskClaude(about pages: [Int]) -> Bool {
        guard !claudeUnavailable else { return false }
        return pages.contains { requested[$0] == .claude && customPanels[$0] == nil && panelCache[$0] == nil }
    }

    /// Panels of every page in the spread, in reading order, in the spread's unit coordinates.
    /// `pages` and `images` are in screen order (left to right).
    private func spreadPanels(pages: [Int], images: [CGImage]) async -> [CGRect] {
        let direction = direction
        var perPage: [[CGRect]] = []
        for (page, image) in zip(pages, images) { perPage.append(await pagePanels(page, image: image)) }
        // Facing pages are drawn at the same height, so widths are proportional to aspect ratios.
        let widths = images.map { CGFloat($0.width) / CGFloat($0.height) }
        let total = widths.reduce(0, +)
        var result: [[CGRect]] = []
        var offset: CGFloat = 0
        spreadGeometry = []
        for (index, found) in perPage.enumerated() {
            let share = widths[index] / total
            spreadGeometry.append((pages[index], offset, share))
            result.append(found.map { CGRect(x: offset + $0.minX * share, y: $0.minY, width: $0.width * share, height: $0.height) })
            offset += share
        }
        // Read the right-hand page first in a right-to-left book.
        return (direction == .rightToLeft ? result.reversed() : result).flatMap { $0 }
    }

    // MARK: - Editing panels

    /// Whether the page has anything to zoom in on: several panels, or a single one smaller than the page.
    private var hasPanelSteps: Bool {
        panels.count > 1 || panels.first.map { !isWholeSpread($0) } == true
    }

    private func isWholeSpread(_ rect: CGRect) -> Bool {
        rect.minX < 0.01 && rect.minY < 0.01 && rect.width > 0.98 && rect.height > 0.98
    }

    func togglePanelEditing() {
        if isEditingPanels {
            commitPanelEdits()
            isEditingPanels = false
            savePanelsToFile()
        } else {
            isEditingPanels = true
        }
        showCurrent()
    }

    /// Called as the reader draws, moves, resizes, reorders or deletes panels.
    func panelsEdited(_ panels: [CGRect], selection: Int?) {
        if panels != editPanels { editPanels = panels; editDirty = true }
        editSelection = selection
    }

    func deleteSelectedPanel() {
        guard let index = editSelection, editPanels.indices.contains(index) else { return }
        var panels = editPanels
        panels.remove(at: index)
        panelsEdited(panels, selection: panels.isEmpty ? nil : min(index, panels.count - 1))
    }

    func movePanels(from source: IndexSet, to destination: Int) {
        var panels = editPanels
        let moving = source.map { panels[$0] }
        // Same arithmetic as Array.move(fromOffsets:toOffset:), which lives in SwiftUI.
        let before = source.filter { $0 < destination }.count
        for index in source.reversed() { panels.remove(at: index) }
        panels.insert(contentsOf: moving, at: destination - before)
        panelsEdited(panels, selection: nil)
    }

    private func panelsArrived(for books: Set<Int64>) {
        guard let recordID, books.contains(recordID), let store = Library.shared.store else { return }
        customPanels = store.panelOverrides(bookID: recordID)
        customSources = store.panelSources(bookID: recordID)
        // Work in progress on the page being edited is left alone; it is saved over the arrival when done.
        if !isEditingPanels { showCurrent() }
    }

    /// Who set a page's panels, when they were set rather than detected: the reader by hand, or Claude.
    /// Panels Claude read that the reader then changed count as set by hand.
    func panelSource(of page: Int) -> PanelSource? {
        // Changes being made right now count at once, before they are saved on leaving the page.
        if isEditingPanels, editDirty, currentPages.contains(page) { return .hand }
        return customPanels[page] != nil ? customSources[page] ?? .hand : embeddedSources[page]
    }

    func removeAllPanels() { panelsEdited([], selection: nil) }

    /// Asks, the first time, whether pages may go to Anthropic. Nothing is sent before the reader agrees.
    private func agreesToSendPages() -> Bool {
        if UserDefaults.standard.bool(forKey: Prefs.claudeConsent) { return true }
        let alert = NSAlert()
        alert.messageText = "Send this page to Anthropic?"
        alert.informativeText = """
            Ask Claude sends a picture of the page on screen to Anthropic, the company that makes Claude, using the \
            Anthropic API key you entered in Settings. Anthropic handles it under its own terms and privacy policy \
            and bills your Anthropic account. Comic Viewer’s developer never receives your pages or your key.

            Only the page you press Ask Claude on is sent, and only when you press it.
            """
        alert.addButton(withTitle: "Send Page")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        UserDefaults.standard.set(true, forKey: Prefs.claudeConsent)
        return true
    }

    /// Throws away the saved panels for the pages on screen and finds them again, with the trained model on
    /// this Mac or by sending the pages to Claude.
    func redetectPanels(with detector: Detector = .onDevice) {
        if detector == .claude, !agreesToSendPages() { return }
        if detector == .claude { claudeUnavailable = false; panelNotice = nil }
        for page in currentPages {
            customPanels[page] = nil
            panelCache[page] = nil
            ignoredEmbedded.insert(page)
            customSources[page] = nil
            embeddedSources[page] = nil
            requested[page] = detector
            if let recordID { Library.shared.store?.setPanelOverride(nil, bookID: recordID, page: page) }
        }
        fileSavePending = true
        editDirty = false
        Library.shared.scheduleCloudSync()
        showCurrent()
    }

    /// Saves the edited panels, page by page. A page left with no panels is shown whole from now on.
    func commitPanelEdits() {
        guard isEditingPanels, editDirty, !spreadGeometry.isEmpty else { return }
        editDirty = false
        var perPage: [Int: [CGRect]] = [:]
        for geometry in spreadGeometry { perPage[geometry.page] = [] }
        for rect in editPanels {
            // A panel belongs to the page its centre is on, and is clipped to that page.
            guard let home = spreadGeometry.first(where: { rect.midX >= $0.offset && rect.midX <= $0.offset + $0.share }) ?? spreadGeometry.last else { continue }
            let local = CGRect(x: (rect.minX - home.offset) / home.share, y: rect.minY, width: rect.width / home.share, height: rect.height)
                .intersection(PanelDetector.wholePage)
            if !local.isNull, local.width > 0.01, local.height > 0.01 { perPage[home.page, default: []].append(local) }
        }
        for (page, panels) in perPage {
            customPanels[page] = panels
            customSources[page] = .hand
            if let recordID { Library.shared.store?.setPanelOverride(panels, bookID: recordID, page: page) }
        }
        fileSavePending = true
        Library.shared.scheduleCloudSync()
    }

    /// Saves every page's set panels (by hand or by Claude) to a file the reader chooses, in the same form
    /// as the one kept inside a CBZ. The only way to get them out for a PDF or CBR, which can't hold them.
    func exportPanels() {
        commitPanelEdits()
        var pages = book.storedPanels().filter { !ignoredEmbedded.contains($0.key) }
        var who = book.storedPanelSources().filter { !ignoredEmbedded.contains($0.key) }
        for (page, panels) in customPanels { pages[page] = panels; who[page] = customSources[page] ?? .hand }
        guard !pages.isEmpty else {
            let alert = NSAlert()
            alert.messageText = "No panels to export"
            alert.informativeText = "No page of this comic has panels set by hand or read by Claude."
            alert.runModal()
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = book.url.deletingPathExtension().lastPathComponent + " panels.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var byName: [String: [CGRect]] = [:], sources: [String: PanelSource] = [:]
        for (page, panels) in pages where (0..<book.pageCount).contains(page) {
            byName[book.pageName(at: page)] = panels
            sources[book.pageName(at: page)] = who[page]
        }
        do {
            try PanelSidecar.encode(byName, sources: sources).write(to: url, options: .atomic)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// Writes every hand-set panel into the comic file, if the reader wants that and the format allows it,
    /// so the edits travel with the comic. Asks once, the first time there is something to save.
    func savePanelsToFile() {
        guard fileSavePending, book.canStorePanels else { return }
        if Prefs.panelStorageChoice == .ask {
            let alert = NSAlert()
            alert.messageText = "Save panel edits inside the comic file too?"
            alert.informativeText = "Comic Viewer always remembers your panel edits itself. It can also store them in the comic, as a small file inside the CBZ (or in the folder), so they come along if you move or copy the comic.\n\nThis changes the comic file. Its pages are not touched. You can change your mind in Settings."
            alert.addButton(withTitle: "Save in Comic File")
            alert.addButton(withTitle: "Keep in Comic Viewer Only")
            Prefs.panelStorageChoice = alert.runModal() == .alertFirstButtonReturn ? .file : .app
        }
        fileSavePending = false
        guard Prefs.panelStorageChoice == .file else { return }
        // What the file already holds, with this session's discards removed and everything set here on top.
        let book = book, custom = customPanels, sources = customSources, ignored = ignoredEmbedded, title = title
        Task.detached(priority: .utility) {
            var pages = book.storedPanels().filter { !ignored.contains($0.key) }
            pages.merge(custom) { _, new in new }
            var who = book.storedPanelSources().filter { !ignored.contains($0.key) }
            for page in custom.keys { who[page] = sources[page] ?? .hand }
            do {
                try book.storePanels(pages, sources: who)
            } catch {
                await MainActor.run {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "Couldn’t save panels inside “\(title)”"
                    alert.informativeText = "Your edits are still saved in Comic Viewer. \(error.localizedDescription)"
                    alert.runModal()
                }
            }
        }
    }

    // MARK: - Zoom

    func setFit(_ mode: FitMode) {
        fit = mode
        if mode != .custom { UserDefaults.standard.set(mode.rawValue, forKey: Prefs.fit) }
    }

    func zoomIn() { canvas?.zoom(by: 1.25) }
    func zoomOut() { canvas?.zoom(by: 0.8) }
}

final class ImageBox {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}
