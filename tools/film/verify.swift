// Checks the three films of the current folder: 1500 frames, 50 seconds, 1920 x 1080, 30 frames a second.
import AVFoundation

for lang in ["ca", "es", "en"] {
    let asset = AVURLAsset(url: URL(fileURLWithPath: "Niu-Global-50s-\(lang).mp4"))
    let track = asset.tracks(withMediaType: .video).first!
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    reader.startReading()
    var frames = 0
    while let sample = output.copyNextSampleBuffer() { frames += sample.numSamples }
    let size = track.naturalSize, seconds = asset.duration.seconds
    print(lang, frames, "frames", seconds, "s", "\(Int(size.width))x\(Int(size.height))", track.nominalFrameRate, "fps")
    guard reader.status == .completed, frames == 1500, seconds == 50, size == CGSize(width: 1920, height: 1080), track.nominalFrameRate == 30
    else { print("not the expected film"); exit(1) }
}
