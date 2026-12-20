---
name: neon-ink-demo
description: Create or edit Neon Ink product demo videos, feature trailers and social clips in the Aurora launch style. Use for shot planning, capture, beat-matched zooms and the original synth score. Skip routine screenshots, static social cards and general app development.
---

# Neon Ink demo

Read [PRODUCT.md](../../../PRODUCT.md), [ROADMAP.md](../../../ROADMAP.md) and the repo’s current AGENTS.md. Check the target build. Show the actual behavior of one feature in a real document. Keep video production separate from PR screenshots. Publish only when requested.

## Recognizable cues

- Start with a question someone can answer by watching. In the [original film](../../../site/public/neon-ink.mp4), which of two Aurora notes contains the camera settings?
- Carry one visual through the edit. The glow above the mountain ridge on the opening card reappears in the note and returns on the closing card. Use [the original sky](../../../site/src/assets/aurora.png), near-black ink (#080712), white type and a single pink accent (#ff70be). Leave teal and violet in the illustration. Keep the app chrome authentic.
- Use a quiet instrumental pulse, no narration by default. The original is 120 BPM in 4/4. One beat is 0.5 seconds, one bar is 2 seconds. Bass and kick mark the edits. Wide pads and short stereo plucks keep movement under still text.
- Cut directly when the user changes modes. Move the camera when the eye needs directions. Hold the starting view briefly, ease in and out, then give the viewer time to see the result. Keep the active line stable across related shots. Avoid repeated pumping zooms.
- Use the current product language for new cards. The original opening line describes the early reader. For a broader launch use “For everything you write. And everything your agents write.” or open directly on the task. Finish with Neon Ink and neonink.app.

## Capture and sequence

Run `./demo/launch` from the repo root for disposable Iceland libraries. See the [demo walkthrough](../../../demo/README.md). Use Cap for native capture. The original used a 1240 × 800 point window at 2×, Neon dark theme and 19 pt text. Capture real input, scrolls and changes when demonstrating behavior. Crisp window captures also work for deliberate cuts between settled states. For sheets, verify the preview includes the sheet and no other windows or personal data.

Use this timing as a reference, adapting the middle to the new story.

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

Run from the repository root. The helpers use inline Python dependencies with uv. This 14-second calibration edit reuses the historical launch cards and existing screenshots. Use fresh captures for new product claims.

```sh
skill=.agents/skills/neon-ink-demo
out=$(mktemp -d)
uv run "$skill/scripts/score.py" "$out/theme.wav" --seconds 14 --variation 2
uv run "$skill/scripts/cut.py" "$skill/themes.json" "$out/demo.mp4" --music "$out/theme.wav"
echo "$out/demo.mp4"
```

- **Exact original music** — For a 26-second edit pass `--music site/public/neon-ink.mp4` directly. This copies its stereo AAC track without re-encoding. The original contains music only. Check before reusing if that file changes.
- **New lengths** — [score.py](scripts/score.py) renders the original composition at 48 kHz. Choose even durations from 8 to 120 seconds. Variation 0 recreates the launch motif. Variations 1–3 change the pluck pattern. The ending lands three seconds before the finish. Match the music duration to the cut. The editor truncates longer audio and leaves shorter tracks silent at the end.
- **Picture** — Copy [themes.json](themes.json) into the output folder and edit it. Paths resolve from the working directory. Each shot has a `file` and `seconds`. For recordings, `in` skips to the source time in seconds. [cut.py](scripts/cut.py) discards source audio. Use a separate mix if speech or UI sounds matter.
- **Camera** — `from` and `to` are [center x, center y, crop width] in source pixels measured from the upper left. For a 2× capture, double point coordinates. Omit `to` for a hold. Omit both for a centered crop. `hold` and `settle` reserve seconds before and after the move. The helper interpolates with the original quintic easing and clamps to image edges.
- **Delivery** — Default to the film’s 1440 × 1080 at 30 fps for readable feed crops. Use `--wide` for 1920 × 1080 at 60 fps and reframe each shot for the new aspect ratio. Rebuild any title cropped by the wider frame. Keep temporary media outside Git.

Watch the full edit with sound and muted when possible. Check the first and last frames of each move at phone size, especially labels, selections, cursors and menu overlays. Verify duration, H.264 picture, stereo AAC and a clean tail. The reference measures about −15 LUFS integrated and −1.6 dB true peak. Disclose sampled checks if full playback was unavailable.
