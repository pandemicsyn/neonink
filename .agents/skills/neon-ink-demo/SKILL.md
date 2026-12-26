---
name: neon-ink-demo
description: Create or edit Neon Ink product demo videos, feature trailers and social clips with Second Pour as the default music and pacing reference. Use the faster Aurora score for dense feature roundups. Skip routine screenshots, static social cards and general app development.
---

# Neon Ink demo

Read [PRODUCT.md](../../../PRODUCT.md), [ROADMAP.md](../../../ROADMAP.md) and the repo’s current AGENTS.md. Check the target build. Show real interactions in a document. Keep video production separate from PR screenshots. Publish only when requested.

## Choose the pace

Default to [Second Pour](../../../demo/media/Neon-Ink-Second-Pour.mp4) for the sound and feel of a demo. Think of reading in a snowy cabin after a second mug of spiked cocoa. Warm electric piano leaves room for the words. A loose West Coast bass groove and a little holiday percussion give the camera moves a playful swing. Keep it instrumental by default.

Use the [25-second mix](../../../demo/media/Second-Pour.wav) when it fits. For other lengths, follow the same feel. Trim on a musical phrase and let the last chord ring out. For longer cuts, extend a steady passage with a short crossfade or arrange a longer cue. Keep silent clips and GIFs unscored.

Switch to the [Aurora launch score](../../../site/public/neon-ink.mp4) when a larger edit needs a quicker pace to show more features. A long walkthrough of one workflow can stay relaxed. In a roundup, cut on the 120 BPM pulse for quick comparisons and hold longer on text.

## Recognizable cues

- Start with a question someone can answer by watching. In the [original film](../../../site/public/neon-ink.mp4), which of two Aurora notes contains the camera settings?
- Carry one visual through the edit. The glow above the mountain ridge on the opening card reappears in the note and returns on the closing card. Use [the original sky](../../../site/src/assets/aurora.png), near-black ink (#080712), white type and a single pink accent (#ff70be). Leave teal and violet in the illustration. Keep the app chrome authentic.
- Cut directly when the user changes modes. Move the camera when the eye needs directions. Hold the starting view briefly, ease in and out, then give the viewer time to see the result. Keep the active line stable across related shots. Avoid repeated pumping zooms.
- Use the current product language for new cards. The original opening line describes the early reader. For a broader launch use “For everything you write. And everything your agents write.” or open directly on the task. Finish with Neon Ink and neonink.app.

## Capture and sequence

Run `./demo/launch` from the repo root for disposable Iceland libraries. See the [demo walkthrough](../../../demo/README.md). Use [script/screenshot](../../../script/README.md#screenshots) for stills. The original used a 1240 × 800 point window at 2×, Neon dark theme and 19 pt text. Capture real input, scrolls and changes when demonstrating behavior. Crisp window captures also work for deliberate cuts between settled states. For sheets, verify the preview includes the sheet and no other windows or personal data.

Use the Lagoon edit as a timing reference. Follow one document through the changes.

| Second Pour | Picture | Rhythm |
| --- | --- | --- |
| 0–4.5 s | Switch from Midnight to Neon | Start in the app. Ease toward the picker and hold the checkmark. |
| 4.5–7.5 s | Follow the relief model link | Let the new colors register before moving to the link. |
| 7.5–13 s | Open the STL and orbit the terrain | Keep the editor visible behind the sheet. Let the model carry the motion as the drums come in. |
| 13–22.5 s | Add a heading and a bold time in Live mode | Settle on the line before typing. Hold the formatted result. |
| 22.5–25 s | Name and URL | Leave space for the music to resolve. |

### Faster feature roundup

The original Aurora launch edit is the alternate timing reference.

| Original time | What the viewer sees | Edit |
| --- | --- | --- |
| 0–2 s | Aurora, name, one line | Small sky drift. Let the title settle quickly. |
| 2–6 s | Libraries, then Quick Open | Pull back to establish the workspace. Jump closer for typing. |
| 6–9 s | The matching note opens | Push from three panes into the photo and heading, about 1.8×. |
| 9–11 s | Find ISO | Pan from query to highlighted cell at fixed scale. |
| 11–15 s | Source and focused reading | Use hard cuts on the same passage. |
| 15–20 s | Report and Appearance | Reveal the chart, then pan to the palette choices. |
| 20–23 s | Six palettes | One cut per beat. Lock the text and image in place. |
| 23–26 s | Name and URL | Resolve the music and hold through the decay. |

For a shorter edit keep one complete action, its visible result and a clean ending. Reserve rapid cuts for instantly recognizable changes. A reviewer reading a comment needs longer than someone comparing colors.

## Reproduce the look and sound

Run from the repository root with uv. For a 25-second cut, adapt the [Lagoon shot list](lagoon.json) with fresh captures. The example uses the finished reference to demonstrate the timing and soundtrack without generating new music.

```sh
skill=.agents/skills/neon-ink-demo
out=$(mktemp -d)
uv run "$skill/scripts/cut.py" "$skill/lagoon.json" "$out/demo.mp4" --music demo/media/Second-Pour.wav
echo "$out/demo.mp4"
```

- **Faster Aurora score** — For a 26-second edit pass `--music site/public/neon-ink.mp4` directly. This copies its stereo AAC track without re-encoding. The original contains music only. Check before reusing if that file changes.
- **Alternate Aurora lengths** — [score.py](scripts/score.py) renders the original composition at 48 kHz. Choose even durations from 8 to 120 seconds. Variation 0 recreates the launch motif. Variations 1–3 change the pluck pattern. The ending lands three seconds before the finish. Match the music duration to the cut. The editor truncates longer audio and leaves shorter tracks silent at the end.
- **Picture** — Use [lagoon.json](lagoon.json) for the relaxed cut or [themes.json](themes.json) for a 14-second rapid comparison. Copy the shot list into the output folder and edit it. Paths resolve from the working directory. Each shot has a `file` and `seconds`. For recordings, `in` skips to the source time in seconds. [cut.py](scripts/cut.py) discards source audio. Use a separate mix if speech or UI sounds matter.
- **Camera** — `from` and `to` are [center x, center y, crop width] in source pixels measured from the upper left. For a 2× capture, double point coordinates. Omit `to` for a hold. Omit both for a centered crop. `hold` and `settle` reserve seconds before and after the move. The helper interpolates with the original quintic easing and clamps to image edges.
- **Delivery** — Default to the film’s 1440 × 1080 at 30 fps for readable feed crops. Use `--wide` for 1920 × 1080 at 60 fps and reframe each shot for the new aspect ratio. Rebuild any title cropped by the wider frame. Keep temporary media outside Git.

Watch the full edit with sound and muted when possible. Check the first and last frames of each move at phone size, especially labels, selections, cursors and menu overlays. Verify duration, H.264 picture, stereo AAC and a clean tail. Second Pour measures about −16 LUFS integrated and −1.4 dB true peak. Disclose sampled checks if full playback was unavailable.
