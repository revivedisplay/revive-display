// render_text.swift <jobs.json>: draws text lines as transparent PNGs with macOS's own text engine, so Arabic, Thai,
// Hindi, Korean and Chinese come out shaped right (Pillow here has no text shaping). Used by make_imac_screens.py.
// jobs.json: [{"text": "...", "font": "HelveticaNeue-Bold", "px": 171, "rgb": [242,242,248], "out": "/path.png"}, ...]
// Each PNG is the text's line box (ascent + descent tall, advance wide) plus pad on every side.
import AppKit

struct Job: Decodable { let text: String; let font: String; let px: Double; let rgb: [Int]; let out: String; let pad: Double? }

let jobs = try JSONDecoder().decode([Job].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
for j in jobs {
    let font = NSFont(name: j.font, size: j.px) ?? NSFont.boldSystemFont(ofSize: j.px)
    let color = NSColor(srgbRed: CGFloat(j.rgb[0]) / 255, green: CGFloat(j.rgb[1]) / 255, blue: CGFloat(j.rgb[2]) / 255, alpha: 1)
    let s = NSAttributedString(string: j.text, attributes: [.font: font, .foregroundColor: color])
    let line = CTLineCreateWithAttributedString(s)
    var asc: CGFloat = 0, desc: CGFloat = 0, lead: CGFloat = 0
    let w = CTLineGetTypographicBounds(line, &asc, &desc, &lead)
    // fallback fonts (Thai, Devanagari) can reach past the main font's ascent/descent: use the glyphs' own box too
    let g = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    let top = max(asc, g.maxY), bottom = max(desc, -g.minY)
    let pad = CGFloat(j.pad ?? j.px / 4)
    let W = Int(ceil(CGFloat(w) + 2 * pad)), H = Int(ceil(top + bottom + 2 * pad))
    guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fatalError("no context") }
    ctx.setShouldAntialias(true); ctx.setShouldSmoothFonts(false)
    ctx.textPosition = CGPoint(x: pad, y: pad + bottom)
    CTLineDraw(line, ctx)
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: j.out))
    // one line per job for the caller: where the baseline sits (from the top) and the main font's ascent
    print("{\"out\": \"\(j.out)\", \"baseline\": \(Double(CGFloat(H) - pad - bottom)), \"ascent\": \(Double(font.ascender))}")
}
