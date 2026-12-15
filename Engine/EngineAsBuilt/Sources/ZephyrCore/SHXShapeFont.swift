import Foundation

// =========================================================================
// MARK: - SHXShapeFont
//
// Parses AutoCAD .SHX shape font files and renders text as vector line-segment
// geometry. SHX fonts encode each glyph as a series of (length, direction)
// bytes with special control codes — pure vector data with no textures or
// rasterization, making them perfect at any zoom level.
//
// Format reference: "AutoCAD Shape Font File Format"
// - Header: null-terminated ASCII text (e.g. "AutoCAD-86 unifont 1.0")
// - Glyph table: (shapeNumber, dataLength) pairs
// - Glyph data: vector bytes terminated by byte 0

// =========================================================================
// MARK: - SHXShapeFont
// =========================================================================

/// Parses an AutoCAD .SHX shape font file and renders text as line-segment geometry.
///
/// SHX fonts encode each glyph as a series of (length, direction) bytes along with
/// special control codes. This is pure vector data — no textures, no rasterization,
/// perfect at any zoom level.
///
/// Format reference: "AutoCAD Shape Font File Format"
/// - Header: null-terminated ASCII text (e.g. "AutoCAD-86 unifont 1.0")
/// - Glyph table: for each glyph: shapeNumber(u16), dataLength(u16)
/// - Glyph data: vector/special bytes, terminated by byte 0
public final class SHXShapeFont: @unchecked Sendable {

    /// A polygon with outer boundary and optional hole loops, used for filled outline fonts.
    public struct GlyphPolygon: Sendable {
        public let outer: [(x: Double, y: Double)]
        public let holes: [[(x: Double, y: Double)]]

        public init(outer: [(x: Double, y: Double)], holes: [[(x: Double, y: Double)]] = []) {
            self.outer = outer
            self.holes = holes
        }
    }

    /// Decoded glyph: a list of line segments in glyph-local coordinates,
    /// plus optional filled polygons for outline shape fonts.
    public struct GlyphShape: Sendable {
        public let segments: [(x1: Double, y1: Double, x2: Double, y2: Double)]
        public let filledPolygons: [GlyphPolygon]
        public let openSegments: [(x1: Double, y1: Double, x2: Double, y2: Double)]
        /// Advance width to next character position.
        public let advanceX: Double

        public init(
            segments: [(x1: Double, y1: Double, x2: Double, y2: Double)],
            filledPolygons: [GlyphPolygon] = [],
            openSegments: [(x1: Double, y1: Double, x2: Double, y2: Double)] = [],
            advanceX: Double
        ) {
            self.segments = segments
            self.filledPolygons = filledPolygons
            self.openSegments = openSegments
            self.advanceX = advanceX
        }
    }

    /// The total height of the font (from top descender to bottom ascender).
    /// All glyph coordinates are relative to origin at baseline-left.
    public private(set) var fontHeight: Double = 21.0

    /// Whether this font represents closed outline shapes (e.g. HELV_OUT, OUTLINE)
    /// that should be filled solid rather than drawn as wireframe strokes.
    public private(set) var isOutlineFont: Bool = false

    /// The stroke width ratio relative to glyph height for rendering multi-stroke or bold fonts.
    /// When > 0, the renderer assigns a geometric model width (`height * strokeWidthRatio`)
    /// so the strokes overlap and render as solid bold glyphs rather than hollow wireframes.
    public private(set) var strokeWidthRatio: Double = 0.0

    public func setOutlineFont(_ isOutline: Bool) {
        guard self.isOutlineFont != isOutline else { return }
        self.isOutlineFont = isOutline
        if isOutline {
            for (code, glyph) in glyphs {
                if glyph.filledPolygons.isEmpty && !glyph.segments.isEmpty {
                    let (polygons, openSegs) = Self.assembleGlyphPolygons(from: glyph.segments)
                    glyphs[code] = GlyphShape(
                        segments: glyph.segments,
                        filledPolygons: polygons,
                        openSegments: openSegs,
                        advanceX: glyph.advanceX)
                }
            }
        }
    }

    public func setStrokeWidthRatio(_ ratio: Double) {
        self.strokeWidthRatio = ratio
    }

    private var glyphs: [Int: GlyphShape] = [:]

    /// Whether parsing produced drawable character shapes. Some legacy SHX
    /// files use a format variant this parser does not yet understand; treating
    /// those as loaded fonts silently drops every text glyph.
    public var isUsable: Bool {
        !glyphs.isEmpty && glyphs.values.contains(where: { !$0.segments.isEmpty })
    }

    // Glyph width cache (used for text layout)
    private var widths: [Int: Double] = [:]

    // Code 7 can invoke another shape from the same SHX file. Keep the raw
    // definitions so referenced shapes can be interpreted in the caller's
    // current position, scale, draw mode, and position stack.
    private var shapeDefinitions: [Int: Data] = [:]
    private var subshapeNumberByteCount: Int = 2

    // MARK: - Initialization

    /// Load an SHX font from a file URL.
    public init(url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        try parse(data: data, sourceName: url.lastPathComponent)
    }

    /// Load an SHX font from in-memory data.
    public init(data: Data, sourceName: String? = nil) throws {
        try parse(data: data, sourceName: sourceName)
    }

    // MARK: - Parsing

    private struct BinaryReader {
        let data: Data
        var pos: Int = 0

        mutating func readUInt8() -> UInt8 {
            let val = data[pos]
            pos += 1
            return val
        }

        // `RawSpan.load` (SE-0525) — safe loading, and available at macOS 10.14.4+ via
        // SwiftCompatibilitySpan despite the 6.4 proposal number. See LittleEndianBytes.read.
        mutating func readUInt16() -> UInt16 {
            let value = UInt16(littleEndian: LittleEndianBytes.read(UInt16.self, from: data, at: pos))
            pos += 2
            return value
        }

        mutating func readUInt32() -> UInt32 {
            let value = UInt32(littleEndian: LittleEndianBytes.read(UInt32.self, from: data, at: pos))
            pos += 4
            return value
        }

        /// Reads to the next CR / LF / NUL. Decodes the scanned range in one step rather than
        /// appending byte-by-byte into a scratch array.
        mutating func readString() -> String {
            let start = pos
            while pos < data.count {
                let b = data[pos]
                pos += 1
                if b == 0x0D || b == 0x0A || b == 0x00 { break }
            }
            var end = pos
            if end > start, data[end - 1] == 0x0D || data[end - 1] == 0x0A || data[end - 1] == 0x00 {
                end -= 1          // the terminator itself is not part of the string
            }
            guard end > start else { return "" }
            return String(data: data[start..<end], encoding: .ascii) ?? ""
        }

        /// Returns a copy, not a slice: callers index the result from zero (`decodeShape` is handed
        /// `offset: 0`), and a `Data` slice keeps the original buffer's indices.
        mutating func readBytes(_ count: Int) -> Data {
            let start = pos
            let end = min(pos + count, data.count)
            pos += count
            return data.subdata(in: start..<end)
        }
    }

