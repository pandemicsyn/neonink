# After Dark implementation plan

Three milestones take the [interactive study](index.html) into the Mac app and the Astro home page. These are proposed work packages within the design exploration. They leave the numbering and delivery status of the [product roadmap](../../ROADMAP.md) intact.

| Milestone | What someone should experience | Decision before moving on |
| --- | --- | --- |
| 1. Getting Started | A quiet first launch and a short path to a real document | Does the palette step earn its place? Which soundtrack, if any, ships? |
| 2. Main UI | A recognisable landscape when the reader is empty and uninterrupted reading when a document opens | Which motion defaults meet the energy budget? Can people share a theme safely? |
| 3. Copy | The same clear language from the download page through a difficult review | Can readers predict what will change, what stays private and how to recover? |

Use the [copy audit](copy-audit.md) from day one. Write and test the final wording of each new screen with its implementation. Track those rows as covered so the third milestone reviews them in context instead of rewriting them twice. Address any confirmed risk of accidental sharing or lost work as soon as it is found.

## 1. Getting Started

**First deliverable.** Build a native welcome window with one working route into the existing sample note. Use this to judge the motion and the transition to reading before extending the renderer across the app.

### A. Prove the landscape on a Mac

- Port the [landing page shader](../../site/src/scripts/aurora.frag) to Metal. Wrap a reusable MetalKit view in SwiftUI. Use the [existing Metal view](../../Sources/NeonInk/Views/RichDocuments/STLMetalView.swift) as a reference for resource lifetime and on-demand drawing.
- Keep stars, ridges and trees fixed. Draw only the sky region at a tunable resolution. Pass time, intensity and colours to the shader. Provide a static fallback if Metal is unavailable or setup fails.
- Give one controller ownership of visibility, motion preference, power state and animation time. Stop drawing when hidden, minimized, fully obscured or dismissed. Respect Reduce Motion and Low Power Mode from the first frame. Keep Pause available.
- Start at 30 fps and a two-second entrance. Compare against a still frame on a Retina display and on battery. Record frame times, CPU, GPU, energy and wakeups. Treat these rates as experiments.

### B. Put a document within reach

- Separate first-run progress from the empty-library condition in [App.swift](../../Sources/NeonInk/App.swift). Store completion or skip in app preferences. Existing users go directly to their workspace. Removing the last library returns to a useful folder chooser without replaying the tour. A file opened directly should take precedence over setup.
- Extend [WelcomeView](../../Sources/NeonInk/Views/WelcomeView.swift). Offer Welcome → optional palette preview → Choose Folder or Explore a Sample Note. Let people skip directly to the sample. Reuse the real folder picker, sample and appearance preferences. A cancelled picker returns to the same step. Adding a folder leaves agent access off.
- Support Back, Return, arrow keys, visible focus and spoken progress. Avoid stealing keys from controls. Return from the sample without creating a library or review history. Test relaunch after skipping and after completing setup.
- Compare [Night Desk](Neon-Ink-Night-Desk.mp3) and [Slow Lights](Neon-Ink-Slow-Lights.mp3) at matched perceived volume against silence. Keep the trailer track as a reference. Verify redistribution rights before bundling the chosen audio as an app resource. Start only on Play, allow pause, check loop seams and fade out on exit. Stop playback when hidden or dismissed. Do not restart automatically.

**Ready when** a fresh install can reach a sample without a folder, reach a real document without agent setup, and complete the flow by keyboard. Returning users bypass the tour. Closing setup leaves no audio or rendering work. Compare the three-step version with a direct folder choice and record the preferred path and soundtrack.

## 2. Main UI

**Dependency.** Reuse the renderer and lifecycle controller from Getting Started. Decide which pane owns each message before drawing the landscape.

### A. Coordinate the list and reader

Define a shared presentation state for [the list](../../Sources/NeonInk/Views/DocumentListView.swift), [reader](../../Sources/NeonInk/Views/ReaderContainerView.swift), Search, Inbox and Recently Changed. Preserve the selected document while navigating where the existing workflow permits. A real document, draft, conflict, loading state or actionable error takes priority over decoration.

| Situation | Reader treatment | Check |
| --- | --- | --- |
| Files available, no selection | Low ridge and Quick Open ⌘K | Duplicate filenames retain their library and path |
| Empty folder | Clearing, supported file types and Show in Finder | No prompt to pick a nonexistent document |
| No matches | Lower horizon, query and Clear action | A name filter and a full-text query clear independently |
| Inbox cleared | Still lake and “All caught up” | First scan, offline, unread and opened-but-pending states keep distinct guidance |
| No recent changes | Taller pines and a short explanation | Explain the active filter and preserve a way back |
| Document open | Remove scenery and stop drawing | No animation under reading, editing, HTML, comparison or review |

