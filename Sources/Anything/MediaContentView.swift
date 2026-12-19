import AppKit
import IOSurface
import Shared

/// Audio and video. Everything that touches the file's contents happens in the
/// renderer; this view shows the frames it is handed and sends back play, pause
/// and seek.
final class MediaContentView: NSView {
    private let doc: Int
    private let status: (String) -> Void
    private let stage = NSView()
    private let picture = CALayer()
    private let bar = NSView()
    private let playButton = NSButton()
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let timeLabel = NSTextField(labelWithString: "0:00 / 0:00")
    private let badge = NSImageView()
    private var timer: Timer?
    private var duration = 0.0
    private var time = 0.0
    private var playing = false
    private var ended = false
    private var hasVideo = false
    private var rotation = 0
    private var videoSize = CGSize.zero
    private var loaded = false
    private var waiting = false
    private var scrubbing = false

    init(doc: Int, typeName: String, status: @escaping (String) -> Void) {
        self.doc = doc
        self.status = status
        super.init(frame: .zero)
        stage.wantsLayer = true
        stage.layer?.backgroundColor = NSColor.black.cgColor
        picture.contentsGravity = .resizeAspect
        picture.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "transform": NSNull()]
        stage.layer?.addSublayer(picture)
        addSubview(stage)

        badge.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Audio")
        badge.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 72, weight: .ultraLight)
        badge.contentTintColor = NSColor.white.withAlphaComponent(0.35)
        badge.isHidden = true
        addSubview(badge)

        playButton.isBordered = false
        playButton.imageScaling = .scaleProportionallyDown
        playButton.target = self
        playButton.action = #selector(togglePlay)
        playButton.contentTintColor = .labelColor
        slider.target = self
        slider.action = #selector(scrub)
        slider.isContinuous = true
        slider.controlSize = .small
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        timeLabel.textColor = .secondaryLabelColor
        timeLabel.alignment = .right
        for v in [playButton, slider, timeLabel] { bar.addSubview(v) }
        addSubview(bar)
        refreshControls()

        status("Opening…")
        let proxy = Renderer.shared.proxy { [weak self] in self?.fail() }
        proxy.mediaOpen(doc) { [weak self] ok, duration, width, height, rotation in
            DispatchQueue.main.async {
                guard let self else { return }
                guard ok else { return self.fail() }
                self.loaded = true
                self.duration = duration
                self.hasVideo = width > 0 && height > 0
                self.videoSize = CGSize(width: width, height: height)
                self.rotation = rotation
                self.slider.maxValue = max(duration, 0.001)
                self.badge.isHidden = self.hasVideo
                self.needsLayout = true
                self.refreshControls()
                self.status(self.hasVideo ? "\(width) × \(height)  ·  \(Self.clock(duration))" : "\(typeName)  ·  \(Self.clock(duration))")
                // Poll at display rate; each poll is one small message to the renderer.
                self.timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.poll() }
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    private static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    private func fail() {
        timer?.invalidate()
        stage.isHidden = true
        bar.isHidden = true
        badge.isHidden = true
        let message = MessageView(symbol: "play.slash", title: "This file can’t be played",
                                  detail: "The system has no decoder for it, or the file is damaged. Hex still shows its contents.")
        message.frame = bounds
        message.autoresizingMask = [.width, .height]
        addSubview(message)
        status("")
    }

    override func layout() {
        super.layout()
        let barHeight: CGFloat = 44
        bar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: barHeight)
        stage.frame = NSRect(x: 0, y: barHeight, width: bounds.width, height: max(0, bounds.height - barHeight))
        badge.frame = stage.frame
        playButton.frame = NSRect(x: 12, y: 8, width: 28, height: 28)
        timeLabel.frame = NSRect(x: bounds.width - 122, y: 14, width: 110, height: 16)
        slider.frame = NSRect(x: 52, y: 11, width: max(40, bounds.width - 52 - 134), height: 22)
        // A rotated video's layer is laid out sideways and then turned upright.
        let turned = rotation % 2 == 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.setAffineTransform(.identity)
        picture.bounds = CGRect(x: 0, y: 0, width: turned ? stage.bounds.height : stage.bounds.width,
                                height: turned ? stage.bounds.width : stage.bounds.height)
        picture.position = CGPoint(x: stage.bounds.midX, y: stage.bounds.midY)
        picture.setAffineTransform(CGAffineTransform(rotationAngle: -CGFloat(rotation) * .pi / 2))
        CATransaction.commit()
    }

    private func refreshControls() {
        let symbol = playing ? "pause.fill" : ended ? "arrow.counterclockwise" : "play.fill"
        playButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: playing ? "Pause" : "Play")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        playButton.isEnabled = loaded
        slider.isEnabled = loaded && duration > 0
        timeLabel.stringValue = "\(Self.clock(time)) / \(Self.clock(duration))"
    }

    private func poll() {
        guard loaded, !waiting, window != nil else { return }
        waiting = true
        let proxy = Renderer.shared.proxy { [weak self] in self?.waiting = false }
        proxy.mediaFrame(doc) { [weak self] surface, time, playing, ended in
            DispatchQueue.main.async {
                guard let self else { return }
                self.waiting = false
                if let surface = validSurface(surface, maxEdge: 16384) { self.picture.contents = surface }
                let changed = playing != self.playing || ended != self.ended || Int(time) != Int(self.time)
                self.time = time
                self.playing = playing
                self.ended = ended
                if !self.scrubbing { self.slider.doubleValue = time }
                if changed { self.refreshControls() }
            }
        }
    }

    private func control(play: Bool, seek: Double = -1) {
        guard loaded else { return }
        Renderer.shared.proxy.mediaControl(doc, play: play, seek: seek) {}
    }

    @objc func togglePlay() { control(play: !playing) }

    @objc private func scrub() {
        // Dragging seeks continuously and keeps the play state it started with.
        scrubbing = NSApp.currentEvent?.type != .leftMouseUp
        control(play: playing, seek: slider.doubleValue)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 1, stage.frame.contains(convert(event.locationInWindow, from: nil)) { togglePlay() }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49: togglePlay()
        case 123: control(play: playing, seek: max(0, time - 5))
        case 124: control(play: playing, seek: min(duration, time + 5))
        case 115: control(play: playing, seek: 0)
        default: super.keyDown(with: event)
        }
    }

    /// Playback must stop when the view goes away, not carry on unseen in the renderer.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            timer?.invalidate()
            timer = nil
            control(play: false)
        }
    }

    // Test support
    var testState: (loaded: Bool, playing: Bool, time: Double, duration: Double, hasFrame: Bool) {
        (loaded, playing, time, duration, picture.contents != nil)
    }
}