    private func parse(data: Data, sourceName: String? = nil) throws {
        if let sourceName {
            let lower = sourceName.lowercased()
            if lower.contains("outline") || lower.contains("_out") || lower.contains("timesout") {
                self.isOutlineFont = true
            }
        }

        var shape0Name: String? = nil
        var reader = BinaryReader(data: data)
        let header = reader.readString()
        
        // The compiled header ends with CR/LF/SUB. `readString()` already
        // consumed CR (or the single terminator used by older variants), so
        // consume only the remaining LF/SUB bytes. Do not skip NUL bytes here:
        // shape fonts commonly begin their content with start-code 0x0000.
        if reader.pos < data.count && data[reader.pos] == 0x0A {
            reader.pos += 1
        }
        if reader.pos < data.count && data[reader.pos] == 0x1A {
            reader.pos += 1
        }
        
        let parts = header.components(separatedBy: " ")
        guard parts.count >= 2 else {
            throw SHXError.invalidHeader
        }
        
        let fontType = parts[1].lowercased()
        
        if fontType == "unifont" {
            subshapeNumberByteCount = 2
            let count = Int(reader.readUInt32())
            _ = reader.readUInt16() // length
            
            // Read font name
            let fontName = reader.readString()
            shape0Name = fontName
            let lowerFontName = fontName.lowercased()
            if lowerFontName.contains("outline") || lowerFontName.contains("_out") || lowerFontName.contains("timesout") {
                self.isOutlineFont = true
            }
            let above = Double(reader.readUInt8())
            _ = reader.readUInt8() // below
            _ = reader.readUInt8() // mode
            _ = reader.readUInt8() // encoding
            _ = reader.readUInt8() // embedded
            _ = reader.readUInt8() // ignore byte
            
            if above > 0 {
                self.fontHeight = above
            }
            
            print("[SHX] Parsing unifont: count=\(count), fontHeight=\(fontHeight)")
            
            for _ in 0..<(count - 1) {
                guard reader.pos + 4 <= data.count else { break }
                let index = Int(reader.readUInt16())
                let len = Int(reader.readUInt16())
                guard reader.pos + len <= data.count else { break }
                let rawGlyphData = reader.readBytes(len)
                
                if let glyph = decodeShape(data: rawGlyphData, offset: 0, length: rawGlyphData.count) {
                    glyphs[index] = glyph
                    if !glyph.segments.isEmpty {
                        let allX = glyph.segments.flatMap { [$0.x1, $0.x2] }
                        widths[index] = (allX.max() ?? 0) - (allX.min() ?? 0)
                    } else {
                        widths[index] = 0
                    }
                }
            }
        } else if fontType == "shapes" {
            subshapeNumberByteCount = 1
            let start = Int(reader.readUInt16())
            let end = Int(reader.readUInt16())
            let count = Int(reader.readUInt16())
            
            print("[SHX] Parsing shapes: start=\(start), end=\(end), count=\(count)")
            
            var glyphRef: [(index: Int, length: Int)] = []
            for _ in 0..<count {
                guard reader.pos + 4 <= data.count else { break }
                let index = Int(reader.readUInt16())
                let len = Int(reader.readUInt16())
                glyphRef.append((index, len))
            }
            
            var definitions: [Int: Data] = [:]
            for ref in glyphRef {
                guard reader.pos + ref.length <= data.count else { break }
                definitions[ref.index] = reader.readBytes(ref.length)
            }

            // All definitions must be available before decoding because a glyph
            // can reference a shape that appears later in the compiled table.
            shapeDefinitions = definitions

            for ref in glyphRef {
                guard let rawGlyphData = definitions[ref.index] else { continue }

                if ref.index == 0 {
                    // Font metadata shape
                    var subReader = BinaryReader(data: rawGlyphData)
                    let name0 = subReader.readString()
                    shape0Name = name0
                    let lowerShape0 = name0.lowercased()
                    if lowerShape0.contains("outline") || lowerShape0.contains("_out") || lowerShape0.contains("timesout") {
                        self.isOutlineFont = true
                    }
                    if subReader.pos < rawGlyphData.count {
                        let above = Double(subReader.readUInt8())
                        if above > 0 {
                            self.fontHeight = above
                            print("[SHX] Parsed fontHeight from shape 0: \(fontHeight)")
                        }
                    }
                } else if let glyph = decodeShape(
                    data: rawGlyphData,
                    offset: 0,
                    length: rawGlyphData.count,
                    rootShapeNumber: ref.index
                ) {
                    glyphs[ref.index] = glyph
                    if !glyph.segments.isEmpty {
                        let allX = glyph.segments.flatMap { [$0.x1, $0.x2] }
                        widths[ref.index] = (allX.max() ?? 0) - (allX.min() ?? 0)
                    } else {
                        widths[ref.index] = 0
                    }
                }
            }
        } else if fontType == "bigfont" {
            subshapeNumberByteCount = 2
            let count = Int(reader.readUInt16())
            let length = Int(reader.readUInt16())
            let changeCount = Int(reader.readUInt16())
            
            print("[SHX] Parsing bigfont: count=\(count), length=\(length), changeCount=\(changeCount)")
            
            // Skip changes
            reader.pos += changeCount * 4
            
            var glyphRef: [(index: Int, length: Int, offset: Int)] = []
            for _ in 0..<count {
                guard reader.pos + 8 <= data.count else { break }
                let index = Int(reader.readUInt16())
                let len = Int(reader.readUInt16())
                let offset = Int(reader.readUInt32())
                glyphRef.append((index, len, offset))
            }
            
            for ref in glyphRef {
                guard ref.offset + ref.length <= data.count else { continue }
                let glyphData = data.subdata(in: ref.offset..<(ref.offset + ref.length))
                
                if ref.index == 0 {
                    var subReader = BinaryReader(data: glyphData)
                    let name0 = subReader.readString()
                    shape0Name = name0
                    let lowerShape0 = name0.lowercased()
                    if lowerShape0.contains("outline") || lowerShape0.contains("_out") || lowerShape0.contains("timesout") {
                        self.isOutlineFont = true
                    }
                    if subReader.pos < glyphData.count {
                        let above = Double(subReader.readUInt8())
                        if above > 0 {
                            self.fontHeight = above
                            print("[SHX] Parsed fontHeight from shape 0: \(fontHeight)")
                        }
                    }
                } else {
                    if let glyph = decodeShape(data: glyphData, offset: 0, length: ref.length) {
                        glyphs[ref.index] = glyph
                        if !glyph.segments.isEmpty {
                            let allX = glyph.segments.flatMap { [$0.x1, $0.x2] }
                            widths[ref.index] = (allX.max() ?? 0) - (allX.min() ?? 0)
                        } else {
                            widths[ref.index] = 0
                        }
                    }
                }
            }
        } else {
            throw SHXError.parseFailed("Unsupported font type: \(fontType)")
        }

        self.strokeWidthRatio = Self.detectStrokeWidthRatio(
            sourceName: sourceName,
            shape0Name: shape0Name,
            fontHeight: self.fontHeight,
            glyphs: self.glyphs
        )
        
        print("[SHX] Parsed font. Glyphs count: \(glyphs.count), isOutlineFont: \(isOutlineFont), strokeWidthRatio: \(strokeWidthRatio)")
    }

    private static func detectStrokeWidthRatio(
        sourceName: String?,
        shape0Name: String?,
        fontHeight: Double,
        glyphs: [Int: GlyphShape]
    ) -> Double {
        guard fontHeight > 0 else { return 0.0 }
        let name = ((sourceName ?? "") + " " + (shape0Name ?? "")).lowercased()

        // Explicit multi-stroke font naming checks
        if name.contains("romand") || name.contains("duplex") || name.contains("-d") || name.contains("2d") {
            return 1.0 / fontHeight
        }
        if name.contains("romant") || name.contains("triplex") || name.contains("-t") || name.contains("3d") {
            return 1.0 / fontHeight
        }
        if name.contains("bold") {
            return 1.0 / fontHeight
        }
        if name.contains("romanc") || name.contains("italicc") || name.contains("italict") || name.contains("gothic") {
            return 1.0 / fontHeight
        }

        // Geometric parallel-stroke detection:
        // In multi-stroke fonts (e.g. duplex/triplex), glyph 'I' (ASCII 73) or '1' (ASCII 49)
        // consists of 2+ parallel vertical strokes spaced ~1.0 unit apart (<= 0.1 * fontHeight).
        // Single-stroke fonts (simplex, txt, isocp, romans) have only 1 vertical line in 'I'.
        if let iGlyph = glyphs[73] ?? glyphs[49] {
            var verticalXs: [Double] = []
            for seg in iGlyph.segments {
                let dx = abs(seg.x2 - seg.x1)
                let dy = abs(seg.y2 - seg.y1)
                if dx < 1e-4 && dy > fontHeight * 0.4 {
                    verticalXs.append(seg.x1)
                }
            }
            if verticalXs.count >= 2 {
                verticalXs.sort()
                var minSpacing = Double.infinity
                for idx in 0..<(verticalXs.count - 1) {
                    let d = verticalXs[idx + 1] - verticalXs[idx]
                    if d > 0.01 && d < minSpacing {
                        minSpacing = d
                    }
                }
                if minSpacing <= 0.1 * fontHeight {
                    return minSpacing / fontHeight
                }
            }
        }

        return 0.0
    }

