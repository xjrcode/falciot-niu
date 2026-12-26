// A sheet of frames of a film, two per row, to look at every scene at once: sheet <film.mp4> <seconds> [seconds ...]
import AppKit
import AVFoundation

let arguments = CommandLine.arguments
let asset = AVURLAsset(url: URL(fileURLWithPath: arguments[1]))
let generator = AVAssetImageGenerator(asset: asset)
generator.requestedTimeToleranceBefore = .zero
generator.requestedTimeToleranceAfter = .zero
let times = arguments.dropFirst(2).map { Double($0)! }
let width = 960, height = 540
let sheet = CGContext(data: nil, width: 2 * width, height: height * ((times.count + 1) / 2), bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
sheet.interpolationQuality = .high
for (i, time) in times.enumerated() {
    let frame = try generator.copyCGImage(at: CMTime(seconds: time, preferredTimescale: 600), actualTime: nil)
    sheet.draw(frame, in: CGRect(x: i % 2 * width, y: sheet.height - (i / 2 + 1) * height, width: width, height: height))
}
let jpeg = NSBitmapImageRep(cgImage: sheet.makeImage()!).representation(using: .jpeg, properties: [.compressionFactor: 0.9])!
try jpeg.write(to: URL(fileURLWithPath: arguments[1].replacingOccurrences(of: ".mp4", with: "-scenes.jpg")))
