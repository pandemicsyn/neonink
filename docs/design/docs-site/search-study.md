# Can someone find the right guide?

[Proposal](README.md) · [Page moves](page-map.md) · [How to measure search traffic](comparisons.md#how-well-know)

**Publish the short guides first.** They gave “import from Bear” and “Neon Ink vs Bear” different first results. Five other searches needed extra help. Giving the visible headings in task guides more weight brought all five to a relevant page.

## Where readers land today

| Published page | Words | Headings | How far down the answer starts |
| --- | ---: | ---: | --- |
| [Using Neon Ink](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/docs/features.md) | 12,446 | 33 | Obsidian after 5,203 words · Bear after 5,638 · Inbox after 7,690 |
| [Connect an agent](https://neonink.app/mcp/) | 6,957 | 33 | What agents can access after 3,303 words |

Neither article has an image. Contents links help readers jump ahead. The counts describe page size. We haven’t measured reading time.

## How much shorter are the examples?

| Task | Current catalog section | Draft on first view | Draft with extra help open |
| --- | ---: | ---: | ---: |
| [Import from Bear](index.html#bear) | 627 words | 260 | 337 |
| [Open an Obsidian vault](index.html#obsidian) | 435 words | 170 | 236 |
| [Review an agent’s draft](index.html#review) | 608 words | 210 | 233 |

The drafts cover a narrower task. For example, the Bear guide drops converter internals, keeps the size limits and encrypted-note warning visible and puts recovery cases under their own questions. The review guide links to separate help for missing requests. Let the steps and their consequences determine the length of each guide.

On 2 January 2027 UTC, the ten published docs matched the article text and heading IDs in a local build of `ebda7149`. Counts use the rendered article body split on whitespace, excluding code blocks, heading links, hidden labels and controls. The [release notes](../../releases.md#10-beta-22) and download point to beta 22. The [roadmap](../../../ROADMAP.md) still opens with beta 21.

## What the site search returned

These are the first **pages** in the Starlight search box. Results can also include links to individual headings within a page. Each phrase below was a separate test.

| Query | Current build | With sample pages | With task headings weighted |
| --- | --- | --- | --- |
| import from bear | Catalog | Import from Bear | Import from Bear |
| open obsidian vault | Catalog | Open a vault | Open a vault |
| bear · bear alternative · neon ink vs bear | Catalog | Bear comparison | Bear comparison |
| obsidian alternative · neon ink vs obsidian | Catalog | Obsidian comparison | Obsidian comparison |
| open a folder | Catalog | Open a folder | Open a folder |
| review an agent draft | Architecture | Review a draft | Review a draft |
| share a folder | Catalog | Catalog | Agent access |
| read only | Themes | Architecture | Agent access |
| private notes | Release notes | Catalog | Agent access |
| agent access | Connect an agent | Agent access | Agent access |
| approve | Architecture | Architecture | Review a draft |
| quick open | Catalog | Catalog | Find a note |
| recover unsaved changes | Catalog | Recover edits | Recover edits |
| restore changes | Architecture | Recover edits | Recover edits |
| icloud | Roadmap | iCloud Drive | iCloud Drive |
| dictation · tags · smart collections | Catalog | Each task’s guide | Each task’s guide |
| keyboard shortcuts | Keyboard and VoiceOver | Same | Same |
| connect codex | Connect an agent | Same | Same |

“Bear” alone could mean either task. Keep both paths visible in results and link the comparison to the import steps. Keep direct shortcuts to agent setup and keyboard help as the remaining guides move.

## A second test with different wording

I replaced the overview, catalog, installation and connection pages with their drafts. This left 21 sample pages and six existing ones. Giving task headings more weight produced the same first-page destinations for the original 23 phrases.

I tried 12 more phrases with that setting. Eight found a relevant page first. The four misses led to these edits.

| Query | First result before editing | New heading on the guide that came first after editing |
| --- | --- | --- |
| empty inbox | Architecture | [If your Inbox is empty](index.html#request) |
| compare with saved file | Roadmap | [Compare with Saved File](index.html#recover) |
| find by filename | Roadmap | [Find by filename with Quick Open](index.html#find) |
| search by tag | Find a note | [Search by tag](index.html#tags) |

The eight other phrases were `bear2bk`, `bear markdown export`, `obsidian plugins`, `vault comments`, `hide my journal`, `cancel dictation`, `icloud offline` and `review version`. Their first results stayed the same.

## How to repeat the check

1. Build the [existing site](../../../site/README.md#commands). Use its search box with Starlight’s ranking settings. Record the first page for each of the 23 queries above.
2. In a temporary copy, leave all ten existing documents intact. Skip the replacement home, directory, installation and connection pages. Render each remaining [sample article](index.html) at its `data-path`. Index the 17 article bodies with Pagefind 1.6.0, including their titles and visible headings. Exclude navigation and the demo’s `data-terms`. Search the 27 pages through the same box.
3. For `/guides/` and `/agents/` articles, join the visible second-level headings and definition terms into a `topics` metadata field. Set [Pagefind’s metadata weight](https://pagefind.app/docs/ranking/) for `topics` to 5. Reindex and repeat. Leave comparison directories out of this boost so their links don’t outrank the comparisons.
4. Replace the four original pages with the drafts and repeat all 35 queries. The standalone prototype uses its own in-page search. Run this check against the site’s Pagefind index.

We chose the queries and tuned headings and ranking on those same phrases. Ask readers to try their own words before adopting the setting. These tests tell us about local site search. We have no visitor data or Google ranking results for the drafts.
