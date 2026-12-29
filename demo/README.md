# Aurora demo

Watch [Second Pour](media/Neon-Ink-Second-Pour.mp4) or browse the [demo videos, music and GIFs](media/README.md).

Open **Add Library** in Neon Ink and choose [Field Notes](Field%20Notes). Open [Iceland/Aurora.md](Field%20Notes/Iceland/Aurora.md) for the photo journal from the trailer. For a similar view, choose the Neon dark theme and 19 pt text.

For the full demo, add [Studio](Studio) and [Journal](Journal) as separate libraries. The three folders contain 13 Markdown notes, two HTML reports, one local image and one STL model. All the sample content works offline.

## Try the trailer sequence

1. Open [Studio/Readme.md](Studio/Readme.md) to start on **Night shift**.
2. From **All Libraries**, press ⌘K and type `Aurora`. Choose the Iceland note in Field Notes. The other result is a personal entry in Journal.
3. Press ⌘F and find `ISO` in the camera settings table. Follow the lagoon link, then use the link back to the camera settings.
4. Open [Exposure.html](Field%20Notes/Exposure.html) in Field Notes for the night’s exposure chart.
5. Return to the Iceland note and switch themes to compare the same image, headings and table.

## Explore rich content in Field Notes

Start with [One night, two peaks](Field%20Notes/Iceland/Shoot-Plan.md). It connects three views of the same shoot.

- **Mermaid** — Follow the exposure decision tree. The fast path leads to the 20 mm shot from the trailer. Check the loop back to the sky check when the aurora is faint.
- **HTML** — Open [Night watch](Field%20Notes/Night-Watch.html). With scripts enabled, switch between 21:00, 00:00 and 03:00. The sky, camera settings and frame notes change together. With scripts disabled, the midnight report stays readable and the time controls stay hidden.
- **STL** — Open [Lagoon.stl](Field%20Notes/Iceland/Lagoon.stl) directly or from the shooting plan. Use millimeters if prompted. Orbit from the wide end of the lagoon to see the winding channel between the peaks. The closed mesh has 14,832 triangles and a 120 × 90 mm base.

## Test edits on a fresh copy

From the repository root, run `./demo/launch` on a Mac set up to build Neon Ink. It copies the three libraries into a new directory under `.build/` and launches the source build with a separate state file. The terminal prints the session path. Use those copies for edits or file changes.

To test reopening the same session, quit Neon Ink and run `.build/debug/NeonInk --state-path "/path/to/session/state.json"` with the printed path. Running `./demo/launch` again starts fresh. The copies are disposable and may disappear when you clean the build directory.

## Test agent setup

Run `./demo/launch --agents` to open **Settings → Agents** with fresh copies of all three libraries and a matching helper. Turn on the server and share a sample library. For a second session, choose a free port in **Server Settings…** before you turn it on.

Each session has its own library permissions, server token and Claude Desktop pairing. Local commands share a saved sign-in for each port across development builds. Release builds use separate command sign-ins. The demo still opens your real apps. Setting up Codex or Claude Desktop can replace an existing plugin or extension in that app. You can repeat setup from your installed copy of Neon Ink to switch back.

To resume, open **Neon Ink Dev.app** in the session folder. A different locally signed build can trigger another macOS Keychain prompt. See [how to check a demo connection](../script/claude-desktop-qa.md#local-demo-with-the-bundled-helper) and [how sign-ins work](../docs/architecture.md#where-sign-ins-live).