    /// Decode a single shape from binary data.
    /// 
    /// SHX shapes use a stack-based byte interpreter where each byte is either a 
    /// special control code (when high nibble = 0) or a direction-length move.
    /// 
    /// Key differences from naive implementations:
    /// - Direction vectors use integer-based multipliers (not trigonometric)
    /// - COND_MODE_2 (0x0E) skips the next command in horizontal text mode
    /// - DIVIDE/MULTIPLY scale is cumulative, not reset
    /// - Segment start points track the last drawn/moved position separately
    private func decodeShape(
        data: Data,
        offset: Int,
        length: Int,
        rootShapeNumber: Int? = nil
    ) -> GlyphShape? {
        guard length > 0 else { return nil }

        var x: Double = 0
        var y: Double = 0
        var lastX: Double = 0
        var lastY: Double = 0
        var penDown = true
        var segments: [(x1: Double, y1: Double, x2: Double, y2: Double)] = []
        var scale: Double = 1.0
        var stack: [(Double, Double)] = []
        var skip = false
        var activeShapes = Set<Int>()
        if let rootShapeNumber {
            activeShapes.insert(rootShapeNumber)
        }

        let dirs: [(dx: Double, dy: Double)] = [
            ( 1.0,  0.0),
            ( 1.0,  0.5),
            ( 1.0,  1.0),
            ( 0.5,  1.0),
            ( 0.0,  1.0),
            (-0.5,  1.0),
            (-1.0,  1.0),
            (-1.0,  0.5),
            (-1.0,  0.0),
            (-1.0, -0.5),
            (-1.0, -1.0),
            (-0.5, -1.0),
            ( 0.0, -1.0),
            ( 0.5, -1.0),
            ( 1.0, -1.0),
            ( 1.0, -0.5),
        ]

        func appendArc(
            centerX: Double,
            centerY: Double,
            radius: Double,
            startAngle: Double,
            sweepAngle: Double
        ) {
            guard radius.isFinite, radius > 1e-12,
                  sweepAngle.isFinite, abs(sweepAngle) > 1e-12 else { return }

            let startX = x
            let startY = y
            let maxSegmentAngle = Double.pi / 18.0
            let segmentCount = max(1, Int(ceil(abs(sweepAngle) / maxSegmentAngle)))

            if penDown {
                var previousX = startX
                var previousY = startY
                for segmentIndex in 1...segmentCount {
                    let fraction = Double(segmentIndex) / Double(segmentCount)
                    let angle = startAngle + sweepAngle * fraction
                    let nextX = centerX + radius * cos(angle)
                    let nextY = centerY + radius * sin(angle)
                    segments.append((
                        x1: previousX,
                        y1: previousY,
                        x2: nextX,
                        y2: nextY))
                    previousX = nextX
                    previousY = nextY
                }
            }

            if abs(abs(sweepAngle) - 2.0 * Double.pi) < 1e-9 {
                x = startX
                y = startY
            } else {
                let endAngle = startAngle + sweepAngle
                x = centerX + radius * cos(endAngle)
                y = centerY + radius * sin(endAngle)
            }
            lastX = x
            lastY = y
        }

        func appendBulgeArc(dx: Double, dy: Double, bulgeByte: Int8) {
            let startX = x
            let startY = y
            let endX = startX + dx
            let endY = startY + dy
            let chordLength = hypot(dx, dy)
            let bulge = Double(bulgeByte) / 127.0

            guard chordLength > 1e-12, abs(bulge) > 1e-12 else {
                if penDown, chordLength > 1e-12 {
                    segments.append((x1: startX, y1: startY, x2: endX, y2: endY))
                }
                x = endX
                y = endY
                lastX = x
                lastY = y
                return
            }

            let midpointX = (startX + endX) * 0.5
            let midpointY = (startY + endY) * 0.5
            let normalX = -dy / chordLength
            let normalY = dx / chordLength
            let centerOffset = chordLength * (1.0 - bulge * bulge) / (4.0 * bulge)
            let centerX = midpointX + normalX * centerOffset
            let centerY = midpointY + normalY * centerOffset
            let radius = hypot(startX - centerX, startY - centerY)
            let startAngle = atan2(startY - centerY, startX - centerX)
            let sweepAngle = 4.0 * atan(bulge)

            appendArc(
                centerX: centerX,
                centerY: centerY,
                radius: radius,
                startAngle: startAngle,
                sweepAngle: sweepAngle)

            x = endX
            y = endY
            lastX = x
            lastY = y
        }

        func interpret(
            _ shapeData: Data,
            offset: Int,
            length: Int,
            depth: Int
        ) {
            guard depth <= 32, length > 0 else { return }

            var pos = offset
            let end = min(shapeData.count, offset + length)

            // Each compiled definition starts with a null-terminated shape name.
            while pos < end {
                let byte = shapeData[pos]
                pos += 1
                if byte == 0 { break }
            }

            while pos < end {
                let b = shapeData[pos]
                pos += 1

                let direction = Int(b & 0x0F)
                let vecLength = Int(b >> 4)

                if vecLength == 0 {
                    switch direction {
                    case 0:
                        return

                    case 1:
                        if !skip { penDown = true }
                        skip = false

                    case 2:
                        if !skip { penDown = false }
                        skip = false

                    case 3:
                        guard pos < end else { return }
                        let factor = Double(shapeData[pos])
                        pos += 1
                        if !skip && factor != 0 { scale /= factor }
                        skip = false

                    case 4:
                        guard pos < end else { return }
                        let factor = Double(shapeData[pos])
                        pos += 1
                        if !skip && factor != 0 { scale *= factor }
                        skip = false

                    case 5:
                        if !skip { stack.append((x, y)) }
                        skip = false

                    case 6:
                        if !skip, let saved = stack.popLast() {
                            x = saved.0
                            y = saved.1
                            lastX = x
                            lastY = y
                        }
                        skip = false

                    case 7:
                        let subshapeNumber: Int
                        if subshapeNumberByteCount == 2 {
                            guard pos + 1 < end else { return }
                            subshapeNumber = Int(shapeData[pos])
                                | (Int(shapeData[pos + 1]) << 8)
                            pos += 2
                        } else {
                            guard pos < end else { return }
                            subshapeNumber = Int(shapeData[pos])
                            pos += 1
                        }

                        if !skip,
                           let subshape = shapeDefinitions[subshapeNumber],
                           !activeShapes.contains(subshapeNumber) {
                            activeShapes.insert(subshapeNumber)
                            interpret(
                                subshape,
                                offset: 0,
                                length: subshape.count,
                                depth: depth + 1)
                            activeShapes.remove(subshapeNumber)
                        }
                        skip = false

                    case 8:
                        guard pos + 1 < end else { return }
                        let dx = Double(Int8(bitPattern: shapeData[pos])) * scale
                        let dy = Double(Int8(bitPattern: shapeData[pos + 1])) * scale
                        pos += 2
                        if !skip {
                            x += dx
                            y += dy
                            if penDown {
                                segments.append((x1: lastX, y1: lastY, x2: x, y2: y))
                            }
                            lastX = x
                            lastY = y
                        }
                        skip = false

                    case 9:
                        while pos + 1 < end {
                            let dx = Double(Int8(bitPattern: shapeData[pos])) * scale
                            let dy = Double(Int8(bitPattern: shapeData[pos + 1])) * scale
                            pos += 2
                            if dx == 0 && dy == 0 { break }
                            if !skip {
                                x += dx
                                y += dy
                                if penDown {
                                    segments.append((x1: lastX, y1: lastY, x2: x, y2: y))
                                }
                                lastX = x
                                lastY = y
                            }
                        }
                        skip = false

                    case 10:
                        guard pos + 1 < end else { return }
                        let radius = Double(shapeData[pos]) * scale
                        // Spec byte `(-)0SC` is sign-magnitude: bit 7 set means
                        // clockwise, bits 6-4 are the start octant, bits 2-0
                        // the octant count. It must not be read as a two's
                        // complement Int8 (abs would give 256 - byte).
                        let spec = Int(shapeData[pos + 1])
                        pos += 2
                        if !skip {
                            let startOctant = (spec >> 4) & 0x7
                            var octantCount = spec & 0x7
                            if octantCount == 0 { octantCount = 8 }
                            let octantAngle = Double.pi / 4.0
                            let startAngle = Double(startOctant) * octantAngle
                            let direction = spec & 0x80 != 0 ? -1.0 : 1.0
                            let sweepAngle = direction * Double(octantCount) * octantAngle
                            let centerX = x - radius * cos(startAngle)
                            let centerY = y - radius * sin(startAngle)
                            appendArc(
                                centerX: centerX,
                                centerY: centerY,
                                radius: radius,
                                startAngle: startAngle,
                                sweepAngle: sweepAngle)
                        }
                        skip = false

                    case 11:
                        guard pos + 4 < end else { return }
                        // Offsets are fractions of an octant, applied in the
                        // direction of travel. An end offset of 0 means a full
                        // offset (256): the arc ends exactly on the *next*
                        // octant boundary, not at the start of its end octant.
                        let startOffset = Double(shapeData[pos]) / 256.0
                        let endOffsetByte = shapeData[pos + 1]
                        let endOffset = endOffsetByte == 0
                            ? 1.0
                            : Double(endOffsetByte) / 256.0
                        let radiusHigh = Int(shapeData[pos + 2])
                        let radiusLow = Int(shapeData[pos + 3])
                        // Sign-magnitude spec byte, same as opcode 10: bit 7
                        // set means clockwise, bits 6-4 are the start octant,
                        // bits 2-0 the octant *span* (not an absolute end
                        // octant). The arc ends in octant
                        // `start ± span ∓ 1`, at endOffset into that octant.
                        // Reading the span as an absolute end octant badly
                        // misplaces arcs whose span differs from it, e.g.
                        // isocp "9" (start 6, span 2 ends at 360°, not 90°).
                        let spec = Int(shapeData[pos + 4])
                        pos += 5
                        if !skip {
                            let radius = Double(256 * radiusHigh + radiusLow) * scale
                            let startOctant = (spec >> 4) & 0x7
                            let octantSpan = spec & 0x7
                            let octantAngle = Double.pi / 4.0
                            let startAngle: Double
                            let endAngle: Double
                            if spec & 0x80 == 0 {
                                startAngle = (Double(startOctant) + startOffset) * octantAngle
                                endAngle = (Double(startOctant + octantSpan - 1) + endOffset) * octantAngle
                            } else {
                                startAngle = (Double(startOctant) - startOffset) * octantAngle
                                endAngle = (Double(startOctant - octantSpan + 1) - endOffset) * octantAngle
                            }
                            var sweepAngle = endAngle - startAngle
                            if spec & 0x80 == 0 {
                                while sweepAngle <= 1e-12 { sweepAngle += 2.0 * Double.pi }
                            } else {
                                while sweepAngle >= -1e-12 { sweepAngle -= 2.0 * Double.pi }
                            }
                            let centerX = x - radius * cos(startAngle)
                            let centerY = y - radius * sin(startAngle)
                            appendArc(
                                centerX: centerX,
                                centerY: centerY,
                                radius: radius,
                                startAngle: startAngle,
                                sweepAngle: sweepAngle)
                        }
                        skip = false

                    case 12:
                        guard pos + 2 < end else { return }
                        let dx = Double(Int8(bitPattern: shapeData[pos])) * scale
                        let dy = Double(Int8(bitPattern: shapeData[pos + 1])) * scale
                        let bulge = Int8(bitPattern: shapeData[pos + 2])
                        pos += 3
                        if !skip {
                            appendBulgeArc(dx: dx, dy: dy, bulgeByte: bulge)
                        }
                        skip = false

                    case 13:
                        while pos + 1 < end {
                            let dx = Double(Int8(bitPattern: shapeData[pos])) * scale
                            let dy = Double(Int8(bitPattern: shapeData[pos + 1])) * scale
                            pos += 2
                            if dx == 0 && dy == 0 { break }
                            guard pos < end else { return }
                            let bulge = Int8(bitPattern: shapeData[pos])
                            pos += 1
                            if !skip {
                                appendBulgeArc(dx: dx, dy: dy, bulgeByte: bulge)
                            }
                        }
                        skip = false

                    case 14:
                        skip = true

                    default:
                        skip = false
                    }
                } else {
                    if !skip {
                        let len = Double(vecLength) * scale
                        let vector = dirs[direction]
                        x += vector.dx * len
                        y += vector.dy * len
                        if penDown {
                            segments.append((x1: lastX, y1: lastY, x2: x, y2: y))
                        }
                        lastX = x
                        lastY = y
                    }
                    skip = false
                }
            }
        }

        interpret(data, offset: offset, length: length, depth: 0)
        let polygons: [GlyphPolygon]
        let openSegs: [(x1: Double, y1: Double, x2: Double, y2: Double)]
        if self.isOutlineFont {
            (polygons, openSegs) = Self.assembleGlyphPolygons(from: segments)
        } else {
            polygons = []
            openSegs = segments
        }
        return GlyphShape(
            segments: segments,
            filledPolygons: polygons,
            openSegments: openSegs,
            advanceX: x)
    }

    // MARK: - Outline Polygon Assembly

