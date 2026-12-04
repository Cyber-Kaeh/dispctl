// dispctl — arrange, resize and re-main macOS displays (physical and BetterDisplay virtual).
//
// One self-contained binary. No BetterDisplay needed: it talks to CoreGraphics directly,
// so it sees whatever macOS sees (BetterDisplay virtual screens included).
// Build with ./build.sh (universal arm64 + x86_64, macOS 13+).

import AppKit
import CryptoKit
import Darwin
import IOKit

let VERSION = "1.0.0"

// MARK: - Basics

struct Fail: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { description = m }
}
/// Not an error, just "nothing to do" (shown in yellow, exit code 0).
struct Notice: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { description = m }
}

let homeDir: String = {
    if let pw = getpwuid(getuid()), let d = pw.pointee.pw_dir { return String(cString: d) }
    return NSHomeDirectory()
}()
let dataDir = URL(fileURLWithPath: homeDir).appendingPathComponent(".dispctl")
let layoutsDir = dataDir.appendingPathComponent("layouts")
let undoFile = dataDir.appendingPathComponent("undo.json")

var colorOn = isatty(STDOUT_FILENO) != 0 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
func c(_ code: String, _ s: String) -> String { colorOn ? "\u{1B}[\(code)m\(s)\u{1B}[0m" : s }
func eprint(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

func pad(_ s: String, _ n: Int) -> String {
    if s.count > n { return String(s.prefix(max(0, n - 1))) + "…" }
    return s + String(repeating: " ", count: n - s.count)
}

func hostName() -> String {
    var b = [CChar](repeating: 0, count: 256)
    gethostname(&b, 255)
    let h = String(cString: b)
    return h.hasSuffix(".local") ? String(h.dropLast(6)) : h
}

func ensureDir(_ u: URL) { try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }

// MARK: - Displays

typealias DID = CGDirectDisplayID

struct Mode {
    let ref: CGDisplayMode
    var w: Int { ref.width }
    var h: Int { ref.height }
    var pw: Int { ref.pixelWidth }
    var ph: Int { ref.pixelHeight }
    /// Refresh rate to 0.01 Hz, so 59.94 isn't shown as 60.
    var hz: Double { (ref.refreshRate * 100).rounded() / 100 }
    var hzText: String { hz <= 0 ? "" : hz == hz.rounded() ? "\(Int(hz))Hz" : String(format: "%.2fHz", hz) }
    var hidpi: Bool { pw > w }
    var label: String { "\(w)x\(h)" + (hidpi ? " HiDPI" : "") + (hz > 0 ? " " + hzText : "") }
    var row: String {
        pad("\(w) x \(h)", 12) + (hidpi ? "HiDPI  " : "       ") + pad(hzText, 8)
            + (hidpi ? c("2", "(\(pw)x\(ph) px)") : "")
    }
    func same(_ o: Mode) -> Bool { w == o.w && h == o.h && pw == o.pw && ph == o.ph && hz == o.hz }
    var saved: SavedMode { SavedMode(w: w, h: h, pw: pw, ph: ph, hz: hz) }
}

struct Display {
    let id: DID
    let name: String
    let uuid: String
    var bounds: CGRect           // global points; main display is at (0,0)
    var isMain: Bool
    let isBuiltin: Bool
    let isAsleep: Bool
    let mirrorOf: DID            // 0 unless this display mirrors another
    var mode: Mode?
    var num = 0                  // 1-based, numbered left → right
    var exactHz: Double? = nil   // what the display engine really runs (Apple Silicon), if published
    var isMirror: Bool { mirrorOf != 0 }
    /// The display whose position actually matters (mirror secondaries follow their primary).
    var layoutID: DID { isMirror ? mirrorOf : id }
}

var nameCache: [DID: String] = [:]

typealias CDInfoFn = @convention(c) (DID) -> Unmanaged<CFDictionary>?
let coreDisplayInfo: CDInfoFn? = {
    guard let h = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
          let s = dlsym(h, "CoreDisplay_DisplayCreateInfoDictionary") else { return nil }
    return unsafeBitCast(s, to: CDInfoFn.self)
}()

func displayName(_ id: DID) -> String {
    if let n = nameCache[id] { return n }
    var name: String? = nil
    for s in NSScreen.screens {
        if let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber, n.uint32Value == id {
            name = s.localizedName
        }
    }
    if name == nil, let f = coreDisplayInfo, let d = f(id)?.takeRetainedValue() as? [String: Any],
       let names = d["DisplayProductName"] as? [String: String] {
        name = names["en_US"] ?? names.values.first
    }
    let n = name ?? (CGDisplayIsBuiltin(id) != 0 ? "Built-in Display" : "Display \(id)")
    nameCache[id] = n
    return n
}

let noWindowServer = Fail("""
    No displays found — dispctl can't reach the WindowServer.
    The user has to be logged in to the desktop. Over SSH, if this keeps happening, try:
      sudo launchctl asuser $(id -u) sudo -u $(id -un) \(CommandLine.arguments[0]) …
    (or from your own Mac: dispctl remote --asuser user@host)
    """)

func numbered(_ list: [Display]) -> [Display] {
    var l = list.sorted { a, b in
        if a.bounds.minX != b.bounds.minX { return a.bounds.minX < b.bounds.minX }
        if a.bounds.minY != b.bounds.minY { return a.bounds.minY < b.bounds.minY }
        if a.isMirror != b.isMirror { return !a.isMirror }
        return a.id < b.id
    }
    for i in l.indices { l[i].num = i + 1 }
    return l
}

func readDisplays() throws -> [Display] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { throw noWindowServer }
    var ids = [DID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success, count > 0 else { throw noWindowServer }
    let list: [Display] = ids.prefix(Int(count)).map { id in
        var uuid = ""
        if let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() { uuid = CFUUIDCreateString(nil, u) as String }
        return Display(id: id, name: displayName(id), uuid: uuid, bounds: CGDisplayBounds(id),
                       isMain: CGDisplayIsMain(id) != 0, isBuiltin: CGDisplayIsBuiltin(id) != 0,
                       isAsleep: CGDisplayIsAsleep(id) != 0, mirrorOf: CGDisplayMirrorsDisplay(id),
                       mode: CGDisplayCopyDisplayMode(id).map { Mode(ref: $0) })
    }
    var l = numbered(list)
    for i in l.indices where !l[i].isBuiltin { l[i].exactHz = activeTiming(l[i])?.refresh }
    return l
}

func mainID(_ ds: [Display]) -> DID { ds.first(where: { $0.isMain })?.id ?? CGMainDisplayID() }

func availableModes(_ id: DID) -> [Mode] {
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
    guard let arr = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode] else { return [] }
    var out: [Mode] = []
    for m in arr where m.isUsableForDesktopGUI() {
        let mm = Mode(ref: m)
        if !out.contains(where: { $0.same(mm) }) { out.append(mm) }
    }
    out.sort { ($0.w, $0.h, $0.hidpi ? 0 : 1, $0.hz) > ($1.w, $1.h, $1.hidpi ? 0 : 1, $1.hz) }
    return out
}

/// One entry per size + HiDPI flag (keeps the current refresh rate when possible, else the highest).
func simpleModes(_ id: DID, current: Mode?) -> [Mode] {
    var out: [Mode] = []
    for m in availableModes(id) {
        if let i = out.firstIndex(where: { $0.w == m.w && $0.h == m.h && $0.hidpi == m.hidpi }) {
            let keep = out[i]
            let better = (m.hz == current?.hz && keep.hz != current?.hz) || (keep.hz != current?.hz && m.hz > keep.hz)
            if better || (current.map { m.same($0) } ?? false) { out[i] = m }
        } else { out.append(m) }
    }
    return out
}

// MARK: - Applying changes

func applyConfig(origins: [DID: CGPoint], modes: [DID: CGDisplayMode] = [:], main: DID) throws {
    let m = origins[main] ?? .zero
    var cfgRef: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfgRef) == .success, let cfg = cfgRef else {
        throw Fail("macOS refused to start a display configuration")
    }
    for (id, mode) in modes {
        let e = CGConfigureDisplayWithDisplayMode(cfg, id, mode, nil)
        if e != .success { CGCancelDisplayConfiguration(cfg); throw Fail("couldn't set mode on display \(id) (CGError \(e.rawValue))") }
    }
    for (id, p) in origins {
        let e = CGConfigureDisplayOrigin(cfg, id, Int32((p.x - m.x).rounded()), Int32((p.y - m.y).rounded()))
        if e != .success { CGCancelDisplayConfiguration(cfg); throw Fail("couldn't move display \(id) (CGError \(e.rawValue))") }
    }
    let e = CGCompleteDisplayConfiguration(cfg, .permanently)
    guard e == .success else { throw Fail("macOS rejected the change (CGError \(e.rawValue))") }
}

func currentOrigins(_ ds: [Display]) -> [DID: CGPoint] {
    var o: [DID: CGPoint] = [:]
    for d in ds where !d.isMirror { o[d.id] = d.bounds.origin }
    return o
}

func sameLayout(_ ds: [Display], _ origins: [DID: CGPoint], main: DID) -> Bool {
    guard main == mainID(ds), let m = origins[main] else { return false }
    for d in ds where !d.isMirror {
        guard let p = origins[d.id] else { continue }
        if abs(p.x - m.x - d.bounds.minX) > 0.5 || abs(p.y - m.y - d.bounds.minY) > 0.5 { return false }
    }
    return true
}

/// Push an undo snapshot, then apply. Drops the snapshot again if macOS refuses.
func commit(_ ds: [Display], origins: [DID: CGPoint], modes: [DID: CGDisplayMode] = [:], main: DID) throws {
    var stack = loadUndo()
    stack.append(snapshot(ds))
    saveUndo(stack)
    defer { invalidateTimingCache() }
    do { try applyConfig(origins: origins, modes: modes, main: main) } catch {
        saveUndo(Array(stack.dropLast()))
        throw error
    }
}

/// What the layout would look like (for dry runs).
func preview(_ ds: [Display], _ origins: [DID: CGPoint], main: DID, sizes: [DID: CGSize] = [:],
             modes: [DID: CGDisplayMode] = [:]) -> [Display] {
    let m = origins[main] ?? .zero
    return numbered(ds.map { d in
        var d = d
        if let nm = modes[d.id] { d.mode = Mode(ref: nm) }
        if let o = origins[d.layoutID] {
            d.bounds = CGRect(x: o.x - m.x, y: o.y - m.y, width: sizes[d.layoutID]?.width ?? d.bounds.width,
                              height: sizes[d.layoutID]?.height ?? d.bounds.height)
        }
        d.isMain = d.id == main
        return d
    })
}

// MARK: - Arrangement model
//
// The layout is read as a "row" (displays beside the main display, left → right) plus displays
// "stacked" above/below a row display. Edits change that structure, then it is re-packed with
// no gaps or overlaps and shifted so the main display stays at (0,0).

enum Edge { case top, bottom }
enum Rel { case left, right, above, below }
struct Stack { var anchor: DID; var edge: Edge; var dx: Double; var dy: Double }

struct Arrangement {
    var main: DID
    var row: [DID] = []
    var rowY: [DID: Double] = [:]
    var stacks: [DID: Stack] = [:]
    var size: [DID: CGSize] = [:]

    func w(_ id: DID) -> Double { Double(size[id]?.width ?? 0) }
    func h(_ id: DID) -> Double { Double(size[id]?.height ?? 0) }

    init(main: DID, row: [DID], sizes: [DID: CGSize]) {
        self.main = main; self.row = row; size = sizes
        for id in row { rowY[id] = 0 }
    }

    init(_ ds: [Display]) {
        let members = ds.filter { !$0.isMirror }
        let mainD = members.first(where: { $0.isMain }) ?? members[0]
        main = mainD.id
        for d in members { size[d.id] = d.bounds.size }
        let M = mainD.bounds
        let rowDs = members.filter { $0.bounds.minY < M.maxY && $0.bounds.maxY > M.minY }
            .sorted { ($0.bounds.minX, $0.bounds.minY) < ($1.bounds.minX, $1.bounds.minY) }
        row = rowDs.map(\.id)
        for d in rowDs { rowY[d.id] = Double(d.bounds.minY) }
        for d in members where rowY[d.id] == nil {
            let b = d.bounds
            // anchor = row display with the most horizontal overlap (or the smallest gap)
            let anchor = rowDs.max { min(b.maxX, $0.bounds.maxX) - max(b.minX, $0.bounds.minX)
                                   < min(b.maxX, $1.bounds.maxX) - max(b.minX, $1.bounds.minX) }!
            let a = anchor.bounds
            stacks[d.id] = b.midY < a.midY
                ? Stack(anchor: anchor.id, edge: .top, dx: Double(b.minX - a.minX), dy: Double(b.minY - a.minY))
                : Stack(anchor: anchor.id, edge: .bottom, dx: Double(b.minX - a.minX), dy: Double(b.minY - a.maxY))
        }
    }

