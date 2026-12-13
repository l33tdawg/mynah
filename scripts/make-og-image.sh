#!/usr/bin/env bash
# Draws docs/og.png — the 1200x630 card that link previews show.
#
# The bird is NOT redrawn here. It is extracted from the icon this app already
# ships, so there is exactly one drawing of the mark in the repository and no way
# for a link preview to show a bird the app does not have. Change the icon in
# scripts/make-icon.sh, re-run that, then re-run this.
#
#   scripts/make-og-image.sh
#
# 1200x630 is what Open Graph consumers crop to; anything else gets letterboxed
# or cut by whichever service is rendering it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ICNS="$ROOT/resources/Mynah.icns"
OUT="${1:-$ROOT/docs/og.png}"

command -v swift >/dev/null || { echo "swift not found — install Xcode command line tools." >&2; exit 1; }
[[ -f "$ICNS" ]] || { echo "No icon at $ICNS. Run scripts/make-icon.sh first." >&2; exit 1; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/mynah-og.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# The largest representation in the icns, so the card is drawn from real pixels
# rather than an upscale.
sips -s format png "$ICNS" --out "$TMP/bird.png" >/dev/null 2>&1 \
  || { echo "Could not read $ICNS" >&2; exit 1; }

cat > "$TMP/draw.swift" <<'SWIFT'
import AppKit

let birdPath = CommandLine.arguments[1]
let outPath = CommandLine.arguments[2]

let width = 1200, height = 630

// Match the paper, ink and voice panel in docs/site.css.
func color(_ rgb: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(rgb >> 16)/255, green: CGFloat((rgb >> 8) & 255)/255,
            blue: CGFloat(rgb & 255)/255, alpha: 1)
}
let paper = color(0xfcfaf4), ink = color(0x1b211d), pine = color(0x194838)
guard let bird = NSImage(contentsOfFile: birdPath),
      let italic = NSFont(name: "Georgia-Italic", size: 130),
      let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                 isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
NSGraphicsContext.current = context
context.imageInterpolation = .high
paper.setFill()
NSRect(x: 0, y: 0, width: width, height: height).fill()

func centered(_ text: String, font: NSFont, fill: NSColor, y: CGFloat, kern: CGFloat = 0, x: CGFloat = 600) {
    let line = NSAttributedString(string: text, attributes: [
        .font: font, .foregroundColor: fill, .kern: kern
    ])
    let size = line.size()
    precondition(size.width < 1100)
    line.draw(at: NSPoint(x: x - size.width / 2, y: y - size.height / 2))
}

bird.draw(in: NSRect(x: 458, y: 476, width: 108, height: 108))
centered("Mynah", font: .systemFont(ofSize: 54, weight: .bold), fill: ink, y: 530, kern: -2, x: 656)
centered("An assistant you can", font: .systemFont(ofSize: 94, weight: .semibold), fill: ink, y: 399, kern: -4)
centered("interrupt.", font: italic, fill: pine, y: 282, kern: -5)
centered("Voice, chat and memory on your Mac.", font: .systemFont(ofSize: 34, weight: .medium),
         fill: color(0x50564e), y: 167, kern: -0.7)

color(0x143e32).setFill()
NSRect(x: 0, y: 0, width: width, height: 112).fill()
color(0xffcf65).setStroke()
let wave = NSBezierPath()
wave.lineWidth = 4
wave.lineCapStyle = .round
for i in 0..<150 {
    let t = Double(i)
    let amplitude = 3 + pow(sin(t * 0.61), 2) * (8 + 30 * pow(sin(t * 0.113), 4))
    wave.move(to: NSPoint(x: t * 8 + 4, y: 56 - amplitude))
    wave.line(to: NSPoint(x: t * 8 + 4, y: 56 + amplitude))
}
wave.stroke()
context.flushGraphics()
NSGraphicsContext.current = nil

guard let png = rep.representation(using: .png, properties: [:]) else {
    FileHandle.standardError.write(Data("could not encode the card\n".utf8))
    exit(1)
}
try png.write(to: URL(fileURLWithPath: outPath))
SWIFT

swift "$TMP/draw.swift" "$TMP/bird.png" "$OUT"
echo "$OUT"