    /// Reconstructs closed loops and nested holes from decoded line segments.
    private static func assembleGlyphPolygons(
        from segments: [(x1: Double, y1: Double, x2: Double, y2: Double)]
    ) -> (polygons: [GlyphPolygon], openSegments: [(x1: Double, y1: Double, x2: Double, y2: Double)]) {
        guard !segments.isEmpty else { return ([], []) }

        var remaining = segments
        var closedLoops: [[(x: Double, y: Double)]] = []
        var openChains: [[(x: Double, y: Double)]] = []

        while !remaining.isEmpty {
            let first = remaining.removeFirst()
            var chain = [(x: first.x1, y: first.y1), (x: first.x2, y: first.y2)]
            var extended = true
            while extended {
                extended = false
                let head = chain.first!
                let tail = chain.last!
                let closeTol = 1e-4
                if chain.count >= 3 && hypot(head.x - tail.x, head.y - tail.y) < closeTol {
                    break
                }
                for i in 0..<remaining.count {
                    let seg = remaining[i]
                    if hypot(seg.x1 - tail.x, seg.y1 - tail.y) < closeTol {
                        chain.append((x: seg.x2, y: seg.y2))
                        remaining.remove(at: i)
                        extended = true
                        break
                    } else if hypot(seg.x2 - tail.x, seg.y2 - tail.y) < closeTol {
                        chain.append((x: seg.x1, y: seg.y1))
                        remaining.remove(at: i)
                        extended = true
                        break
                    } else if hypot(seg.x2 - head.x, seg.y2 - head.y) < closeTol {
                        chain.insert((x: seg.x1, y: seg.y1), at: 0)
                        remaining.remove(at: i)
                        extended = true
                        break
                    } else if hypot(seg.x1 - head.x, seg.y1 - head.y) < closeTol {
                        chain.insert((x: seg.x2, y: seg.y2), at: 0)
                        remaining.remove(at: i)
                        extended = true
                        break
                    }
                }
            }
            if chain.count >= 3 && hypot(chain.first!.x - chain.last!.x, chain.first!.y - chain.last!.y) < 1e-4 {
                // Remove the duplicate closing point so polygon vertices are unique
                chain.removeLast()
                closedLoops.append(chain)
            } else {
                openChains.append(chain)
            }
        }

        var openSegments: [(x1: Double, y1: Double, x2: Double, y2: Double)] = []
        for chain in openChains {
            for i in 0..<(chain.count - 1) {
                openSegments.append((x1: chain[i].x, y1: chain[i].y, x2: chain[i+1].x, y2: chain[i+1].y))
            }
        }

        guard !closedLoops.isEmpty else {
            return ([], openSegments)
        }

        func signedArea(_ pts: [(x: Double, y: Double)]) -> Double {
            var sum = 0.0
            for i in 0..<pts.count {
                let p1 = pts[i]
                let p2 = pts[(i + 1) % pts.count]
                sum += (p1.x * p2.y - p2.x * p1.y)
            }
            return sum * 0.5
        }

        func pointInPoly(pt: (x: Double, y: Double), poly: [(x: Double, y: Double)]) -> Bool {
            var inside = false
            var j = poly.count - 1
            for i in 0..<poly.count {
                let pi = poly[i]
                let pj = poly[j]
                if ((pi.y > pt.y) != (pj.y > pt.y)) &&
                   (pt.x < (pj.x - pi.x) * (pt.y - pi.y) / (pj.y - pi.y) + pi.x) {
                    inside.toggle()
                }
                j = i
            }
            return inside
        }

        // Sort closed loops descending by absolute area so outer loops come before inner holes
        let sortedLoops = closedLoops.sorted(by: { abs(signedArea($0)) > abs(signedArea($1)) })

        var outers: [[(x: Double, y: Double)]] = []
        var holesForOuter: [[[(x: Double, y: Double)]]] = []

        for loop in sortedLoops {
            let cx = loop.reduce(0.0, { $0 + $1.x }) / Double(loop.count)
            let cy = loop.reduce(0.0, { $0 + $1.y }) / Double(loop.count)

            var parentIdx: Int? = nil
            for (idx, outLoop) in outers.enumerated() {
                if pointInPoly(pt: (x: cx, y: cy), poly: outLoop) {
                    parentIdx = idx
                    break
                }
            }

            if let pIdx = parentIdx {
                holesForOuter[pIdx].append(loop)
            } else {
                outers.append(loop)
                holesForOuter.append([])
            }
        }

        var polygons: [GlyphPolygon] = []
        for (i, outer) in outers.enumerated() {
            polygons.append(GlyphPolygon(outer: outer, holes: holesForOuter[i]))
        }

        return (polygons, openSegments)
    }


    private static func resolvedSpaceAdvance(
        stored: Double,
        fontHeight: Double
    ) -> Double {
        let fallback = max(fontHeight * 0.4, 1e-9)
        guard stored.isFinite, stored > 0, stored <= fontHeight * 2.0 else {
            return fallback
        }
        return stored
    }

    // MARK: - Measurement

    /// Advance-sum width of the widest line of `text` in world units at
    /// the given cap height and width factor. This is the same pen-advance
    /// metric `renderText` lays glyphs out with (including the resolved
    /// space advance and %% control codes), so a string rendered after
    /// scaling by `span / measuredAdvanceWidth(...)` ends its pen exactly
    /// `span` from its origin.
    public func measuredAdvanceWidth(
        _ text: String,
        height: Double,
        widthFactor: Double = 1.0
    ) -> Double {
        guard height.isFinite, height > 0, fontHeight > 0 else { return 0 }
        let storedSpaceAdvance = glyphs[0x20]?.advanceX ?? 0.0
        let spaceAdvance = Self.resolvedSpaceAdvance(
            stored: storedSpaceAdvance,
            fontHeight: fontHeight)
        let scale = (height / fontHeight) * max(widthFactor, 1e-9)
        var widest = 0.0
        for line in text.components(separatedBy: "\n") {
            widest = max(widest, getLocalStringWidth(line, spaceAdvance: spaceAdvance) * scale)
        }
        return widest
    }

    /// AutoCAD Fit (72 = 5) / Aligned (72 = 3) adjustment: scale the text
    /// so its advance width exactly spans `fitWidth` (same units as
    /// `height`). Fit keeps the height and stretches the width factor;
    /// Aligned scales height and width together (aspect preserved).
    /// Returns the adjusted metrics plus the effective horizontal
    /// alignment to render with (0 = left from the first definition
    /// point), or the inputs unchanged when this is not fitted text.
    public func fitAdjustedMetrics(
        text: String,
        height: Double,
        widthFactor: Double,
        alignH: Int,
        fitWidth: Double?
    ) -> (height: Double, widthFactor: Double, alignH: Int) {
        guard alignH == 3 || alignH == 5,
              let fitWidth, fitWidth.isFinite, fitWidth > 0 else {
            return (height, widthFactor, alignH)
        }
        let natural = measuredAdvanceWidth(text, height: height, widthFactor: widthFactor)
        guard natural > 1e-12 else { return (height, widthFactor, alignH) }
        let k = fitWidth / natural
        if alignH == 3 {
            return (height * k, widthFactor, 0)
        }
        return (height, widthFactor * k, 0)
    }

    // MARK: - Text-to-Geometry

