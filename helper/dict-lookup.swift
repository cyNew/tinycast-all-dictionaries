// dict-lookup: looks a word up in every dictionary enabled in Dictionary.app
// and prints JSON:
//   [{ "dictionary": String,
//      "entries": [{ "headword", "summary", "markdown", "text" }] }]
//
// Usage: dict-lookup [--limit N] <word…>
//        dict-lookup --speak <en-US|en-GB|zh-CN|auto> <text…>   (reads it aloud, then exits)
//
// The entry XHTML is converted to Markdown directly from its structure (no
// WebKit), which keeps a lookup at roughly a tenth of a second.
import AVFoundation
import Foundation

// MARK: - Private DictionaryServices API (what Dictionary.app and Raycast use)

@_silgen_name("DCSGetActiveDictionaries") func DCSGetActiveDictionaries() -> Unmanaged<CFArray>?
@_silgen_name("DCSDictionaryGetName") func DCSDictionaryGetName(_ d: AnyObject) -> Unmanaged<CFString>?
@_silgen_name("DCSCopyRecordsForSearchString") func DCSCopyRecordsForSearchString(_ d: AnyObject, _ s: CFString, _ a: UnsafeRawPointer?, _ b: UnsafeRawPointer?) -> Unmanaged<CFArray>?
@_silgen_name("DCSRecordCopyData") func DCSRecordCopyData(_ r: AnyObject, _ version: Int) -> Unmanaged<CFString>?
@_silgen_name("DCSRecordGetHeadword") func DCSRecordGetHeadword(_ r: AnyObject) -> Unmanaged<CFString>?

// MARK: - Markdown model

struct Style: OptionSet, Hashable {
  let rawValue: Int
  static let bold = Style(rawValue: 1)
  static let italic = Style(rawValue: 2)
}

struct Run {
  var text: String
  var style: Style
  var isLabel: Bool  // part of a block's own header (sense number, part of speech…)
}

func escapeInline(_ s: String) -> String {
  var out = ""
  for ch in s {
    if "\\`*_[]<>".contains(ch) { out.append("\\") }
    out.append(ch)
  }
  return out
}

