// Makes the app icon set from one square picture.
//
//   swift scripts/make-icon.swift <picture.png> <folder for AppIcon.appiconset>
//
// The picture is cut to the rounded shape of macOS icons (824 of 1024 points; the margin stays
// clear) and written in every size the asset catalog asks for. Only the pixels are kept: no
// metadata of the source file gets into the result.
import AppKit

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("Usage: make-icon.swift <picture.png> <folder for AppIcon.appiconset>\n".utf8))
    exit(2)
}
let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
guard let image = NSImage(contentsOf: URL(fileURLWithPath: arguments[1])),
      let picture = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
      picture.width == picture.height
else {
    FileHandle.standardError.write(Data("The picture cannot be read or is not square.\n".utf8))
    exit(1)
}

func icon(side: Int) -> Data? {
    guard let context = CGContext(
        data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    let scale = CGFloat(side) / 1024
    let body = CGRect(x: 100 * scale, y: 100 * scale, width: 824 * scale, height: 824 * scale)
    context.interpolationQuality = .high
    context.addPath(CGPath(roundedRect: body, cornerWidth: 185.4 * scale, cornerHeight: 185.4 * scale, transform: nil))
    context.clip()
    context.draw(picture, in: body)
    return context.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
}

// Points, scale, pixels.
let entries: [(Int, Int)] = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
var images: [[String: String]] = []
for (points, scale) in entries {
    let side = points * scale
    let name = "icon-\(side).png"
    guard let data = icon(side: side) else { exit(1) }
    try data.write(to: folder.appendingPathComponent(name))
    images.append(["idiom": "mac", "size": "\(points)x\(points)", "scale": "\(scale)x", "filename": name])
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: folder.appendingPathComponent("Contents.json"))
print("Icon set written to \(folder.path)")