    /// Convert a string into line primitives at the given position and height.
    /// - Parameters:
    ///   - text: The text to render.
    ///   - origin: Bottom-left origin in world coordinates.
    ///   - height: Cap height in world units (text height from DXF).
    ///   - rotation: Text rotation angle in radians.
    /// - Returns: Array of line primitives in world coordinates.
    /// Convert a string into line primitives at the given position and height,
    /// wrapping text if a bounding box maxWidth is provided.
    public func renderText(
        _ text: String,
        origin: Vector3,
        height: Double,
        rotation: Double = 0,
        alignH: Int = 0,
        alignV: Int = 0,
        widthFactor: Double = 1.0,
        obliqueAngle: Double = 0.0,
        maxWidth: Double? = nil,
        fitWidth: Double? = nil,
        mirrorX: Bool = false,
        mirrorY: Bool = false,
        vertical: Bool = false,
        lineSpacingFactor: Double = 1.0,
        fillOutline: Bool = true
    ) -> [CADPrimitive] {
        var primitives: [CADPrimitive] = []
        let fitAdjusted = fitAdjustedMetrics(
            text: text, height: height, widthFactor: widthFactor,
            alignH: alignH, fitWidth: fitWidth)
        let scaleY = fitAdjusted.height / fontHeight
        let scaleX = scaleY * max(fitAdjusted.widthFactor, 1e-9)
        let cosR = cos(rotation)
        let sinR = sin(rotation)
        let shear = tan(obliqueAngle * .pi / 180.0)
        let mx: Double = mirrorX ? -1.0 : 1.0
        let my: Double = mirrorY ? -1.0 : 1.0
        let storedSpaceAdvanceEarly = glyphs[0x20]?.advanceX ?? 0.0
        let spaceAdvanceEarly = Self.resolvedSpaceAdvance(
            stored: storedSpaceAdvanceEarly,
            fontHeight: fontHeight)
        let spacingFactor = max(lineSpacingFactor, 0.01)
        if vertical {
            return renderVerticalText(text, origin: origin, height: fitAdjusted.height, rotation: rotation, alignH: fitAdjusted.alignH, alignV: alignV, widthFactor: fitAdjusted.widthFactor, obliqueAngle: obliqueAngle, maxWidth: maxWidth, mirrorX: mirrorX, mirrorY: mirrorY, lineSpacingFactor: spacingFactor, scaleX: scaleX, scaleY: scaleY, cosR: cosR, sinR: sinR, shear: shear, spaceAdvance: spaceAdvanceEarly, fillOutline: fillOutline)
        }
        let storedSpaceAdvance = glyphs[0x20]?.advanceX ?? 0.0
        let spaceAdvance = Self.resolvedSpaceAdvance(
            stored: storedSpaceAdvance,
            fontHeight: fontHeight)

        // Split text into explicit paragraphs first
        let paragraphs = text.components(separatedBy: "\n")
        var finalLines: [String] = []

        if let maxW = maxWidth, maxW > 0 {
            let maxWLocal = maxW / scaleX
            for paragraph in paragraphs {
                let words = paragraph.components(separatedBy: " ")
                var currentLine = ""

                for word in words {
                    let candidate = currentLine.isEmpty
                        ? word
                        : currentLine + " " + word
                    // Wrap on the same pen-advance sum the renderer lays
                    // out with: ink bounds exclude the last glyph's right
                    // bearing (and the old code additionally subtracted a
                    // full space advance), so "example a b c d" tested
                    // under the reference width it overflows when drawn.
                    let candidateWidth = getLocalStringWidth(
                        candidate,
                        spaceAdvance: spaceAdvance)

                    // 1e-9 relative slack: an exact-fit candidate must not
                    // wrap on floating-point division noise.
                    if !currentLine.isEmpty && candidateWidth > maxWLocal * (1.0 + 1e-9) {
                        finalLines.append(currentLine)
                        currentLine = word
                    } else {
                        currentLine = candidate
                    }
                }
                if !currentLine.isEmpty {
                    finalLines.append(currentLine)
                }
            }
        } else {
            finalLines = paragraphs
        }

        let localLineSpacing = 1.666 * fontHeight * max(lineSpacingFactor, 0.01)

        var blockOffsetY: Double = 0
        switch alignV {
        case 1: // Bottom
            blockOffsetY = Double(finalLines.count - 1) * localLineSpacing + 0.2 * fontHeight
        case 2: // Middle
            blockOffsetY = 0.5 * Double(finalLines.count - 1) * localLineSpacing - 0.5 * fontHeight
        case 3: // Top
            blockOffsetY = -fontHeight
        default: // Baseline (0)
            blockOffsetY = Double(finalLines.count - 1) * localLineSpacing
        }

        if alignH == 4 {
            blockOffsetY = 0.5 * Double(finalLines.count - 1) * localLineSpacing - 0.5 * fontHeight
        }

        var isUnderlined = false
        let underlineY = -0.23 * fontHeight // Underline below baseline

        for (lineIndex, lineText) in finalLines.enumerated() {
            let lineScalars = Array(lineText.unicodeScalars)
            let lineLocalWidth = getLocalStringWidth(lineText, spaceAdvance: spaceAdvance)
            let drawableBounds = getLocalDrawableBounds(lineText, spaceAdvance: spaceAdvance)
                ?? (minX: 0.0, maxX: lineLocalWidth)

            var offsetX: Double = 0
            switch fitAdjusted.alignH {
            case 1, 3, 4, 5:
                offsetX = -0.5 * (drawableBounds.minX + drawableBounds.maxX)
            case 2:
                offsetX = -drawableBounds.maxX
            default:
                offsetX = 0
            }

            // The vertical offset for this specific line (line 0 is at the top)
            let currentLineOffsetY = blockOffsetY - Double(lineIndex) * localLineSpacing

            var cursorX: Double = 0

            func renderCharacter(_ codePoint: Int) {
                if codePoint == 0x0A || codePoint == 0x0D { return }

                let charAdvance: Double
                if codePoint == 0x20 {
                    charAdvance = spaceAdvance
                } else if codePoint == 0x09 {
                    let tabStep = max(4.0 * fontHeight, 1e-9)
                    let nextStop = (floor(cursorX / tabStep) + 1.0) * tabStep
                    charAdvance = max(nextStop - cursorX, 1e-9)
                } else if let glyph = glyphs[codePoint] {
                    charAdvance = glyph.advanceX
                    
                    if fillOutline && self.isOutlineFont && !glyph.filledPolygons.isEmpty {
                        for poly in glyph.filledPolygons {
                            let worldOuter = poly.outer.map { pt -> Vector3 in
                                let lx = (offsetX + cursorX + pt.x) * scaleX
                                let ly = -(currentLineOffsetY + pt.y) * scaleY
                                let sx = lx - ly * shear
                                let wx = origin.x + sx * cosR - ly * sinR
                                let wy = origin.y + sx * sinR + ly * cosR
                                return Vector3(x: wx, y: wy, z: origin.z)
                            }
                            let worldHoles = poly.holes.map { hole -> [Vector3] in
                                hole.map { pt -> Vector3 in
                                    let lx = (offsetX + cursorX + pt.x) * scaleX
                                    let ly = -(currentLineOffsetY + pt.y) * scaleY
                                    let sx = lx - ly * shear
                                    let wx = origin.x + sx * cosR - ly * sinR
                                    let wy = origin.y + sx * sinR + ly * cosR
                                    return Vector3(x: wx, y: wy, z: origin.z)
                                }
                            }
                            if worldHoles.isEmpty {
                                primitives.append(.fillPolygon(points: worldOuter))
                            } else {
                                primitives.append(.fillComplexPolygon(outer: worldOuter, holes: worldHoles))
                            }
                        }
                        for seg in glyph.openSegments {
                            let lx1 = (offsetX + cursorX + seg.x1) * scaleX
                            let ly1 = -(currentLineOffsetY + seg.y1) * scaleY
                            let lx2 = (offsetX + cursorX + seg.x2) * scaleX
                            let ly2 = -(currentLineOffsetY + seg.y2) * scaleY

                            let sx1 = lx1 - ly1 * shear
                            let wx1 = origin.x + sx1 * cosR - ly1 * sinR
                            let wy1 = origin.y + sx1 * sinR + ly1 * cosR
                            let sx2 = lx2 - ly2 * shear
                            let wx2 = origin.x + sx2 * cosR - ly2 * sinR
                            let wy2 = origin.y + sx2 * sinR + ly2 * cosR

                            primitives.append(.line(
                                start: Vector3(x: wx1, y: wy1, z: origin.z),
                                end: Vector3(x: wx2, y: wy2, z: origin.z)
                            ))
                        }
                    } else {
                        for seg in glyph.segments {
                            let lx1 = (offsetX + cursorX + seg.x1) * scaleX
                            let ly1 = -(currentLineOffsetY + seg.y1) * scaleY
                            let lx2 = (offsetX + cursorX + seg.x2) * scaleX
                            let ly2 = -(currentLineOffsetY + seg.y2) * scaleY

                            let sx1 = lx1 - ly1 * shear
                            let wx1 = origin.x + sx1 * cosR - ly1 * sinR
                            let wy1 = origin.y + sx1 * sinR + ly1 * cosR
                            let sx2 = lx2 - ly2 * shear
                            let wx2 = origin.x + sx2 * cosR - ly2 * sinR
                            let wy2 = origin.y + sx2 * sinR + ly2 * cosR

                            primitives.append(.line(
                                start: Vector3(x: wx1, y: wy1, z: origin.z),
                                end: Vector3(x: wx2, y: wy2, z: origin.z)
                            ))
                        }
                    }
                } else {
                    charAdvance = spaceAdvance
                }

                // Draw underline if active
                if isUnderlined {
                    let lx1 = (offsetX + cursorX) * scaleX
                    let ly1 = -(currentLineOffsetY + underlineY) * scaleY
                    let lx2 = (offsetX + cursorX + charAdvance) * scaleX
                    let ly2 = -(currentLineOffsetY + underlineY) * scaleY

                    let sx1 = lx1 - ly1 * shear
                    let wx1 = origin.x + sx1 * cosR - ly1 * sinR
                    let wy1 = origin.y + sx1 * sinR + ly1 * cosR
                    let sx2 = lx2 - ly2 * shear
                    let wx2 = origin.x + sx2 * cosR - ly2 * sinR
                    let wy2 = origin.y + sx2 * sinR + ly2 * cosR

                    primitives.append(.line(
                        start: Vector3(x: wx1, y: wy1, z: origin.z),
                        end: Vector3(x: wx2, y: wy2, z: origin.z)
                    ))
                }

                cursorX += charAdvance
            }

            var i = 0
            while i < lineScalars.count {
                let char = lineScalars[i]
                
                if char.value == 0x25 && i + 2 < lineScalars.count && lineScalars[i + 1].value == 0x25 {
                    let codeChar = lineScalars[i + 2]
                    let codeLower = codeChar.value | 0x20
                    if codeLower == 0x75 { // 'u'
                        isUnderlined.toggle()
                        i += 3
                        continue
                    } else if codeLower == 0x64 { // 'd'
                        let codePoint = glyphs[0x00B0] != nil ? 0x00B0 : (glyphs[127] != nil ? 127 : 0x00B0)
                        renderCharacter(codePoint)
                        i += 3
                        continue
                    } else if codeLower == 0x70 { // 'p'
                        let codePoint = glyphs[0x00B1] != nil ? 0x00B1 : 0x00B1
                        renderCharacter(codePoint)
                        i += 3
                        continue
                    } else if codeLower == 0x63 { // 'c'
                        let codePoint = glyphs[0x2205] != nil ? 0x2205 : (glyphs[0x00D8] != nil ? 0x00D8 : 0x2205)
                        renderCharacter(codePoint)
                        i += 3
                        continue
                    } else if codeChar.value == 0x25 { // '%'
                        renderCharacter(0x25)
                        i += 3
                        continue
                    }
                }
                
                let codePoint = Int(char.value)
                renderCharacter(codePoint)
                i += 1
            }
        }
        if mirrorX || mirrorY {
            func mirrorPoint(_ p: Vector3) -> Vector3 {
                let dx = p.x - origin.x
                let dy = p.y - origin.y
                let sx0 = dx * cosR + dy * sinR
                let ly0 = -dx * sinR + dy * cosR
                let sx = mx * sx0
                let ly = my * ly0
                return Vector3(x: origin.x + sx * cosR - ly * sinR, y: origin.y + sx * sinR + ly * cosR, z: p.z)
            }
            for idx in primitives.indices {
                switch primitives[idx] {
                case .line(let s, let e, let c):
                    primitives[idx] = .line(start: mirrorPoint(s), end: mirrorPoint(e), color: c)
                case .fillPolygon(let pts, let c):
                    primitives[idx] = .fillPolygon(points: pts.map(mirrorPoint), color: c)
                case .fillComplexPolygon(let o, let h, let c):
                    primitives[idx] = .fillComplexPolygon(outer: o.map(mirrorPoint), holes: h.map { $0.map(mirrorPoint) }, color: c)
                default:
                    break
                }
            }
        }

        return primitives
    }

