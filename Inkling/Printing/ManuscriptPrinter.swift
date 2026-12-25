//
//  ManuscriptPrinter.swift
//  Inkling
//
//  Builds NSPrintOperations for printing/exporting a manuscript. Each chapter
//  is laid out independently and starts on a fresh page, because the Cocoa text
//  system has no built-in "page break before" — so we paginate ourselves in a
//  custom NSView (knowsPageRange/rectForPage/draw). The print panel's
//  "Save as PDF" provides PDF export for free.
//

import AppKit

struct PrintableChapter {
    let title: String?
    let bodyData: Data?

    enum ContentError: LocalizedError, Equatable {
        case unreadableBody(String)

        var errorDescription: String? {
            switch self {
            case .unreadableBody(let title):
                return "The stored text for “\(title)” could not be read. Inkling left the original data unchanged."
            }
        }
    }

    nonisolated var hasUnreadableBody: Bool {
        // Text-only decode: it fails exactly when the full decode does, without
        // restoring every image just to check the bytes are readable.
        bodyData != nil && RichTextCodec.decodeText(bodyData) == nil
    }

    nonisolated func decodedBody() throws -> NSAttributedString {
        guard let bodyData else { return NSAttributedString() }
        guard let decoded = RichTextCodec.decode(bodyData) else {
            let name = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ContentError.unreadableBody(name?.isEmpty == false ? name! : "Untitled Chapter")
        }
        return decoded
    }

    nonisolated static func validateReadable(_ chapters: [PrintableChapter]) throws {
        for chapter in chapters where chapter.hasUnreadableBody {
            _ = try chapter.decodedBody()
        }
    }

    /// Whether the chapter has anything worth printing: visible body text or an
    /// embedded image (whose object-replacement glyph survives whitespace
    /// trimming). Empty chapters are skipped so they don't print blank pages.
    nonisolated var hasContent: Bool {
        if hasUnreadableBody { return true }
        guard let decoded = RichTextCodec.decodeText(bodyData) else { return false }
        return !decoded.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

enum ManuscriptPrinter {

    private static let margin: CGFloat = 72  // 1 inch

    static func printOperation(
        chapters: [PrintableChapter],
        jobTitle: String,
        bookTitle: String,
        subtitle: String = "",
        author: String = "",
        includeTitlePage: Bool = false,
        pageNumberPosition: PageNumberPosition = .bottomCenter,
        printInfo: NSPrintInfo
    ) -> NSPrintOperation {
        let info = printInfo.copy() as! NSPrintInfo
        info.topMargin = margin
        info.bottomMargin = margin
        info.leftMargin = margin
        info.rightMargin = margin

        let pageSize = NSSize(
            width: info.paperSize.width - info.leftMargin - info.rightMargin,
            height: info.paperSize.height - info.topMargin - info.bottomMargin
        )

        let view = ManuscriptPrintView(
            chapters: chapters,
            pageSize: pageSize,
            leftMargin: info.leftMargin,
            topMargin: info.topMargin,
            bookTitle: bookTitle,
            subtitle: subtitle,
            author: author,
            includeTitlePage: includeTitlePage,
            pageNumberPosition: pageNumberPosition
        )
        let operation = NSPrintOperation(view: view, printInfo: info)
        operation.jobTitle = jobTitle
        return operation
    }

    static func pictureBookPrintOperation(
        pages: [PrintableChapter],
        jobTitle: String,
        printInfo: NSPrintInfo,
        firstPageNumber: Int = 1,
        pageNumberPosition: PageNumberPosition = .bottomCenter
    ) throws -> NSPrintOperation {
        try PrintableChapter.validateReadable(pages)
        let layout = PagedEditorLayout.pictureBook
        let info = printInfo.copy() as! NSPrintInfo
        info.orientation = .portrait
        info.paperSize = layout.paperSize
        info.scalingFactor = 1
        info.topMargin = 0
        info.bottomMargin = 0
        info.leftMargin = 0
        info.rightMargin = 0
        // The square sheet is the default paper, but few printers stock it:
        // on any other paper the page prints centred, at full size unless
        // the person scales it down to fit.
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = true
        info.horizontalPagination = .clip
        info.verticalPagination = .clip

        let view = ManuscriptPrintView(
            chapters: pages.isEmpty ? [PrintableChapter(title: nil, bodyData: nil)] : pages,
            pageSize: NSSize(width: layout.contentWidth, height: layout.contentHeight),
            leftMargin: layout.leftMargin,
            topMargin: layout.topMargin,
            preserveTextColors: true,
            canvasPaperSize: layout.paperSize,
            pageNumberPosition: pageNumberPosition,
            firstPageNumber: firstPageNumber
        )
        if let index = view.firstOverflowingChapterIndex {
            throw NSError(
                domain: "Inkling.PictureBookPrinting",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Page \(firstPageNumber + index) does not fit.",
                    NSLocalizedRecoverySuggestionErrorKey: "Move or resize some of its content before printing."
                ]
            )
        }
        let operation = NSPrintOperation(view: view, printInfo: info)
        operation.jobTitle = jobTitle
        operation.printPanel.options.insert([.showsPaperSize, .showsScaling])
        return operation
    }

    /// The chapter body, as written. The chapter title is intentionally not
    /// prepended — authors put their own heading at the top of the body, and the
    /// title still appears in the recto running head. Text is forced to black so
    /// default adaptive colors don't print invisibly on white paper.
    static func attributedString(for chapter: PrintableChapter, preserveTextColors: Bool = false) -> NSAttributedString {
        let result = NSMutableAttributedString()

        if let body = try? chapter.decodedBody() {
            result.append(body)
        }

        if !preserveTextColors {
            result.addAttribute(.foregroundColor, value: NSColor.black,
                                range: NSRange(location: 0, length: result.length))
        }
        return result
    }
}

/// Pure text rules for the printed running head and page-number folio. Books
/// place the book title on verso (even) pages and the chapter title on recto
/// (odd) pages, and omit the running head on a chapter's opening page where the
/// chapter title already appears in the body.
enum ManuscriptRunningHead {

