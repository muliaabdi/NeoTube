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
  // Set while the background handoff is playing: the page is paused then and its
  // commands must not touch this player.
  private var audio: AVPlayer?
  private var audioObserver: Any?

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
    // While the handoff owns the sound the page is paused; its stale ticks would
    // overwrite the real progress on the lock screen.
    guard audio == nil else { return }

    installCommands()
    self.playing = playing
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

  // The background handoff: the page hands over the audio track for the video it
  // is playing and this player owns the sound while the app is away. A real,
  // audible AVPlayer keeps the app running and readable by the lock screen; the
  // silent loop and Picture-in-Picture both ended with iOS suspending the app a
  // few minutes into a pause (syslog 2026-12-07).
  func startBackgroundAudio() {
    guard audio == nil, let owner else { return }
    // The view has its own async evaluateJavaScript; the WKWebView one is what
    // answers with a value in a completion handler.
    owner.webView.evaluateJavaScript(
      "window.__nouAudioSource ? window.__nouAudioSource() : ''",
      completionHandler: { [weak self] result, error in
      guard let self else { return }
      guard
        let json = result as? String, !json.isEmpty,
        let data = json.data(using: .utf8),
        let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
        let urlString = payload["url"] as? String,
        let url = URL(string: urlString)
      else {
        self.log("background audio: no source (\(String(describing: error)))")
        return
      }

      // Stop the page first: WebKit wins the session when both want it and the
      // handoff then plays nothing (syslog 2026-12-04).
      _ = self.run("NouTube.pause()")
      self.ensureAudioSessionActive()

      self.title = payload["title"] as? String ?? self.title
      self.author = payload["author"] as? String ?? self.author
      self.duration = payload["duration"] as? Double ?? self.duration
      let position = payload["position"] as? Double ?? 0

      let player = AVPlayer(url: url)
      self.audio = player
      if position > 0 {
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600))
      }
      // Publish before the first frame of audio: the lock screen otherwise keeps
      // showing stale progress from the page.
      var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
      info[MPMediaItemPropertyTitle] = self.title
      info[MPMediaItemPropertyArtist] = self.author
      info[MPMediaItemPropertyPlaybackDuration] = self.duration
      info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
      info[MPNowPlayingInfoPropertyPlaybackRate] = 1.0
      MPNowPlayingInfoCenter.default().nowPlayingInfo = info

      self.playing = true
      _ = self.run("window.__nouHandoffActive = true")
      player.play()
      self.audioObserver = player.addPeriodicTimeObserver(
        forInterval: CMTime(seconds: 1, preferredTimescale: 600),
        queue: .main
      ) { [weak self] time in
        self?.publish(elapsed: time.seconds)
      }
      self.log("background audio: playing \(self.title) at \(position)")
      }
    )
  }

  // Returns the position the page should pick up from, if the handoff was on.
  func stopBackgroundAudio() -> Double? {
    guard let player = audio else { return nil }
    let position = player.currentTime().seconds
    if let audioObserver {
      player.removeTimeObserver(audioObserver)
    }
    audioObserver = nil
    player.pause()
    audio = nil
    playing = false
    _ = run("window.__nouHandoffActive = false")
    log("background audio: stopped at \(position)")
    return position.isFinite ? position : nil
  }

  private func publish(elapsed seconds: Double) {
    var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
    info[MPMediaItemPropertyPlaybackDuration] = duration
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = seconds
    info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
  }

  private func log(_ message: String) {
    let escaped = message
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "'", with: "\\'")
    _ = run("window.__nouLog && window.__nouLog('\(escaped)')")
  }

  // Play used to be served by a silent loop that kept the app runnable in the
  // background. Syslog disproved it: iOS 18 suspends the app anyway ("[...] is
  // considered to stop when device locks"), the WebContent process freezes with
  // it, and the silent client can block the video's own session from restarting
  // ("Cannot interrupt others"). The background handoff player is what answers
  // these commands now; the page is only asked when there is no handoff.
  private func playFromCommand() {
    if let player = audio {
      ensureAudioSessionActive()
      player.play()
      playing = true
      return
    }
    ensureAudioSessionActive()
    _ = run("NouTube.play()")
  }

  private func pauseFromCommand() {
    if let player = audio {
      player.pause()
      playing = false
      publish(elapsed: player.currentTime().seconds)
      return
    }
    _ = run("NouTube.pause()")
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
      guard let self, self.owner != nil else { return .noSuchContent }
      self.playFromCommand()
      return .success
    }
    center.pauseCommand.addTarget { [weak self] _ in
      guard let self, self.owner != nil else { return .noSuchContent }
      self.pauseFromCommand()
      return .success
    }
    center.togglePlayPauseCommand.addTarget { [weak self] _ in
      guard let self, self.owner != nil else { return .noSuchContent }
      if self.playing {
        self.pauseFromCommand()
      } else {
        self.playFromCommand()
      }
      return .success
    }
    center.nextTrackCommand.addTarget { [weak self] _ in
      guard let self else { return .noSuchContent }
      // The handoff player holds one track only; skipping ahead is a page job.
      guard self.audio == nil else { return .commandFailed }
      return self.run("NouTube.next()")
    }
    center.previousTrackCommand.addTarget { [weak self] _ in
      guard let self else { return .noSuchContent }
      guard self.audio == nil else { return .commandFailed }
      return self.run("NouTube.prev()")
    }
    center.skipBackwardCommand.preferredIntervals = [10]
    center.skipBackwardCommand.addTarget { [weak self] _ in
      self?.seekFromCommand(by: -10) ?? .noSuchContent
    }
    center.skipForwardCommand.preferredIntervals = [30]
    center.skipForwardCommand.addTarget { [weak self] _ in
      self?.seekFromCommand(by: 30) ?? .noSuchContent
    }
    center.changePlaybackPositionCommand.addTarget { [weak self] event in
      guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
      return self?.seekFromCommand(to: event.positionTime) ?? .noSuchContent
    }
  }

  // Seeking is the one control the handoff player has to serve itself: the page
  // is frozen, and a queued seek would land minutes later.
  private func seekFromCommand(to position: Double) -> MPRemoteCommandHandlerStatus {
    guard let player = audio else {
      return run("NouTube.seekTo(\(position))")
    }
    let target = max(0, min(duration > 0 ? duration : position, position))
    player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    publish(elapsed: target)
    return .success
  }

  private func seekFromCommand(by delta: Double) -> MPRemoteCommandHandlerStatus {
    guard let player = audio else {
      return run("NouTube.seekBy(\(delta))")
    }
    let target = max(0, player.currentTime().seconds + delta)
    player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    publish(elapsed: target)
    return .success
  }
}