    /// Vertical top-to-bottom layout for MTEXT drawing direction 3 (and 5
    /// with a vertical style): each paragraph is one column, characters stack
    /// downward, columns advance rightward. Mirrors compose via the same
    /// post-process as horizontal text.
    private func renderVerticalText(
        _ text: String,
        origin: Vector3,
        height: Double,
        rotation: Double,
        alignH: Int,
        alignV: Int,
        widthFactor: Double,
        obliqueAngle: Double,
        maxWidth: Double?,
        mirrorX: Bool,
        mirrorY: Bool,
        lineSpacingFactor: Double,
        scaleX: Double,
        scaleY: Double,
        cosR: Double,
        sinR: Double,
        shear: Double,
        spaceAdvance: Double,
        fillOutline: Bool
    ) -> [CADPrimitive] {
        var primitives: [CADPrimitive] = []
        let mx: Double = mirrorX ? -1.0 : 1.0
        let my: Double = mirrorY ? -1.0 : 1.0
        let pitch = max(fontHeight * max(lineSpacingFactor, 0.01), 1e-9)
        let columns = text.components(separatedBy: "\n")
        var colWidths: [Double] = []
        var colScalars: [[Unicode.Scalar]] = []
        colScalars.reserveCapacity(columns.count)
        for col in columns {
            let scalars = Array(col.unicodeScalars)
            colScalars.append(scalars)
            var w = 0.0
            for s in scalars {
                let cp = Int(s.value)
                if cp == 0x20 { w = max(w, spaceAdvance) }
                else if cp == 0x09 { w = max(w, 4.0 * fontHeight) }
                else if let g = glyphs[cp] { w = max(w, g.advanceX) }
                else { w = max(w, spaceAdvance) }
            }
            if scalars.isEmpty { w = spaceAdvance * 0.5 }
            colWidths.append(w)
        }
        let gap = spaceAdvance
        var totalW = 0.0
        for (i, w) in colWidths.enumerated() {
            totalW += w
            if i < colWidths.count - 1 { totalW += gap }
        }
        let maxRows = colScalars.map(\.count).max() ?? 0
        var baseX: Double = 0
        switch alignH {
        case 1, 3, 4, 5: baseX = -totalW * 0.5
        case 2: baseX = -totalW
        default: baseX = 0
        }
        var baseTop: Double = 0
        let totalH = max(Double(max(maxRows, 1)) - 1.0, 0.0) * pitch + fontHeight
        switch alignV {
        case 1: baseTop = totalH - 0.2 * fontHeight
        case 2: baseTop = totalH * 0.5 - 0.5 * fontHeight
        case 3: baseTop = -fontHeight
        default:
            if alignH == 4 { baseTop = totalH * 0.5 - 0.5 * fontHeight }
            else { baseTop = Double(max(maxRows, 1) - 1) * pitch }
        }
        func emitGlyph(_ codePoint: Int, atX: Double, lineOff: Double) {
            if codePoint == 0x0A || codePoint == 0x0D { return }
            if codePoint == 0x20 || codePoint == 0x09 { return }
            guard let glyph = glyphs[codePoint] else { return }
            if fillOutline && self.isOutlineFont && !glyph.filledPolygons.isEmpty {
                for poly in glyph.filledPolygons {
                    let worldOuter = poly.outer.map { pt -> Vector3 in
                        let lx = (atX + pt.x) * scaleX
                        let ly = -(lineOff + pt.y) * scaleY
                        let sx = lx - ly * shear
                        let wx = origin.x + sx * cosR - ly * sinR
                        let wy = origin.y + sx * sinR + ly * cosR
                        return Vector3(x: wx, y: wy, z: origin.z)
                    }
                    primitives.append(.fillPolygon(points: worldOuter))
                }
                for seg in glyph.openSegments {
                    let lx1 = (atX + seg.x1) * scaleX
                    let ly1 = -(lineOff + seg.y1) * scaleY
                    let lx2 = (atX + seg.x2) * scaleX
                    let ly2 = -(lineOff + seg.y2) * scaleY
                    let sx1 = lx1 - ly1 * shear
                    let sx2 = lx2 - ly2 * shear
                    primitives.append(.line(start: Vector3(x: origin.x + sx1 * cosR - ly1 * sinR, y: origin.y + sx1 * sinR + ly1 * cosR, z: origin.z), end: Vector3(x: origin.x + sx2 * cosR - ly2 * sinR, y: origin.y + sx2 * sinR + ly2 * cosR, z: origin.z)))
                }
            } else {
                for seg in glyph.segments {
                    let lx1 = (atX + seg.x1) * scaleX
                    let ly1 = -(lineOff + seg.y1) * scaleY
                    let lx2 = (atX + seg.x2) * scaleX
                    let ly2 = -(lineOff + seg.y2) * scaleY
                    let sx1 = lx1 - ly1 * shear
                    let sx2 = lx2 - ly2 * shear
                    primitives.append(.line(start: Vector3(x: origin.x + sx1 * cosR - ly1 * sinR, y: origin.y + sx1 * sinR + ly1 * cosR, z: origin.z), end: Vector3(x: origin.x + sx2 * cosR - ly2 * sinR, y: origin.y + sx2 * sinR + ly2 * cosR, z: origin.z)))
                }
            }
        }
        var cursorX = baseX
        for (ci, scalars) in colScalars.enumerated() {
            for (ri, scalar) in scalars.enumerated() {
                let lineOff = baseTop - Double(ri) * pitch
                emitGlyph(Int(scalar.value), atX: cursorX, lineOff: lineOff)
            }
            cursorX += colWidths[ci] + (ci < colWidths.count - 1 ? gap : 0)
        }
        if mirrorX || mirrorY {
            func mirrorPoint(_ p: Vector3) -> Vector3 {
                let dx = p.x - origin.x
                let dy = p.y - origin.y
                let sx0 = dx * cosR + dy * sinR
                let ly0 = -dx * sinR + dy * cosR
                return Vector3(x: origin.x + mx * sx0 * cosR - my * ly0 * sinR, y: origin.y + mx * sx0 * sinR + my * ly0 * cosR, z: p.z)
            }
            for idx in primitives.indices {
                switch primitives[idx] {
                case .line(let s, let e, let c): primitives[idx] = .line(start: mirrorPoint(s), end: mirrorPoint(e), color: c)
                case .fillPolygon(let pts, let c): primitives[idx] = .fillPolygon(points: pts.map(mirrorPoint), color: c)
                case .fillComplexPolygon(let o, let h, let c): primitives[idx] = .fillComplexPolygon(outer: o.map(mirrorPoint), holes: h.map { $0.map(mirrorPoint) }, color: c)
                default: break
                }
            }
        }
        return primitives
    }

    /// Ink bounding box of `renderText` for the same arguments, measured in
    /// the text's local frame (origin at the insertion point, unrotated).
    /// This is the same layout `renderText` produces — including alignment
    /// offsets, oblique shear, and MTEXT wrapping — so selection boxes,
    /// hit-testing, and background masks match the drawn ink. Returns nil
    /// when the string produces no drawable geometry (empty or blank text);
    /// callers fall back to the advance width in that case.
    public func measuredLocalBounds(
        _ text: String,
        height: Double,
        widthFactor: Double = 1.0,
        obliqueAngle: Double = 0.0,
        alignH: Int = 0,
        alignV: Int = 0,
        maxWidth: Double? = nil,
        fitWidth: Double? = nil,
        mirrorX: Bool = false,
        mirrorY: Bool = false,
        vertical: Bool = false,
        lineSpacingFactor: Double = 1.0
    ) -> (minX: Double, maxX: Double, minY: Double, maxY: Double)? {
        guard !text.isEmpty, height.isFinite, height > 0 else { return nil }
        let prims = renderText(
            text,
            origin: .zero,
            height: height,
            rotation: 0,
            alignH: alignH,
            alignV: alignV,
            widthFactor: widthFactor,
            obliqueAngle: obliqueAngle,
            maxWidth: maxWidth,
            fitWidth: fitWidth,
            mirrorX: mirrorX,
            mirrorY: mirrorY,
            vertical: vertical,
            lineSpacingFactor: lineSpacingFactor)
        var minX = Double.infinity
        var minY = Double.infinity
        var maxX = -Double.infinity
        var maxY = -Double.infinity
        func include(_ x: Double, _ y: Double) {
            minX = min(minX, x)
            minY = min(minY, y)
            maxX = max(maxX, x)
            maxY = max(maxY, y)
        }
        for prim in prims {
            switch prim {
            case .line(let start, let end, _):
                include(start.x, start.y)
                include(end.x, end.y)
            case .fillPolygon(let points, _):
                for point in points { include(point.x, point.y) }
            case .fillComplexPolygon(let outer, let holes, _):
                for point in outer { include(point.x, point.y) }
                for hole in holes {
                    for point in hole { include(point.x, point.y) }
                }
            default:
                break
            }
        }
        guard minX.isFinite, minY.isFinite, maxX.isFinite, maxY.isFinite else { return nil }
        return (minX, maxX, minY, maxY)
    }


    private struct FormattedGlyphLayout {
        let scalar: Unicode.Scalar
        let font: SHXShapeFont
        let height: Double
        let underline: Bool
        let overline: Bool
        let widthFactor: Double
        let tracking: Double
        let oblique: Double
    }

    private struct FormattedLineLayout {
        var glyphs: [FormattedGlyphLayout]
        let alignment: Int
        let isLastInParagraph: Bool
        let leftIndent: Double
        let rightIndent: Double
        let tabStops: [Double]
    }