/// Merges neighbouring runs of the same style and writes inline Markdown.
func serialize(_ runs: [Run]) -> String {
  var merged: [Run] = []
  for r in runs {
    let t = r.text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    if t.isEmpty { continue }
    if var last = merged.last, last.style == r.style {
      last.text += t
      merged[merged.count - 1] = last
    } else {
      merged.append(Run(text: t, style: r.style, isLabel: r.isLabel))
    }
  }
  var out = ""
  for r in merged {
    let core = r.text.trimmingCharacters(in: .whitespaces)
    if core.isEmpty { out += " "; continue }
    let lead = r.text.hasPrefix(" ") ? " " : ""
    let trail = r.text.hasSuffix(" ") ? " " : ""
    var piece = escapeInline(core)
    if r.style.contains(.bold) && r.style.contains(.italic) { piece = "***\(piece)***" }
    else if r.style.contains(.bold) { piece = "**\(piece)**" }
    else if r.style.contains(.italic) { piece = "*\(piece)*" }
    out += lead + piece + trail
  }
  out = out.replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
    .replacingOccurrences(of: #" ([,;。，；])"#, with: "$1", options: .regularExpression)
  return out.trimmingCharacters(in: .whitespaces)
}

func plain(_ runs: [Run]) -> String {
  runs.map(\.text).joined()
    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    .trimmingCharacters(in: .whitespaces)
}

/// Keeps a line from being read as a block (heading, list, quote, table).
func guardBlockStart(_ s: String) -> String {
  guard let first = s.first else { return s }
  if "#>-+|".contains(first) { return "\\" + s }
  if first.isNumber, let r = s.range(of: #"^\d+[.)] "#, options: .regularExpression) {
    let digits = s[r].dropLast(2)
    return digits + "\\" + s[s.index(r.upperBound, offsetBy: -2)...]
  }
  return s
}

func trimTrailingPunctuation(_ s: String) -> String {
  var t = s
  while let last = t.last, " :;,|".contains(last) { t.removeLast() }
  return t
}

// MARK: - Entry renderer

final class EntryRenderer {
  // Hidden by the dictionaries' own stylesheet.
  static let hidden: Set<String> = [
    "construction", "cdf", "domClass", "semClass", "encClass", "morphSet", "meta",
    "syl_txt", "lbrk_txt", "hsb", "lineart",
  ]
  static let boldClasses: Set<String> = ["hw", "sn", "trans", "l", "x_xoh", "inf", "rf", "xrg"]
  static let italicClasses: Set<String> = [
    "ex", "gg", "lbl", "gr", "sy", "cnt", "ind", "lev", "reg", "ty_pinyin", "ff", "sj", "lg", "dg",
  ]

  private final class Line {
    var prefix: String
    var runs: [Run] = []
    var inlineExamples: [[Run]] = []
    var blockExamples: [[Run]] = []
    init(prefix: String) { self.prefix = prefix }
    var isHeaderOnly: Bool { !runs.isEmpty && runs.allSatisfy { $0.isLabel || $0.text.trimmingCharacters(in: .whitespaces).isEmpty } }
  }

  private var blocks: [String] = []
  private var plainLines: [String] = []
  private var line: Line?
  private var exampleSink: [Run]?
  private var headingSink: (heading: [Run], rest: [Run])?
  private var inPOS = false
  private(set) var summary = ""

  func render(_ root: XMLElement) -> (markdown: String, text: String) {
    walk(root, style: [], label: false)
    flush()
    return (blocks.joined(separator: "\n\n"), plainLines.joined(separator: "\n"))
  }

  private static func classes(_ e: XMLElement) -> [String] {
    (e.attribute(forName: "class")?.stringValue ?? "").split(separator: " ").map(String.init)
  }

  private static func blockLevel(_ cls: [String]) -> (kind: Character, level: Int, sub: Bool)? {
    for c in cls where c.hasPrefix("x_x") && c.count >= 5 {
      let chars = Array(c)
      let kind = chars[3]
      guard "dho".contains(kind) else { continue }
      let rest = String(chars[4...])
      let digits = rest.prefix { $0.isNumber }
      guard let n = Int(digits) else { continue }
      let tail = rest.dropFirst(digits.count)
      if tail.isEmpty || tail == "sub" { return (kind, n, tail == "sub") }
    }
    return nil
  }

  // MARK: Output

  private func append(_ text: String, style: Style, label: Bool) {
    if exampleSink != nil { exampleSink!.append(Run(text: text, style: style.subtracting(.bold), isLabel: label)); return }
    if headingSink != nil {
      if inPOS { headingSink!.heading.append(Run(text: text, style: [], isLabel: true)) }
      else { headingSink!.rest.append(Run(text: text, style: style.subtracting(.bold), isLabel: true)) }
      return
    }
    if line == nil { line = Line(prefix: "") }
    line!.runs.append(Run(text: text, style: style, isLabel: label))
  }

  private func emit(_ block: String, plain p: String) {
    blocks.append(block)
    if !p.isEmpty { plainLines.append(p) }
  }

  private func flush() {
    guard let l = line else { return }
    line = nil
    let hasExamples = !l.inlineExamples.isEmpty || !l.blockExamples.isEmpty
    var body = serialize(l.runs)
    if hasExamples { body = trimTrailingPunctuation(body) }
    if !body.isEmpty {
      emit(l.prefix + guardBlockStart(body), plain: (l.prefix.isEmpty ? "" : "• ") + plain(l.runs))
    }
    if !l.inlineExamples.isEmpty {
      let parts = l.inlineExamples.map { trimTrailingPunctuation(serialize($0)) }.filter { !$0.isEmpty }
      if !parts.isEmpty {
        emit("> " + parts.joined(separator: "  ·  "),
             plain: "  " + l.inlineExamples.map { trimTrailingPunctuation(plain($0)) }.joined(separator: " | "))
      }
    }
    for ex in l.blockExamples {
      let s = trimTrailingPunctuation(serialize(ex))
      if !s.isEmpty { emit("> " + s, plain: "  " + trimTrailingPunctuation(plain(ex))) }
    }
  }

  private func startLine(prefix: String) {
    if let l = line, l.isHeaderOnly, l.inlineExamples.isEmpty, l.blockExamples.isEmpty {
      return  // "1" or "① 形" stays on the same line as the sense that follows
    }
    flush()
    line = Line(prefix: prefix)
  }

  // MARK: Walk

  private func walkChildren(_ e: XMLElement, style: Style, label: Bool) {
    for child in e.children ?? [] {
      if let el = child as? XMLElement {
        walk(el, style: style, label: label)
      } else if child.kind == .text, let t = child.stringValue {
        append(t, style: style, label: label)
      }
    }
  }

  private func walk(_ e: XMLElement, style: Style, label: Bool) {
    let tag = e.localName ?? e.name ?? ""
    if tag == "head" || tag == "style" || tag == "script" || tag == "img" { return }
    let cls = Self.classes(e)
    if cls.contains(where: Self.hidden.contains) { return }
    let text = (e.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

    // Separators the layout doesn't need: "|" around pronunciations and between examples,
    // and the bullet/arrow glyphs we replace with Markdown lists and quotes.
    if cls.contains("gp") && (text == "|" || cls.contains("tg_eg")) { return }
    if cls.contains("gp") && text.isEmpty {
      if !(e.stringValue ?? "").isEmpty { append(" ", style: [], label: label) }
      return
    }
    // Pronunciations read as /…/.
    if cls.contains("ph") {
      var core = text
      var tail = ""
      while let last = core.last, ",;".contains(last) { tail = String(last) + tail; core.removeLast() }
      core = core.trimmingCharacters(in: .whitespaces)
      if !core.isEmpty { append(" /" + core + "/" + tail + " ", style: [], label: label) }
      return
    }
    if cls.contains("sn") && (text == "•" || text == "▸") { return }

    var style = style
    if cls.contains(where: Self.boldClasses.contains), !cls.contains("ty_pinyin") { style.insert(.bold) }
    if cls.contains(where: Self.italicClasses.contains) { style.insert(.italic) }
    let isLabel = label || cls.contains("x_xdh") || cls.contains("x_xoh") || cls.contains("sn")

    if summary.isEmpty, exampleSink == nil, cls.contains("df") || (cls.contains("trans") && !cls.contains("ty_pinyin")) {
      summary = text
    }

    // Examples: collected and shown as quotes under the line they belong to.
    if exampleSink == nil, headingSink == nil, cls.contains("eg") || cls.contains("exg") {
      exampleSink = []
      walkChildren(e, style: [], label: false)
      let runs = exampleSink!
      exampleSink = nil
      if line == nil { line = Line(prefix: "") }
      if Self.blockLevel(cls) != nil || cls.contains("x_blk") || cls.contains("exg") {
        line!.blockExamples.append(runs)
      } else {
        line!.inlineExamples.append(runs)
      }
      return
    }

    // Entry header: headword as a title, pronunciations underneath.
    if cls.contains("x_xh0") {
      flush()
      var head: [Run] = []
      var rest: [Run] = []
      for child in e.children ?? [] {
        guard let el = child as? XMLElement else {
          if let t = child.stringValue { rest.append(Run(text: t, style: [], isLabel: false)) }
          continue
        }
        let c = Self.classes(el)
        if c.contains(where: Self.hidden.contains) { continue }
        if c.contains("hw") {
          head.append(Run(text: el.stringValue ?? "", style: [], isLabel: false))
        } else {
          let saved = line
          line = Line(prefix: "")
          walk(el, style: [], label: false)
          rest += line?.runs ?? []
          line = saved
        }
      }
      let h = serialize(head)
      if !h.isEmpty { emit("# " + h, plain: plain(head)) }
      let pron = rest.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
      if !pron.isEmpty {
        let parts = pron.map { r -> Run in
          var r = r
          r.style = []
          return r
        }
        let s = trimTrailingPunctuation(serialize(parts))
          .replacingOccurrences(of: "|", with: " ")
          .replacingOccurrences(of: #"\s*,\s*"#, with: "  ·  ", options: .regularExpression)
          .replacingOccurrences(of: #" {3,}"#, with: "  ", options: .regularExpression)
          .trimmingCharacters(in: .whitespaces)
        if !s.isEmpty { emit(guardBlockStart(s), plain: plain(parts)) }
      }
      return
    }

    let block = Self.blockLevel(cls)

    // Part-of-speech header of a top-level group ("verb", "A. intransitive verb").
    if cls.contains("x_xdh"), headingSink == nil, let parent = e.parent as? XMLElement,
       Self.blockLevel(Self.classes(parent)).map({ $0.kind == "d" && $0.level == 0 }) == true {
      flush()
      headingSink = ([], [])
      walkPOSHeader(e)
      let sink = headingSink!
      headingSink = nil
      let h = trimTrailingPunctuation(serialize(sink.heading))
      let rest = trimTrailingPunctuation(serialize(sink.rest))
      if !h.isEmpty { emit("#### " + h, plain: plain(sink.heading)) }
      if !rest.isEmpty { emit(guardBlockStart(rest), plain: plain(sink.rest)) }
      return
    }

    if let b = block, exampleSink == nil, headingSink == nil {
      switch (b.kind, b.level) {
      case ("d", 0):
        flush()
        walkChildren(e, style: style, label: isLabel)
        flush()
        return
      case ("o", 0):
        // ORIGIN, PHRASES, DERIVATIVES…: a section of its own.
        flush()
        emit("---", plain: "")
        walkChildren(e, style: style, label: isLabel)
        flush()
        return
      case ("o", _) where cls.contains("x_xoLblBlk"):
        break
      case ("h", _):
        startLine(prefix: "")
      default:
        if b.sub && cls.contains("t_first") { break }  // first sub-sense shares its number's line
        let top = !b.sub && ((b.kind == "d" && b.level == 1) || (b.kind == "o" && b.level == 1))
        startLine(prefix: top ? "" : "- ")
      }
      walkChildren(e, style: style, label: isLabel)
      return
    }

    if cls.contains("x_xoLblBlk") {
      flush()
      emit("#### " + (text.prefix(1).uppercased() + text.dropFirst().lowercased()), plain: text)
      return
    }

    walkChildren(e, style: style, label: isLabel)
    if cls.contains("sn") || cls.contains("posg") || cls.contains("pos") { append(" ", style: [], label: isLabel) }
  }

  /// Splits "verb (runs, running…)" into the heading ("verb") and the rest.
  private func walkPOSHeader(_ e: XMLElement) {
    for child in e.children ?? [] {
      if let el = child as? XMLElement {
        let c = Self.classes(el)
        if c.contains(where: Self.hidden.contains) { continue }
        let t = (el.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        if c.contains("gp") && t == "|" { continue }
        if c.contains("gp") && t.isEmpty {
          if !(el.stringValue ?? "").isEmpty { append(" ", style: [], label: true) }
          continue
        }
        if c.contains("pos") || c.contains("ps") || c.contains("posg") || c.contains("sn") {
          inPOS = true
          walkPOSHeader(el)
          append(" ", style: [], label: true)
          inPOS = false
        } else if c.contains("ph") || c.contains("pr") || c.contains("prx") {
          continue
        } else if c.contains("infg") {
          var parts: [Run] = []
          for sub in el.children ?? [] {
            guard let se = sub as? XMLElement else { continue }
            let sc = Self.classes(se)
            if sc.contains("gp") || sc.contains("ph") || sc.contains("pr") || sc.contains("prx") { continue }
            var st: Style = []
            if sc.contains("inf") { st.insert(.bold) }
            if sc.contains(where: Self.italicClasses.contains) { st.insert(.italic) }
            if !parts.isEmpty { parts.append(Run(text: " ", style: [], isLabel: true)) }
            parts.append(Run(text: se.stringValue ?? "", style: st, isLabel: true))
          }
          if !parts.isEmpty {
            if !(headingSink?.rest.isEmpty ?? true) { headingSink!.rest.append(Run(text: ", ", style: [], isLabel: true)) }
            headingSink?.rest += parts
          }
        } else if el.children?.contains(where: { $0 is XMLElement }) == true {
          walkPOSHeader(el)
        } else {
          var style: Style = []
          if c.contains(where: Self.boldClasses.contains) { style.insert(.bold) }
          if c.contains(where: Self.italicClasses.contains) { style.insert(.italic) }
          append(el.stringValue ?? "", style: style, label: true)
        }
      } else if let t = child.stringValue {
        append(t, style: [], label: true)
      }
    }
  }
}

func convert(html: String) -> (markdown: String, text: String, summary: String)? {
  guard let doc = try? XMLDocument(xmlString: html, options: [.nodePreserveWhitespace]),
        let root = doc.rootElement() else { return nil }
  // Render the <d:entry> (or the body) only.
  let entry = (try? root.nodes(forXPath: "//*[local-name()='entry']"))?.first as? XMLElement ?? root
  let r = EntryRenderer()
  let out = r.render(entry)
  var summary = r.summary
  if summary.isEmpty {
    // e.g. a thesaurus: the first line after the headword and part of speech.
    summary = out.markdown.components(separatedBy: "\n\n")
      .first { !$0.hasPrefix("#") && !$0.hasPrefix(">") && $0 != "---" }
      .map { out.text.isEmpty ? $0 : $0 } ?? ""
    summary = summary.replacingOccurrences(of: #"[*\\]|^\S+ "#, with: "", options: .regularExpression)
  }
  return (out.markdown, out.text, String(summary.prefix(120)))
}

// MARK: - Pronunciation

/// The best installed voice for a language: highest quality first, then Apple's natural voices
/// over the novelty / Eloquence ones.
func bestVoice(for language: String) -> AVSpeechSynthesisVoice? {
  func score(_ v: AVSpeechSynthesisVoice) -> Int {
    var s = v.quality.rawValue * 100
    if v.identifier.hasPrefix("com.apple.voice.") || v.identifier.contains("siri") { s += 20 }
    if v.identifier.contains("eloquence") || v.identifier.hasPrefix("com.apple.speech.synthesis") { s -= 20 }
    if ["Samantha", "Daniel", "Tingting", "Ava", "Zoe", "Serena", "Lili", "Yu-shu"].contains(v.name) { s += 5 }
    return s
  }
  return AVSpeechSynthesisVoice.speechVoices()
    .filter { $0.language == language && !$0.voiceTraits.contains(.isNoveltyVoice) }
    .max { score($0) < score($1) }
    ?? AVSpeechSynthesisVoice(language: language)
}

final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
  let synth = AVSpeechSynthesizer()
  var done = false
  func speak(_ text: String, language: String) {
    synth.delegate = self
    let lang = language == "auto"
      ? (text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } ? "zh-CN" : "en-US")
      : language
    let u = AVSpeechUtterance(string: text)
    u.voice = bestVoice(for: lang)
    u.rate = AVSpeechUtteranceDefaultSpeechRate * 0.9
    synth.speak(u)
    let deadline = Date().addingTimeInterval(30)
    while !done && Date() < deadline {
      RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
  }
  func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { done = true }
  func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { done = true }
}

// MARK: - Main

var args = Array(CommandLine.arguments.dropFirst())
if args.first == "--speak", args.count >= 3 {
  let language = args[1]
  let text = args.dropFirst(2).joined(separator: " ")
  Speaker().speak(text, language: language)
  exit(0)
}
var limit = 5
if args.first == "--limit", args.count >= 2, let n = Int(args[1]) {
  limit = n
  args.removeFirst(2)
}
let word = args.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
if word.isEmpty {
  FileHandle.standardOutput.write("[]".data(using: .utf8)!)
  exit(0)
}

let dicts = (DCSGetActiveDictionaries()?.takeUnretainedValue() as? [AnyObject]) ?? []
let needle = word.lowercased()
var found: [(name: String, ranked: [(rank: Int, index: Int, record: AnyObject, headword: String)])] = []

for d in dicts {
  let name = DCSDictionaryGetName(d)?.takeUnretainedValue() as String? ?? "Dictionary"
  guard let recs = DCSCopyRecordsForSearchString(d, word as CFString, nil, nil)?.takeRetainedValue() as? [AnyObject],
        !recs.isEmpty else { continue }
  // Exact headword matches first, then the dictionary's own order.
  let ranked = recs.enumerated().map { i, r -> (rank: Int, index: Int, record: AnyObject, headword: String) in
    let hw = (DCSRecordGetHeadword(r)?.takeUnretainedValue() as String? ?? "").trimmingCharacters(in: .whitespaces)
    let h = hw.lowercased()
    let rank = h == needle ? 0 : (h.hasPrefix(needle) ? 1 : 2)
    return (rank, i, r, hw)
  }.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
  found.append((name, ranked))
}

// When some dictionary has the word itself, drop unrelated fuzzy hits (e.g. pinyin "run" → 闰).
let anyExact = found.contains { $0.ranked.first?.rank == 0 }
var out: [[String: Any]] = []
for (name, all) in found {
  let ranked = anyExact ? all.filter { $0.rank < 2 } : all
  var entries: [[String: String]] = []
  var seen = Set<String>()
  for item in ranked.prefix(limit) {
    guard let html = DCSRecordCopyData(item.record, 1)?.takeRetainedValue() as String?,
          let c = convert(html: html), !c.markdown.isEmpty, !seen.contains(c.text) else { continue }
    seen.insert(c.text)
    entries.append([
      "headword": item.headword,
      "summary": c.summary,
      "markdown": c.markdown,
      "text": c.text,
    ])
  }
  if !entries.isEmpty { out.append(["dictionary": name, "entries": entries]) }
}

let json = try JSONSerialization.data(withJSONObject: out, options: [])
FileHandle.standardOutput.write(json)
