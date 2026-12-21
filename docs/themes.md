# Themes

In [beta 1](releases.md), typography and themes share **Settings → Appearance**. In the current source build, reading controls and colors have their own panes.

## Settings → Reading

Adjust typeface, text size, line spacing and column width while watching the sample. **Comfortable** fits about 70 characters per line at your chosen size. Wide tables, code and images can use more room. **Custom** keeps a fixed width in points. If you already chose a width, Neon Ink keeps it.

Below the sample you can see the current theme and both of your choices for light and dark mode. **Reset Type Settings** leaves your colors alone.

## Settings → Appearance

Choose **System** to follow macOS, or **Light** or **Dark** to stay in one mode. **Choose Themes…** in Reading takes you straight to the palette for the current mode.

- Select either side of the light and dark pair to browse its themes. The checkmark shows your choice for that side. Setting up your dark theme during the day leaves the light page in place.
- Open the menu beside a theme’s name to preview it on the current document without changing your selection. Press Escape to stop the preview.
- Each side has its own **New** starts from the selected palette. Editing a built-in theme creates a copy. Choose **Reader**, **Navigation**, **Code** or **Selection** to see each color’s name, exact value and color well. Expand **Extended colors** for headings, list markers and syntax highlighting.

Choose a color or type a six- or eight-digit hexadecimal value. The preview highlights the relevant part of the sample workspace. Check the contrast ratios for text, links, code and list rows before saving. The list checks include ordinary, hovered and selected rows, including the time shown in Inbox. **Preview on Current Document** is optional. **Cancel** restores your previous appearance.

Choose **Export JSON…** from a theme’s menu to share it. **Import Theme…** shows a preview before saving, offers to rename duplicates and checks the file format. A theme contains color data only. It cannot run code or load external assets.

See the [roadmap](../ROADMAP.md) for the first milestone and the [architecture](architecture.md) for rendering and caching.
