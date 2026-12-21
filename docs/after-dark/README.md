# Neon Ink after dark

Open [the interactive briefing](index.html) locally in a browser. The file includes the artwork, shader and all three soundtracks so you can send it around on its own. This is a design study. It uses sample content, simulates the folder picker and leaves the native app and your files alone.

## Implementation

Follow the [three-milestone plan](implementation-plan.md) for Getting Started, the main UI and copy. It includes dependencies, design decisions and acceptance checks for each milestone.

## Copy audit

Open **Copy audit** in the [interactive briefing](index.html#copy-audit) or [read the full review on GitHub](copy-audit.md). Search 102 app entries and 30 Astro landing page entries by wording, source file, area or priority. Start with **First** for decisions involving unsaved work, agent access and approval. **Keep** marks wording worth preserving. The mockups remain design experiments.

## Walk through the study

1. **Onboarding.** Press Play music and switch tracks while the same sky moves. Try Return, the arrow keys and Skip to sample. Preview the same paragraph in different palettes, then choose a folder or explore a sample note.
2. **Reader scenes.** Try the ridge at 2× and then 0.5×. Lower Light to 25% and pause. Does the scene still feel like Neon Ink? Compare it with the empty folder, clear Inbox, unsuccessful search and quiet days.
3. **Reading.** Open a note and watch the landscape leave. Replay the simulated slow opening to see a loading ribbon after 350 ms. A fast open needs no flourish.
4. **Theme studio.** Try Ember, Glacier and Rose dawn. Change just one ribbon, switch between Automatic and Handpicked, then try Plain background. Save colours downloads a design sketch in JSON. It is not an importable Neon Ink theme.

## What makes it ours

The [launch film](../../site/public/neon-ink.mp4) opens and closes on the same mountain range. The [landing page](../../site/src/pages/index.astro) gives the sky motion. Bring that place inside the app, with the widest, brightest view at first launch. Let the document take over completely when someone starts reading.

Bear’s astronaut turns an unused pane into a place to explore. Todoist’s flower gives a clear next action a friendly setting. Cap’s drifting clouds, sound control and keyboard navigation make the first minute feel intentional. For Neon Ink, the recognisable details are the shape of the ridge, the fine strands of light and the stillness below them.

We explored illustrated scenes, delicate monochrome linework and a recurring companion. A moth, firefly, arctic fox and living ink drop were early ideas. The sleeping fox felt out of place. The cabin and telescope looked oversized against the mountains, especially in Porcelain. We dropped all three from the mockups. Keep the sense of one world by changing the viewpoint, light and water instead.

| Moment | View and purpose |
| --- | --- |
| First launch | Full sky, app icon and a single invitation to get started. Music is optional. |
| Nothing selected | A low ridge and discreet Quick Open shortcut (⌘K). Leave generous space. |
| Empty folder | A clearing among pines. Say “This folder is empty” and explain how to add a file. Offer Show in Finder. |
| Inbox clear | A reflection in a still lake. “All caught up” needs no button. |
| No search results | A lower horizon leaves room for the query and Clear search. |
| Nothing recently changed | Taller trees frame a sheltered valley. Explain when changes will appear. |
| Reading | Remove the scenery. Keep colour in the document typography and controls. |

Use one explanation per window. The list can give a count while the reader offers the next action. Avoid terms like “scope”. An empty folder and an unsuccessful search need different remedies.

## First launch and sound

Try a three-step welcome, reading palette and folder choice. Compare that with going straight from the welcome to the folder choice if the palette slows people down. Make the sample easy to reach. Explain that adding a folder leaves the files in place and that agent access starts off. Defer agent setup until someone wants to share a library.

The two original 40-second ElevenLabs Music v2.5 instrumentals are also included separately for reuse. Tempos below are prompt targets. No selection is final.

| Track | Direction |
| --- | --- |
| [Night Desk](Neon-Ink-Night-Desk.mp3) | 64 BPM lo-fi chill-hop. Warm Rhodes ninth chords, a three-note phrase, upright bass and a sparse brushed groove. |
| [Slow Lights](Neon-Ink-Slow-Lights.mp3) | 56 BPM atmospheric electronica. Soft synth swells, glassy plucks and felt piano with no drum kit. |
| Original launch film | The 26-second instrumental extracted from the film is embedded for comparison. Its faster pace suits the demo. |

Keep playback opt-in, easy to pause and confined to setup. Check repeated loops and the handoff into the reader before choosing a track. Consider a short audio fade on entry.

## Theme proposal

Existing themes should work without edits. Automatic derives scenery from the reader background and accent. Handpicked adds four optional colours for two aurora ribbons, distant peaks and the foreground forest. Derive the intervening layers by blending. Explore a separate sky colour only if the reader background proves limiting. Preserve text contrast above the light. Test light, dark, low-contrast and increased-contrast appearances.

Keep motion speed, pause, intensity and the option to hide scenery under the reader’s control. A shared theme should never override accessibility preferences. The [current theme model](../../Sources/NeonInkCore/ThemeModels.swift) is unchanged.

## Native motion and energy proposal

The HTML adapts the [site shader](../../site/src/scripts/aurora.frag) with colour controls. WebGL is required for moving ribbons. The browser study does not implement the native power policy below.

For macOS, port the curtain calculations to Metal. Draw a limited sky region, cache the stars and terrain at display resolution, and test a lower resolution for the soft light. Pass colours and elapsed time to the shader. Change speed through elapsed time independently of frame rate. The existing [Metal view](../../Sources/NeonInk/Views/RichDocuments/STLMetalView.swift) is a reference for on-demand drawing. The [loading ribbon](../../Sources/NeonInk/Views/ReaderAurora.swift) is a separate SwiftUI effect.

| Condition | Proposed behaviour |
| --- | --- |
| First launch | Try 30 fps. Fade in over two seconds. |
| Visible empty reader | Try 15–20 fps. Keep the landscape fixed. |
| 30 seconds without interaction | Gradually slow the ribbons. |
| 60 seconds | Begin a ten-second fade of the light only. |
| 70 seconds | Keep the stars, trees and mountains. Stop the draw loop. |
| Meaningful interaction resumes | Gently restore the light over two seconds if animation is enabled. |
| Document opens, app hides, window minimizes or becomes fully obscured | Stop drawing immediately. Do not wait for the idle timeout. |
| Reduce Motion, Low Power Mode or manual pause | Use a still scene. Never resume against the reader’s preference. |

Observe window visibility and app state. Use an inactivity deadline reset by real input in the window. Avoid polling and stop scheduling frames when idle. On return, check visibility, document state and accessibility preferences before resuming. These frame rates are starting points. Profile CPU, GPU, energy and wakeups against a plain window on battery and at Retina resolution before choosing defaults. Verify that minimized and sleeping scenes generate no ongoing animation work.

Smaller ideas to test separately include a brief Inbox glow when a request arrives, a wash of light behind Quick Open, a palette transition and a single shimmer on approval. Keep feedback legible without motion. Never animate behind a document.
