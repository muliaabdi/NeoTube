import Foundation
import MediaPlayer
import AVFoundation
import UIKit

// The lock screen and Control Center controls. Only one view drives them at a
// time: the split watch layout keeps two views alive and JS says which of them
// holds the video (claimMediaSession).
final class NouNowPlaying {
  static let shared = NouNowPlaying()

  private weak var owner: NouTubeView?
  private var commandsInstalled = false
  private var sessionConfigured = false
  private var title = ""
  private var author = ""
  private var duration: Double = 0
  private var thumbnailUrl = ""
  // notifyProgress lands about once a second, so this is what the toggle
  // command reads: the page has no getter to ask.
  private var playing = false
  private var artworkTask: URLSessionDataTask?

  func claim(_ view: NouTubeView) {
    guard owner !== view else { return }
    owner = view
    playing = false
  }

  func pause() {
    _ = run("NouTube.pause()")
  }

  // Configured once and left alone. Re-issuing setActive(true) while WebKit is
  // already playing reads as an activation request against its own session and
  // pauses the video, and notifyProgress arrives about once a second -- so this
  // has to stay idempotent no matter how often it is called.
  func activateAudioSession() {
    guard !sessionConfigured else { return }
    sessionConfigured = true

    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playback, mode: .moviePlayback)
    try? session.setActive(true)

