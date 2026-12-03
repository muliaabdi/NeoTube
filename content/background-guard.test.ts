import { afterAll, beforeAll, describe, expect, it } from 'bun:test'

// No DOM engine in bun, so events are dispatched straight into the
// document-level capture listeners installBackgroundGuard registers.
class FakeNode {}
const video = new FakeNode() as any
let playVideoCalls = 0
const player = {
  contains: () => true,
  getPlayerState: () => 2, // PAUSED
  playVideo: () => {
    playVideoCalls++
  },
} as any

type Listener = (event: any) => void
const listeners: Record<string, Listener[]> = {}
const dispatch = (type: string) => {
  for (const fn of listeners[type] ?? []) {
    fn({ target: video, stopImmediatePropagation: () => {} })
  }
}

// installBackgroundGuard arms a looping silent <audio> while paused in the
// background so iOS cannot suspend the page; this stands in for it.
const audioElements: any[] = []
class FakeAudio {
  loop = false
  src = ''
  playCalls = 0
  paused = true
  constructor(src?: string) {
    if (src) this.src = src
    audioElements.push(this)
  }
  play() {
    this.playCalls++
    this.paused = false
    return Promise.resolve()
  }
  pause() {
    this.paused = true
  }
}

const fakeDocument: any = {
  location: { host: 'm.youtube.com', pathname: '/watch' },
  addEventListener: (type: string, fn: Listener) => {
    ;(listeners[type] ??= []).push(fn)
  },
  getElementById: (id: string) => (id === 'movie_player' ? player : null),
  querySelector: () => null,
}
const fakeWindow: any = { NouTubeBackground: false }

let guard: typeof import('./background-guard')
beforeAll(async () => {
  const realSetInterval = (globalThis as any).setInterval
  ;(globalThis as any).setInterval = () => 0
  ;(globalThis as any).Node = FakeNode
  ;(globalThis as any).Audio = FakeAudio
  Object.assign(globalThis, { document: fakeDocument, window: fakeWindow, navigator: {} })
  try {
    guard = await import('./background-guard')
    guard.installBackgroundGuard()
  } finally {
    ;(globalThis as any).setInterval = realSetInterval
  }
})

afterAll(() => {
  delete (globalThis as any).document
  delete (globalThis as any).window
  delete (globalThis as any).Node
  delete (globalThis as any).Audio
})

const goBackground = () => {
  fakeWindow.NouTubeBackground = true
  ;(fakeWindow as any).__nouCheckBackgroundResume()
}

describe('background guard pause attribution', () => {
  it('resumes a WebKit backgrounding pause that raced the NouTubeBackground flag', () => {
    fakeWindow.NouTubeBackground = false
    dispatch('playing')
    // WebKit pauses the media as the app backgrounds; its notification
    // observer is older than ours, so this pause lands before the
    // window.NouTubeBackground flag does.
    dispatch('pause')
    goBackground()
    expect(playVideoCalls).toBe(1)
  })

  it('keeps resuming across many WebKit re-pauses in one backgrounding episode', async () => {
    fakeWindow.NouTubeBackground = false
    dispatch('playing')
    goBackground()
    for (let i = 0; i < 5; i++) {
      dispatch('pause')
      ;(fakeWindow as any).__nouCheckBackgroundResume()
    }
    // Flush the 150ms pause -> check timers inside this test so they do not
    // leak into other files that run without the document stub.
    await new Promise((resolve) => setTimeout(resolve, 250))
    expect(playVideoCalls).toBeGreaterThanOrEqual(5)
  })

  it('keeps a pause the user just asked for paused after backgrounding', () => {
    const before = playVideoCalls
    fakeWindow.NouTubeBackground = false
    dispatch('playing')
    dispatch('pointerdown')
    dispatch('pause')
    goBackground()
    expect(playVideoCalls).toBe(before)
  })

  it('runs a silent keepalive while paused in the background and stops it when playback resumes', () => {
    fakeWindow.NouTubeBackground = false
    ;(fakeWindow as any).__nouCheckBackgroundResume()
    const el = audioElements[audioElements.length - 1]
    expect(el).toBeTruthy()
    expect(el.paused).toBe(true)
    expect(el.loop).toBe(true)
    expect(el.src.startsWith('data:audio/wav')).toBe(true)
    dispatch('playing')
    dispatch('pointerdown')
    dispatch('pause')
    goBackground()
    expect(el.paused).toBe(false)
    expect(el.playCalls).toBeGreaterThan(0)
    player.getPlayerState = () => 1
    ;(fakeWindow as any).__nouCheckBackgroundResume()
    expect(el.paused).toBe(true)
    player.getPlayerState = () => 2
  })
})