    static func headText(
        bookTitle: String,
        chapterTitle: String,
        page: Int,
        isChapterStart: Bool
    ) -> String? {
        guard !isChapterStart else { return nil }
        let raw = page.isMultiple(of: 2) ? bookTitle : chapterTitle
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func folioText(page: Int) -> String { "\(page)" }

    /// Where the page number sits for `position` on printed page `page`.
    /// Outside corners use the running head's own parity rule, so number and
    /// head share a side: a title page shifts physical pages, not numbers.
    static func folioAlignment(position: PageNumberPosition, page: Int) -> NSTextAlignment {
        switch position {
        case .hidden, .bottomCenter: .center
        case .bottomLeft: .left
        case .bottomRight: .right
        case .bottomOutside: headAlignment(page: page)
        }
    }

    /// Verso (even) heads hug the left edge; recto (odd) heads hug the right.
    static func headAlignment(page: Int) -> NSTextAlignment {
        page.isMultiple(of: 2) ? .left : .right
    }
}

/// The standalone title page that precedes the manuscript: the book title,
/// optional subtitle, and author, centered. A pure builder so it can be tested
/// and reused independent of the print view. Returns an empty string when there
/// is no metadata to show, which the view treats as "no title page".
enum ManuscriptTitlePage {

    static func attributedString(
        title: String,
        subtitle: String = "",
        author: String
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center

        func line(_ text: String, size: CGFloat, weight bold: Bool) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [
                .font: bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size),
                .foregroundColor: NSColor.black,
                .paragraphStyle: paragraph
            ])
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSubtitle = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)

        let result = NSMutableAttributedString()
        if !cleanTitle.isEmpty {
            result.append(line(cleanTitle, size: 28, weight: true))
        }
        if !cleanSubtitle.isEmpty {
            if result.length > 0 { result.append(line("\n\n", size: 18, weight: false)) }
            result.append(line(cleanSubtitle, size: 18, weight: false))
        }
        if !cleanAuthor.isEmpty {
            if result.length > 0 { result.append(line("\n\n\n", size: 14, weight: false)) }
            result.append(line("by\n", size: 14, weight: false))
            result.append(line(cleanAuthor, size: 18, weight: false))
        }
        return result
    }
}

final class ManuscriptPrintView: NSView {

    private struct ChapterLayout {
        let textStorage: NSTextStorage
        let layoutManager: NSLayoutManager
    }

    private struct PlacedImage {
        let order: Int
        let contentRect: NSRect
        let image: NSImage
        let rotationDegrees: Double
        var caption: String?
        var captionFont: NSFont?
        var captionHeight: CGFloat = 0
    }

    private struct PlacedSidebar {
        let order: Int
        let contentRect: NSRect
        let content: NSAttributedString
        let title: String
    }

    private struct PageLayout {
        let chapterIndex: Int
        let textContainer: NSTextContainer
        let glyphRange: NSRange
        var droppedExclusions = false
        var images: [PlacedImage] = []
        var sidebars: [PlacedSidebar] = []
    }

    private let pageSize: NSSize
    private let canvasPaperSize: NSSize?
    private var sheetSize: NSSize { canvasPaperSize ?? pageSize }
    private let leftMargin: CGFloat
    private let topMargin: CGFloat
    private let bookTitle: String
    private let chapterTitles: [String]
    private let titlePage: NSAttributedString?
    private let pageNumberPosition: PageNumberPosition
    private let firstPageNumber: Int
    private var layouts: [ChapterLayout] = []
    private var pages: [PageLayout] = []
    /// Each image attachment's full-resolution image, read once from its bytes.
    /// Decoded attachments are data-backed and carry no `image` of their own;
    /// see `ImageAttachmentContent`.
    private var attachmentImages: [ObjectIdentifier: NSImage] = [:]

    /// Number of floating images drawn on a physical page (title page excluded).
    /// Exposed for tests.
    func floatingImageCount(onPage physicalPage: Int) -> Int {
        let bodyPage = physicalPage - titlePageCount
        guard bodyPage >= 1, pages.indices.contains(bodyPage - 1) else { return 0 }
        return pages[bodyPage - 1].images.count
    }

    /// Complete image-and-caption rectangles in printable-content coordinates.
    /// Exposed for geometry regression tests.
    func floatingImageFootprints(onPage physicalPage: Int) -> [NSRect] {
        let bodyPage = physicalPage - titlePageCount
        guard bodyPage >= 1, pages.indices.contains(bodyPage - 1) else { return [] }
        return pages[bodyPage - 1].images.map { image in
            var footprint = ImageRotation.bounds(of: image.contentRect, degrees: image.rotationDegrees)
            footprint.size.height += image.captionHeight
            return footprint
        }
    }

