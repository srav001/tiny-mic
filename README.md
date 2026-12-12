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

While I speak, a greyscale ribbon moves across a Liquid Glass pill. Louder sounds make the wave taller, and higher frequencies bring out finer ripples.

TinyMic runs in the background without a Dock icon. The menu bar icon is optional. Open TinyMic again from Spotlight or Applications to change settings or quit.

## Keeping it small

TinyMic runs on Apple silicon with macOS 26 or later. It loads Cohere Transcribe 2.0 Nano when I start dictating. Each dictation resets a two-minute countdown, so I can dictate again without reloading the model. The model sits idle between dictations and unloads when the countdown ends.

TinyMic uses [my fork of cohere-metal](https://github.com/srav001/cohere-metal), based on [Bradley Farquharson’s original cohere-metal](https://github.com/BradleyFarquharson/cohere-metal). The fork compiles the Metal kernels once and reuses them across model loads. That keeps reloads fast and avoids memory growth over repeated dictations.