    func realize() -> [DID: CGPoint] {
        var pos: [DID: CGPoint] = [:]
        var x = 0.0
        for id in row { pos[id] = CGPoint(x: x, y: rowY[id] ?? 0); x += w(id) }
        var endX = x
        func resolve(_ id: DID, _ depth: Int) -> CGPoint {
            if let p = pos[id] { return p }
            guard depth < 32, let s = stacks[id], s.anchor != id else {
                let p = CGPoint(x: endX, y: 0); endX += w(id); pos[id] = p; return p
            }
            let a = resolve(s.anchor, depth + 1)
            let p = CGPoint(x: a.x + s.dx, y: s.edge == .top ? a.y + s.dy : a.y + h(s.anchor) + s.dy)
            pos[id] = p
            return p
        }
        for id in stacks.keys.sorted() { _ = resolve(id, 0) }
        let m = pos[main] ?? .zero
        return pos.mapValues { CGPoint(x: ($0.x - m.x).rounded(), y: ($0.y - m.y).rounded()) }
    }

    func rootAnchor(_ id: DID) -> DID? {
        var cur = id
        var seen = Set<DID>()
        while let s = stacks[cur] {
            if !seen.insert(cur).inserted { return nil }
            cur = s.anchor
        }
        return row.contains(cur) ? cur : nil
    }

    func chain(_ id: DID) -> [DID] {
        var out = [id]
        var cur = id
        while let s = stacks[cur], !out.contains(s.anchor) { out.append(s.anchor); cur = s.anchor }
        return out
    }

    func isAbove(_ id: DID) -> Bool {
        guard let s = stacks[id] else { return false }
        let p = realize()
        guard let a = p[id], let b = p[s.anchor] else { return s.edge == .top }
        return a.y + h(id) / 2 < b.y + h(s.anchor) / 2
    }

    mutating func detach(_ id: DID) {
        if let i = row.firstIndex(of: id) { row.remove(at: i); rowY[id] = nil }
        stacks[id] = nil
    }

    /// ←/→ : swap with the row neighbour; a stacked display slides to the next row display
    /// (or drops into the row when it runs off the end).
    mutating func nudgeH(_ id: DID, _ dir: Int) -> Bool {
        if let i = row.firstIndex(of: id) {
            let j = i + dir
            guard row.indices.contains(j) else { return false }
            row.swapAt(i, j)
            return true
        }
        guard stacks[id] != nil, let root = rootAnchor(id), let ri = row.firstIndex(of: root) else { return false }
        let j = ri + dir
        if row.indices.contains(j) {
            let na = row[j]
            let above = isAbove(id)
            stacks[id] = Stack(anchor: na, edge: above ? .top : .bottom, dx: (w(na) - w(id)) / 2, dy: above ? -h(id) : 0)
        } else {
            let y = rowY[root] ?? 0
            stacks[id] = nil
            if dir < 0 { row.insert(id, at: 0) } else { row.append(id) }
            rowY[id] = y
        }
        return true
    }

    /// ↑/↓ : a row display goes above/below its neighbour; a stacked display pressed the other
    /// way comes back into the row next to the display it was on.
    mutating func nudgeV(_ id: DID, up: Bool) -> Bool {
        if let i = row.firstIndex(of: id) {
            if row.count > 1 {
                let anchor = i > 0 ? row[i - 1] : row[i + 1]
                row.remove(at: i); rowY[id] = nil
                stacks[id] = Stack(anchor: anchor, edge: up ? .top : .bottom, dx: (w(anchor) - w(id)) / 2, dy: up ? -h(id) : 0)
                return true
            }
            // Alone in its row: join the displays stacked on that side, beside them.
            let p = realize()
            let side = stacks.filter { $0.value.anchor == id && isAbove($0.key) == up }.map(\.key)
                .sorted { (p[$0]?.x ?? 0) < (p[$1]?.x ?? 0) }
            guard !side.isEmpty else { return false }
            for s in side { stacks[s] = nil }
            let y = Double(p[side[0]]?.y ?? 0)
            row = side
            for s in side { rowY[s] = Double(p[s]?.y ?? 0) }
            let cx = Double(p[id]?.x ?? 0) + w(id) / 2
            let at = side.firstIndex { Double(p[$0]?.x ?? 0) + w($0) / 2 > cx } ?? side.count
            row.insert(id, at: at)
            rowY[id] = y
            // whatever was on the other side of `id` keeps following it
            return true
        }
        guard stacks[id] != nil, let root = rootAnchor(id), let ri = row.firstIndex(of: root) else { return false }
        if isAbove(id) == up { return false }
        stacks[id] = nil
        row.insert(id, at: ri + 1)
        rowY[id] = rowY[root] ?? 0
        return true
    }

    mutating func place(_ id: DID, _ rel: Rel, of anchor: DID) throws {
        guard id != anchor else { throw Fail("can't place a display relative to itself") }
        if chain(anchor).contains(id) {
            // anchor sits on id: let anchor take id's spot first
            stacks[anchor] = nil
            if let i = row.firstIndex(of: id) { row[i] = anchor; rowY[anchor] = rowY[id] ?? 0 }
            else if let s = stacks[id] { stacks[anchor] = s }
        }
        detach(id)
        switch rel {
        case .left, .right:
            if let ai = row.firstIndex(of: anchor) {
                row.insert(id, at: rel == .left ? ai : ai + 1)
                rowY[id] = rowY[anchor] ?? 0
            } else {
                stacks[id] = Stack(anchor: anchor, edge: .top, dx: rel == .right ? w(anchor) : -w(id), dy: 0)
            }
        case .above: stacks[id] = Stack(anchor: anchor, edge: .top, dx: (w(anchor) - w(id)) / 2, dy: -h(id))
        case .below: stacks[id] = Stack(anchor: anchor, edge: .bottom, dx: (w(anchor) - w(id)) / 2, dy: 0)
        }
    }
}

func sizes(_ ds: [Display]) -> [DID: CGSize] {
    var s: [DID: CGSize] = [:]
    for d in ds where !d.isMirror { s[d.id] = d.bounds.size }
    return s
}

/// Plain translation: the target moves to (0,0), everything else keeps its relative spot.
func mainOrigins(_ ds: [Display], _ t: Display) -> [DID: CGPoint] {
    currentOrigins(ds).mapValues { CGPoint(x: $0.x - t.bounds.minX, y: $0.y - t.bounds.minY) }
}

/// One tidy row in the current left → right order (optionally forcing a display first).
func rowLayout(_ ds: [Display], first: DID? = nil, main: DID? = nil) -> Arrangement {
    var order = ds.filter { !$0.isMirror }.map(\.id)
    if let f = first, let i = order.firstIndex(of: f) { order.remove(at: i); order.insert(f, at: 0) }
    return Arrangement(main: main ?? mainID(ds), row: order, sizes: sizes(ds))
}

func rescueTarget(_ ds: [Display]) -> Display {
    let members = ds.filter { !$0.isMirror }
    if let b = members.first(where: { $0.isBuiltin }) { return b }
    func area(_ d: Display) -> Int { d.mode.map { $0.pw * $0.ph } ?? Int(d.bounds.width * d.bounds.height) }
    return members.sorted { area($0) != area($1) ? area($0) > area($1) : $0.num < $1.num }[0]
}

func resolutionChange(_ ds: [Display], _ d: Display, _ m: Mode) -> (origins: [DID: CGPoint], main: DID, sizes: [DID: CGSize]) {
    var a = Arrangement(ds)
    if !d.isMirror { a.size[d.id] = CGSize(width: m.w, height: m.h) }
    return (a.realize(), a.main, a.size)
}

// MARK: - Targets

func resolve(_ s: String, _ ds: [Display]) throws -> Display {
    let q = s.lowercased().trimmingCharacters(in: .whitespaces)
    let list = ds.map { "\($0.num)=\($0.name)" }.joined(separator: ", ")
    if let n = Int(q) {
        guard let d = ds.first(where: { $0.num == n }) else { throw Fail("there's no display #\(n) (\(list))") }
        return d
    }
    if q == "main" { return ds.first(where: { $0.isMain }) ?? ds[0] }
    if ["builtin", "built-in", "internal"].contains(q) {
        guard let d = ds.first(where: { $0.isBuiltin }) else { throw Fail("no built-in display here (\(list))") }
        return d
    }
    if q.hasPrefix("id:"), let id = UInt32(q.dropFirst(3)) {
        guard let d = ds.first(where: { $0.id == id }) else { throw Fail("no display with id \(id)") }
        return d
    }
    let exact = ds.filter { $0.name.lowercased() == q }
    if exact.count == 1 { return exact[0] }
    let part = exact.isEmpty ? ds.filter { $0.name.lowercased().contains(q) } : exact
    if part.count == 1 { return part[0] }
    if part.isEmpty { throw Fail("no display matches \"\(s)\" (\(list))") }
    throw Fail("\"\(s)\" matches more than one display (\(part.map { "\($0.num)=\($0.name)" }.joined(separator: ", "))) — use its number")
}

// MARK: - Snapshots (undo + saved layouts)

struct SavedMode: Codable { var w, h, pw, ph: Int; var hz: Double }
struct SavedDisplay: Codable { var uuid: String; var name: String; var x, y, w, h: Double; var mode: SavedMode? }
struct Snapshot: Codable { var date: Date; var displays: [SavedDisplay] }

let jsonEncoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e }()
let jsonDecoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

func snapshot(_ ds: [Display]) -> Snapshot {
    Snapshot(date: Date(), displays: ds.map {
        SavedDisplay(uuid: $0.uuid, name: $0.name, x: Double($0.bounds.minX), y: Double($0.bounds.minY),
                     w: Double($0.bounds.width), h: Double($0.bounds.height), mode: $0.mode?.saved)
    })
}

func loadUndo() -> [Snapshot] {
    guard let d = try? Data(contentsOf: undoFile) else { return [] }
    return (try? jsonDecoder.decode([Snapshot].self, from: d)) ?? []
}

func saveUndo(_ s: [Snapshot]) {
    ensureDir(dataDir)
    try? jsonEncoder.encode(Array(s.suffix(25))).write(to: undoFile, options: .atomic)
}

func restorePlan(_ snap: Snapshot, _ ds: [Display]) -> (origins: [DID: CGPoint], modes: [DID: CGDisplayMode], main: DID, notes: [String]) {
    var used = Set<Int>()
    func match(_ d: Display) -> SavedDisplay? {
        let idx = snap.displays.indices.first { !used.contains($0) && !d.uuid.isEmpty && snap.displays[$0].uuid == d.uuid }
            ?? snap.displays.indices.first { !used.contains($0) && snap.displays[$0].name == d.name }
        guard let i = idx else { return nil }
        used.insert(i)
        return snap.displays[i]
    }
    var origins: [DID: CGPoint] = [:], modes: [DID: CGDisplayMode] = [:], notes: [String] = []
    var unmatched: [Display] = []
    var main: DID? = nil
    var maxX = 0.0
    for d in ds {
        guard let s = match(d) else { if !d.isMirror { unmatched.append(d) }; continue }
        if let sm = s.mode, let cm = d.mode, !(cm.w == sm.w && cm.h == sm.h && cm.pw == sm.pw && cm.ph == sm.ph && cm.hz == sm.hz) {
            if let m = availableModes(d.id).first(where: { $0.w == sm.w && $0.h == sm.h && $0.pw == sm.pw && $0.ph == sm.ph && $0.hz == sm.hz }) {
                modes[d.id] = m.ref
            } else { notes.append("\(d.name): saved resolution \(sm.w)x\(sm.h) isn't available, left as is") }
        }
        if d.isMirror { continue }
        origins[d.id] = CGPoint(x: s.x, y: s.y)
        if s.x == 0 && s.y == 0 { main = d.id }
        maxX = max(maxX, s.x + s.w)
    }
    for d in unmatched {
        origins[d.id] = CGPoint(x: maxX, y: 0)
        maxX += Double(d.bounds.width)
        notes.append("\(d.name) wasn't in that layout — put it on the right")
    }
    for i in snap.displays.indices where !used.contains(i) {
        notes.append("\(snap.displays[i].name) from that layout isn't connected")
    }
    return (origins, modes, main ?? mainID(ds), notes)
}