    /// Sidebar box rectangles in printable-content coordinates. Exposed for
    /// geometry regression tests.
    func sidebarFootprints(onPage physicalPage: Int) -> [NSRect] {
        let bodyPage = physicalPage - titlePageCount
        guard bodyPage >= 1, pages.indices.contains(bodyPage - 1) else { return [] }
        return pages[bodyPage - 1].sidebars.map(\.contentRect)
    }

    /// 1 when a leading title page is present, 0 otherwise. Body pages are
    /// shifted by this so the title page occupies physical page 1 on its own.
    private var titlePageCount: Int { titlePage == nil ? 0 : 1 }

    var pageCount: Int { max(titlePageCount + pages.count, 1) }

    /// Whether the given physical page is the standalone title page.
    func isTitlePage(page: Int) -> Bool { titlePage != nil && page == 1 }

    func chapterIndex(forPage page: Int) -> Int? {
        let bodyPage = page - titlePageCount
        guard bodyPage >= 1, pages.indices.contains(bodyPage - 1) else { return nil }
        return pages[bodyPage - 1].chapterIndex
    }

    /// True for the first page of each chapter (where the running head is
    /// suppressed). The page after the title page is a chapter start because the
    /// title page maps to no chapter.
    func isChapterStart(page: Int) -> Bool {
        guard let current = chapterIndex(forPage: page) else { return false }
        return chapterIndex(forPage: page - 1) != current
    }

