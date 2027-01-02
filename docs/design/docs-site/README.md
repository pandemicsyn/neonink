# A shorter path through Neon Ink’s docs

Proposal for the Mac app · 2 January 2027

This study records the design before implementation. For current pages and publishing steps, see the [site guide](../../../site/README.md#add-a-guide).

[Try the layout](index.html) · [Page moves](page-map.md) · [Comparisons](comparisons.md) · [Demos and screenshots](media.md) · [Editing guide](voice.md) · [Search study](search-study.md)

**Start Docs with a task.** At `/docs/`, put search beside **Neon Ink guides**. Lead with [Open a folder](index.html#folder) and [Review an agent’s draft](index.html#review), the [two ways people start](../../../PRODUCT.md#two-ways-in). Keep **Docs**, **Compare** and **Install** in the header.

Today the [homepage](https://neonink.app/) sends people to a [second copy of the README](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/README.md). The [GitHub README](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/README.md) sends them to a [12,400-word catalog](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/docs/features.md). The Bear instructions start more than 5,600 words in. In a [local search test](search-study.md), “import from Bear” went from the catalog to a [short guide](index.html#bear) with separate answers for large exports and import errors.

## What changes

| Decision | What happens |
| --- | --- |
| **Remove** | Drop the repeated product pitch, old beta recaps, speculative features and “Priorities” from everyday help. Retire the navigation labels “Product,” “Feature catalog” and “Under the hood.” |
| **Keep** | The product homepage, search, theme picker, sample notes, keyboard and VoiceOver help. Keep warnings and recovery steps beside the action. |
| **Refactor** | Replace the README mirror with **Neon Ink guides**. Turn the catalog into **All guides** at `/guides/`. Split agent setup by app. Move Swift and protocol examples to **Developers**, release checks to the contributor checklist and version history to **Release notes**. |
| **Add** | Short guides for individual tasks, **Fix a problem**, and a comparison and a how-to for each of Bear and Obsidian. Link plans and developer material from the footer. |

## How readers move through the site

[Docs home](index.html) shows two starting tasks with examples. Below them, **Bring your notes** offers instructions and a comparison for each app. A Bear import saves copies. An Obsidian vault opens in place, so edits save to the same files. On a phone, skip the preview images and keep both choices visible.

[All guides](index.html#all) gives each task a home. A guide can still appear where someone might need help, such as **Choose what agents can access** under **Fix a problem** on the home page.

[Bear Help](https://bear.app/faq/) gives imports and troubleshooting their own groups. [Obsidian Help](https://obsidian.md/help) separates first steps from developer docs. For Neon Ink, keep the review request as easy to find as the first note.

| Section | Examples |
| --- | --- |
| Start here | Install on Mac · Open a folder · Import from Bear · Open a vault |
| Read and write | Read, Live and Source · Dictate · Ask about your notes · Save a web page |
| Find and organize | Quick Open · Tags · Smart Collections · Move a note · iCloud Drive |
| Review with agents | Connect an app · Choose what to share · Review a draft · Pause access |
| Fix a problem | Restore edits · Reconnect a folder · Find a missing request |
| Reference | Keyboard and VoiceOver · Themes · Formats · Privacy and costs |

**Inside a guide**, show just its group in the sidebar. Keep names steady on hover and focus. On small screens, put the links under the group name above the article. Keep the text column about 65 characters wide. Reserve a contents list for long references.

Start with what will change. Give the steps, show how to check the result and offer a way back. Fold away unusual cases. [Keep the tone calm](voice.md) even when a save fails.

Use the [Iceland checklist](index.html#collections) to show why a note appears in a collection. Offer [short demos](media.md) when a sequence is easier to follow in motion. The [tag guide](index.html#tags) shows the keys and links to a 12-second example. Keep the home page still.

## Publishing order

1. Point both **Docs** links to `/docs/`. Ship the two starting tasks, installation, [Connect an app](index.html#connect), access and recovery help, and the Bear and Obsidian guides. Keep the other sections available until each replacement is ready.
2. [Check the examples](comparisons.md) in current versions of all three apps before publishing **Compare**. Link comparisons from the homepage, footer and relevant guides. Measure where readers land before adding more.
3. [Move the remaining sections](page-map.md) by group. Retire each duplicate as the new guide goes live. Check search and links from the website, README and Mac app.

The [prototype](index.html) opens locally and includes 21 sample pages. Search covers the sample pages. Links marked ↗ open published resources. The live site is unchanged.

## Tweet This Progress

We’re trying a shorter path through the guides at [neonink.app](https://neonink.app/). Coming from Bear or Obsidian? We’ll show which notes get copied and which files you’ll edit in place.