/// Undo the last change. Returns notes, or throws Notice when there's nothing to undo.
func undoLast() throws -> [String] {
    var stack = loadUndo()
    guard let last = stack.popLast() else { throw Notice("nothing to undo") }
    let ds = try readDisplays()
    let plan = restorePlan(last, ds)
    try applyConfig(origins: plan.origins, modes: plan.modes, main: plan.main)
    invalidateTimingCache()
    saveUndo(stack)
    return plan.notes
}

func layoutURL(_ name: String) throws -> URL {
    let ok = !name.isEmpty && name.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) }
    guard ok else { throw Fail("layout names can use letters, numbers, - _ and .") }
    return layoutsDir.appendingPathComponent(name + ".json")
}

func saveLayout(_ name: String, _ ds: [Display]) throws {
    ensureDir(layoutsDir)
    try jsonEncoder.encode(snapshot(ds)).write(to: try layoutURL(name), options: .atomic)
}

func loadLayout(_ name: String) throws -> Snapshot {
    let u = try layoutURL(name)
    guard let d = try? Data(contentsOf: u) else { throw Fail("no saved layout \"\(name)\" (see: dispctl layouts)") }
    return try jsonDecoder.decode(Snapshot.self, from: d)
}

func savedLayouts() -> [(name: String, snap: Snapshot)] {
    let files = (try? FileManager.default.contentsOfDirectory(at: layoutsDir, includingPropertiesForKeys: nil)) ?? []
    return files.filter { $0.pathExtension == "json" }.compactMap { u in
        guard let d = try? Data(contentsOf: u), let s = try? jsonDecoder.decode(Snapshot.self, from: d) else { return nil }
        return (u.deletingPathExtension().lastPathComponent, s)
    }.sorted { $0.name.lowercased() < $1.name.lowercased() }
}

// MARK: - Drawing

/// ANSI-aware truncation to `width` visible columns.
func fit(_ s: String, _ width: Int) -> String {
    var out = "", vis = 0, inEsc = false
    for ch in s {
        if inEsc { out.append(ch); if ch.isLetter { inEsc = false }; continue }
        if ch == "\u{1B}" { inEsc = true; out.append(ch); continue }
        if vis >= width { continue }
        out.append(ch); vis += 1
    }
    return out + (colorOn ? "\u{1B}[0m" : "")
}

func mapLines(_ ds: [Display], sel: DID?, width: Int, height: Int) -> [String] {
    let items = ds.filter { !$0.isMirror }
    guard !items.isEmpty, width >= 10, height >= 3 else { return [] }
    let u = items.dropFirst().reduce(items[0].bounds) { $0.union($1.bounds) }
    let s = min(Double(width) / Double(u.width), 2.0 * Double(height) / Double(u.height))
    struct Box { var c0, c1, r0, r1: Int; let d: Display; let selected: Bool }
    let boxes: [Box] = items.map { d in
        let b = d.bounds
        let c0 = Int((Double(b.minX - u.minX) * s).rounded())
        var c1 = Int((Double(b.maxX - u.minX) * s).rounded()) - 1
        let r0 = Int((Double(b.minY - u.minY) * s / 2).rounded())
        var r1 = Int((Double(b.maxY - u.minY) * s / 2).rounded()) - 1
        if c1 - c0 < 5 { c1 = c0 + 5 }
        if r1 - r0 < 2 { r1 = r0 + 2 }
        let selected = sel != nil && (d.id == sel || ds.contains { $0.id == sel && $0.mirrorOf == d.id })
        return Box(c0: c0, c1: c1, r0: r0, r1: r1, d: d, selected: selected)
    }
    let gw = boxes.map(\.c1).max()! + 1, gh = boxes.map(\.r1).max()! + 1
    var ch = Array(repeating: Array(repeating: Character(" "), count: gw), count: gh)
    var st = Array(repeating: Array(repeating: UInt8(0), count: gw), count: gh)
    // styles: 0 plain, 1 border, 2 selected border, 3 star, 4 number, 5 selected number, 6 dim
    for b in boxes.sorted(by: { ($0.selected ? 1 : 0) < ($1.selected ? 1 : 0) }) {
        let g: [Character] = b.selected ? ["╔", "╗", "╚", "╝", "═", "║"] : ["┌", "┐", "└", "┘", "─", "│"]
        for r in b.r0...b.r1 {
            for x in b.c0...b.c1 {
                let t = r == b.r0, bo = r == b.r1, l = x == b.c0, ri = x == b.c1
                let glyph: Character = t && l ? g[0] : t && ri ? g[1] : bo && l ? g[2] : bo && ri ? g[3]
                    : (t || bo) ? g[4] : (l || ri) ? g[5] : " "
                ch[r][x] = glyph
                st[r][x] = glyph == " " ? 0 : (b.selected ? 2 : 1)
            }
        }
        let iw = b.c1 - b.c0 - 1, ih = b.r1 - b.r0 - 1
        guard iw > 0, ih > 0 else { continue }
        let mirrors = ds.filter { $0.mirrorOf == b.d.id }.map { "+\($0.num)" }.joined()
        var labels: [(String, UInt8)] = [("\(b.d.num)\(mirrors)" + (b.d.isMain ? " ★" : ""), b.selected ? 5 : 4)]
        labels.append((b.d.name, 0))
        labels.append(("\(Int(b.d.bounds.width))x\(Int(b.d.bounds.height))", 6))
        for (k, (text, style)) in labels.prefix(ih).enumerated() {
            let lead = iw > text.count ? 1 : 0
            for (j, cch) in text.prefix(iw - lead).enumerated() {
                let x = b.c0 + 1 + lead + j, r = b.r0 + 1 + k
                ch[r][x] = cch
                st[r][x] = cch == "★" ? 3 : style
            }
        }
    }
    let codes: [UInt8: String] = [1: "37", 2: "1;36", 3: "1;33", 4: "1", 5: "1;36", 6: "2"]
    return (0..<gh).map { r in
        var line = "", curStyle: UInt8 = 0
        for x in 0..<gw {
            let sty = st[r][x]
            if colorOn && sty != curStyle {
                line += "\u{1B}[0m"
                if let code = codes[sty] { line += "\u{1B}[\(code)m" }
                curStyle = sty
            }
            line.append(ch[r][x])
        }
        if colorOn && curStyle != 0 { line += "\u{1B}[0m" }
        return line
    }
}

func tableLines(_ ds: [Display], sel: DID?) -> [String] {
    let nameW = min(28, max(7, ds.map { $0.name.count }.max() ?? 7))
    var out = [c("2", "     #   " + pad("Display", nameW) + "  " + pad("Resolution", 24) + "  " + pad("Position", 12) + "  Notes")]
    for d in ds {
        var notes: [String] = []
        if d.isMain { notes.append("main") }
        if d.isBuiltin { notes.append("built-in") }
        if d.isMirror, let p = ds.first(where: { $0.id == d.mirrorOf }) { notes.append("mirrors #\(p.num)") }
        if d.isAsleep { notes.append("asleep") }
        let isSel = d.id == sel
        let mark = isSel ? c("1;36", " ▸ ") : "   "
        let star = d.isMain ? c("1;33", "★") : " "
        let body = pad(d.name, nameW) + "  " + pad(modeLabel(d), 24) + "  "
            + pad("\(Int(d.bounds.minX)),\(Int(d.bounds.minY))", 12) + "  " + notes.joined(separator: ", ")
        out.append(mark + pad("\(d.num)", 2) + star + "  " + (isSel ? c("1", body) : body))
    }
    return out
}

func printLayout(_ ds: [Display]) {
    let cols = isatty(STDOUT_FILENO) != 0 ? Term.size().cols : 100
    for l in mapLines(ds, sel: nil, width: max(20, min(cols - 4, 90)), height: 10) { print("  " + l) }
    print()
    for l in tableLines(ds, sel: nil) { print(fit(l, max(cols, 40))) }
}

// MARK: - Probe (what's actually going down the cable)
//
// Apple Silicon Macs publish the display engine's real timing table, link and HDCP details in
// the IOKit registry (framebuffer class AppleCLCD2 on macOS 26, IOMobileFramebufferShim on 27).
// Reading it is public; CoreGraphics only gives a nominal refresh number.

func registryNodes(_ classes: [String]) -> [[String: Any]] {
    var out: [[String: Any]] = []
    var seen = Set<UInt64>()
    for cls in classes {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &it) == KERN_SUCCESS else { continue }
        defer { IOObjectRelease(it) }
        while true {
            let s = IOIteratorNext(it)
            if s == 0 { break }
            defer { IOObjectRelease(s) }
            var eid: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(s, &eid)
            guard seen.insert(eid).inserted else { continue }
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(s, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let d = props?.takeRetainedValue() as? [String: Any] { out.append(d) }
        }
    }
    return out
}

func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
func dict(_ v: Any?) -> [String: Any] { v as? [String: Any] ?? [:] }

func edidVendor(_ v: Any?) -> Int? {
    guard let e = v as? Data, e.count > 9 else { return nil }
    return Int(e[8]) << 8 | Int(e[9])
}

/// Framebuffer nodes, cached for a few seconds (the arranger redraws every second and this
/// read costs ~10–50 ms). Cleared after every change dispctl makes.
var fbCache: (at: Date, nodes: [[String: Any]])? = nil
func framebuffers(maxAge: Double = 3) -> [[String: Any]] {
    if let c = fbCache, Date().timeIntervalSince(c.at) < maxAge { return c.nodes }
    let n = registryNodes(["IOMobileFramebufferShim", "AppleCLCD2", "IOMobileFramebuffer"]).filter { $0["TimingElements"] != nil }
    fbCache = (Date(), n)
    return n
}
func invalidateTimingCache() { fbCache = nil }

/// Pick the registry node for a display by EDID vendor/product (+serial when there are twins).
func matchNode(_ nodes: [[String: Any]], _ d: Display,
               attrs: ([String: Any]) -> (vendor: Int?, product: Int?, serial: Int?)) -> (node: [String: Any]?, twin: Bool) {
    let vendor = Int(CGDisplayVendorNumber(d.id)), product = Int(CGDisplayModelNumber(d.id)), serial = Int(CGDisplaySerialNumber(d.id))
    var c = nodes.filter { let a = attrs($0); return a.vendor == vendor && a.product == product }
    if c.count > 1 {
        let s = c.filter { attrs($0).serial == serial }
        if !s.isEmpty { c = s }
    }
    return (c.first, c.count > 1)
}

func framebuffer(_ d: Display, fresh: Bool = false) -> (node: [String: Any]?, twin: Bool) {
    if d.isBuiltin { return (nil, false) }
    return matchNode(framebuffers(maxAge: fresh ? 0 : 3), d) { n in
        let pa = dict(dict(n["DisplayAttributes"])["ProductAttributes"])
        return (num(pa["LegacyManufacturerID"]).map(Int.init), num(pa["ProductID"]).map(Int.init), num(pa["SerialNumber"]).map(Int.init))
    }
}

struct Timing {
    let element: [String: Any]
    let w, h: Int
    let hTotal, vTotal, refresh, pixelClock: Double
    let interlaced: Bool
    let vic: Int?
    var fractional: Bool { abs(refresh - refresh.rounded()) > 0.005 }
}

/// The timing the display engine actually programmed for this display.
func activeTiming(_ d: Display, fresh: Bool = false) -> Timing? {
    guard let fb = framebuffer(d, fresh: fresh).node, let ts = fb["TimingElements"] as? [[String: Any]],
          let t = ts.first(where: { num($0["ID"]) == num(fb["DPTimingModeId"]) }) else { return nil }
    let H = dict(t["HorizontalAttributes"]), V = dict(t["VerticalAttributes"])
    let hT = num(H["Total"]) ?? 0, vT = num(V["Total"]) ?? 0
    let lineHz = (num(H["PreciseSyncRate"]) ?? num(H["SyncRate"]) ?? 0) / 65536 * 1000   // 16.16 fixed point kHz
    let refresh = num(V["PreciseSyncRate"]).map { $0 / 65536 } ?? (vT > 0 ? lineHz / vT : 0)
    return Timing(element: t, w: Int(num(H["Active"]) ?? 0), h: Int(num(V["Active"]) ?? 0), hTotal: hT, vTotal: vT,
                  refresh: refresh, pixelClock: lineHz * hT, interlaced: (t["IsInterlaced"] as? Bool) == true,
                  vic: num(t["CEAShortID"]).flatMap { $0 > 0 ? Int($0) : nil })
}

