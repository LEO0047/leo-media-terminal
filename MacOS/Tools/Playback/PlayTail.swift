import AppKit
import AVFoundation
import CoreVideo

@main
struct PlayTail {
    @MainActor static func main() async {
        do {
            if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--measure" {
                let asset = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[2]))
                let seconds = try await asset.load(.duration).seconds
                let tracks = try await asset.loadTracks(withMediaType: .video)
                for track in tracks {
                    guard try await track.load(.isEnabled), try await track.load(.nominalFrameRate) > 0 else { continue }
                    let size = try await track.load(.naturalSize)
                    guard size.width > 0, size.height > 0, seconds.isFinite, seconds > 0 else { continue }
                    let data = try JSONSerialization.data(withJSONObject: [size.width, size.height, seconds])
                    FileHandle.standardOutput.write(data)
                    return
                }
                throw CheckError.failed("無法確認主要影片軌與片長")
            }
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let url = URL(fileURLWithPath: CommandLine.arguments[1])
            let asset = AVURLAsset(url: url)
            let length = try await asset.load(.duration).seconds
            let item = AVPlayerItem(asset: asset)
            let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            item.add(out)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            for _ in 0..<200 where item.status == .unknown {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard item.status == .readyToPlay else { throw CheckError.failed("播放器無法開檔") }
            let start = max(0, length-8)
            let ok = await player.seek(to: CMTime(seconds:start,preferredTimescale:60000),
                                       toleranceBefore:.zero,toleranceAfter:.zero)
            guard ok else { throw CheckError.failed("跳轉片尾失敗") }
            var ended=false
            let note = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object:item, queue:.main) { _ in
                MainActor.assumeIsolated { ended=true }
            }
            defer { NotificationCenter.default.removeObserver(note) }
            var frames=0, hashes=Set<UInt64>(), last=Double.nan
            player.play()
            for _ in 0..<500 {
                let time = player.currentTime()
                if out.hasNewPixelBuffer(forItemTime:time), let buf=out.copyPixelBuffer(forItemTime:time,itemTimeForDisplay:nil) {
                    CVPixelBufferLockBaseAddress(buf,.readOnly)
                    if let base=CVPixelBufferGetBaseAddress(buf) {
                        let addr=base.assumingMemoryBound(to:UInt8.self), row=CVPixelBufferGetBytesPerRow(buf)
                        let w=CVPixelBufferGetWidth(buf), h=CVPixelBufferGetHeight(buf)
                        var hash:UInt64=1469598103934665603
                        for y in stride(from:0,to:h,by:max(1,h/12)) {
                            for x in stride(from:0,to:w,by:max(1,w/16)) { hash=(hash ^ UInt64(addr[y*row+x*4+1])) &* 1099511628211 }
                        }
                        hashes.insert(hash)
                    }
                    CVPixelBufferUnlockBaseAddress(buf,.readOnly)
                    frames+=1; last=time.seconds
                }
                if ended { break }
                if item.status == .failed { throw CheckError.failed("片尾播放時發生錯誤") }
                try await Task.sleep(for:.milliseconds(35))
            }
            let final=player.currentTime().seconds
            player.pause()
            print(String(format:"AVPlayer 起點 %.3f 秒、終點 %.3f 秒、最後取樣 %.3f 秒、讀到 %d 個畫面及 %d 個不同影格、正常播放完畢 %@",start,final,last,frames,hashes.count,String(ended)))
            guard ended, final >= length-0.2, frames>15, last > length-0.55 else { throw CheckError.failed("片尾播放未達驗收條件") }
        } catch { fputs("驗收失敗：\(error)\n",stderr); exit(1) }
    }
    enum CheckError:Error {case failed(String)}
}
