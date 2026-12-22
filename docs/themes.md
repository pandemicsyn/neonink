# Themes

In [1.0 beta 2](releases.md), use **Reading** for type and layout and **Appearance** for light and dark themes.

## Settings → Reading

Adjust typeface, text size, line spacing and column width while watching the sample. **Comfortable** fits about 70 characters per line at your chosen size. Wide tables, code and images can use more room. **Custom** keeps a fixed width in points. If you already chose a width, Neon Ink keeps it.

Below the sample you can see the current theme and both of your choices for light and dark mode. **Reset Type Settings** leaves your colors alone.

## Settings → Appearance

Choose **System** to follow macOS, or **Light** or **Dark** to stay in one mode. **Choose Themes…** in Reading opens Appearance.

In **1.0 beta 2**, pick the light or dark side to browse its themes. You can set the dark theme during the day and keep reading in the light theme. Find **App Icon** in **Settings → General**.

### In the current source build

Light and dark themes share one gallery. Pick any card to apply it immediately, even if your Mac uses the other mode. Neon Ink remembers one choice for each mode. For example, choose **Porcelain** and then **Neon**. Choose **System** to use Porcelain when your Mac is light and Neon when it’s dark.

**Extended palette** adds colors for headings, list markers and syntax highlighting. It starts on for both modes. Neon Ink keeps your existing preferences when you upgrade. **Manage Themes** (•••) → **Reset to Default Pair** restores Paper and Midnight with extended colors.

**App Icon** now lives in Appearance. Pick a Dock icon independently or choose **Match Theme** to copy the current theme’s icon once. Each built-in theme has a matching icon. Custom themes use their base theme’s icon. Finder always shows Neon.

### Empty reader

In the source build, the northern lights move by default when no document is open. Choose **Still** to pause the lights, **Plain** to hide the landscape or **Animated** to bring back motion. **Light** adjusts the brightness of the ribbons. **Speed** runs from 0.25× to 3×. These choices stay on this Mac.

The lights slow after 30 seconds without interaction and fade out between 60 and 70 seconds. Click, scroll or type in the window to bring them back. Reduce Motion and Low Power Mode keep the landscape still. Opening a document removes it.

### Preview and customize

Open the menu beside a theme’s name and choose **Preview in Reader** to try it on a document or the empty reader without changing your selection. Press Escape to stop the preview.

Choose **New Theme…** (**New** in beta 2) to start from the selected palette. Editing a built-in theme creates a copy. Choose **Reader**, **Navigation**, **Code** or **Selection** to see each color’s name, exact value and color well. Expand **Extended colors** for more options.

Choose a color or type a six- or eight-digit hexadecimal value. The preview highlights the relevant part of the sample workspace. Check the contrast ratios for text, links, code and list rows before saving. The list checks include ordinary, hovered and selected rows, including the time shown in Inbox. **Preview in Reader** is optional. **Cancel** restores your previous appearance.

Expand **Landscape** in the theme editor. **Automatic** picks colors from the reading background and accent. Choose **Handpicked** to set four opaque colors for the two aurora ribbons, distant peaks and forest.

Choose **Export JSON…** from a theme’s menu to share it. Choose **Import Theme…** to see a preview before saving. In the source build, open **Manage Themes** to find it. Neon Ink checks the file format and offers to rename duplicates. A theme contains color data only. It cannot run code or load external assets.

Automatic themes still use version 1. Handpicked themes use version 2. To share one with someone running an older build, select **Legacy export (v1) without landscape colors** in the save panel. This leaves the original theme unchanged.

See the [roadmap](../ROADMAP.md) for the first milestone and the [architecture](architecture.md) for rendering and caching.