func hzString(_ hz: Double) -> String {
    abs(hz - hz.rounded()) < 0.005 ? "\(Int(hz.rounded()))Hz" : String(format: "%.2fHz", hz)
}

/// Resolution label for the table, using the real refresh rate when macOS publishes it.
func modeLabel(_ d: Display) -> String {
    guard let m = d.mode else { return "?" }
    guard let hz = d.exactHz else { return m.label }
    return "\(m.w)x\(m.h)" + (m.hidpi ? " HiDPI" : "") + " " + hzString(hz)
}

func colorText(_ m: [String: Any]) -> String {
    let enc = Int(num(m["PixelEncoding"]) ?? -1)
    var s = (enc == 0 ? "RGB" : "YCbCr") + " \(Int(num(m["Depth"]) ?? 0))-bit"
    if enc == 0 {
        switch Int(num(m["DynamicRange"]) ?? -1) {
        case 0: s += " full"
        case 1: s += " limited"
        default: break
        }
    }
    if Int(num(m["EOTF"]) ?? 0) != 0 { s += " HDR" }
    return s
}

// MARK: - BetterDisplay (optional)
//
// Hidden refresh rates (59.94/29.97/23.98) and color modes can only be changed through private
// macOS functions. BetterDisplay maintains that, so dispctl asks it — only when you use a
// command that needs it, never in the background, never launching it or touching its license.

func runCapture(_ exe: String, _ args: [String], timeout: Double) -> (status: Int32, out: String, timedOut: Bool) {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else { return (127, "", false) }
    var fa: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&fa)
    defer { posix_spawn_file_actions_destroy(&fa) }
    posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&fa, fds[1], STDOUT_FILENO)
    posix_spawn_file_actions_adddup2(&fa, fds[1], STDERR_FILENO)
    posix_spawn_file_actions_addclose(&fa, fds[0])
    posix_spawn_file_actions_addclose(&fa, fds[1])
    let argv = ([exe] + args).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, exe, &fa, nil, argv, environ)
    close(fds[1])
    guard rc == 0 else { close(fds[0]); return (127, "", false) }
    var data = Data(), timedOut = false
    let deadline = Date().addingTimeInterval(timeout)
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let ms = Int32(max(0, deadline.timeIntervalSinceNow * 1000))
        if ms == 0 { timedOut = true; break }
        var pfd = pollfd(fd: fds[0], events: Int16(POLLIN), revents: 0)
        let r = poll(&pfd, 1, ms)
        if r == 0 { timedOut = true; break }
        if r < 0 { if errno == EINTR { continue }; break }
        let n = read(fds[0], &buf, buf.count)
        if n > 0 { data.append(contentsOf: buf[0..<n]) } else if n < 0 && errno == EINTR { continue } else { break }
    }
    if timedOut { kill(pid, SIGKILL) }
    close(fds[0])
    var st: Int32 = 0
    while waitpid(pid, &st, 0) == -1 && errno == EINTR {}
    let code = (st & 0x7f) == 0 ? (st >> 8) & 0xff : 128 + (st & 0x7f)
    return (code, String(decoding: data, as: UTF8.self), timedOut)
}

enum BD {
    static let paths = [homeDir + "/T1VApps/BetterDisplay.app/Contents/MacOS/BetterDisplay",
                        "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay",
                        homeDir + "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"]
    static var exe: String? { paths.first { FileManager.default.isExecutableFile(atPath: $0) } }

    enum Status { case missing, notRunning, unresponsive, ready(pro: Bool?) }
    static var cached: Status? = nil

    /// Checked once per run (or per minute in the arranger) and only when a feature needs it.
    static func status() -> Status {
        if let c = cached { return c }
        let s: Status
        if exe == nil { s = .missing }
        else if run("/usr/bin/pgrep", ["-x", "BetterDisplay"], capture: true).status != 0 { s = .notRunning }
        else {
            let r = call(["get", "-proAvailable"], timeout: 3)
            s = r.ok ? .ready(pro: r.out == "on" ? true : r.out == "off" ? false : nil) : .unresponsive
        }
        cached = s
        return s
    }

    static var ready: Bool { if case .ready = status() { return true }; return false }

    static var reason: String {
        switch status() {
        case .missing: return "BetterDisplay isn't installed (looked in ~/T1VApps and /Applications)"
        case .notRunning: return "BetterDisplay is installed but not running"
        case .unresponsive: return "BetterDisplay is running but not answering"
        case .ready(let pro): return "BetterDisplay \(version ?? "") is running" + (pro == true ? " (Pro)" : pro == false ? " (no Pro license — not needed for this)" : "")
        }
    }

    static var version: String? {
        guard let e = exe else { return nil }
        let plist = URL(fileURLWithPath: e).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        return (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String)
    }

    static func require() throws {
        guard ready else { throw Fail(reason + ". Hidden refresh rates and color modes need BetterDisplay; everything else in dispctl still works.") }
    }

    /// BetterDisplay prints "Failed." on errors, and sometimes succeeds silently with bad values,
    /// so every change is validated against its own list first and read back afterwards.
    static func call(_ args: [String], timeout: Double = 4) -> (ok: Bool, out: String) {
        guard let e = exe else { return (false, "") }
        let r = runCapture(e, args, timeout: timeout)
        let out = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        let bad = r.timedOut || r.status != 0 || out.hasPrefix("Failed") || out.lowercased().contains("timed out")
        if r.timedOut { cached = .unresponsive }
        return (!bad, out)
    }

    static func get(_ d: Display, _ f: String) -> String? {
        guard ready, !d.uuid.isEmpty else { return nil }
        let r = call(["get", "-UUID=\(d.uuid)", "-\(f)"])
        return r.ok && !r.out.isEmpty ? r.out : nil
    }

    static func set(_ d: Display, _ f: String, _ v: String) throws {
        try require()
        let r = call(["set", "-UUID=\(d.uuid)", "-\(f)=\(v)"], timeout: 10)
        guard r.ok else { throw Fail("BetterDisplay refused to set \(f) on \(d.name)" + (r.out.isEmpty ? "" : ": \(r.out)")) }
    }

    struct ConnMode: Equatable { let id: String; let text: String }

    static func parseConn(_ line: String) -> ConnMode? {
        guard let r = line.range(of: " - ") else { return nil }
        let id = String(line[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }
        return ConnMode(id: id, text: String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces))
    }

    static func connModes(_ d: Display) -> [ConnMode] {
        (get(d, "connectionModeList") ?? "").split(separator: "\n").compactMap { parseConn(String($0)) }
    }
    static func currentConn(_ d: Display) -> ConnMode? { get(d, "connectionMode").flatMap { parseConn($0) } }

    static func rates(_ d: Display) -> [Double] {
        (get(d, "refreshRateList") ?? "").split(separator: "\n").compactMap { Double($0.lowercased().replacingOccurrences(of: "hz", with: "").trimmingCharacters(in: .whitespaces)) }
    }
}

/// Short form of BetterDisplay's connection-mode text, e.g. "8bit SDR YCbCr 4:4:4 Limited".
func connShort(_ text: String) -> String {
    var t = text
    if let r = t.range(of: " (") { t = String(t[..<r.lowerBound]) }
    let words = t.split(separator: " ").map(String.init)
    let keep = words.drop { !$0.hasSuffix("bit") }
    return (keep.isEmpty ? words : Array(keep)).filter { $0 != "SRGB" }.joined(separator: " ")
}

// MARK: - Refresh rate and color mode changes

struct RateOptions { let via: String; let rates: [Double]; let current: Double? }

func rateOptions(_ d: Display) -> RateOptions {
    let actual = activeTiming(d, fresh: true)?.refresh ?? d.mode?.hz
    if BD.ready, !d.isBuiltin {
        let r = BD.rates(d)
        if !r.isEmpty { return RateOptions(via: "BetterDisplay", rates: r.sorted(by: >), current: actual) }
    }
    var r: [Double] = []
    if let m = d.mode {
        for x in availableModes(d.id) where x.w == m.w && x.h == m.h && x.pw == m.pw && x.ph == m.ph && !r.contains(x.hz) { r.append(x.hz) }
    }
    return RateOptions(via: "macOS", rates: r.sorted(by: >), current: actual)
}

/// Set a refresh rate, then read back what the display engine actually runs.
func applyRate(_ ds: [Display], _ d: Display, _ hz: Double, via: String) throws -> String {
    if via == "BetterDisplay" {
        try BD.set(d, "refreshRate", (hz == hz.rounded() ? "\(Int(hz))" : String(format: "%.2f", hz)) + "Hz")
    } else {
        guard let cm = d.mode, let m = availableModes(d.id).first(where: { $0.w == cm.w && $0.h == cm.h && $0.pw == cm.pw && $0.ph == cm.ph && abs($0.hz - hz) < 0.01 })
        else { throw Fail("\(hzString(hz)) isn't offered by macOS for this display") }
        let plan = resolutionChange(ds, d, m)
        try commit(ds, origins: plan.origins, modes: [d.id: m.ref], main: plan.main)
    }
    var now: Double? = nil
    for _ in 0..<8 {   // the link retrains; give it up to ~4 s
        usleep(500_000)
        now = activeTiming(d, fresh: true)?.refresh ?? (try? readDisplays())?.first { $0.id == d.id }?.mode?.hz
        if let n = now, abs(n - hz) < 0.01 { break }
    }
    invalidateTimingCache()
    guard let n = now else { return "Asked for \(hzString(hz)) on \(d.name) (couldn't read it back)" }
    if abs(n - hz) >= 0.01 {
        throw Fail("Asked for \(hzString(hz)) on \(d.name), but it's running at " + String(format: "%.3f Hz", n)
                   + " — the display, an adapter, or a BetterDisplay protect setting didn't accept it")
    }
    return "\(d.name) is running at " + String(format: "%.3f Hz", n)
}

/// Set a color (connection) mode through BetterDisplay, then read it back.
func applyColor(_ d: Display, _ m: BD.ConnMode) throws -> String {
    try BD.set(d, "connectionMode", m.id)
    var now: BD.ConnMode? = nil
    for _ in 0..<8 {
        usleep(500_000)
        now = BD.currentConn(d)
        if now == m || now?.text == m.text { break }
    }
    invalidateTimingCache()
    guard let n = now else { return "Asked for \(connShort(m.text)) on \(d.name) (couldn't read it back)" }
    if n.id != m.id && n.text != m.text {
        throw Fail("Asked for \(connShort(m.text)) on \(d.name), but it's running \(connShort(n.text))"
                   + " — the display, an adapter, or a BetterDisplay protect setting didn't accept it")
    }
    return "\(d.name) is now \(connShort(n.text))"
}

/// Pick a connection mode by list number or by words ("rgb full", "ycbcr 444 10bit").
func chooseConn(_ modes: [BD.ConnMode], _ words: [String]) throws -> BD.ConnMode {
    if words.count == 1, let n = Int(words[0]) {
        guard modes.indices.contains(n - 1) else { throw Fail("pick 1–\(modes.count) (see: dispctl color <display>)") }
        return modes[n - 1]
    }
    let norm: [String: String] = ["444": "4:4:4", "422": "4:2:2", "420": "4:2:0", "8": "8bit", "10": "10bit", "12": "12bit",
                                  "8-bit": "8bit", "10-bit": "10bit", "12-bit": "12bit", "ycc": "ycbcr", "yuv": "ycbcr"]
    let want = words.map { norm[$0.lowercased()] ?? $0.lowercased() }
    let hits = modes.filter { m in
        let have = m.text.lowercased().split(separator: " ").map(String.init)
        return want.allSatisfy { have.contains($0) }
    }
    if hits.count == 1 { return hits[0] }
    if hits.isEmpty { throw Fail("no color mode matches \"\(words.joined(separator: " "))\" (see: dispctl color <display>)") }
    throw Fail("\"\(words.joined(separator: " "))\" matches \(hits.count) modes — add more words or use its number")
}

