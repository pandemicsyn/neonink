# Aurora demo

Open **Add Library** in Neon Ink and choose [Field Notes](Field%20Notes). Open [Iceland/Aurora.md](Field%20Notes/Iceland/Aurora.md) for the photo journal from the trailer. For a similar view, choose the Neon dark theme and 19 pt text.

For the full demo, add [Studio](Studio) and [Journal](Journal) as separate libraries. The three folders contain 13 documents and one local image. All the sample content works offline.

## Try the trailer sequence

1. Open [Studio/Readme.md](Studio/Readme.md) to start on **Night shift**.
2. From **All Libraries**, press ⌘K and type `Aurora`. Choose the Iceland note in Field Notes. The other result is a personal entry in Journal.
3. Press ⌘F and find `ISO` in the camera settings table. Follow the lagoon link, then use the link back to the camera settings.
4. Open [Exposure.html](Field%20Notes/Exposure.html) in Field Notes for the night’s exposure chart.
5. Return to the Iceland note and switch themes to compare the same image, headings and table.

## Test edits on a fresh copy

From the repository root, run `./demo/launch` on a Mac set up to build Neon Ink. It copies the three libraries into a new directory under `.build/` and launches the source build with a separate state file. The terminal prints the session path. Use those copies for edits or file changes.

To test reopening the same session, quit Neon Ink and run `swift run NeonInk --state-path "/path/to/session/state.json"` with the printed path. Running `./demo/launch` again starts fresh. The copies are disposable and may disappear when you clean the build directory.