    public func renderFormattedText(
        _ formatted: FormattedText,
        origin: Vector3,
        rotation: Double = 0,
        alignH: Int = 0,
        alignV: Int = 0,
        widthFactor: Double = 1.0,
        maxWidth: Double? = nil,
        lineSpacingFactor: Double = 1.0,
        lineSpacingStyle: Int = 1,
        textStyleFonts: [String: String] = [:],
        fillOutline: Bool = true
    ) -> [CADPrimitive] {
        let defaultHeight = max(formatted.defaultHeight, 1e-9)
        let entityWidthFactor = max(widthFactor, 1e-9)

        func resolvedFont(for run: FormattedTextRun) -> SHXShapeFont {
            let filename = CADFontManager.resolveFontReference(
                run.fontName ?? formatted.defaultFont,
                textStyleFonts: textStyleFonts,
                fallback: "")
            if !filename.isEmpty,
               let font = CADFontManager.getOrLoadSHXFont(
                filename: filename,
                allowFallback: false) {
                return font
            }
            return self
        }

        func spaceAdvance(for font: SHXShapeFont) -> Double {
            Self.resolvedSpaceAdvance(
                stored: font.glyphs[0x20]?.advanceX ?? 0.0,
                fontHeight: font.fontHeight)
        }

        func makeGlyphs(_ run: FormattedTextRun) -> [FormattedGlyphLayout] {
            let text: String
            if let stack = run.stack {
                text = stack.numerator + "/" + stack.denominator
            } else {
                text = run.text
            }
            let font = resolvedFont(for: run)
            let height = max(run.height ?? defaultHeight, 1e-9)
            let widthFactor = max(run.widthFactor ?? 1.0, 1e-9) * entityWidthFactor
            let tracking = max(run.tracking ?? 1.0, 0.0)
            let oblique = (run.oblique ?? 0.0) * .pi / 180.0
            return text.unicodeScalars.map {
                FormattedGlyphLayout(
                    scalar: $0,
                    font: font,
                    height: height,
                    underline: run.underline,
                    overline: run.overline,
                    widthFactor: widthFactor,
                    tracking: tracking,
                    oblique: oblique)
            }
        }

        func baseAdvance(_ glyph: FormattedGlyphLayout) -> Double {
            let codePoint = Int(glyph.scalar.value)
            let glyphSpaceAdvance = spaceAdvance(for: glyph.font)
            let localAdvance: Double
            if codePoint == 0x20 || codePoint == 0x09 {
                localAdvance = glyphSpaceAdvance
            } else {
                localAdvance = glyph.font.glyphs[codePoint]?.advanceX ?? glyphSpaceAdvance
            }
            return localAdvance
                * (glyph.height / glyph.font.fontHeight)
                * glyph.widthFactor
                * glyph.tracking
        }

        func advance(
            _ glyph: FormattedGlyphLayout,
            cursor: Double,
            lineLeft: Double,
            tabStops: [Double]
        ) -> Double {
            guard glyph.scalar.value == 0x09 else {
                return baseAdvance(glyph)
            }

            if let stop = tabStops.first(where: { $0 > cursor + 1e-9 }) {
                return stop - cursor
            }

            let step = max(defaultHeight * 4.0, 1e-9)
            let fallbackOrigin = max(lineLeft, tabStops.last ?? lineLeft)
            let distance = max(0.0, cursor - fallbackOrigin)
            let next = fallbackOrigin + (floor(distance / step) + 1.0) * step
            return max(next - cursor, 1e-9)
        }

        func lineAdvance(
            _ glyphs: [FormattedGlyphLayout],
            lineLeft: Double,
            tabStops: [Double]
        ) -> Double {
            var cursor = lineLeft
            for glyph in glyphs {
                cursor += advance(
                    glyph,
                    cursor: cursor,
                    lineLeft: lineLeft,
                    tabStops: tabStops)
            }
            return cursor - lineLeft
        }

        func drawableBounds(
            _ glyphs: [FormattedGlyphLayout],
            lineLeft: Double,
            tabStops: [Double]
        ) -> (minX: Double, maxX: Double)? {
            var cursor = lineLeft
            var minX = Double.infinity
            var maxX = -Double.infinity

            for glyph in glyphs {
                let codePoint = Int(glyph.scalar.value)
                let scaleY = glyph.height / glyph.font.fontHeight
                let scaleX = scaleY * glyph.widthFactor
                let shear = tan(glyph.oblique)
                if let shape = glyph.font.glyphs[codePoint] {
                    for segment in shape.segments {
                        let x1 = cursor + (segment.x1 + shear * segment.y1) * scaleX
                        let x2 = cursor + (segment.x2 + shear * segment.y2) * scaleX
                        minX = min(minX, x1, x2)
                        maxX = max(maxX, x1, x2)
                    }
                }
                cursor += advance(
                    glyph,
                    cursor: cursor,
                    lineLeft: lineLeft,
                    tabStops: tabStops)
            }

            guard minX.isFinite, maxX.isFinite else { return nil }
            return (minX, maxX)
        }

        func splitRuns(
            _ glyphs: [FormattedGlyphLayout]
        ) -> [(glyphs: [FormattedGlyphLayout], isWhitespace: Bool)] {
            var result: [(glyphs: [FormattedGlyphLayout], isWhitespace: Bool)] = []
            var current: [FormattedGlyphLayout] = []
            var currentWhitespace: Bool? = nil

            func flush() {
                guard let whitespace = currentWhitespace, !current.isEmpty else { return }
                result.append((current, whitespace))
                current.removeAll(keepingCapacity: true)
            }

            for glyph in glyphs {
                let whitespace = glyph.scalar.value == 0x20 || glyph.scalar.value == 0x09
                if let currentWhitespace, currentWhitespace != whitespace {
                    flush()
                }
                currentWhitespace = whitespace
                current.append(glyph)
            }
            flush()
            return result
        }

        var lines: [FormattedLineLayout] = []
        for paragraph in formatted.paragraphs {
            let paragraphGlyphs = paragraph.runs.flatMap(makeGlyphs)
            // MTEXT \p indents and tab stops are drawing units in the
            // formatted string (same space as the run heights here);
            // callers that rescale heights rescale these to match.
            let leftIndent = paragraph.leftIndent ?? 0.0
            let firstLineIndent = paragraph.firstLineIndent ?? 0.0
            let rightIndent = max(0.0, paragraph.rightIndent ?? 0.0)
            let firstLineLeft = leftIndent + firstLineIndent
            let continuationLeft = leftIndent
            let tabStops = (paragraph.tabStops ?? []).sorted()

            guard let maxWidth, maxWidth > 0 else {
                lines.append(FormattedLineLayout(
                    glyphs: paragraphGlyphs,
                    alignment: paragraph.alignment,
                    isLastInParagraph: true,
                    leftIndent: firstLineLeft,
                    rightIndent: rightIndent,
                    tabStops: tabStops))
                continue
            }

            let runs = splitRuns(paragraphGlyphs)
            if runs.isEmpty {
                lines.append(FormattedLineLayout(
                    glyphs: [],
                    alignment: paragraph.alignment,
                    isLastInParagraph: true,
                    leftIndent: firstLineLeft,
                    rightIndent: rightIndent,
                    tabStops: tabStops))
                continue
            }

            var current: [FormattedGlyphLayout] = []
            var pendingWhitespace: [FormattedGlyphLayout] = []
            var currentLeft = firstLineLeft

            for run in runs {
                if run.isWhitespace {
                    if current.isEmpty {
                        current.append(contentsOf: run.glyphs)
                    } else {
                        pendingWhitespace.append(contentsOf: run.glyphs)
                    }
                    continue
                }

                let candidate = current + pendingWhitespace + run.glyphs
                let currentHasText = current.contains {
                    $0.scalar.value != 0x20 && $0.scalar.value != 0x09
                }
                let availableWidth = max(0.0, maxWidth - currentLeft - rightIndent)
                // Wrap on the same pen-advance sum the emitter lays out
                // with: ink bounds exclude the last glyph's right bearing
                // (and the old code additionally subtracted the separator),
                // so "example a b c d" tested under a reference width it
                // overflows when drawn.
                let candidateWidth = lineAdvance(
                    candidate,
                    lineLeft: currentLeft,
                    tabStops: tabStops)
                let separatorWidth: Double
                if pendingWhitespace.isEmpty {
                    separatorWidth = 0.0
                } else {
                    var cursor = currentLeft + lineAdvance(
                        current,
                        lineLeft: currentLeft,
                        tabStops: tabStops)
                    let separatorStart = cursor
                    for glyph in pendingWhitespace {
                        cursor += advance(
                            glyph,
                            cursor: cursor,
                            lineLeft: currentLeft,
                            tabStops: tabStops)
                    }
                    separatorWidth = cursor - separatorStart
                }

                // Overlong leading whitespace keeps its own (invisible) line slot:
                // AutoCAD wraps a leading space run that already exceeds the
                // reference width onto its own line instead of collapsing it,
                // so the following words sit one slot lower (MTEXT 65B
                // "spc def", MTEXT 567 "abc abcd"). Fitting indent is still
                // kept on the first word's line.
                let leadingOverflow = !currentHasText
                    && !current.isEmpty
                    && lineAdvance(
                        current,
                        lineLeft: currentLeft,
                        tabStops: tabStops) > availableWidth * (1.0 + 1e-9)
                // 1e-9 relative slack, as in renderText: exact-fit
                // candidates must not wrap on floating-point noise.
                let limit = availableWidth * (1.0 + 1e-9)
                if (currentHasText && (candidateWidth > limit || separatorWidth > limit)) || leadingOverflow {
                    lines.append(FormattedLineLayout(
                        glyphs: current,
                        alignment: paragraph.alignment,
                        isLastInParagraph: false,
                        leftIndent: currentLeft,
                        rightIndent: rightIndent,
                        tabStops: tabStops))
                    current = run.glyphs
                    currentLeft = continuationLeft
                } else {
                    current = candidate
                }
                pendingWhitespace.removeAll(keepingCapacity: true)
            }

            if !pendingWhitespace.isEmpty {
                current.append(contentsOf: pendingWhitespace)
            }
            lines.append(FormattedLineLayout(
                glyphs: current,
                alignment: paragraph.alignment,
                isLastInParagraph: true,
                leftIndent: currentLeft,
                rightIndent: rightIndent,
                tabStops: tabStops))
        }

        if lines.isEmpty {
            lines = [FormattedLineLayout(
                glyphs: [],
                alignment: 0,
                isLastInParagraph: true,
                leftIndent: 0,
                rightIndent: 0,
                tabStops: [])]
        }

        let lineHeights = lines.map { line in
            line.glyphs.map(\.height).max() ?? defaultHeight
        }
        let spacingFactor = max(lineSpacingFactor, 0.01)
        let defaultLineAdvance = defaultHeight * (5.0 / 3.0) * spacingFactor
        var lineTops = [Double](repeating: 0, count: lines.count)
        if lines.count > 1 {
            for index in 1..<lines.count {
                let previousHeight = lineHeights[index - 1]
                let requestedAdvance: Double
                if lineSpacingStyle == 2 {
                    requestedAdvance = defaultLineAdvance
                } else {
                    requestedAdvance = previousHeight * (5.0 / 3.0) * spacingFactor
                }
                let lineAdvance = lineSpacingStyle == 2
                    ? requestedAdvance
                    : max(previousHeight, requestedAdvance)
                lineTops[index] = lineTops[index - 1] + lineAdvance
            }
        }
        let contentHeight = (lineTops.last ?? 0) + (lineHeights.last ?? defaultHeight)

        let verticalOffset: Double
        switch alignV {
        case 1:
            verticalOffset = -contentHeight
        case 2, 4:
            verticalOffset = -contentHeight * 0.5
        case 3:
            verticalOffset = 0
        default:
            verticalOffset = -contentHeight
        }

        let cosR = cos(rotation)
        let sinR = sin(rotation)
        var primitives: [CADPrimitive] = []

        func worldPoint(_ x: Double, _ y: Double) -> Vector3 {
            Vector3(
                x: origin.x + x * cosR - y * sinR,
                y: origin.y + x * sinR + y * cosR,
                z: origin.z)
        }

        for lineIndex in lines.indices {
            let line = lines[lineIndex]
            let measuredBounds = drawableBounds(
                line.glyphs,
                lineLeft: line.leftIndent,
                tabStops: line.tabStops)
            let minX = measuredBounds?.minX ?? line.leftIndent
            let maxX = measuredBounds?.maxX
                ?? (line.leftIndent + lineAdvance(
                    line.glyphs,
                    lineLeft: line.leftIndent,
                    tabStops: line.tabStops))

            let hasParagraphAlignment = line.alignment != 0
            let paragraphAlignment = hasParagraphAlignment ? line.alignment : alignH
            let effectiveAlignment = paragraphAlignment == 5 ? 0 : paragraphAlignment
            let referenceBoxLeft: Double
            if let maxWidth, maxWidth > 0 {
                switch alignH {
                case 1, 4:
                    referenceBoxLeft = -maxWidth * 0.5
                case 2:
                    referenceBoxLeft = -maxWidth
                default:
                    referenceBoxLeft = 0
                }
            } else {
                referenceBoxLeft = 0
            }

            let offsetX: Double
            if let maxWidth, maxWidth > 0 {
                let contentLeft = referenceBoxLeft + line.leftIndent
                let contentRight = referenceBoxLeft + maxWidth - line.rightIndent
                switch effectiveAlignment {
                case 1:
                    offsetX = (contentLeft + contentRight) * 0.5
                        - 0.5 * (minX + maxX)
                case 2:
                    offsetX = contentRight - maxX
                default:
                    offsetX = contentLeft - minX
                }
            } else {
                switch effectiveAlignment {
                case 1:
                    offsetX = -0.5 * (minX + maxX)
                case 2:
                    offsetX = -maxX
                default:
                    offsetX = 0
                }
            }

            let shouldJustify = effectiveAlignment == 4
                || (effectiveAlignment == 3 && !line.isLastInParagraph)
            let spaceCount = line.glyphs.reduce(into: 0) { count, glyph in
                if glyph.scalar.value == 0x20 {
                    count += 1
                }
            }
            let extraSpace: Double
            if shouldJustify, spaceCount > 0, let maxWidth {
                let availableWidth = max(
                    0.0,
                    maxWidth - line.leftIndent - line.rightIndent)
                let usedWidth = lineAdvance(
                    line.glyphs,
                    lineLeft: line.leftIndent,
                    tabStops: line.tabStops)
                extraSpace = max(0.0, availableWidth - usedWidth)
                    / Double(spaceCount)
            } else {
                extraSpace = 0
            }

            var cursor = line.leftIndent
            let lineTop = verticalOffset + lineTops[lineIndex]
            for glyph in line.glyphs {
                let codePoint = Int(glyph.scalar.value)
                let glyphAdvance = advance(
                    glyph,
                    cursor: cursor,
                    lineLeft: line.leftIndent,
                    tabStops: line.tabStops)
                let scaleY = glyph.height / glyph.font.fontHeight
                let scaleX = scaleY * glyph.widthFactor
                let shear = tan(glyph.oblique)

                if let shape = glyph.font.glyphs[codePoint] {
                    if fillOutline && glyph.font.isOutlineFont && !shape.filledPolygons.isEmpty {
                        for poly in shape.filledPolygons {
                            let worldOuter = poly.outer.map { pt in
                                let localX = offsetX + cursor + (pt.x + shear * pt.y) * scaleX
                                let localY = lineTop + glyph.height - pt.y * scaleY
                                return worldPoint(localX, localY)
                            }
                            let worldHoles = poly.holes.map { hole in
                                hole.map { pt in
                                    let localX = offsetX + cursor + (pt.x + shear * pt.y) * scaleX
                                    let localY = lineTop + glyph.height - pt.y * scaleY
                                    return worldPoint(localX, localY)
                                }
                            }
                            if worldHoles.isEmpty {
                                primitives.append(.fillPolygon(points: worldOuter))
                            } else {
                                primitives.append(.fillComplexPolygon(outer: worldOuter, holes: worldHoles))
                            }
                        }
                        for seg in shape.openSegments {
                            let localX1 = offsetX + cursor + (seg.x1 + shear * seg.y1) * scaleX
                            let localY1 = lineTop + glyph.height - seg.y1 * scaleY
                            let localX2 = offsetX + cursor + (seg.x2 + shear * seg.y2) * scaleX
                            let localY2 = lineTop + glyph.height - seg.y2 * scaleY
                            primitives.append(.line(
                                start: worldPoint(localX1, localY1),
                                end: worldPoint(localX2, localY2)))
                        }
                    } else {
                        for segment in shape.segments {
                            let localX1 = offsetX + cursor + (segment.x1 + shear * segment.y1) * scaleX
                            let localY1 = lineTop + glyph.height - segment.y1 * scaleY
                            let localX2 = offsetX + cursor + (segment.x2 + shear * segment.y2) * scaleX
                            let localY2 = lineTop + glyph.height - segment.y2 * scaleY
                            primitives.append(.line(
                                start: worldPoint(localX1, localY1),
                                end: worldPoint(localX2, localY2)))
                        }
                    }
                }

                if glyph.underline || glyph.overline {
                    let localX1 = offsetX + cursor
                    let localX2 = offsetX + cursor + glyphAdvance
                    if glyph.underline {
                        let y = lineTop + glyph.height * 1.23
                        primitives.append(.line(
                            start: worldPoint(localX1, y),
                            end: worldPoint(localX2, y)))
                    }
                    if glyph.overline {
                        let y = lineTop + glyph.height * 0.05
                        primitives.append(.line(
                            start: worldPoint(localX1, y),
                            end: worldPoint(localX2, y)))
                    }
                }

                cursor += glyphAdvance
                if glyph.scalar.value == 0x20 {
                    cursor += extraSpace
                }
            }
        }

        return primitives
    }