// MARK: - Probe output

func probeLines(_ d: Display) -> [(String, String)] {
    var L: [(String, String)] = []
    if let m = d.mode { L.append(("macOS says", m.label + c("2", "   (CoreGraphics' nominal mode)"))) }
    if d.isBuiltin { L.append(("Connection", "built-in panel")); return L }
    let fbAll = framebuffers(maxAge: 0)
    let (fbNode, fbTwin) = framebuffer(d)
    guard let fb = fbNode else {
        L.append(("Connection", fbAll.isEmpty
            ? "macOS on this Mac doesn't publish link details (Apple Silicon only)"
            : "no physical link found — a virtual display (e.g. BetterDisplay) or one macOS doesn't describe"))
        return L
    }

    let t = activeTiming(d)
    if let t {
        var parts = ["\(t.w)x\(t.h)\(t.interlaced ? "i" : "") @ " + String(format: "%.3f Hz", t.refresh)]
        if let v = t.vic { parts.append("CEA VIC \(v)") }
        parts.append("\(Int(t.hTotal))x\(Int(t.vTotal)) total")
        parts.append(String(format: "%.3f MHz pixel clock", t.pixelClock / 1e6))
        L.append(("Timing", parts.joined(separator: " · ")))
        if t.fractional { L.append(("", c("33", "fractional rate (×1000/1001, the \"59.94\" family)"))) }
    } else {
        L.append(("Timing", "not published for this display"))
    }

    // Live color mode: only BetterDisplay can see it
    let live = BD.ready ? BD.currentConn(d) : nil
    if let live {
        L.append(("Live mode", connShort(live.text) + c("2", "   (from BetterDisplay)")))
    } else {
        L.append(("Live mode", c("2", "not available — " + BD.reason)))
    }
    if let t, let cms = t.element["ColorModes"] as? [[String: Any]], !cms.isEmpty {
        var seen: [String] = []
        for m in cms { let s = colorText(m); if !seen.contains(s) { seen.append(s) } }
        L.append(("Offered", c("2", "at this timing: " + seen.joined(separator: ", "))))
    }

    // Physical path
    let tr = dict(fb["Transport"])
    let up = tr["Upstream"] as? String, down = tr["Downstream"] as? String
    let (port, portTwin) = matchNode(registryNodes(["IOPortTransportStateDisplayPort"]), d) { n in
        (edidVendor(n["EDID"]), num(n["ProductID"]).map(Int.init), num(dict(n["Metadata"])["SerialNumber"]).map(Int.init))
    }
    if let p = port {
        let pType = (p["ParentPortTypeDescription"] as? String) ?? "?"
        let builtIn = (p["ParentPortBuiltIn"] as? Bool) == true
        let pNum = num(p["ParentPortNumber"]).map { " \(Int($0))" } ?? ""
        var place = (builtIn ? "Mac's built-in \(pType) port" : "\(pType) port") + pNum
        if (p["Tunneled"] as? Bool) == true { place += " (tunneled through Thunderbolt/USB4)" }
        L.append(("Port", place))
        var link = "DisplayPort " + ((p["LinkRateDescription"] as? String) ?? "?")
        if let lanes = num(p["LaneCount"]) { link += " × \(Int(lanes)) lane\(lanes == 1 ? "" : "s")" }
        if let down, down != (up ?? "") {
            let branch = ((p["BranchDeviceID"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
            link += " → \(up ?? "DP")-to-\(down) converter" + (branch.isEmpty ? "" : " (\(branch))") + " → \(down)"
        }
        L.append(("Link", link))
    } else if let up, let down {
        L.append(("Link", up == down ? up : "\(up) → \(down)"))
    }

    // HDMI side, estimated from the timing and (when known) the live color mode
    if down == "HDMI", let t, t.pixelClock > 0 {
        let lt = live?.text ?? ""
        let bpcs: [(String, Double)] = [("16bit", 16), ("12bit", 12), ("10bit", 10)]
        let bpc: Double = bpcs.first { lt.contains($0.0) }?.1 ?? 8
        let rate = lt.contains("4:2:0") ? t.pixelClock * bpc / 16 : lt.contains("4:2:2") ? t.pixelClock : t.pixelClock * bpc / 8
        let cls = rate > 600e6 ? "beyond HDMI 2.0 TMDS: needs HDMI 2.1 FRL or DSC"
            : rate > 340e6 ? "HDMI 2.0 TMDS with scrambling" : "HDMI 1.4-class TMDS"
        L.append(("HDMI signal", String(format: "≈ %.2f Gbps per TMDS channel", rate * 10 / 1e9) + " · \(cls)" + c("2", "   (estimated)")))
    }

    // HDCP: macOS only publishes capabilities, not per-display live status
    let hdcp = registryNodes(["AppleHDCPInterface"])
    let protos = Set(hdcp.flatMap { (dict($0["HDCPTXCapabilities"])["Protocols"] as? [NSNumber] ?? []).map(\.intValue) }).sorted()
    if !hdcp.isEmpty {
        let open = hdcp.contains { ($0["HDCPRole"] as? String) == "Transmitter" }
        let caps = protos.isEmpty ? "unknown" : protos.map { "\($0).x" }.joined(separator: " and ")
        L.append(("HDCP", "Mac can send HDCP \(caps)" + (open ? "; a transmitter session is open somewhere on this Mac" : "; no session open right now")))
        L.append(("", c("2", "macOS doesn't publish live per-display HDCP status")))
    }
    if fbTwin || portTwin { L.append(("Note", c("33", "another identical display is connected; details may belong to its twin"))) }
    return L
}

func probeText(_ d: Display) -> [String] {
    [c("1", "\(d.num)  \(d.name)")] + probeLines(d).map { "   " + c("1;36", pad($0.0, 12)) + $0.1 }
}

// MARK: - Identify (big numbers on every screen)

func identify(_ ds: [Display], seconds: Double) -> Int {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let mainH = CGDisplayBounds(CGMainDisplayID()).height
    var wins: [NSWindow] = []
    func label(_ s: String, _ size: CGFloat, _ bold: Bool, _ frame: NSRect) -> NSTextField {
        let t = NSTextField(labelWithString: s)
        t.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
        t.textColor = .white
        t.alignment = .center
        t.lineBreakMode = .byTruncatingTail
        t.frame = frame
        return t
    }
    for d in ds where !d.isMirror && !d.isAsleep {
        let b = d.bounds
        let W = min(560, b.width * 0.7), H = min(400, b.height * 0.7)
        // CoreGraphics is top-left/y-down; AppKit is bottom-left/y-up from the main display.
        let rect = NSRect(x: b.midX - W / 2, y: mainH - b.midY - H / 2, width: W, height: H)
        let win = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.level = .screenSaver
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        let v = NSView(frame: NSRect(x: 0, y: 0, width: W, height: H))
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor(white: 0, alpha: 0.8).cgColor
        v.layer?.cornerRadius = 32
        if d.isMain { v.layer?.borderWidth = 6; v.layer?.borderColor = NSColor.systemYellow.cgColor }
        let nums = ([d] + ds.filter { $0.mirrorOf == d.id }).map { "\($0.num)" }.joined(separator: "+")
        v.addSubview(label(nums, H * 0.42, true, NSRect(x: 0, y: H * 0.36, width: W, height: H * 0.56)))
        v.addSubview(label(d.name + (d.isMain ? "  ★ main" : ""), max(14, H * 0.075), true, NSRect(x: 12, y: H * 0.2, width: W - 24, height: H * 0.12)))
        v.addSubview(label((d.mode?.label ?? "") + "   at \(Int(b.minX)),\(Int(b.minY))", max(12, H * 0.055), false,
                           NSRect(x: 12, y: H * 0.07, width: W - 24, height: H * 0.1)))
        win.contentView = v
        win.orderFrontRegardless()
        wins.append(win)
    }
    if !wins.isEmpty { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
    for w in wins { w.orderOut(nil) }
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    return wins.count
}

// MARK: - Terminal

enum Key: Equatable { case none, eof, up, down, left, right, enter, esc, tab, backtab, backspace, pageUp, pageDown, ch(Character) }

var winchFlag: Int32 = 0

enum Term {
    static var saved = termios()
    static var active = false

    static func size() -> (rows: Int, cols: Int) {
        var w = winsize()
        if ioctl(STDOUT_FILENO, TIOCGWINSZ, &w) == 0, w.ws_col > 0, w.ws_row > 0 { return (Int(w.ws_row), Int(w.ws_col)) }
        return (24, 80)
    }

    static func write(_ s: String) { fputs(s, stdout); fflush(stdout) }

    static func enter() {
        tcgetattr(STDIN_FILENO, &saved)
        var raw = saved
        raw.c_lflag &= ~tcflag_t(ECHO | ICANON | ISIG | IEXTEN)
        raw.c_iflag &= ~tcflag_t(IXON | ICRNL | BRKINT | INPCK | ISTRIP)
        withUnsafeMutableBytes(of: &raw.c_cc) { p in p[Int(VMIN)] = 1; p[Int(VTIME)] = 0 }
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
        active = true
        signal(SIGWINCH) { _ in winchFlag = 1 }
        signal(SIGTERM) { _ in Term.leave(); exit(1) }
        signal(SIGHUP) { _ in Term.leave(); exit(1) }
        write("\u{1B}[?1049h\u{1B}[?25l")
    }

    static func leave() {
        guard active else { return }
        active = false
        write("\u{1B}[0m\u{1B}[?25h\u{1B}[?1049l")
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &saved)
    }

    static func readBytes() -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: 64)
        let n = read(STDIN_FILENO, &buf, 64)
        if n == 0 { return nil }
        return n > 0 ? Array(buf[0..<n]) : []
    }

    /// Wait up to `timeout` ms (-1 = forever) for a key. Returns .none on timeout/signal.
    static func key(_ timeout: Int32) -> Key {
        var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, timeout) > 0 else { return .none }
        guard var b = readBytes() else { return .eof }
        if b.isEmpty { return .none }
        if b == [0x1B] {
            var p2 = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            if poll(&p2, 1, 40) > 0, let more = readBytes() { b += more }
        }
        if b.count >= 3, b[0] == 0x1B, b[1] == 0x5B || b[1] == 0x4F {
            switch b[2] {
            case 0x41: return .up
            case 0x42: return .down
            case 0x43: return .right
            case 0x44: return .left
            case 0x5A: return .backtab
            case 0x35: return .pageUp
            case 0x36: return .pageDown
            default: return .none
            }
        }
        switch b[0] {
        case 0x1B: return .esc
        case 13, 10: return .enter
        case 9: return .tab
        case 127, 8: return .backspace
        default: return String(decoding: b, as: UTF8.self).first.map { .ch($0) } ?? .none
        }
    }
}

// MARK: - Interactive UI

final class TUI {
    var ds: [Display] = []
    var sel: DID = 0
    var msg = ""
    var msgStyle = "32"
    var lastSig = ""

    var cur: Display { ds.first { $0.id == sel } ?? ds[0] }
    var layoutCur: Display { let id = cur.layoutID; return ds.first { $0.id == id } ?? cur }

    func signature(_ l: [Display]) -> String { l.map { "\($0.id)@\($0.bounds)\($0.mode?.label ?? "")\($0.isMain)" }.joined(separator: "|") }

    @discardableResult func refresh() -> Bool {
        guard let n = try? readDisplays() else { return false }
        ds = n
        if !ds.contains(where: { $0.id == sel }) { sel = mainID(ds) }
        let s = signature(ds)
        defer { lastSig = s }
        return s != lastSig
    }

    func say(_ s: String, _ style: String = "32") { msg = s; msgStyle = style }

    func run() throws {
        ds = try readDisplays()
        lastSig = signature(ds)
        sel = mainID(ds)
        Term.enter()
        defer { Term.leave() }
        draw()
        while true {
            let k = Term.key(1000)
            switch k {
            case .none:
                if refresh() || winchFlag != 0 { winchFlag = 0; draw() }
                continue
            case .eof, .ch("q"), .ch("Q"), .ch("\u{03}"), .ch("\u{04}"): return
            default: break
            }
            msg = ""
            do { try handle(k) }
            catch let n as Notice { say(n.description, "33") }
            catch { say("\(error)", "31") }
            refresh()
            draw()
        }
    }