    /// Exposed internally for a focused regression test. Page-sized text
    /// containers make TextKit move an entire line fragment to the next page
    /// instead of clipping a line at an arbitrary vertical offset.
    var pagesUseWholeLineFragments: Bool {
        for page in pages {
            let layoutManager = layouts[page.chapterIndex].layoutManager
            var glyph = page.glyphRange.location
            while glyph < NSMaxRange(page.glyphRange) {
                var lineRange = NSRange()
                let rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &lineRange)
                if rect.maxY > pageSize.height + 0.5 { return false }
                glyph = max(NSMaxRange(lineRange), glyph + 1)
            }
        }
        return true
    }

    init(
        chapters: [PrintableChapter],
        pageSize: NSSize,
        leftMargin: CGFloat = 0,
        topMargin: CGFloat = 0,
        bookTitle: String = "",
        subtitle: String = "",
        author: String = "",
        includeTitlePage: Bool = false,
        preserveTextColors: Bool = false,
        canvasPaperSize: NSSize? = nil,
        pageNumberPosition: PageNumberPosition = .bottomCenter,
        firstPageNumber: Int = 1
    ) {
        self.pageSize = pageSize
        self.canvasPaperSize = canvasPaperSize
        self.leftMargin = leftMargin
        self.topMargin = topMargin
        self.bookTitle = bookTitle
        self.pageNumberPosition = pageNumberPosition
        self.firstPageNumber = firstPageNumber
        self.chapterTitles = chapters.map {
            ($0.title?.isEmpty == false) ? $0.title! : "Untitled Chapter"
        }
        if includeTitlePage {
            let page = ManuscriptTitlePage.attributedString(title: bookTitle, subtitle: subtitle, author: author)
            self.titlePage = page.length > 0 ? page : nil
        } else {
            self.titlePage = nil
        }
        super.init(frame: NSRect(origin: .zero, size: pageSize))
        buildLayouts(chapters, preserveTextColors: preserveTextColors)
        frame = NSRect(x: 0, y: 0, width: sheetSize.width, height: sheetSize.height * CGFloat(pageCount))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    /// Every image prints as a floating rect, drawn manually beside its
    /// paragraph, never as part of the text flow — matching the editor, where
    /// every image floats whether or not the user has dragged it. Positioned
    /// images (the user dragged them) already know their page. Un-positioned
    /// images don't, so building a chapter's pages takes two passes: the first
    /// discovers which page each un-positioned image's paragraph naturally
    /// falls on (using only the positioned images' exclusions, since those are
    /// known upfront and can shift surrounding text), and the second lays out
    /// the chapter for real with every image's page already known.
    var firstOverflowingChapterIndex: Int? {
        var seenChapters: Set<Int> = []
        for page in pages {
            let chapter = page.chapterIndex
            if let canvasPaperSize {
                let sheet = NSRect(x: -leftMargin, y: -topMargin, width: canvasPaperSize.width, height: canvasPaperSize.height)
                if page.sidebars.contains(where: { !sheet.contains($0.contentRect) }) { return chapter }
            }
            if page.droppedExclusions || !seenChapters.insert(chapter).inserted
                || NSMaxRange(page.glyphRange) < layouts[chapter].layoutManager.numberOfGlyphs {
                return chapter
            }
        }
        return nil
    }

    private func buildLayouts(_ chapters: [PrintableChapter], preserveTextColors: Bool) {
        for chapter in chapters {
            let baseText = ManuscriptPrinter.attributedString(for: chapter, preserveTextColors: preserveTextColors)
            let chapterIndex = layouts.count

            // Record each attachment's real display size before collapsing its
            // inline glyph to near nothing; every attachment is drawn manually
            // regardless of whether it ends up positioned or auto-floated.
            var sizes: [ObjectIdentifier: NSSize] = [:]
            var cellBacked: [(NSRange, NSTextAttachment)] = []
            baseText.enumerateAttribute(
                .attachment, in: NSRange(location: 0, length: baseText.length)
            ) { value, range, _ in
                guard let attachment = value as? NSTextAttachment,
                      !(attachment is SidebarAttachment),
                      let stored = Self.displaySize(of: attachment)
                else { return }
                // The editor fits an oversized image to the page; a stored
                // size it never fitted (a chapter printed before it was
                // opened, a Word extent wider than this text area) printed
                // past the paper's edge.
                let size = FloatingImagePlacement.fittedSize(stored, within: sheetSize) { width in
                    Self.captionHeight(at: range.location, in: baseText, width: width)
                }
                guard size.width > 0, size.height > 0 else { return }
                var anchor = attachment
                // A cell-backed attachment lays out at its image's full size
                // and ignores `bounds`, so its "near nothing" glyph would
                // shove the text aside. Swap in a data-backed copy.
                if attachment.attachmentCell != nil,
                   let payload = ImageAttachmentContent.storedPayload(of: attachment) {
                    anchor = ImageAttachmentContent.makeSizedAttachment(payload: payload, size: size)
                    cellBacked.append((range, anchor))
                }
                sizes[ObjectIdentifier(anchor)] = size
                attachmentImages[ObjectIdentifier(anchor)] = ImageAttachmentContent.image(of: attachment)
                anchor.bounds = NSRect(x: 0, y: 0, width: 0.1, height: 0.1)
            }
            if !cellBacked.isEmpty, let mutable = baseText as? NSMutableAttributedString {
                for (range, anchor) in cellBacked {
                    mutable.addAttribute(.attachment, value: anchor, range: range)
                }
            }

            let explicitPlacements = floatingPlacementsWithSavedPosition(in: baseText, sizes: sizes)
            let sidebarsByPage = sidebarPlacements(in: baseText)

            // Discover the auto-floated images one at a time, in document
            // order, re-laying out after each so the next is measured against
            // a page layout that already includes its predecessors' wrapping.
            // Mirrors `PageStackView.rebuildFloatingImageLayout`; see the
            // comment there for why this is a single ordered sweep rather than
            // one pass or a fixed-point iteration.
            var final = layOutPages(
                chapterIndex: chapterIndex,
                text: baseText,
                placements: Self.groupedByPage(explicitPlacements),
                sidebars: sidebarsByPage
            )
            var discovered: [FloatingPlacement] = []
            for location in unplacedAttachmentLocations(in: baseText, sizes: sizes) {
                guard let placement = discoverPlacement(
                    at: location,
                    in: final.storage,
                    layoutManager: final.layoutManager,
                    pages: final.pages,
                    sizes: sizes
                ) else { continue }
                discovered.append(placement)
                final = layOutPages(
                    chapterIndex: chapterIndex,
                    text: baseText,
                    placements: Self.groupedByPage(explicitPlacements + discovered),
                    sidebars: sidebarsByPage
                )
            }

            layouts.append(ChapterLayout(textStorage: final.storage, layoutManager: final.layoutManager))
            pages.append(contentsOf: final.pages)
        }
    }

    private struct FloatingPlacement {
        var order = 0
        var rotationDegrees: Double = 0
        let page: Int
        let contentRect: NSRect
        let image: NSImage
        /// Mirrors `PageStackView.FloatingPlacement.anchoredToParagraph`: an
        /// image sitting at its paragraph's top must not let its exclusion
        /// reach into the line above, or that line gets narrowed and shoved.
        var anchoredToParagraph = false
        /// Mirrors `PageStackView.FloatingPlacement`: the caption beneath the
        /// image and the height it adds.
        var caption: String?
        var captionFont: NSFont?
        var captionHeight: CGFloat = 0

        var footprintRect: NSRect {
            NSRect(
                x: contentRect.minX,
                y: contentRect.minY,
                width: contentRect.width,
                height: contentRect.height + captionHeight
            )
        }
    }

    /// The caption stored for the image at `location`, and the font it is set
    /// in — small italic in the family of the surrounding text, as the editor
    /// does.
    private static func caption(at location: Int, in text: NSAttributedString) -> (String, NSFont)? {
        guard location < text.length,
              let caption = ImageCaption.normalized(
                  text.attribute(.inklingImageCaption, at: location, effectiveRange: nil) as? String
              )
        else { return nil }
        let textFont = text.attribute(.font, at: location, effectiveRange: nil) as? NSFont
        return (caption, ImageCaption.font(near: textFont))
    }

    private static func captionHeight(at location: Int, in text: NSAttributedString, width: CGFloat) -> CGFloat {
        guard let (caption, font) = caption(at: location, in: text) else { return 0 }
        return ImageCaption.height(of: caption, width: width, font: font)
    }

    /// `placement` with the caption of the image at `location` attached.
    private static func withCaption(
        _ placement: FloatingPlacement,
        at location: Int,
        in text: NSAttributedString
    ) -> FloatingPlacement {
        var placement = placement
        placement.order = location
        guard let (caption, font) = caption(at: location, in: text) else { return placement }
        placement.caption = caption
        placement.captionFont = font
        placement.captionHeight = ImageCaption.height(
            of: caption, width: ImageRotation.bounds(of: placement.contentRect, degrees: placement.rotationDegrees).width, font: font
        )
        return placement
    }

    private struct LayoutPass {
        let storage: NSTextStorage
        let layoutManager: NSLayoutManager
        let pages: [PageLayout]
    }

    private static func displaySize(of attachment: NSTextAttachment) -> NSSize? {
        let boundsSize = attachment.bounds.size
        if boundsSize.width > 0, boundsSize.height > 0 { return boundsSize }
        guard let imageSize = (attachment.image ?? ImageAttachmentContent.image(of: attachment))?.size,
              imageSize.width > 0, imageSize.height > 0
        else { return nil }
        return imageSize
    }

    private static func groupedByPage(_ placements: [FloatingPlacement]) -> [Int: [FloatingPlacement]] {
        Dictionary(grouping: placements, by: \.page)
    }

    /// Finds attachments the user positioned (they carry a placement
    /// attribute) and converts each to a page + content-relative rect.
    private func floatingPlacementsWithSavedPosition(
        in text: NSAttributedString,
        sizes: [ObjectIdentifier: NSSize]
    ) -> [FloatingPlacement] {
        var placements: [FloatingPlacement] = []
        let fullRange = NSRange(location: 0, length: text.length)
        text.enumerateAttribute(.attachment, in: fullRange) { value, range, _ in
            guard let attachment = value as? NSTextAttachment,
                  let savedPosition = text.attribute(
                      .inklingFloatingImagePosition,
                      at: range.location,
                      effectiveRange: nil
                  ) as? FloatingImagePosition,
                  savedPosition.isValidForPersistence,
                  let size = sizes[ObjectIdentifier(attachment)],
                  let image = attachmentImages[ObjectIdentifier(attachment)]
            else { return }

            let captionHeight = Self.captionHeight(
                at: range.location,
                in: text,
                width: size.width
            )
            // The print view represents the printer's imageable area, not the
            // full sheet. Translate the saved paper origin into that space and
            // clamp the complete footprint there so neither image nor caption
            // is silently clipped by a printer's non-printable margins.
            let contentOrigin = CGPoint(
                x: savedPosition.origin.x - leftMargin,
                y: savedPosition.origin.y - topMargin
            )
            let clampedContentOrigin = FloatingImagePlacement.clampedOrigin(
                contentOrigin,
                imageSize: NSSize(
                    width: size.width,
                    height: size.height + captionHeight
                ),
                paperSize: pageSize
            )
            let contentRect = NSRect(
                origin: canvasPaperSize == nil ? clampedContentOrigin : contentOrigin,
                size: size
            )
            let rotation = canvasPaperSize == nil ? 0 : ImageRotation.normalized(
                text.attribute(.inklingImageRotation, at: range.location, effectiveRange: nil) as? Double
            )
            placements.append(Self.withCaption(
                FloatingPlacement(rotationDegrees: rotation, page: savedPosition.page, contentRect: contentRect, image: image),
                at: range.location,
                in: text
            ))
        }
        return placements
    }

    /// Collects each floating sidebar's page + content-relative rect and its
    /// (forced-black) text, mirroring how positioned images are gathered.
    private func sidebarPlacements(in text: NSAttributedString) -> [Int: [PlacedSidebar]] {
        var byPage: [Int: [PlacedSidebar]] = [:]
        text.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: text.length)
        ) { value, range, _ in
            guard let sidebar = value as? SidebarAttachment else { return }
            let page: Int
            let contentRect: NSRect
            var size = sidebar.displaySize
            if canvasPaperSize != nil { size.height -= SidebarStyle.headerHeight }
            if let position = sidebar.position {
                page = position.page
                contentRect = FloatingImagePlacement.contentRect(
                    origin: position.origin,
                    imageSize: size,
                    leftMargin: leftMargin,
                    topMargin: topMargin
                )
            } else {
                // Same fallback as the editor (`PageStackView.layoutSidebars`):
                // a box with no usable saved position — its record failed
                // validation on load — sits at the top right of the first
                // page. Leaving it out dropped it from print and PDF.
                page = 0
                contentRect = NSRect(
                    x: max(0, pageSize.width - size.width), y: 0,
                    width: size.width, height: size.height
                )
            }
            let content = NSMutableAttributedString()
            if let decoded = RichTextCodec.decode(sidebar.contentData) {
                content.append(decoded)
                if canvasPaperSize == nil {
                    content.addAttribute(.foregroundColor, value: NSColor.black,
                                         range: NSRange(location: 0, length: content.length))
                }
            }
            byPage[page, default: []].append(
                PlacedSidebar(
                    order: range.location, contentRect: contentRect, content: content, title: sidebar.displayTitle
                )
            )
        }
        return byPage
    }

    /// Finds attachments *without* a saved position and locates each one's
    /// containing page and its paragraph's first line, mirroring the editor's
    /// auto-float anchor. An image that can't fit in what's left of its
    /// paragraph's page moves to the top of the next page instead of printing
    /// past the page's bottom edge.
    /// Character locations of the attachments with no saved position, in
    /// document order — the order they have to be measured and wrapped in.
    private func unplacedAttachmentLocations(
        in text: NSAttributedString,
        sizes: [ObjectIdentifier: NSSize]
    ) -> [Int] {
        var locations: [Int] = []
        text.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: text.length)
        ) { value, range, _ in
            guard let attachment = value as? NSTextAttachment,
                  !(attachment is SidebarAttachment),
                  text.attribute(.inklingFloatingImagePosition, at: range.location, effectiveRange: nil) == nil,
                  sizes[ObjectIdentifier(attachment)] != nil,
                  attachmentImages[ObjectIdentifier(attachment)] != nil
            else { return }
            locations.append(range.location)
        }
        return locations
    }

    private func discoverPlacement(
        at location: Int,
        in storage: NSTextStorage,
        layoutManager: NSLayoutManager,
        pages: [PageLayout],
        sizes: [ObjectIdentifier: NSSize]
    ) -> FloatingPlacement? {
        var placement: FloatingPlacement?
        let range = NSRange(location: location, length: 1)
        storage.enumerateAttribute(.attachment, in: range) { value, range, _ in
            guard let attachment = value as? NSTextAttachment,
                  !(attachment is SidebarAttachment),
                  let size = sizes[ObjectIdentifier(attachment)],
                  let image = attachmentImages[ObjectIdentifier(attachment)]
            else { return }

            let hint = storage.attribute(
                .inklingImportedImagePlacementHint,
                at: range.location,
                effectiveRange: nil
            ) as? ImportedImagePlacementHint

            // Float beside the image's own line (matching the editor), so an
            // image referenced mid-paragraph lands beside that text rather than
            // being lifted to the paragraph's top — except for an imported
            // Word anchor that is explicitly paragraph-relative, which Word
            // itself draws at the paragraph's top.
            let measurementLocation = ImportedImageAnchor.measurementLocation(
                for: hint,
                attachmentLocation: range.location,
                in: storage
            )
            let glyphIndex = layoutManager.glyphRange(
                forCharacterRange: NSRange(location: measurementLocation, length: 1),
                actualCharacterRange: nil
            ).location
            guard let page = pages.firstIndex(where: { NSLocationInRange(glyphIndex, $0.glyphRange) })
            else { return }

            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)

            if let hint {
                let paperSize = NSSize(
                    width: pageSize.width + leftMargin * 2,
                    height: pageSize.height + topMargin * 2
                )
                let origin = FloatingImagePlacement.approximatedOrigin(
                    for: hint,
                    anchorLineRect: lineRect,
                    imageSize: size,
                    paperSize: paperSize,
                    leftMargin: leftMargin,
                    topMargin: topMargin,
                    contentWidth: pageSize.width,
                    contentHeight: pageSize.height
                )
                var rect = FloatingImagePlacement.contentRect(
                    origin: origin,
                    imageSize: size,
                    leftMargin: leftMargin,
                    topMargin: topMargin
                )
                var targetPage = page
                let captionHeight = Self.captionHeight(at: range.location, in: storage, width: rect.width)
                // Matches the editor: an imported offset can drop a tall image
                // past the bottom of the page its paragraph landed on, so park
                // it at the top of the next page instead of bleeding over.
                if rect.minY > 0, rect.maxY + captionHeight > pageSize.height {
                    targetPage = page + 1
                    rect.origin.y = 0
                }
                placement = Self.withCaption(
                    FloatingPlacement(page: targetPage, contentRect: rect, image: image,
                                      anchoredToParagraph: true),
                    at: range.location,
                    in: storage
                )
                return
            }

            // The caption counts, as in the editor: an image must not leave
            // its caption on another page.
            let width = min(size.width, pageSize.width)
            let footprintHeight = size.height
                + Self.captionHeight(at: range.location, in: storage, width: width)
            let fits = lineRect.minY + footprintHeight <= pageSize.height
            let placedPage = fits ? page : page + 1
            let y: CGFloat = fits ? lineRect.minY : 0
            let contentRect = NSRect(x: 0, y: y, width: width, height: size.height)
            placement = Self.withCaption(
                FloatingPlacement(page: placedPage, contentRect: contentRect, image: image,
                                  anchoredToParagraph: true),
                at: range.location,
                in: storage
            )
        }
        return placement
    }

    /// Lays out one chapter's pages given every floating image's page number
    /// (known upfront). Builds a fresh storage/layout manager each call so the
    /// discovery pass and the final pass never share layout state.
    private func layOutPages(
        chapterIndex: Int,
        text: NSAttributedString,
        placements: [Int: [FloatingPlacement]],
        sidebars: [Int: [PlacedSidebar]] = [:]
    ) -> LayoutPass {
        let storage = NSTextStorage(attributedString: text)
        // A callout-aware layout manager. The print view draws one page per
        // container, so each callout box is naturally page-bounded.
        let layoutManager = CalloutLayoutManager()
        storage.addLayoutManager(layoutManager)

        var exclusions: [Int: [NSBezierPath]] = [:]
        var drawables: [Int: [PlacedImage]] = [:]
        for (page, list) in placements {
            for placement in list {
                if canvasPaperSize == nil, var rect = FloatingImagePlacement.exclusionRect(
                    contentRect: placement.footprintRect,
                    contentWidth: pageSize.width,
                    gutter: 8,
                    topGutter: placement.anchoredToParagraph ? 0 : nil
                ) {
                    if placement.anchoredToParagraph {
                        let snapped = rect.minY.rounded(.up)
                        rect = CGRect(x: rect.minX, y: snapped,
                                      width: rect.width, height: max(0, rect.maxY - snapped))
                    }
                    exclusions[page, default: []].append(NSBezierPath(rect: rect))
                }
                drawables[page, default: []].append(PlacedImage(
                    order: placement.order,
                    contentRect: placement.contentRect,
                    image: placement.image,
                    rotationDegrees: placement.rotationDegrees,
                    caption: placement.caption,
                    captionFont: placement.captionFont,
                    captionHeight: placement.captionHeight
                ))
            }
        }
        // Sidebars reserve the same kind of exclusion so body text wraps around them.
        for (page, list) in sidebars {
            for sidebar in list {
                if canvasPaperSize == nil, let rect = FloatingImagePlacement.exclusionRect(
                    contentRect: sidebar.contentRect,
                    contentWidth: pageSize.width,
                    gutter: 8
                ) {
                    exclusions[page, default: []].append(NSBezierPath(rect: rect))
                }
            }
        }
        let maxImagePage = max(placements.keys.max() ?? -1, sidebars.keys.max() ?? -1)

        var laidOutPages: [PageLayout] = []
        var laidOutGlyphs = 0
        var pageIndex = 0
        while pageIndex < Self.maximumPages {
            let container = NSTextContainer(size: pageSize)
            container.lineFragmentPadding = 0
            container.exclusionPaths = exclusions[pageIndex] ?? []
            layoutManager.addTextContainer(container)
            layoutManager.ensureLayout(for: container)

            var range = layoutManager.glyphRange(for: container)
            var droppedExclusions = false

            // A page that swallows no glyphs at all stops the loop below, and
            // everything after it would simply never be printed. The usual cause
            // is this page's own exclusions leaving no room to set a line — an
            // image as tall as the text column, say. Dropping them and trying
            // again prints the text over the image, which is wrong-looking but
            // recoverable; losing the rest of the chapter silently is not.
            if NSMaxRange(range) <= laidOutGlyphs,
               laidOutGlyphs < layoutManager.numberOfGlyphs,
               !container.exclusionPaths.isEmpty {
                container.exclusionPaths = []
                droppedExclusions = true
                layoutManager.ensureLayout(for: container)
                range = layoutManager.glyphRange(for: container)
            }

            laidOutPages.append(PageLayout(
                chapterIndex: chapterIndex,
                textContainer: container,
                glyphRange: range,
                droppedExclusions: droppedExclusions,
                images: drawables[pageIndex] ?? [],
                sidebars: sidebars[pageIndex] ?? []
            ))

            // Still nothing after dropping the exclusions means a single line
            // taller than the page, which no amount of further pages can fix.
            let progressed = NSMaxRange(range) > laidOutGlyphs
            laidOutGlyphs = max(laidOutGlyphs, NSMaxRange(range))
            pageIndex += 1

            let moreText = progressed && laidOutGlyphs < layoutManager.numberOfGlyphs
            let moreImages = pageIndex <= maxImagePage
            if !moreText && !moreImages { break }
        }
        return LayoutPass(storage: storage, layoutManager: layoutManager, pages: laidOutPages)
    }

    /// Upper bound on pages per chapter. `maxImagePage` comes from a page number
    /// stored in the document, so a corrupt or hand-edited file could otherwise
    /// ask this loop to allocate a container per page for billions of pages.
    /// Matches `PageStackView.maxPages`.
    private static let maximumPages = 5_000

    override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        range.pointee = NSRange(location: 1, length: pageCount)
        return true
    }

    override func rectForPage(_ page: Int) -> NSRect {
        NSRect(x: 0, y: CGFloat(page - 1) * sheetSize.height, width: sheetSize.width, height: sheetSize.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        if let titlePage {
            let pageRect = NSRect(x: 0, y: 0, width: pageSize.width, height: pageSize.height)
            if pageRect.intersects(dirtyRect) {
                drawTitlePage(titlePage, in: pageRect)
            }
        }

        for (bodyPage, page) in pages.enumerated() {
            let physicalPage = bodyPage + titlePageCount
            let pageRect = rectForPage(physicalPage + 1)
            guard pageRect.intersects(dirtyRect) else { continue }

            let layoutManager = layouts[page.chapterIndex].layoutManager
            let origin = canvasPaperSize == nil ? pageRect.origin
                : NSPoint(x: pageRect.minX + leftMargin, y: pageRect.minY + topMargin)

            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: pageRect).addClip()
            layoutManager.drawBackground(forGlyphRange: page.glyphRange, at: origin)
            layoutManager.drawGlyphs(forGlyphRange: page.glyphRange, at: origin)
            if canvasPaperSize != nil {
                let images = page.images.map { image in (image.order, { self.drawImage(image, at: origin) }) }
                let boxes = page.sidebars.map { box in (box.order, { self.drawSidebar(box, at: origin) }) }
                for (_, draw) in (images + boxes).sorted(by: { $0.0 < $1.0 }) { draw() }
            } else {
                for image in page.images { drawImage(image, at: origin) }
                for sidebar in page.sidebars { drawSidebar(sidebar, at: origin) }
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func drawImage(_ placed: PlacedImage, at origin: NSPoint) {
        let imageRect = placed.contentRect.offsetBy(dx: origin.x, dy: origin.y)
        ImageRotation.draw(placed.image, in: imageRect, degrees: placed.rotationDegrees)
        if let caption = placed.caption, let font = placed.captionFont {
            ImageCaption.draw(
                caption,
                in: ImageCaption.textRect(
                    below: ImageRotation.bounds(of: imageRect, degrees: placed.rotationDegrees),
                    height: placed.captionHeight
                ),
                font: font
            )
        }
    }

    /// Draws the title-page block centered both horizontally (via the string's
    /// centered paragraph style) and vertically (by measuring the block and
    /// insetting it within the page).
    private func drawTitlePage(_ text: NSAttributedString, in pageRect: NSRect) {
        let measured = text.boundingRect(
            with: NSSize(width: pageRect.width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let y = pageRect.minY + max(0, (pageRect.height - measured.height) / 2)
        let drawRect = NSRect(x: pageRect.minX, y: y, width: pageRect.width, height: measured.height)
        text.draw(with: drawRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
    }

    /// Draws one floating sidebar box (fill, header, wrapped text, border) at its
    /// placed rect. Mirrors `SidebarTextView.draw` so screen and paper match.
    private func drawSidebar(_ sidebar: PlacedSidebar, at origin: NSPoint) {
        let box = sidebar.contentRect.offsetBy(dx: origin.x, dy: origin.y)
        if canvasPaperSize != nil {
            let textRect = box.insetBy(dx: SidebarStyle.padding, dy: SidebarStyle.padding)
            sidebar.content.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
            return
        }
        let path = NSBezierPath(
            roundedRect: box.insetBy(dx: SidebarStyle.borderWidth / 2, dy: SidebarStyle.borderWidth / 2),
            xRadius: SidebarStyle.cornerRadius,
            yRadius: SidebarStyle.cornerRadius
        )
        SidebarStyle.fillColor.setFill()
        path.fill()

        (sidebar.title as NSString).draw(
            at: NSPoint(x: box.minX + SidebarStyle.padding, y: box.minY + 5),
            withAttributes: [
                .font: NSFont.boldSystemFont(ofSize: 10),
                .foregroundColor: SidebarStyle.accentColor,
            ]
        )

        let textRect = NSRect(
            x: box.minX + SidebarStyle.padding,
            y: box.minY + SidebarStyle.headerHeight + SidebarStyle.padding,
            width: max(0, box.width - SidebarStyle.padding * 2),
            height: max(0, box.height - SidebarStyle.headerHeight - SidebarStyle.padding * 2)
        )
        sidebar.content.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])

        SidebarStyle.accentColor.setStroke()
        path.lineWidth = SidebarStyle.borderWidth
        path.stroke()
    }

    /// Draws the running head and page-number folio into the page margins. The
    /// print system invokes this once per page with the full paper size; we
    /// temporarily resize to that size so margin-band coordinates are valid,
    /// then restore. The current page number comes from the active operation.
    override func drawPageBorder(with borderSize: NSSize) {
        guard let operation = NSPrintOperation.current else { return }
        let page = operation.currentPage
        let info = operation.printInfo

        // The title page carries no running head or folio.
        guard !isTitlePage(page: page) else { return }
        let bodyPage = page - titlePageCount
        let folioPage = firstPageNumber + bodyPage - 1

        let savedFrame = frame
        frame = NSRect(origin: .zero, size: borderSize)
        defer { frame = savedFrame }

        // A picture book page is centred on whatever paper was chosen, so its
        // margins are measured from the square sheet, not the paper's edge.
        let sheetInset = canvasPaperSize.map {
            NSSize(width: max(0, (borderSize.width - $0.width) / 2),
                   height: max(0, (borderSize.height - $0.height) / 2))
        } ?? .zero
        let left = canvasPaperSize == nil ? info.leftMargin : sheetInset.width + leftMargin
        let right = canvasPaperSize == nil ? info.rightMargin : sheetInset.width + leftMargin
        // Distance from the paper's bottom edge to the middle of the folio band.
        let folioFromBottom = canvasPaperSize == nil
            ? info.bottomMargin / 2
            : sheetInset.height + topMargin / 2
        let contentWidth = borderSize.width - left - right
        // Page borders draw in the print context, whose orientation can differ from the view.
        let borderIsFlipped = NSGraphicsContext.current?.isFlipped == true
        let headCenterY = borderIsFlipped ? info.topMargin / 2 : borderSize.height - info.topMargin / 2
        let folioCenterY = borderIsFlipped ? borderSize.height - folioFromBottom : folioFromBottom

        let chapterTitle = chapterIndex(forPage: page).map { chapterTitles[$0] } ?? ""
        if let head = ManuscriptRunningHead.headText(
            bookTitle: bookTitle,
            chapterTitle: chapterTitle,
            page: folioPage,
            isChapterStart: isChapterStart(page: page)
        ) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = ManuscriptRunningHead.headAlignment(page: folioPage)
            paragraph.lineBreakMode = .byTruncatingTail
            let rect = NSRect(
                x: left,
                y: headCenterY - 6,
                width: contentWidth,
                height: 12
            )
            (head as NSString).draw(in: rect, withAttributes: marginAttributes(paragraph))
        }

        guard pageNumberPosition != .hidden else { return }
        let folioParagraph = NSMutableParagraphStyle()
        folioParagraph.alignment = ManuscriptRunningHead.folioAlignment(
            position: pageNumberPosition, page: folioPage
        )
        let folioRect = NSRect(
            x: left,
            y: folioCenterY - 6,
            width: contentWidth,
            height: 12
        )
        (ManuscriptRunningHead.folioText(page: folioPage) as NSString)
            .draw(in: folioRect, withAttributes: marginAttributes(folioParagraph))
    }

    private func marginAttributes(_ paragraph: NSParagraphStyle) -> [NSAttributedString.Key: Any] {
        [
            .font: NSFont.systemFont(ofSize: 9),
            .foregroundColor: NSColor.black,
            .paragraphStyle: paragraph
        ]
    }
}
