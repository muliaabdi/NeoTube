import { log } from './utils'

// The page hands the audio track of the video it is playing to the native
// player when the app goes to the background. WebKit stops its own audio the
// moment the page is frozen, while a real AVPlayer keeps the app running and
// the lock screen controls talking to it -- the silent loop and
// Picture-in-Picture both lost the app to suspension within minutes
// (syslog 2026-12-07).

const getPlayer = (): any => document.getElementById('movie_player')

const audioFormat = () => {
  const formats: any[] = getPlayer()?.getPlayerResponse?.()?.streamingData?.adaptiveFormats ?? []
  return (
    formats
      // AVPlayer has no Opus/WebM support, so the m4a track is the only one.
      .filter((f) => typeof f?.mimeType === 'string' && f.mimeType.startsWith('audio/mp4') && f.url)
      .sort((a, b) => (b.bitrate ?? 0) - (a.bitrate ?? 0))[0] ?? null
  )
}

const backgroundAudioSource = (): string => {
  // Only a video that was actually playing when the app left has something to
  // hand over: browsing, or a pause the user asked for, must stay silent.
  if (!(window as any).NouTubeBackground || !(window as any).__nouWasPlaying) {
    log('background audio: nothing was playing')
    return ''
  }
  const format = audioFormat()
  if (!format) {
    log('background audio: no m4a track in the player response')
    return ''
  }
  const details = getPlayer()?.getPlayerResponse()?.videoDetails ?? {}
  return JSON.stringify({
    url: format.url,
    position: getPlayer()?.getCurrentTime?.() ?? 0,
    duration: Number(details.lengthSeconds ?? 0),
    title: details.title ?? '',
    author: details.author ?? '',
  })
}

// Back from the background: the native player held the position while the page
// was frozen, so seek first and only then let the watch page resume.
const resumeFromBackground = (position: number) => {
  try {
    getPlayer()?.seekTo?.(position, true)
  } catch (e) {
    log('background audio: seek failed', e)
  }
  window.NouTube?.play?.()
}

export function installBackgroundAudio() {
  const root = window as any
  root.__nouAudioSource = backgroundAudioSource
  root.__nouResumeFromBackground = resumeFromBackground
  root.__nouLog = (message: string) => log(message)
}