    func handle(_ k: Key) throws {
        switch k {
        case .left, .ch("h"): try nudgeH(-1)
        case .right, .ch("l"): try nudgeH(1)
        case .up, .ch("k"): try nudgeV(up: true)
        case .down, .ch("j"): try nudgeV(up: false)
        case .tab: cycle(1)
        case .backtab: cycle(-1)
        case .ch(let ch) where ch.isNumber:
            if let n = ch.wholeNumberValue, let d = ds.first(where: { $0.num == n }) { sel = d.id }
        case .enter, .ch("m"): try makeMain()
        case .ch("r"): try pickResolution()
        case .ch("a"): try lineUp()
        case .ch("i"): identifyNow()
        case .ch("u"): try undoNow()
        case .ch("s"): try saveNow()
        case .ch("o"): try openNow()
        case .ch("p"): showProbe()
        case .ch("f"): try pickRefresh()
        case .ch("c"): try pickColor()
        case .ch("?"): showHelp()
        default: break
        }
    }

    func cycle(_ dir: Int) {
        guard let i = ds.firstIndex(where: { $0.id == sel }) else { return }
        sel = ds[(i + dir + ds.count) % ds.count].id
    }

    func apply(_ origins: [DID: CGPoint], modes: [DID: CGDisplayMode] = [:], main: DID, _ what: String) throws {
        if modes.isEmpty && sameLayout(ds, origins, main: main) { throw Notice("nothing to change") }
        try commit(ds, origins: origins, modes: modes, main: main)
        usleep(150_000)
        say(what)
    }

    func nudgeH(_ dir: Int) throws {
        let d = layoutCur
        var a = Arrangement(ds)
        guard a.nudgeH(d.id, dir) else { throw Notice("\(d.name) is already at the \(dir < 0 ? "left" : "right") end") }
        try apply(a.realize(), main: a.main, "Moved \(d.name) \(dir < 0 ? "left" : "right")")
    }

    func nudgeV(up: Bool) throws {
        let d = layoutCur
        guard ds.filter({ !$0.isMirror }).count > 1 else { throw Notice("only one display") }
        var a = Arrangement(ds)
        guard a.nudgeV(d.id, up: up) else { throw Notice("\(d.name) is already \(up ? "on top" : "at the bottom")") }
        try apply(a.realize(), main: a.main, "Moved \(d.name) \(up ? "up" : "down")")
    }

    func makeMain() throws {
        let d = layoutCur
        if d.isMain { throw Notice("\(d.name) is already the main display") }
        try apply(mainOrigins(ds, d), main: d.id, "\(d.name) is now the main display (menu bar + Dock)")
    }

    func lineUp() throws {
        let a = rowLayout(ds)
        try apply(a.realize(), main: a.main, "Lined everything up in one row")
    }

    func pickResolution() throws {
        let d = cur
        let ms = simpleModes(d.id, current: d.mode)
        guard !ms.isEmpty else { throw Fail("\(d.name) doesn't report any resolutions") }
        let start = d.mode.flatMap { m in ms.firstIndex { $0.same(m) } ?? ms.firstIndex { $0.w == m.w && $0.h == m.h && $0.hidpi == m.hidpi } } ?? 0
        let items = ms.map { m -> String in
            let isCur = d.mode.map { m.same($0) } ?? false
            return m.row + (isCur ? c("33", "  ← current") : "")
        }
        guard let i = pick("Resolution for \(d.num) \(d.name)", items, start: start) else { return }
        let m = ms[i]
        if let cm = d.mode, cm.same(m) { throw Notice("\(d.name) is already \(m.label)") }
        let plan = resolutionChange(ds, d, m)
        try commit(ds, origins: plan.origins, modes: [d.id: m.ref], main: plan.main)
        usleep(300_000)
        refresh()
        if confirmKeep(15, "Keep \(m.label) on \(d.name)?") {
            say("\(d.name) is now \(m.label)")
        } else {
            _ = try undoLast()
            usleep(300_000)
            say("Put \(d.name) back to \(d.mode?.label ?? "its old resolution")", "33")
        }
    }

    func identifyNow() {
        say("Showing numbers on the displays…", "36")
        draw()
        let n = identify(ds, seconds: 2.5)
        if n == 0 { say("Couldn't draw on the displays from this session", "33") } else { msg = "" }
    }

    func undoNow() throws {
        let notes = try undoLast()
        usleep(150_000)
        say("Undid the last change" + (notes.isEmpty ? "" : " — " + notes.joined(separator: "; ")))
    }

    func saveNow() throws {
        guard let name = prompt("Save this layout as:", initial: "") , !name.isEmpty else { return }
        try saveLayout(name, ds)
        say("Saved layout \"\(name)\"")
    }

    func openNow() throws {
        let all = savedLayouts()
        guard !all.isEmpty else { throw Notice("no saved layouts yet — press s to save one") }
        let df = DateFormatter()
        df.dateStyle = .short; df.timeStyle = .short
        let items = all.map { pad($0.name, 20) + c("2", "  \(df.string(from: $0.snap.date))   " + $0.snap.displays.map(\.name).joined(separator: ", ")) }
        guard let i = pick("Open saved layout", items, start: 0) else { return }
        let plan = restorePlan(all[i].snap, ds)
        try commit(ds, origins: plan.origins, modes: plan.modes, main: plan.main)
        usleep(200_000)
        say("Opened \"\(all[i].name)\"" + (plan.notes.isEmpty ? "" : " — " + plan.notes.joined(separator: "; ")))
    }

    func showProbe() {
        BD.cached = nil
        say("Probing \(cur.name)…", "36"); draw(); msg = ""
        draw(bottom: probeText(cur) + ["", c("2", " Press any key")])
        _ = Term.key(-1)
    }

    func pickRefresh() throws {
        BD.cached = nil
        let d = cur
        let o = rateOptions(d)
        guard !o.rates.isEmpty else { throw Fail("no refresh rates reported for \(d.name)") }
        let ci = o.current.flatMap { cur in o.rates.firstIndex { abs($0 - cur) < 0.01 } }
        let items = o.rates.enumerated().map { pad(hzString($0.element), 10) + ($0.offset == ci ? c("33", "← current") : "") }
        let note = o.via == "BetterDisplay" ? "" : "   (\(BD.reason): only the rates macOS lists)"
        guard let i = pick("Refresh rate for \(d.num) \(d.name)" + c("2", "   via \(o.via)" + note), items, start: ci ?? 0) else { return }
        let hz = o.rates[i]
        if i == ci { throw Notice("\(d.name) is already at \(hzString(hz))") }
        say("Switching \(d.name) to \(hzString(hz))…", "36"); draw()
        let done = try applyRate(ds, d, hz, via: o.via)
        refresh()
        if confirmKeep(15, "Keep \(hzString(hz)) on \(d.name)?") { say(done); return }
        if o.via == "macOS" { _ = try undoLast() }
        else if let old = o.current, let back = o.rates.min(by: { abs($0 - old) < abs($1 - old) }) { _ = try applyRate(ds, d, back, via: o.via) }
        say("Put \(d.name) back to \(o.current.map(hzString) ?? "its old rate")", "33")
    }

    func pickColor() throws {
        BD.cached = nil
        let d = cur
        try BD.require()
        let ms = BD.connModes(d)
        guard !ms.isEmpty else { throw Fail("BetterDisplay lists no color modes for \(d.name) (only displays connected directly to the Mac)") }
        let old = BD.currentConn(d)
        let ci = old.flatMap { o in ms.firstIndex { $0.id == o.id || $0.text == o.text } }
        let items = ms.enumerated().map { pad(connShort($0.element.text), 34) + ($0.offset == ci ? c("33", "← current") : "") }
        guard let i = pick("Color mode for \(d.num) \(d.name)" + c("2", "   via BetterDisplay"), items, start: ci ?? 0) else { return }
        if i == ci { throw Notice("\(d.name) is already \(connShort(ms[i].text))") }
        say("Switching \(d.name) to \(connShort(ms[i].text))…", "36"); draw()
        let done = try applyColor(d, ms[i])
        refresh()
        if confirmKeep(15, "Keep \(connShort(ms[i].text)) on \(d.name)?") { say(done); return }
        if let old { _ = try applyColor(d, old) }
        say("Put \(d.name) back to \(old.map { connShort($0.text) } ?? "its old mode")", "33")
    }

    func showHelp() {
        func k(_ s: String) -> String { c("1;36", pad(s, 9)) }
        draw(bottom: [
            c("1", " Moving"),
            "  \(k("← →"))swap the selected display with its neighbour in the row",
            "  \(k("↑ ↓"))put it above / below its neighbour (press the other way to bring it back)",
            "  \(k("m Enter"))make it the main display (menu bar + Dock)",
            "  \(k("a"))line every display up in one row, top-aligned, no gaps",
            c("1", " Other"),
            "  \(k("r"))change resolution (reverts by itself after 15s unless you keep it)",
            "  \(k("u"))undo the last change (press again to go further back)",
            "  \(k("i"))flash each display's number on the screens",
            "  \(k("p"))probe the connection: exact refresh, pixel clock, color mode, link, HDCP",
            "  \(k("f"))refresh rate (59.94 etc. through BetterDisplay); reverts after 15s unless kept",
            "  \(k("c"))color mode: RGB/YCbCr, 4:4:4/4:2:0, bit depth, range (needs BetterDisplay)",
            "  \(k("s / o"))save / open a named layout",
            "  \(k("Tab 1-9"))pick a display   \(c("1;36", "h j k l")) work like the arrows",
            "",
            c("2", " From your own Mac:  dispctl remote user@host   runs this on that Mac over SSH."),
            c("2", " Press any key"),
        ])
        _ = Term.key(-1)
    }

    // modal helpers

    func mapHeight(_ rows: Int) -> Int { max(4, min(18, rows - 9 - ds.count)) }

    func pick(_ title: String, _ items: [String], start: Int) -> Int? {
        var i = max(0, min(start, items.count - 1)), top = 0
        while true {
            let rows = Term.size().rows
            let avail = max(3, rows - mapHeight(rows) - 8)
            if i < top { top = i }
            if i >= top + avail { top = i - avail + 1 }
            var lines = [c("1", " " + title)]
            for j in top..<min(items.count, top + avail) {
                lines.append(j == i ? c("1;36", " ▸ ") + c("7", " " + items[j] + " ") : "    " + items[j])
            }
            lines.append(items.count > avail ? c("2", "    \(top + 1)–\(min(items.count, top + avail)) of \(items.count)") : "")
            lines.append(c("2", " ↑↓ choose   Enter select   Esc cancel"))
            draw(bottom: lines)
            switch Term.key(-1) {
            case .up, .ch("k"): i = max(0, i - 1)
            case .down, .ch("j"): i = min(items.count - 1, i + 1)
            case .pageUp: i = max(0, i - avail)
            case .pageDown: i = min(items.count - 1, i + avail)
            case .enter: return i
            case .esc, .ch("q"), .eof, .ch("\u{03}"): return nil
            default: break
            }
        }
    }

    func prompt(_ label: String, initial: String) -> String? {
        var text = initial
        while true {
            draw(bottom: [c("1", " " + label), "  > " + text + c("7", " "), "", c("2", " Enter save   Esc cancel")])
            switch Term.key(-1) {
            case .enter: return text.trimmingCharacters(in: .whitespaces)
            case .esc, .eof, .ch("\u{03}"): return nil
            case .backspace: if !text.isEmpty { text.removeLast() }
            case .ch(let ch): if text.count < 40, !ch.isNewline { text.append(ch) }
            default: break
            }
        }
    }

    func confirmKeep(_ secs: Int, _ question: String) -> Bool {
        let deadline = Date().addingTimeInterval(Double(secs))
        while true {
            let left = Int(deadline.timeIntervalSinceNow.rounded(.up))
            if left <= 0 { return false }
            refresh()
            draw(bottom: [c("1;33", " \(question)"), "", "  Reverting in \(c("1", "\(left)"))s…", "",
                          c("2", " y / Enter  keep      n / Esc  revert now")])
            switch Term.key(250) {
            case .enter, .ch("y"), .ch("Y"): return true
            case .esc, .ch("n"), .ch("N"), .eof: return false
            default: continue
            }
        }
    }