    // A call or another app taking the audio deactivates our session; without
    // reclaiming it here playback stays silent for the rest of the session.
    NotificationCenter.default.addObserver(
      forName: AVAudioSession.interruptionNotification,
      object: session,
      queue: .main
    ) { note in
      guard
        let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
        AVAudioSession.InterruptionType(rawValue: raw) == .ended
      else {
        return
      }
      try? session.setActive(true)
    }
  }

  func update(view: NouTubeView, title: String, author: String, seconds: Double, thumbnail: String) {
    // Whoever is playing owns the controls unless another view has claimed them.
    if owner == nil { owner = view }
    guard owner === view else { return }

    installCommands()
    self.title = title
    self.author = author
    self.duration = seconds
    var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
    info[MPMediaItemPropertyTitle] = title
    info[MPMediaItemPropertyArtist] = author
    info[MPMediaItemPropertyPlaybackDuration] = seconds
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info

    if thumbnail != thumbnailUrl {
      thumbnailUrl = thumbnail
      loadArtwork(thumbnail)
    }
  }

  func updateProgress(view: NouTubeView, playing: Bool, position: Double) {
    if owner == nil { owner = view }
    guard owner === view else { return }

    installCommands()
    self.playing = playing
    if playing { stopSilence() }
    var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
    info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
  }

  private func loadArtwork(_ urlString: String) {
    artworkTask?.cancel()
    guard let url = URL(string: urlString) else { return }
    artworkTask = URLSession.shared.dataTask(with: url) { data, _, _ in
      guard let data, let image = UIImage(data: data) else { return }
      DispatchQueue.main.async {
        // A newer video may have landed while this download was in flight.
        guard urlString == self.thumbnailUrl else { return }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
      }
    }
    artworkTask?.resume()
  }

  func ensureAudioSessionActive() {
    activateAudioSession()
    try? AVAudioSession.sharedInstance().setActive(true)
  }

  // MARK: - Background silence

  // 0.25 s of 8 kHz 8-bit mono silence. While nothing renders through the
  // audio session (user paused from the lock screen, WebKit re-pause,
  // stall), iOS suspends the audio-mode app after a few minutes: the
  // WebContent process freezes, the next play press is still delivered but
  // its NouTube.play() never executes, and the now-playing card is left
  // stuck at a stale position (00:00). A looping silent AVAudioPlayer keeps
  // the app runnable instead. Unlike an <audio> element in the page it does
  // not publish its own now-playing metadata, so the card stays intact.
  private static let silenceData: Data = {
    var data = Data(capacity: 44 + 2000)
    data.append(contentsOf: [
      82, 73, 70, 70, 244, 7, 0, 0, 87, 65, 86, 69, 102, 109, 116, 32, 16, 0, 0, 0,
      1, 0, 1, 0, 64, 31, 0, 0, 64, 31, 0, 0, 1, 0, 8, 0, 100, 97, 116, 97, 208, 7, 0, 0,
    ])
    data.append(Data(repeating: 0x80, count: 2000))
    return data
  }()
  private var silence: AVAudioPlayer?
  // Latest intent. Retry timers must not fire a silence start after the user
  // changed their mind (play command), or the session re-activation inside
  // would pause the video that just started.
  private var silenceWanted = false

  func startSilence() {
    silenceWanted = true
    beginSilence(retry: 0)
  }

  func stopSilence() {
    silenceWanted = false
    silence?.stop()
    silence = nil
  }

  // The pause command arrives while the video's audio is still tearing down
  // on the WebKit side, and CoreAudio refuses a second client mid-transition:
  // play() returns false, no audio client ever joins (syslog 2026-12-07
  // 13:09:08, app pid had zero AQIONode clients), and iOS suspends the whole
  // app ~20 s later. Retry until the session accepts us.
  private func beginSilence(retry: Int) {
    guard silenceWanted, owner != nil, silence?.isPlaying != true else { return }
    ensureAudioSessionActive()
    if silence == nil {
      silence = try? AVAudioPlayer(data: Self.silenceData)
      silence?.numberOfLoops = -1
    }
    if silence?.play() == true { return }
    if retry < 6 {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
        self?.beginSilence(retry: retry + 1)
      }
    }
  }

  // Only when the page itself is not rendering audio. Starting the silent
  // loop while the video plays steals the audio session from WebKit (the
  // same activation conflict that pauses the video), and background playback
  // dies the moment the screen locks -- syslog shows the 8 kHz stream join
  // the mix and WebKit's session stop together at screen-off. While the
  // video plays its own audio keeps the app alive; a background pause
  // re-arms silence from the pause command instead.
  func backgrounded() {
    if owner != nil && !playing && duration > 0 { startSilence() }
  }

  func foregrounded() {
    stopSilence()
  }

  // Stopping the loop first lets the video's audio take the session cleanly
  // (a looping silence client colliding with it can kill the video's audio).
  // If the page then fails to resume -- frozen WebContent, network stall --
  // re-arm silence so the app stays alive and the controls keep responding.
  private func playFromCommand() {
    stopSilence()
    ensureAudioSessionActive()
    _ = run("NouTube.play()")
    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
      guard let self, self.owner != nil, !self.playing else { return }
      self.startSilence()
    }
  }

  private func run(_ script: String) -> MPRemoteCommandHandlerStatus {
    guard let owner else { return .noSuchContent }
    DispatchQueue.main.async {
      owner.webView.evaluateJavaScript(script, completionHandler: nil)
    }
    return .success
  }

  private func installCommands() {
    guard !commandsInstalled else { return }
    commandsInstalled = true
    activateAudioSession()

    let center = MPRemoteCommandCenter.shared()
    center.playCommand.addTarget { [weak self] _ in
      self?.playFromCommand()
      return .success
    }
    center.pauseCommand.addTarget { [weak self] _ in
      self?.startSilence()
      return self?.run("NouTube.pause()") ?? .noSuchContent
    }
    center.togglePlayPauseCommand.addTarget { [weak self] _ in
      guard let self, self.owner != nil else { return .noSuchContent }
      if self.playing {
        self.startSilence()
        return self.run("NouTube.pause()")
      }
      self.playFromCommand()
      return .success
    }
    center.nextTrackCommand.addTarget { [weak self] _ in self?.run("NouTube.next()") ?? .noSuchContent }
    center.previousTrackCommand.addTarget { [weak self] _ in self?.run("NouTube.prev()") ?? .noSuchContent }
    center.skipBackwardCommand.preferredIntervals = [10]
    center.skipBackwardCommand.addTarget { [weak self] _ in self?.run("NouTube.seekBy(-10)") ?? .noSuchContent }
    center.skipForwardCommand.preferredIntervals = [30]
    center.skipForwardCommand.addTarget { [weak self] _ in self?.run("NouTube.seekBy(30)") ?? .noSuchContent }
    center.changePlaybackPositionCommand.addTarget { [weak self] event in
      guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
      return self?.run("NouTube.seekTo(\(event.positionTime))") ?? .noSuchContent
    }
  }
}
