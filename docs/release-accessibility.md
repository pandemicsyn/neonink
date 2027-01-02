# Check a release build

Use the downloaded **Field Notes** library to [try a first review](guides/sample-review.md) with [agent access](agents/access.md) off. Record the build, macOS version, display scale, refresh rate and input method. Note the control, expected behavior and actual result for each problem.

## Keyboard and VoiceOver

1. With macOS Keyboard navigation enabled, open **Iceland → Shoot-Plan.md**. Use Tab and Shift-Tab to move in both directions. Check that the focused control stays visible and has a descriptive name. Press **⇧⌘L** and move to another document with the arrow keys. Verify that VoiceOver identifies just the highlighted row as selected and still identifies the open document. Press Return to open the highlighted row, then return to the plan.
2. Choose **Read**. With VoiceOver, read the passage under **Scout the shore**. Check the document name and distinguish the reader, source view and Markdown editor. In Review, use the shared question from your first review or share one now. Select another sentence, start a private note and confirm the quote and audience. Enter some text. On the shared thread, try an empty reply and an unsent reply. Press Escape in each and check that the private note stays intact.
3. Under **Choose an exposure**, find the diagram’s Source, Copy and Zoom controls. Check the Actions menu on the reader. Open Zoom, then try **+**, **−**, **0** for Fit, **1** for actual size and the arrow keys to pan. Switch to Source and copy selected text. Switch back and check that the canvas regains focus. Check other image attachments independently.
4. Open **Night-Watch.html**. Check the preview name and script setting, then navigate into the page’s headings and time controls. With JavaScript off in Settings, verify that the midnight view remains readable. Restore the previous preference.
5. Open **Lagoon.stl** from the shooting plan. Check the thumbnail and interactive view. Listen for the loading status, then check that the arrow keys and VoiceOver rotation actions change the reported yaw and pitch. Zoom in, press **0** and verify the original orientation and 100% zoom return.

## Appearance, resizing and motion

- With no document open, check **Animated**, **Still** and **Plain** in [Appearance](themes.md#empty-reader). With Reduce Motion enabled, check that the northern lights stay still.
- Test light, dark and a custom palette. Check focus rings, scrollbars, selection, warnings, links and diff colors. Confirm that a change can be recognized without color.
- Keep Find and Review open. Select part of the query and resize from a wide window to 920 × 600 and back. Check that typing still edits the selected text, the passage stays readable and the inspector controls fit. Try the same resize with the sidebar hidden.
- After editing the sample shooting plan outside Neon Ink, compare the revisions in Unified and Split view. Check title, badges, keyboard dismissal and selection in both widths.
- Resize the diagram window to 480 × 340. Check zoom and source controls, full-screen entry and exit, then trackpad scrolling and panning.
- On a high-refresh display, record the **active** refresh rate and logical resolution. Scroll normally and quickly, then jump into unseen paragraphs in a long document. Watch for delayed text, diagrams and highlights. If another display is available, move the window between scales and check sharpness.

Automated tests exercise AppKit accessibility attributes, focus transitions, recovery of unsaved changes and hosted layouts. Record actual VoiceOver speech, keyboard traversal and perceived motion separately before signing off on release accessibility.
