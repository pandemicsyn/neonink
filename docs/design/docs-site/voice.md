# Editing for a calm voice

[Docs proposal](README.md) · [Product voice](../../../PRODUCT.md#copy-and-tone) · [Past copy decisions](../../after-dark/copy-decisions.md)

Read the paragraph as if someone had just turned their Mac toward you. Can they tell what to click and what will happen to their notes?

## What to check for in AI prose

- **Look for density.** [Reinhart and colleagues](https://arxiv.org/abs/2410.16107) found that several instruction-tuned models used more nouns made from verbs and more clauses beginning with an *-ing* form than the people in their study. When a sentence packs in actions, name the person or app doing each one. Give the consequence its own sentence.
- **Read for patterns.** [Wikipedia’s editor guide](https://en.wikipedia.org/wiki/Wikipedia:Signs_of_AI_writing) collects practical warning signs, including inflated significance, vague attribution, forced contrasts, repeated groups of three and citations that don’t support the claim. It describes editorial experience. A real list of three modes is useful.
- **Avoid judging authorship.** [Kobak and colleagues](https://arxiv.org/abs/2406.07016) found vocabulary shifts across millions of biomedical abstracts. That can’t tell us who wrote a particular sentence in a Mac guide. [Liang and colleagues](https://arxiv.org/abs/2304.02819) found that detectors misclassified writing by non-native English speakers. Don’t reject copy based on a detector score, punctuation or a word list.
- **Listen for vague or overformal language.** Experienced readers in [Russell and colleagues’ study](https://arxiv.org/abs/2501.15654) considered clarity and originality as well as vocabulary. Could someone paste the line unchanged into another product’s help? If so, name the control or show the result.

Context matters. [Landscape](../../themes.md#preview-and-customize) is a control. “Check Again” is the button someone needs to find. Elsewhere, replace repeated instructions to “check” with what the reader should see.

## Edits to make

The biggest problem in the catalog is a shift in audience. The Bear section starts by helping someone import notes, then tells an engineer how to build the importer. Keep the conversion rules that help people check their files. Keep the import limits beside the steps. Move the Swift calls and ZIP implementation details to the developer reference.

| Current excerpt | Proposed copy | Why |
| --- | --- | --- |
| [“built for the agent era”](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/README.md) | Open a folder of Markdown notes on your Mac. | Start with a task. Agent review has its own entrance. |
| [“A buttery smooth live markdown editor”](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/README.md#a-buttery-smooth-live-markdown-editor) | Edit a paragraph in Live | The next sentence can show what changes when you click. |
| [“Review exceptions. Flag filename conflicts and missing link targets.”](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/docs/features.md#import-from-bear) | Open **Warnings** to check for duplicate filenames and links to missing notes. | The app finds the problems. The reader checks them. |
| [“Preserve untouched bytes.”](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/docs/features.md#writing) | If you open a note and close it without editing, the file stays unchanged. | Keep the encoding details in the developer reference. |
| [“Approval is bound to the exact revision (content hash and generation)”](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/docs/features.md#inbox-and-review) | **Approve** signs off on this saved revision. A later edit clears approval. Resolved comments stay resolved. | Say what changes after the next edit. |
| [“Your Inbox … is dedicated to agent submissions”](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/docs/features.md#inbox-and-review) | Open **Inbox** for review requests. To see other edits, open **Changes**. | Answer the question someone with an empty Inbox is likely to have. |
| [“Obsidian vaults work as they are.”](../../../site/src/pages/index.astro) | Open an Obsidian vault in place. Edits save to the same files. Neon Ink doesn’t run Obsidian plugins. | Replace a broad promise with its limits. |

In [the sample pages](index.html), we cut matching “See how…” teasers, joined runs of clipped sentences and replaced a staged question followed by “No” with **Try one note first**. A sentence can sound natural and still be wrong. The first draft suggested unlocking a note before a new backup. Bear distinguishes [unlocking a note from removing its password](https://bear.app/faq/how-to-encrypt-lock-notes-with-bear/) and [keeps protected notes encrypted in backups](https://bear.app/faq/backup-restore/). The guide now tells readers what gets skipped.

**Keep** the recovery line [“If the check fails, download both files again before continuing.”](../../install.md#verify-the-download) It gives a precise next step without blame. Keep the [rollback question](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/README.md#review-what-your-agents-write) too. It sounds like something a reviewer would actually ask.

## Before publishing

- Read just the title, first sentence and bold controls. Can someone start? Delete throat-clearing, summaries that repeat the steps, and interchangeable praise such as “effortless” or “seamless.”
- Use the Mac’s labels, including **Read**, **Live** and **Source**. Keep one name for each action. Use contractions where they sound natural.
- Say who can see what, when a file changes, what costs money and how to back out. Never hide a warning to shorten a page.
- Check the example, source, screenshot, alt text and any empty state against the same release. For a comparison, name a specific advantage of the other app and verify it.
