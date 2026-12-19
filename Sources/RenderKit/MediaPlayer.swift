import AVFoundation
import CoreVideo
import Foundation
import IOSurface
import QuartzCore

/// Plays audio and video entirely inside the sandbox. The container is parsed
/// and decoded here; sound is played from here; and each video frame leaves as
/// an IOSurface, which is finished pixels the app can show but cannot be hurt by.
///
/// AVFoundation normally wants a file path, and the sandbox has none to give:
/// all it holds is the mapped file. A resource loader serves byte ranges
/// straight out of that mapping, with no copying.
public final class MediaPlayer: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let file: MappedFile
    private let contentType: String
    private let asset: AVURLAsset
    private var item: AVPlayerItem?
    private var player: AVPlayer?
    private var output: AVPlayerItemVideoOutput?
    private let loaderQueue = DispatchQueue(label: "media.loader")
    private let lock = NSLock()
    private var ended = false
    private var endObserver: NSObjectProtocol?
    private var lastPausedFrame = CMTime.invalid
    private var primed = false

    public private(set) var duration = 0.0
    public private(set) var width = 0
    public private(set) var height = 0
    /// Clockwise quarter turns needed to show the video upright (phone footage).
    public private(set) var rotation = 0

    /// Type name from the sniffer -> (uniform type, extension AVFoundation recognises).
    static func format(for typeName: String) -> (type: String, ext: String)? {
        switch typeName {
        case "QuickTime movie": return ("com.apple.quicktime-movie", "mov")
        case "MPEG-4 video": return ("public.mpeg-4", "mp4")
        case "MPEG-4 audio": return ("com.apple.m4a-audio", "m4a")
        case "MP3 audio": return ("public.mp3", "mp3")
        case "WAV audio": return ("com.microsoft.waveform-audio", "wav")
        case "AIFF audio": return ("public.aiff-audio", "aiff")
        case "FLAC audio": return ("org.xiph.flac", "flac")
        case "Core Audio file": return ("com.apple.coreaudio-format", "caf")
        default: return nil
        }
    }

    init?(file: MappedFile, typeName: String) {
        guard let format = Self.format(for: typeName), let url = URL(string: "anything-media://local/media.\(format.ext)") else { return nil }
        self.file = file
        contentType = format.type
        asset = AVURLAsset(url: url)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: loaderQueue)
    }

    deinit {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        player?.pause()
    }

    public func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                               shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = Int64(file.size)
            info.isByteRangeAccessSupported = true
        }
        if let data = request.dataRequest {
            var offset = max(0, Int(data.currentOffset != 0 ? data.currentOffset : data.requestedOffset))
            let end = data.requestsAllDataToEndOfResource
                ? file.size : min(file.size, Int(data.requestedOffset) + data.requestedLength)
            // Hand over views of the mapping, not copies; the file stays mapped for the player's lifetime.
            while offset < end, !request.isCancelled {
                let n = min(4 << 20, end - offset)
                data.respond(with: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: file.base + offset), count: n, deallocator: .none))
                offset += n
            }
        }
        request.finishLoading()
        return true
    }

    /// Why the file could not be loaded, in the system's words, when `load` answered false.
    public private(set) var loadFailure: String?

    /// Reads the file's tracks. Calls back with false if AVFoundation cannot play it.
    public func load(_ done: @escaping (Bool) -> Void) {
        Task { [self] in
            // Any failure here means the system cannot play the file; the view says so.
            let length: CMTime
            do {
                guard try await asset.load(.isPlayable) else {
                    lock.withLock { loadFailure = "the system says it cannot play this file" }
                    return done(false)
                }
                length = try await asset.load(.duration)
            } catch {
                lock.withLock { loadFailure = "\(error)" }
                return done(false)
            }
            let seconds = CMTimeGetSeconds(length)
            let video = try? await asset.loadTracks(withMediaType: .video).first
            let shape = try? await video?.load(.preferredTransform, .naturalSize)
            let item = AVPlayerItem(asset: asset)
            var size = CGSize.zero, turns = 0
            if let (t, natural) = shape {
                let angle = atan2(Double(t.b), Double(t.a))
                turns = ((Int((angle / (.pi / 2)).rounded()) % 4) + 4) % 4
                size = turns % 2 == 1 ? CGSize(width: natural.height, height: natural.width) : natural
                let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                ])
                item.add(out)
                lock.withLock { output = out }
            }
            let player = AVPlayer(playerItem: item)
            player.actionAtItemEnd = .pause
            lock.withLock {
                self.item = item
                self.player = player
                duration = seconds.isFinite ? max(0, seconds) : 0
                width = Int(size.width.rounded())
                height = Int(size.height.rounded())
                rotation = turns
            }
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: nil
            ) { [weak self] _ in
                self?.lock.lock()
                self?.ended = true
                self?.lock.unlock()
            }
            done(true)
        }
    }

    public func setPlaying(_ playing: Bool) {
        lock.lock()
        let wasEnded = ended
        ended = false
        let p = player
        lock.unlock()
        guard let p else { return }
        if playing {
            if wasEnded { p.seek(to: .zero) }
            p.play()
        } else {
            p.pause()
        }
    }

    public func seek(to seconds: Double) {
        lock.lock()
        ended = false
        let p = player, limit = duration
        lock.unlock()
        let t = CMTime(seconds: min(max(0, seconds), limit), preferredTimescale: 600)
        p?.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    public func stop() { player?.pause() }

    /// The newest video frame if there is one the caller has not seen, with the playback position.
    public func frame() -> (surface: IOSurface?, time: Double, playing: Bool, ended: Bool) {
        lock.lock()
        let p = player, out = output, isEnded = ended
        lock.unlock()
        guard let p else { return (nil, 0, false, false) }
        var surface: IOSurface?
        // A video output delivers nothing until the player first renders. An exact seek to the
        // current position makes it render one frame, so a paused video is never a blank box.
        if out != nil, !primed, p.currentItem?.status == .readyToPlay {
            primed = true
            p.seek(to: p.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        if let out {
            // While playing, the wall clock picks the frame. While paused there is no clock, so ask
            // for the frame at the player's position, once per position so it is not resent forever.
            let playing = p.rate != 0
            let t = playing ? out.itemTime(forHostTime: CACurrentMediaTime()) : p.currentTime()
            let stale = !playing && CMTimeCompare(t, lastPausedFrame) == 0
            if out.hasNewPixelBuffer(forItemTime: t) || (!playing && !stale && p.currentItem?.status == .readyToPlay),
               let buffer = out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil),
               let ref = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() {
                surface = unsafeBitCast(ref, to: IOSurface.self)
                lastPausedFrame = playing ? .invalid : t
            }
        }
        let now = CMTimeGetSeconds(p.currentTime())
        return (surface, now.isFinite ? now : 0, p.rate != 0, isEnded)
    }
}
