import { afterAll, beforeAll, describe, expect, it } from 'bun:test'

import { installBackgroundAudio } from './background-audio'

const player: any = {
  getPlayerResponse: () => ({
    streamingData: {
      adaptiveFormats: [
        { mimeType: 'audio/webm; codecs="opus"', bitrate: 160000, url: 'https://x/opus' },
        { mimeType: 'audio/mp4; codecs="mp4a.40.2"', bitrate: 128000, url: 'https://x/low' },
        { mimeType: 'audio/mp4; codecs="mp4a.40.5"', bitrate: 256000, url: 'https://x/high' },
      ],
    },
    videoDetails: { lengthSeconds: '300', title: 'Judul', author: 'Kanal' },
  }),
  getCurrentTime: () => 42.5,
}

const fakeDocument: any = {
  getElementById: (id: string) => (id === 'movie_player' ? player : null),
}
const fakeWindow: any = { NouTubeBackground: false }

beforeAll(() => {
  Object.assign(globalThis, { document: fakeDocument, window: fakeWindow })
  installBackgroundAudio()
})

afterAll(() => {
  delete (globalThis as any).document
  delete (globalThis as any).window
})

describe('background audio handoff', () => {
  it('hands nothing over when the app is still in the foreground', () => {
    fakeWindow.NouTubeBackground = false
    fakeWindow.__nouWasPlaying = true
    expect(fakeWindow.__nouAudioSource()).toBe('')
  })

  it('hands nothing over when no video was playing', () => {
    fakeWindow.NouTubeBackground = true
    fakeWindow.__nouWasPlaying = false
    expect(fakeWindow.__nouAudioSource()).toBe('')
  })

  it('hands over the highest quality m4a track with the page position', () => {
    fakeWindow.__nouWasPlaying = true
    const source = JSON.parse(fakeWindow.__nouAudioSource())
    expect(source.url).toBe('https://x/high')
    expect(source.position).toBe(42.5)
    expect(source.duration).toBe(300)
    expect(source.title).toBe('Judul')
    expect(source.author).toBe('Kanal')
  })

  it('hands nothing over when the player only offers opus', () => {
    const original = player.getPlayerResponse
    player.getPlayerResponse = () => ({
      streamingData: { adaptiveFormats: [{ mimeType: 'audio/webm; codecs="opus"', url: 'https://x/opus' }] },
    })
    expect(fakeWindow.__nouAudioSource()).toBe('')
    player.getPlayerResponse = original
  })
})
