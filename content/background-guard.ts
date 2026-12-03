import { log } from './utils'

// YouTube stops background playback on purpose: mobile web pauses for
// non-premium users when it believes the page is hidden, and inactivity
// prompts ("Video paused. Continue watching?", ytmusic-you-there-renderer)
// pause after a few hours. The WebView reports itself as always visible, so
// the page can't tell it is backgrounded — but the native side can, and it
// mirrors the real app visibility into window.NouTubeBackground
// (NouTubeView.onWindowVisibilityChanged).
//
// While the app is in the background the user cannot reach the page, so a
// pause that the user did not ask for -- through NouTube.pause() (media
// notification, bluetooth, sleep timer) or the page's own Media Session
// handlers (see guardMediaSessionHandlers) -- and that is not an audio
// interruption (call, another app playing — NouTubeI.canAutoResume) can only
// come from YouTube itself: dismiss the prompt if one is shown and resume.

const PLAYING = 1
const PAUSED = 2

// 0.25 s of 8 kHz 8-bit mono silence. Playing this while paused in the
// background keeps WebKit's audio session active so iOS does not suspend the
// page — without it, a Bluetooth/lock-screen resume after a few minutes
// lands in a frozen WebContent process and NouTube.play() never runs.
const SILENT_LOOP = (() => {
  const bytes = new Uint8Array(44 + 2000)
  bytes.set([82, 73, 70, 70, 244, 7, 0, 0, 87, 65, 86, 69, 102, 109, 116, 32, 16, 0, 0, 0, 1, 0, 1, 0, 64, 31, 0, 0, 64, 31, 0, 0, 1, 0, 8, 0, 100, 97, 116, 97, 208, 7, 0, 0])
  bytes.fill(0x80, 44)
  let s = ''
  for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i])
  return 'data:audio/wav;base64,' + btoa(s)
})()

let keepaliveAudio: HTMLAudioElement | null = null
const setKeepalive = (active: boolean) => {
  if (typeof Audio !== 'function') return
  if (active) {
    if (!keepaliveAudio) {
      keepaliveAudio = new Audio(SILENT_LOOP)
      keepaliveAudio.loop = true
    }
    Promise.resolve(keepaliveAudio.play()).catch(() => {})
  } else {
    keepaliveAudio?.pause?.()
  }
}

const bridgeToken = () => window.NouTubeToken || ''

let appPaused = false
let wasPlaying = false
let pausedByInterruption = false
let pausedTicks = 0
let resumeAttempts = 0
let lastUserInteractionAt = 0

const isBackground = () => window.NouTubeBackground === true

function confirmYouThereDialogs() {
  // "Continue watching?" prompts. Only click when the dialog has exactly one
  // button, so a wrong guess is impossible; with more buttons playVideo()
  // below resumes playback just as well and YouTube drops the prompt itself.
  for (const selector of ['ytmusic-you-there-renderer', 'ytm-confirm-dialog-renderer']) {
    const dialog = document.querySelector(selector)
    if (!dialog) {
      continue
    }
    const buttons = dialog.querySelectorAll('button')
    if (buttons.length === 1) {
      ;(buttons[0] as HTMLElement).click()
      return true
    }
    // A dialog left in the DOM but not clickable must not hide the next one.
  }
  return false
}

// The transport controls -- headphone button, lock screen, Control Center --
// do not all arrive through NouTube.pause(). WebKit hands the press to the
// page's own Media Session handlers, and YouTube registers a full set of them,
// so on iOS that pause never touches the app's own play/pause at all. It also
// never reaches the capture listener below, which only records a pause while
// the app is in the foreground. Left unattributed it looks exactly like the
// YouTube background pause this guard exists to undo, and the poll plays the
// video again a tick later: one press, paused and then resumed on its own.
//
// Wrapping the registration is what tells the two apart, and it has to be in
// place before YouTube registers: it does that while its own early scripts
// run, which is before DOMContentLoaded and so before the rest of this guard
// is installed. main.ts calls this at document start for that reason.
export function guardMediaSessionHandlers() {
  const session = navigator.mediaSession as any
  if (!session?.setActionHandler || session.__nouGuardedHandlers) {
    return
  }
  // WebKit can collect the JS wrapper for navigator.mediaSession whenever
  // nothing holds it, and the patch below goes with it -- the handler it
  // installs is an own property of that wrapper, so a collected one comes back
  // bare and every press lands unmarked again. Keeping the reference is what
  // makes the patch outlive it.
  ;(window as any).__nouMediaSession = session
  const original = session.setActionHandler.bind(session)
  session.setActionHandler = (action: string, handler: ((details: unknown) => void) | null) => {
    if (!handler || (action !== 'play' && action !== 'pause')) {
      return original(action, handler)
    }
    return original(action, (details: unknown) => {
      // The user asked for this through the system controls, so the episode is
      // theirs however long it lasts -- the same standing NouTube.pause() has.
      appPaused = action === 'pause'
      return handler(details)
    })
  }
  session.__nouGuardedHandlers = true
}

