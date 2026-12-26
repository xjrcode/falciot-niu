// rate <take.mp4>…   fails when any whole second of a take holds fewer than 20 of its 30 frames.
// The title bar's Global SQL button is always moving, so a healthy take has a new frame every time.
import AVFoundation

var slow = false
for path in CommandLine.arguments.dropFirst() {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard let track = asset.tracks(withMediaType: .video).first else { print(path, "has no video"); exit(1) }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    reader.startReading()
    var frames = [Int](repeating: 0, count: Int(asset.duration.seconds))
    while let sample = output.copyNextSampleBuffer() {
        let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        if t.isFinite, t >= 0, Int(t) < frames.count { frames[Int(t)] += 1 }
    }
    // The first second starts with the stream, the last one ends with it.
    let worst = frames.dropFirst().dropLast().min() ?? 0
    print(URL(fileURLWithPath: path).lastPathComponent, "slowest second:", worst, "frames")
    if reader.status != .completed || worst < 20 { slow = true }
}
exit(slow ? 1 : 0)
