# TinyMic

I built TinyMic for one job: turn speech into text wherever I’m typing on my Mac. It uses a local speech model, so dictation works offline. The goal is fast transcription, low memory use, and near-zero CPU use between dictations.

<p align="center">
  <img src="docs/images/light.png" width="32%" alt="TinyMic’s greyscale ribbon on Liquid Glass over a light blue background">
  <img src="docs/images/sunset.png" width="32%" alt="The ribbon dipping in the middle over a sunset landscape">
  <img src="docs/images/dark.png" width="32%" alt="The ribbon rising into a broad wave over a dark blue background">
</p>

**TinyMic is for my personal use only. The feature set is complete.** I’ll fix bugs and improve efficiency, but I won’t add features or release TinyMic publicly as an app.

## How it works

1. Put the cursor where the text should go.
2. Press **Right Option**, speak, then press it again. **Escape** cancels.
3. TinyMic transcribes the recording on the Mac and pastes the text at the cursor. The text stays on the clipboard.

If audio or video is playing when I start dictating, TinyMic pauses it, then resumes it after the text is pasted or when I cancel. It only resumes what it paused.

For longer recordings, TinyMic transcribes complete sections while I speak and pastes once, after I stop. Changes to **Keep fillers** during a recording apply to the next one.

If I switch apps while TinyMic finishes, I can paste the text myself with **Cmd+V**. If copying fails or the clipboard changes before the paste, the text is still available under **Last dictation** in settings.

A short rising chime means the mic is recording. A falling chime means it has stopped, including when I cancel.

While I speak, a greyscale ribbon moves across a Liquid Glass pill. Louder sounds make the wave taller, and higher frequencies bring out finer ripples.

TinyMic runs in the background without a Dock icon. The menu bar icon is optional. Open TinyMic again from Spotlight or Applications to change settings or quit.

## Keeping it small

TinyMic runs on Apple silicon with macOS 26 or later. It loads Cohere Transcribe 2.0 Nano when I start dictating. Each dictation resets a two-minute countdown, so I can dictate again without reloading the model. The model sits idle between dictations and unloads when the countdown ends.

TinyMic uses [my fork of cohere-metal](https://github.com/srav001/cohere-metal), based on [Bradley Farquharson’s original cohere-metal](https://github.com/BradleyFarquharson/cohere-metal). The fork compiles the Metal kernels once and reuses them across model loads. That keeps reloads fast and avoids memory growth over repeated dictations.

## Performance baseline

I measured a release build on an **Apple M5 with 24 GB of memory**, running macOS 27.3.1. The model was Cohere Transcribe 2.0 Nano with an 8-bit encoder and a 4-bit decoder, using [this revision of cohere-metal](https://github.com/srav001/cohere-metal/commit/7106cb6117c6bc922780ef7d456ee28f545f141a).

| Recording | Runs | Stop to final text | Peak memory | CPU (% of one core) |
|---|---:|---:|---:|---:|
| 8 seconds | 12 | 36.7 ms | 171.5 MiB | 1.30% |
| 8 seconds, settings open | 8 | 37.3 ms | 180.3 MiB | 1.39% |
| 1 minute | 6 | 115.5 ms | 178.4 MiB | 1.71% |
| 10 minutes | 2 | 93.0 ms | 179.5 MiB | 1.29% |

These are medians from recorded English speech replayed in real time. CPU covers the full cycle from start to final text. Memory is the process footprint, including the test harness, not total GPU allocation. The tests used the real model and ribbon but excluded microphone hardware, chime playback and delivery into another app.

**Why can ten minutes finish faster than one?** Once TinyMic has more than 35 seconds of audio, it can transcribe a complete section while I keep speaking. The wait after stop depends on how much speech is left. On the ten-minute clip, this cut the wait from 3.88 seconds to 93 ms and peak memory from 210.9 to 179.5 MiB. CPU went from 1.21% to 1.29% of one core. All 56 transcript comparisons matched the previous approach byte for byte.

### Between dictations

- **Background launch:** 8.1 MiB median across 12 launches with settings closed.
- **Model ready for reuse:** after a ten-minute recording, TinyMic held 140.2 MiB and used 0.0018% of one core over 99 idle seconds. The ribbon drew no frames.
- **After unloading:** in that run, the model unloaded 121 seconds after dictation. Thirteen seconds later, TinyMic used 26.4 MiB and 0.0037% of one core.