export function installBackgroundGuard() {
  guardMediaSessionHandlers()

  // On iOS WebKit pauses the media itself when the app is backgrounded, and
  // its notification observer is older than the native one that mirrors the
  // real state into window.NouTubeBackground, so that pause usually reaches
  // the page while it still looks foregrounded. A pause the user asked for
  // always follows a real interaction (a tap on the pause control, the k
  // key); one without is WebKit's or YouTube's own and must stay resumable.
  for (const type of ['pointerdown', 'touchstart', 'click', 'keydown']) {
    document.addEventListener(
      type,
      () => {
        lastUserInteractionAt = Date.now()
      },
      true,
    )
  }

  // Track pauses the app itself asked for (media notification, bluetooth,
  // sleep timer): those episodes are never fought, however long they last.
  const nouTube = window.NouTube as any
  if (nouTube && !nouTube.__nouGuardedPause) {
    const originalPause = nouTube.pause.bind(nouTube)
    const originalPlay = nouTube.play.bind(nouTube)
    nouTube.pause = () => {
      appPaused = true
      return originalPause()
    }
    nouTube.play = () => {
      appPaused = false
      return originalPlay()
    }
    nouTube.__nouGuardedPause = true
  }

  // A pause from YouTube's own controls bypasses NouTube.pause(). Record it
  // synchronously while the app is visible -- but only when it followed an
  // interaction -- so immediately backgrounding the app cannot race the
  // polling loop below and restart user-paused playback, while WebKit's own
  // backgrounding pause (which wins that race) still can be resumed.
  document.addEventListener(
    'pause',
    (event) => {
      const player = document.getElementById('movie_player')
      if (event.target instanceof Node && player?.contains(event.target)) {
        if (!isBackground()) {
          if (Date.now() - lastUserInteractionAt < 700) {
            appPaused = true
          }
        } else if (!appPaused && wasPlaying) {
          setTimeout(checkAndResumeBackgroundPlayback, 150)
        }
      }
    },
    true,
  )

  // Playback that starts right before the app is backgrounded would otherwise
  // not be seen by the poll below at all, and a YouTube pause in that window
  // would look like a video that was never playing.
  for (const type of ['play', 'playing']) {
    document.addEventListener(
      type,
      (event) => {
        const player = document.getElementById('movie_player')
        if (event.target instanceof Node && player?.contains(event.target)) {
          appPaused = false
          wasPlaying = true
        }
      },
      true,
    )
  }

  const checkAndResumeBackgroundPlayback = () => {
    const player = document.getElementById('movie_player') as any
    if (!player?.getPlayerState) {
      setKeepalive(false)
      return
    }

    const state = player.getPlayerState()
    // Nothing playing while backgrounded: hold a silent looping player so
    // iOS keeps the page (and with it the app) runnable. Without it the
    // WebContent process is suspended after a few minutes of background
    // silence, and the next play press from the headphones or lock screen
    // is delivered but its NouTube.play() never executes.
    setKeepalive(isBackground() && wasPlaying && state !== PLAYING)
    if (state === PLAYING) {
      appPaused = false
      wasPlaying = true
      pausedByInterruption = false
      pausedTicks = 0
      resumeAttempts = 0
      return
    }

    if (!isBackground()) {
      // The user can interact with the page again; whatever is paused now is
      // their business.
      wasPlaying = false
      pausedByInterruption = false
      pausedTicks = 0
      resumeAttempts = 0
      return
    }

    if (state !== PAUSED || !wasPlaying || appPaused || pausedByInterruption) {
      return
    }
    pausedTicks++
    // WebKit re-pauses a backgrounded media element every few minutes unless
    // it is in PiP, so a single backgrounding episode needs many resumes, not
    // three: each return to PLAYING resets this counter, and pauses the user
    // asked for never get here (appPaused / NouTube.pause()).
    if (resumeAttempts >= 60) {
      return
    }
    if (window.NouTubeI?.canAutoResume?.(bridgeToken()) === false) {
      // Our own stream lingers as "active" for ~10s after a pause, so give it
      // a few ticks to clear. Still blocked after that means a call or another
      // app really took the audio over: stay paused for good — if the
      // interruption ends, the user resumes from the media notification, not us.
      if (pausedTicks >= 6) {
        pausedByInterruption = true
      }
      return
    }

    resumeAttempts++
    const dismissed = confirmYouThereDialogs()
    log(`background guard: resuming (attempt ${resumeAttempts}, dialog: ${dismissed})`)
    player.playVideo?.()
  }

  ;(window as any).__nouCheckBackgroundResume = checkAndResumeBackgroundPlayback
  setInterval(checkAndResumeBackgroundPlayback, 5000)
}