    /// Helper to get local width of a string in font-local units.
    private func getLocalStringWidth(_ str: String, spaceAdvance: Double) -> Double {
        var width: Double = 0
        let scalars = Array(str.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let char = scalars[i]
            
            if char.value == 0x25 && i + 2 < scalars.count && scalars[i + 1].value == 0x25 {
                let codeChar = scalars[i + 2]
                if let codePoint = resolvedSpecialCodePoint(for: codeChar) {
                    width += glyphs[codePoint]?.advanceX ?? spaceAdvance
                    i += 3
                    continue
                }
                let codeLower = codeChar.value | 0x20
                if codeLower == 0x75 {
                    i += 3
                    continue
                }
            }
            
            let codePoint = Int(char.value)
            if codePoint == 0x20 {
                width += spaceAdvance
            } else if codePoint == 0x09 {
                let tabStep = max(4.0 * fontHeight, 1e-9)
                let nextStop = (floor(width / tabStep) + 1.0) * tabStep
                width = nextStop
            } else if codePoint == 0x0A || codePoint == 0x0D {
                // skip
            } else {
                width += glyphs[codePoint]?.advanceX ?? spaceAdvance
            }
            i += 1
        }
        return width
    }

    private func getLocalDrawableBounds(_ str: String, spaceAdvance: Double) -> (minX: Double, maxX: Double)? {
        var cursorX: Double = 0
        var minX = Double.infinity
        var maxX = -Double.infinity
        let scalars = Array(str.unicodeScalars)
        var i = 0

        func includeGlyph(_ codePoint: Int) {
            guard let glyph = glyphs[codePoint] else {
                cursorX += spaceAdvance
                return
            }
            for seg in glyph.segments {
                minX = min(minX, cursorX + seg.x1, cursorX + seg.x2)
                maxX = max(maxX, cursorX + seg.x1, cursorX + seg.x2)
            }
            cursorX += glyph.advanceX
        }

        while i < scalars.count {
            let char = scalars[i]

            if char.value == 0x25 && i + 2 < scalars.count && scalars[i + 1].value == 0x25 {
                let codeChar = scalars[i + 2]
                if let codePoint = resolvedSpecialCodePoint(for: codeChar) {
                    includeGlyph(codePoint)
                    i += 3
                    continue
                }
                let codeLower = codeChar.value | 0x20
                if codeLower == 0x75 {
                    i += 3
                    continue
                }
            }

            let codePoint = Int(char.value)
            if codePoint == 0x20 {
                cursorX += spaceAdvance
            } else if codePoint == 0x09 {
                let tabStep = max(4.0 * fontHeight, 1e-9)
                cursorX = (floor(cursorX / tabStep) + 1.0) * tabStep
            } else if codePoint != 0x0A && codePoint != 0x0D {
                includeGlyph(codePoint)
            }
            i += 1
        }

        guard minX.isFinite, maxX.isFinite else { return nil }
        return (minX, maxX)
    }

    private func resolvedSpecialCodePoint(for codeChar: Unicode.Scalar) -> Int? {
        let codeLower = codeChar.value | 0x20
        if codeLower == 0x64 {
            return glyphs[0x00B0] != nil ? 0x00B0 : (glyphs[127] != nil ? 127 : 0x00B0)
        }
        if codeLower == 0x70 {
            return 0x00B1
        }
        if codeLower == 0x63 {
            return glyphs[0x2205] != nil ? 0x2205 : (glyphs[0x00D8] != nil ? 0x00D8 : 0x2205)
        }
        if codeChar.value == 0x25 {
            return 0x25
        }
        return nil
    }

    // MARK: - Helpers

    private func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(littleEndian: LittleEndianBytes.read(UInt16.self, from: data, at: offset))
    }

    private static func stripGlyphHeader(_ glyphData: Data) -> Data {
        if glyphData.count >= 2 && glyphData[0] == 0 && glyphData[1] == 0 {
            return glyphData.subdata(in: 2..<glyphData.count)
        } else if glyphData.count >= 1 && glyphData[0] == 0 {
            var nameEnd = -1
            for idx in 1..<glyphData.count {
                if glyphData[idx] == 0 {
                    nameEnd = idx
                    break
                }
            }
            if nameEnd != -1 {
                var isValidName = true
                for idx in 1..<nameEnd {
                    let c = glyphData[idx]
                    let isUpper = (c >= 65 && c <= 90) // A-Z
                    let isDigit = (c >= 48 && c <= 57) // 0-9
                    let isSpace = (c == 32)
                    let isAmp = (c == 38)
                    if !isUpper && !isDigit && !isSpace && !isAmp {
                        isValidName = false
                        break
                    }
                }
                if isValidName {
                    return glyphData.subdata(in: (nameEnd + 1)..<glyphData.count)
                } else {
                    return glyphData.subdata(in: 1..<glyphData.count)
                }
            } else {
                return glyphData.subdata(in: 1..<glyphData.count)
            }
        }
        return glyphData
    }
}

// MARK: - Errors

public enum SHXError: Error {
    case invalidHeader
    case parseFailed(String)
}
