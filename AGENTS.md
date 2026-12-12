# TinyMic

Personal, offline dictation for macOS. The feature set is complete. Maintain correctness, compatibility and efficiency without expanding the product. Do not package or publish a public app release. See [README.md](README.md) for scope and usage.

## Hard requirements

1. **Performance is the product.** Minimize CPU and memory use without sacrificing accuracy, latency or reliability.
   - Target ~0% CPU while idle. No polling, repeating timers, animation or periodic GPU work. The one-shot model expiry is intentional.
   - Minimal resident memory. Measure footprint idle and while dictating; pick engine/model settings from measurements.
   - Never sit in the critical path of the user's typing (keyboard event tap is listen-only, off the main thread, does integer compares only).
   - No per-buffer allocations in the audio path; no SwiftUI updates driven by audio callbacks.
   - Review all code for performance. Verify changes with measurements of CPU (% of one core), memory footprint (MiB) and latency (ms).
2. Native Swift Mac app (Apple Silicon, macOS 26+). Always a background app (`LSUIElement`): never show a Dock icon. “Show in menu bar” controls only the optional status item, off by default. Opening TinyMic again from Spotlight or Applications shows settings. AppKit owns the window and status item; SwiftUI only renders the settings window's content, which is freed on close.
3. Engine: [cohere-metal](https://github.com/BradleyFarquharson/cohere-metal) running Cohere Transcribe 2.0 Nano. [Package.swift](Package.swift) pins the [srav001 fork](https://github.com/srav001/cohere-metal) with TinyMic's patches.
4. Fully offline. No network at runtime.

## Measured decisions (M5, 24 GB) — change only with new measurements

- Model: 8-bit encoder / 4-bit decoder export (`~/.cache/cohere-metal/nano-q8q4`): 35 ms vs 65 ms per 6.5 s clip, 0.06 s vs 0.18 s load, 577 MB vs 1,030 MB GPU memory, same accuracy as standard Nano.
- Load on hotkey press, stop GPU warm-up when recording ends, and release the model on a single cancellable 120 s deadline after finish or cancel. A successful start replaces that deadline with the recording limit. Never wait for expiry on the engine queue. The retained model costs memory (~142 MiB process footprint between dictations) but no periodic work. This avoids reloads, not necessarily paste latency (historically 32.9 vs 33.2 ms).
- The fork keeps the compiled kernels and their 56 pipelines for the life of the process: rebuilding them per load grew GPU memory with every dictation (+13 MB over 200 loads; footprint 34 → 26 MB after 20 dictations) and cost ~9 ms more CPU per load (`tmp/creep/RESULTS.md`).
- Not the 200 MB compact model: similar accuracy (13 languages tested; zh/ko unsettled) and −58 MB while loaded, but +5 ms per paste, and its keep-warm needs an engine fork (app-side GPU work doesn't keep it warm: 53 vs 38 ms). See `tmp/compact/RESULTS.md`.
- Keep-warm every 0.90 s only while recording. Interleaved engine test: ~0.26% CPU vs ~0.34% at 0.75 s, median stop-to-text 33 vs 35 ms. At 0.975 s, two trials hit expensive cold passes. One initial warm-up without repeats cost less CPU but delayed text to 57 ms.
- Paste posts Command down, V down, V up, Command up. Posting only V with the Command flag leaves the system modifier state reporting Command held.
- Mic capture is a raw AUHAL input unit with an `AudioConverter` to 16 kHz, not `AVAudioEngine`: audio lost at the start of a recording 42 ms median vs 82 ms (first after launch ~40 ms vs 154–234 ms), `stop()` 0.1 ms vs 8 ms, 0.20% vs 0.32% CPU while recording.
- The audio unit is set up only once Microphone is granted, never at launch before that: setting up an input unit while the permission prompt is pending blocks the main thread until the user answers.
- `prepareForNextStart()` (device and sample-rate check, ~0.5 ms) runs after the paste, never between release and paste (deferred work there delayed transcription ~60 ms).
- Hotkey taps are listen-only on their own thread: `flagsChanged` always, `keyDown` only while recording (typing otherwise never wakes TinyMic: 300 keys → 0 callbacks, was 60 µs each); ~5 ns per event. Disabling a tap delivers `tapDisabledByUserInput`; the handler only ever re-enables, or it loops at 40% CPU.
- Toggle mode by default (press to start, press to stop; Escape cancels); hold mode is a setting. The dictation stays on the clipboard so Cmd+V pastes it again.
- Permission checks on the press and paste paths use the cached set (a live check costs ~2 ms); only a "no" is re-checked.
- The window opens at launch only when a permission is missing or something failed: opening any window costs ~12 MB that closing does not return.
- Overlay: native Regular Liquid Glass (system transparency, no tint) with the greyscale Silk ribbon and matching Echo icon. Loudness sets height; relative low/mid/high energy sets wavelength. No central rod. User chose 60 fps over 30. Once flat, sleep until an audible audio slice, scale change or dismissal. No silent polling; end the render thread on hide.
- At 288 × 56 px, direct SIMD drawing into three sRGB IOSurfaces beats submitting and waiting for a Metal kernel: 0.152 vs 0.667 ms median draw through layer commit, 16.2 vs 19.7 million instructions/s at 60 fps. The two audio filters run together (0.87 vs 1.80 µs per 512 samples).
- Recorded-speech replay with two-minute retention (no hardware input, global hotkey or paste): 9 MiB on launch, 174 MiB speaking, 142 MiB retained at 0.0027% CPU, 23 MiB after unload. The second clip averaged 1.88% CPU, with 34 ms from stop to text. These are process footprints, not total GPU allocations. See `tmp/proof.md` for local measurements.

## GitHub

- Use only the `srav001` GitHub account for TinyMic and the cohere-metal fork. Check `gh auth status` and switch to `srav001` before any write. Never create, fork or push under any other account.

## Local build and verification

- Export the Nano weights once with the pinned engine's `tools/export.py --encoder-quant q8 --decoder-quant q4 --out ~/.cache/cohere-metal/nano-q8q4`. The app never downloads a model.
- Signing uses a dedicated local keychain, not the Mac login password. Supply its password through `TINYMIC_KEYCHAIN_PASSWORD`, a private single-line `.env.signing` file (mode 600), or the interactive prompt. Never commit signing material.
- `scripts/run.sh --no-launch` builds and signs `build/TinyMic.app` with the stable local identity `TinyMic Dev`. Verify with `codesign --verify --strict build/TinyMic.app`. Without the flag, the script restarts TinyMic from the build directory.
- Only install on request. `scripts/install.sh` replaces `/Applications/TinyMic.app` and restarts it, interrupting any active dictation.
- Permissions the app needs: Microphone, Input Monitoring (hotkey), Accessibility (paste).
- Scratch files, simulations and proof go in `tmp/` (git-ignored). Hold `tmp/.measure-lock` while measuring. Local test scripts and evidence in `tmp/` are not part of a fresh checkout.
- Use recorded speech only. Do not use the microphone, speakers, clipboard, foreground apps or global hotkeys for testing without explicit approval.
- With approval, the local `tmp/e2e/run.sh` test uses TextEdit, the speakers and synthetic Right Option presses to check transcription, clipboard, paste latency, idle CPU and footprint. Options: `MODE=toggle|hold`, `PHRASES_FILE=tmp/e2e/phrases20.txt`.