    func draw(bottom: [String]? = nil) {
        let (rows, cols) = Term.size()
        var L: [String] = []
        L.append(c("1", " dispctl") + c("2", "  ·  \(hostName())  ·  \(ds.count) display\(ds.count == 1 ? "" : "s")"
                                           + "  ·  ? help  ·  q quit"))
        L.append("")
        for line in mapLines(ds, sel: sel, width: cols - 4, height: mapHeight(rows)) { L.append("  " + line) }
        L.append("")
        if let b = bottom { L += b } else {
            L += tableLines(ds, sel: sel)
            L.append("")
            L.append(msg.isEmpty ? "" : " " + c(msgStyle, msg))
            func k(_ s: String) -> String { c("1;36", s) }
            L.append(" \(k("←→")) move  \(k("↑↓")) above/below  \(k("m")) main  \(k("r")) resolution  \(k("f")) refresh  \(k("c")) color")
            L.append(" \(k("Tab")) pick  \(k("a")) line up  \(k("u")) undo  \(k("p")) probe  \(k("i")) identify  \(k("s"))/\(k("o")) save/load  \(k("?")) help  \(k("q")) quit")
        }
        var out = "\u{1B}[H"
        for (n, l) in L.prefix(rows).enumerated() { out += (n > 0 ? "\r\n" : "") + fit(l, cols) + "\u{1B}[K" }
        out += "\u{1B}[J"
        Term.write(out)
    }
}

// MARK: - Remote (copy self over SSH and run there)

func selfPath() -> String {
    var size: UInt32 = 4096
    var buf = [CChar](repeating: 0, count: Int(size))
    _NSGetExecutablePath(&buf, &size)
    if let r = realpath(buf, nil) { defer { free(r) }; return String(cString: r) }
    return String(cString: buf)
}

func shellQuote(_ s: String) -> String {
    if !s.isEmpty && s.allSatisfy({ $0.isLetter || $0.isNumber || "-_./:=@,+".contains($0) }) { return s }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// Run a program and wait for it, optionally capturing stdout. Uses posix_spawn rather than
/// Foundation's Process: Process puts the child in its own process group, and then ssh gets
/// suspended (SIGTTIN) the moment it tries to read a password from the terminal.
@discardableResult
func run(_ exe: String, _ args: [String], capture: Bool = false) -> (status: Int32, out: String) {
    var fds: [Int32] = [-1, -1]
    if capture && pipe(&fds) != 0 { return (127, "") }
    var fa: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&fa)
    defer { posix_spawn_file_actions_destroy(&fa) }
    if capture {
        posix_spawn_file_actions_adddup2(&fa, fds[1], STDOUT_FILENO)
        posix_spawn_file_actions_addclose(&fa, fds[0])
        posix_spawn_file_actions_addclose(&fa, fds[1])
    }
    let argv = ([exe] + args).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, exe, &fa, nil, argv, environ)
    if capture { close(fds[1]) }
    guard rc == 0 else { if capture { close(fds[0]) }; return (127, "") }
    var data = Data()
    if capture {
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fds[0], &buf, buf.count)
            if n > 0 { data.append(contentsOf: buf[0..<n]) } else if n < 0 && errno == EINTR { continue } else { break }
        }
        close(fds[0])
    }
    var st: Int32 = 0
    while waitpid(pid, &st, 0) == -1 && errno == EINTR {}
    let code = (st & 0x7f) == 0 ? (st >> 8) & 0xff : 128 + (st & 0x7f)
    return (code, String(decoding: data, as: UTF8.self))
}

func remote(host: String, args: [String], asUser: Bool, pushOnly: Bool) throws -> Int32 {
    let me = selfPath()
    let local = SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: me))).map { String(format: "%02x", $0) }.joined()
    ensureDir(dataDir)
    // One SSH connection, reused for every step, so you type the password at most once.
    // No SSH key? ssh asks for the password on the first connection; the rest reuse it.
    // DISPCTL_SSH_OPTS adds extra `-o Option=value` settings (passed to both ssh and scp).
    let extra = (ProcessInfo.processInfo.environment["DISPCTL_SSH_OPTS"] ?? "").split(separator: " ").map(String.init)
    let mux = extra + ["-o", "ControlMaster=auto", "-o", "ControlPath=\(dataDir.path)/ssh-%C", "-o", "ControlPersist=60"]
    if isatty(STDERR_FILENO) != 0 { eprint(c("2", "Connecting to \(host)…")) }
    let check = run("/usr/bin/ssh", mux + [host, "mkdir -p ~/.dispctl && (shasum -a 256 ~/.dispctl/dispctl 2>/dev/null || true)"], capture: true)
    guard check.status == 0 else { throw Fail("couldn't connect to \(host) over SSH (exit \(check.status))") }
    var prep = ""
    if check.out.split(separator: " ").first.map(String.init) != local {
        eprint(c("2", "Copying dispctl to \(host):~/.dispctl/dispctl …"))
        guard run("/usr/bin/scp", ["-q"] + mux + [me, "\(host):.dispctl/dispctl.new"]).status == 0 else {
            throw Fail("copying to \(host) failed")
        }
        prep = "mv -f ~/.dispctl/dispctl.new ~/.dispctl/dispctl && chmod 755 ~/.dispctl/dispctl && "
    }
    if pushOnly {
        let r = run("/usr/bin/ssh", mux + [host, prep + "~/.dispctl/dispctl --version"])
        if r.status == 0 { print("Installed at \(host):~/.dispctl/dispctl") }
        return r.status
    }
    var cmd = "~/.dispctl/dispctl" + args.map { " " + shellQuote($0) }.joined()
    if asUser { cmd = "sudo launchctl asuser $(id -u) sudo -u $(id -un) " + cmd }
    var sshArgs = ["ssh"] + (isatty(STDIN_FILENO) != 0 ? ["-t"] : []) + ["-q"] + mux + [host, prep + cmd]
    // Hand the terminal straight to ssh.
    let cargs = sshArgs.map { strdup($0) } + [nil]
    execv("/usr/bin/ssh", cargs)
    sshArgs.removeAll()
    throw Fail("couldn't run ssh: \(String(cString: strerror(errno)))")
}

// MARK: - CLI

let usage = """
dispctl \(VERSION) — arrange, resize and re-main macOS displays (physical + BetterDisplay virtual)

  dispctl                          interactive arranger (arrow keys; ? for help)
  dispctl list [--json]            show the layout (displays are numbered left → right)
  dispctl main <d>                 make <d> the main display (menu bar + Dock)
  dispctl move <d> left|right      swap <d> with its neighbour in the row
  dispctl move <d> up|down         put <d> above/below its neighbour (or back into the row)
  dispctl move <d> left|right|above|below <other>
  dispctl move <d> <x> <y>         exact position in points (main's top-left is 0,0)
  dispctl order <d> <d> …          line displays up left → right in this order
  dispctl arrange                  one tidy row, top-aligned, no gaps (main stays main)
  dispctl rescue [<d>]             emergency reset: <d> becomes main and leftmost, everything
                                   else in a row to its right (default: built-in, else largest)
  dispctl res <d> [--all]          list resolutions for <d>
  dispctl res <d> <WxH>[@Hz]|<n>   set resolution   [--hidpi | --lodpi]
  dispctl identify [secs]          show each display's number on the screens
  dispctl info [<d>]               probe the connection: exact refresh, color mode, link, HDCP
  dispctl hz <d> [<rate>]          list / set refresh rate (59.94 & co. through BetterDisplay)
  dispctl color <d> [<n>|<words>]  list / set color mode, e.g. rgb full 8bit (needs BetterDisplay)
  dispctl undo                     undo the last change (repeat to go further back)
  dispctl save <name> | restore <name> | layouts
  dispctl remote <user@host> [cmd] copy dispctl to a Mac over SSH and run it there
  dispctl push <user@host>         just copy it there (to ~/.dispctl/dispctl)

<d> = a number from `dispctl list`, part of a name ("vc1", "samsung"), main, builtin, or id:<n>

Options:
  -n, --dry-run          show the result without changing anything
  --confirm[=secs]       revert automatically unless you confirm (default 15s)
  --asuser               (remote) run through `launchctl asuser` if SSH can't see the displays
"""

struct Opts {
    var dryRun = false, json = false, asUser = false, all = false
    var hidpi: Bool? = nil
    var confirm: Int? = nil
}

func askKeep(_ secs: Int) -> Bool {
    guard isatty(STDIN_FILENO) != 0 else { return true }
    print(c("1;33", "Keep this? Type y + Enter within \(secs)s, otherwise it reverts: "), terminator: "")
    fflush(stdout)
    var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    let deadline = Date().addingTimeInterval(Double(secs))
    while true {
        let ms = Int32(max(0, deadline.timeIntervalSinceNow * 1000))
        if ms <= 0 { print(); return false }
        let r = poll(&pfd, 1, ms)
        if r > 0 { return (readLine() ?? "").lowercased().hasPrefix("y") }
        if r == 0 { print(); return false }
    }
}

func change(_ ds: [Display], _ origins: [DID: CGPoint], modes: [DID: CGDisplayMode] = [:], main: DID,
            sizes: [DID: CGSize] = [:], _ o: Opts, _ what: String) throws {
    if modes.isEmpty && sameLayout(ds, origins, main: main) { throw Notice("nothing to change") }
    if o.dryRun {
        print(c("33", "Dry run (nothing changed): ") + what)
        printLayout(preview(ds, origins, main: main, sizes: sizes, modes: modes))
        return
    }
    try commit(ds, origins: origins, modes: modes, main: main)
    usleep(250_000)
    print(c("32", what))
    printLayout(try readDisplays())
    if let secs = o.confirm, !askKeep(secs) {
        let notes = try undoLast()
        usleep(250_000)
        print(c("33", "Reverted.") + (notes.isEmpty ? "" : " " + notes.joined(separator: "; ")))
        printLayout(try readDisplays())
    }
}