Keep the count in the list and the explanation in one place. Ensure a collapsed pane never hides the only action. Leave the fox, cabin and telescope out. Retain the existing delayed [loading ribbon](../../Sources/NeonInk/Views/ReaderAurora.swift) for slow opens. Evaluate Inbox glow, Quick Open lighting, palette transitions and approval feedback separately after the core states work. Each must still communicate its meaning without motion.

### B. Let the sky go to sleep

- Trial 15–20 fps in the empty reader. Drive speed from elapsed time independently of frame rate. Use a resettable deadline for meaningful input in that window. Ignore animation callbacks and background library updates.
- At 30 seconds slow down. At 60 seconds fade the ribbons over ten seconds. At 70 seconds leave a static landscape and stop scheduling frames. On local interaction restore the light over two seconds if allowed.
- Immediately suspend on document open, hide, minimize or full occlusion. Never let a pending wake override a pause, plain background, reduced motion or power constraint. Cancel timers on teardown. Keep the policy local to the visible window as tabs and multiwindow navigation evolve.
- Test transitions with a controllable clock, including interruption halfway through a fade. Compare native profiles against a plain window. Require zero recurring landscape draws while asleep, obscured or reading. Measure the rest of the app separately.

### C. Extend appearance and theme sharing

- Default existing themes to Automatic using reader background and accent. Handpicked adds optional primary and secondary aurora, distant peak and foreground forest colours. Derive intermediate layers. Keep a separate sky override deferred until testing shows the need.
- Extend [theme models](../../Sources/NeonInkCore/ThemeModels.swift), [JSON import and export](../../Sources/NeonInkCore/ThemeJSONCodec.swift) and the theme editor together. Version 1 rejects unknown colour roles. Continue reading v1 and exporting v1 for unchanged automatic themes. Propose v2 for custom landscape data, with a clearly labelled legacy export that omits those overrides. Validate unknown roles, missing values, invalid colours and round trips. The study’s JSON sketch is not the app schema.
- Preview changes live in Appearance. Keep Plain background, Pause, intensity and motion speed as local choices outside shared themes. Use the study’s 0.25×–3× range for evaluation. Ensure importing a theme cannot enable motion or audio.
- Test light, dark, system switching, increased contrast, reduced transparency, low-contrast custom colours, narrow layouts and external displays. Use Ember, Glacier and Rose dawn as test palettes. Preserve type, reading width and scroll position.

**Ready when** every empty state has one clear explanation, no scenery obscures a document, a legacy theme still works and a new palette survives export and import. Attach native profiling results and record the chosen defaults before enabling continuous motion by default.

## 3. Copy

**Dependency.** The first two milestones settle the actions and state names. Keep the [132-entry audit](copy-audit.md) as the baseline, with a disposition for every row in the implementation PRs. Record implemented, retained or deferred with a reason and a test reference. Keep the original excerpts pinned.

1. **Start with consequences.** Check the 31 First entries against actual behavior. Test draft conflicts, removal, exclusions, sharing, token replacement, recovery, partial previews and approval changes with disposable files. Name the affected file or library and who can see it before confirmation. Preserve the distinction between opening, marking reviewed, resolving and approving.
2. **Finish the Mac app.** Review all 102 app entries across menus, settings, accessibility labels, keyboard hints, empty states, progress and recovery. Reconcile changes already shipped in the first two milestones. Use familiar names in the interface and keep exact filenames, MCP configuration and diagnostic details where they help someone recover. Check singular, plural, zero, long names, keyboard navigation and VoiceOver.
3. **Align the [Astro landing page](../../site/src/pages/index.astro).** Review all 30 web entries including metadata, navigation, trailer, aurora controls, review story, folder and editing claims, theme picker, roadmap states and download links. Preserve the headline. Explain who replies and which revision receives approval. Check availability against the roadmap. Keep the Starlight guides technical. Verify the site build, mobile layout, links, keyboard order, alt text, reduced motion and social description.

**Ready when** the audit has a disposition for all 31 First, 62 Next, 19 Polish and 20 Keep entries. Walk from the home page through setup, a search miss, a review and a conflicting save. Confirm each action and warning predicts the observed outcome. Keep product claims within the released feature set.

## Delivery checks

Keep user-facing features in focused PRs within these three milestones. Pair implementation with tests and relevant documentation. Run `script/verify` for app changes and `pnpm build` from `site/` for landing page work. Follow the [repository guidelines](../../AGENTS.md) for screenshots with synthetic data on the assets branch, verification evidence and a short progress blurb for each handoff. Keep audio alternatives and the standalone briefing out of the app bundle. Update roadmap status only after verification.