func cliMain() -> Int32 {
    var raw = Array(CommandLine.arguments.dropFirst())
    var o = Opts()

    // remote/push pass everything after the host straight through
    if let first = raw.first, first == "remote" || first == "push" {
        raw.removeFirst()
        if let i = raw.firstIndex(of: "--asuser") { raw.remove(at: i); o.asUser = true }
        guard let host = raw.first else { eprint("usage: dispctl \(first) <user@host> [command]"); return 2 }
        do { return try remote(host: host, args: Array(raw.dropFirst()), asUser: o.asUser, pushOnly: first == "push") }
        catch { eprint(c("31", "\(error)")); return 1 }
    }

    var pos: [String] = []
    for a in raw {
        switch a {
        case "-n", "--dry-run": o.dryRun = true
        case "--json": o.json = true
        case "--all": o.all = true
        case "--hidpi": o.hidpi = true
        case "--lodpi", "--no-hidpi": o.hidpi = false
        case "--confirm": o.confirm = 15
        case "--no-color": colorOn = false
        case "-h", "--help", "help": print(usage); return 0
        case "-v", "--version", "version": print("dispctl \(VERSION)"); return 0
        default:
            if a.hasPrefix("--confirm="), let n = Int(a.dropFirst(10)) { o.confirm = n }
            else if a.hasPrefix("--") { eprint("unknown option \(a)\n\n\(usage)"); return 2 }
            else { pos.append(a) }
        }
    }

    let cmd = pos.first?.lowercased() ?? ((isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0) ? "ui" : "list")
    let args = Array(pos.dropFirst())
    func need(_ n: Int, _ u: String) throws { if args.count < n { throw Fail("usage: dispctl \(u)") } }

    do {
        switch cmd {
        case "ui":
            try TUI().run()

        case "list", "ls", "l":
            let ds = try readDisplays()
            if o.json {
                let arr: [[String: Any]] = ds.map { d in
                    var j: [String: Any] = ["num": d.num, "id": d.id, "name": d.name, "uuid": d.uuid, "main": d.isMain,
                                            "builtin": d.isBuiltin, "asleep": d.isAsleep,
                                            "x": Int(d.bounds.minX), "y": Int(d.bounds.minY),
                                            "width": Int(d.bounds.width), "height": Int(d.bounds.height)]
                    if d.isMirror { j["mirrorOf"] = d.mirrorOf }
                    if let hz = d.exactHz ?? d.mode?.hz { j["refreshHz"] = (hz * 1000).rounded() / 1000 }
                    if let m = d.mode { j["mode"] = ["width": m.w, "height": m.h, "pixelWidth": m.pw, "pixelHeight": m.ph, "hz": m.hz, "hidpi": m.hidpi] }
                    return j
                }
                let data = try JSONSerialization.data(withJSONObject: arr, options: [.prettyPrinted, .sortedKeys])
                print(String(decoding: data, as: UTF8.self))
            } else { printLayout(ds) }

        case "main":
            try need(1, "main <display>")
            let ds = try readDisplays()
            let t = try resolve(args[0], ds)
            let d = ds.first { $0.id == t.layoutID } ?? t
            if d.isMain { throw Notice("\(d.name) is already the main display") }
            try change(ds, mainOrigins(ds, d), main: d.id, o, "\(d.name) is now the main display")

        case "move", "mv":
            try need(2, "move <display> left|right|up|down [<other>]  or  move <display> <x> <y>")
            let ds = try readDisplays()
            let d = try resolve(args[0], ds)
            let id = d.layoutID
            if args.count == 3, let x = Double(args[1]), let y = Double(args[2]) {
                var origins = currentOrigins(ds)
                origins[id] = CGPoint(x: x, y: y)
                try change(ds, origins, main: mainID(ds), o, "Moved \(d.name) to \(Int(x)),\(Int(y))")
                break
            }
            let dir = args[1].lowercased()
            let rest = args.dropFirst(2).filter { $0.lowercased() != "of" }
            var a = Arrangement(ds)
            if let other = rest.first {
                let anchor = try resolve(other, ds)
                let rel: Rel
                switch dir {
                case "left", "left-of": rel = .left
                case "right", "right-of": rel = .right
                case "up", "above": rel = .above
                case "down", "below": rel = .below
                default: throw Fail("direction must be left, right, above or below")
                }
                try a.place(id, rel, of: anchor.layoutID)
                try change(ds, a.realize(), main: a.main, o, "Put \(d.name) \(dir) \(anchor.name)")
            } else {
                let ok: Bool
                switch dir {
                case "left": ok = a.nudgeH(id, -1)
                case "right": ok = a.nudgeH(id, 1)
                case "up", "above": ok = a.nudgeV(id, up: true)
                case "down", "below": ok = a.nudgeV(id, up: false)
                default: throw Fail("direction must be left, right, up or down")
                }
                guard ok else { throw Notice("\(d.name) can't go further \(dir)") }
                try change(ds, a.realize(), main: a.main, o, "Moved \(d.name) \(dir)")
            }

        case "order":
            try need(1, "order <display> <display> …")
            let ds = try readDisplays()
            var listed: [DID] = []
            for s in args {
                let id = try resolve(s, ds).layoutID
                if !listed.contains(id) { listed.append(id) }
            }
            let rest = ds.filter { !$0.isMirror && !listed.contains($0.id) }.map(\.id)
            let a = Arrangement(main: mainID(ds), row: listed + rest, sizes: sizes(ds))
            try change(ds, a.realize(), main: a.main, o, "Reordered displays")

        case "arrange", "tidy":
            let ds = try readDisplays()
            let a = rowLayout(ds)
            try change(ds, a.realize(), main: a.main, o, "Lined everything up in one row")

        case "rescue":
            let ds = try readDisplays()
            let t = try args.first.map { try resolve($0, ds) } ?? rescueTarget(ds)
            let target = ds.first { $0.id == t.layoutID } ?? t
            let a = rowLayout(ds, first: target.id, main: target.id)
            try change(ds, a.realize(), main: a.main, o, "\(target.name) is main and leftmost; everything else is in a row to its right")

        case "res", "resolution", "mode", "modes":
            try need(1, "res <display> [<WxH>[@Hz] | <n>] [--hidpi|--lodpi]")
            let ds = try readDisplays()
            let d = try resolve(args[0], ds)
            // numbered list = one entry per size (all refresh rates with --all); WxH@Hz searches every mode
            let ms = o.all ? availableModes(d.id) : simpleModes(d.id, current: d.mode)
            guard !ms.isEmpty else { throw Fail("\(d.name) doesn't report any resolutions") }
            guard args.count >= 2 else {
                print(c("1", "Resolutions for \(d.num) \(d.name)") + c("2", "  (set with: dispctl res \(d.num) <n> or <WxH>[@Hz]"
                    + (o.all ? ")" : "; --all shows every refresh rate)")))
                for (i, m) in ms.enumerated() {
                    let isCur = d.mode.map { m.same($0) } ?? false
                    print((isCur ? c("1;33", " ▸") : "  ") + pad("\(i + 1)", 4) + m.row + (isCur ? c("33", "  ← current") : ""))
                }
                break
            }
            let m = Int(args[1]) != nil ? try chooseMode(ms, spec: args[1], current: d.mode, hidpi: o.hidpi)
                                        : try chooseMode(availableModes(d.id), spec: args[1], current: d.mode, hidpi: o.hidpi)
            if let cm = d.mode, cm.same(m) { throw Notice("\(d.name) is already \(m.label)") }
            let plan = resolutionChange(ds, d, m)
            try change(ds, plan.origins, modes: [d.id: m.ref], main: plan.main, sizes: plan.sizes, o, "Set \(d.name) to \(m.label)")

        case "info", "probe":
            let ds = try readDisplays()
            let targets = try args.first.map { [try resolve($0, ds)] } ?? ds
            for (i, d) in targets.enumerated() {
                if i > 0 { print() }
                for l in probeText(d) { print(l) }
            }

        case "hz", "refresh", "rate":
            try need(1, "hz <display> [<rate>]")
            let ds = try readDisplays()
            let d = try resolve(args[0], ds)
            let ro = rateOptions(d)
            guard !ro.rates.isEmpty else { throw Fail("no refresh rates reported for \(d.name)") }
            guard args.count >= 2 else {
                print(c("1", "Refresh rates for \(d.num) \(d.name)") + c("2", "   via \(ro.via)"))
                if ro.via != "BetterDisplay" { print(c("2", "  \(BD.reason): hidden rates like 59.94 need BetterDisplay")) }
                for r in ro.rates {
                    let isCur = ro.current.map { abs($0 - r) < 0.01 } ?? false
                    print((isCur ? c("1;33", " ▸ ") : "   ") + pad(hzString(r), 10) + (isCur ? c("33", "← current") : ""))
                }
                if let cur = ro.current { print(c("2", "  running now: " + String(format: "%.3f Hz", cur))) }
                break
            }
            guard let want = Double(args[1].lowercased().replacingOccurrences(of: "hz", with: "")) else { throw Fail("rate should look like 60 or 59.94") }
            guard let hz = ro.rates.first(where: { abs($0 - want) < 0.01 }) else {
                throw Fail("\(hzString(want)) isn't available for \(d.name) via \(ro.via) (options: \(ro.rates.map(hzString).joined(separator: ", ")))")
            }
            if let cur = ro.current, abs(cur - hz) < 0.01 { throw Notice("\(d.name) is already at \(hzString(hz))") }
            if o.dryRun { print(c("33", "Dry run (nothing changed): ") + "would set \(d.name) to \(hzString(hz)) via \(ro.via)"); break }
            print(c("32", try applyRate(ds, d, hz, via: ro.via)))
            if let secs = o.confirm, !askKeep(secs) {
                if ro.via == "macOS" { _ = try undoLast() }
                else if let old = ro.current, let back = ro.rates.min(by: { abs($0 - old) < abs($1 - old) }) { _ = try applyRate(ds, d, back, via: ro.via) }
                print(c("33", "Reverted to \(ro.current.map(hzString) ?? "the old rate")."))
            }

        case "color", "colour":
            try need(1, "color <display> [<n> | <words…>]")
            let ds = try readDisplays()
            let d = try resolve(args[0], ds)
            try BD.require()
            let ms = BD.connModes(d)
            guard !ms.isEmpty else { throw Fail("BetterDisplay lists no color modes for \(d.name) (only displays connected directly to the Mac)") }
            let old = BD.currentConn(d)
            guard args.count >= 2 else {
                print(c("1", "Color modes for \(d.num) \(d.name)") + c("2", "   via BetterDisplay (set with: dispctl color \(d.num) <n> or words like: rgb full 8bit)"))
                for (i, m) in ms.enumerated() {
                    let isCur = old.map { $0.id == m.id || $0.text == m.text } ?? false
                    print((isCur ? c("1;33", " ▸") : "  ") + pad("\(i + 1)", 4) + pad(connShort(m.text), 34) + (isCur ? c("33", "← current") : ""))
                }
                break
            }
            let m = try chooseConn(ms, Array(args.dropFirst()))
            if let old, old.id == m.id || old.text == m.text { throw Notice("\(d.name) is already \(connShort(m.text))") }
            if o.dryRun { print(c("33", "Dry run (nothing changed): ") + "would set \(d.name) to \(connShort(m.text))"); break }
            print(c("32", try applyColor(d, m)))
            if let secs = o.confirm, !askKeep(secs), let old {
                _ = try applyColor(d, old)
                print(c("33", "Reverted to \(connShort(old.text))."))
            }

        case "identify", "id":
            let ds = try readDisplays()
            let secs = args.first.flatMap(Double.init) ?? 3
            printLayout(ds)
            if identify(ds, seconds: secs) == 0 { throw Fail("couldn't draw on the displays from this session") }

        case "undo":
            let notes = try undoLast()
            usleep(250_000)
            print(c("32", "Undid the last change.") + (notes.isEmpty ? "" : " " + notes.joined(separator: "; ")))
            printLayout(try readDisplays())

        case "save":
            try need(1, "save <name>")
            try saveLayout(args[0], try readDisplays())
            print(c("32", "Saved layout \"\(args[0])\"") + c("2", "  (\(layoutsDir.path))"))

        case "restore", "load", "open":
            try need(1, "restore <name>")
            let ds = try readDisplays()
            let plan = restorePlan(try loadLayout(args[0]), ds)
            for n in plan.notes { print(c("33", "note: ") + n) }
            try change(ds, plan.origins, modes: plan.modes, main: plan.main, o, "Restored \"\(args[0])\"")

        case "layouts":
            let all = savedLayouts()
            if all.isEmpty { print("No saved layouts yet. Save one with: dispctl save <name>") }
            let df = DateFormatter()
            df.dateStyle = .short; df.timeStyle = .short
            for l in all { print(pad(l.name, 20) + c("2", "  \(df.string(from: l.snap.date))   ") + l.snap.displays.map(\.name).joined(separator: ", ")) }

        default:
            eprint("unknown command \"\(cmd)\"\n\n\(usage)")
            return 2
        }
    } catch let n as Notice {
        print(c("33", n.description))
        return 0
    } catch {
        Term.leave()
        eprint(c("31", "\(error)"))
        return error is Fail && "\(error)" == noWindowServer.description ? 3 : 1
    }
    return 0
}

func chooseMode(_ ms: [Mode], spec: String, current: Mode?, hidpi: Bool?) throws -> Mode {
    if let n = Int(spec) {
        guard ms.indices.contains(n - 1) else { throw Fail("pick 1–\(ms.count) (see: dispctl res <display>)") }
        return ms[n - 1]
    }
    let parts = spec.lowercased().split(separator: "@")
    let wh = parts.first?.split(separator: "x") ?? []
    guard wh.count == 2, let w = Int(wh[0]), let h = Int(wh[1]) else { throw Fail("resolution should look like 1920x1080 or 1920x1080@60") }
    let hz = parts.count > 1 ? Double(parts[1].replacingOccurrences(of: "hz", with: "")) : nil
    var cands = ms.filter { $0.w == w && $0.h == h }
    guard !cands.isEmpty else { throw Fail("\(w)x\(h) isn't offered by this display (list them with: dispctl res <display>)") }
    if let want = hidpi {
        cands = cands.filter { $0.hidpi == want }
        guard !cands.isEmpty else { throw Fail("no \(want ? "HiDPI" : "non-HiDPI") \(w)x\(h) mode") }
    }
    if let hz {
        cands = cands.filter { abs($0.hz - hz) < 0.01 }
        guard !cands.isEmpty else { throw Fail("\(w)x\(h) isn't available at \(parts[1])Hz (list them with: dispctl res <display> --all)") }
    }
    let curHi = current?.hidpi ?? false
    cands.sort { a, b in
        if (a.hidpi == curHi) != (b.hidpi == curHi) { return a.hidpi == curHi }
        if (a.hz == current?.hz) != (b.hz == current?.hz) { return a.hz == current?.hz }
        return a.hz > b.hz
    }
    return cands[0]
}

exit(cliMain())
