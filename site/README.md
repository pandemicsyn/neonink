# neonink.app

The Neon Ink landing page and product docs, built with [Astro](https://astro.build) and [Starlight](https://starlight.astro.build) and served from a Cloudflare Worker with static assets.

## Where the content comes from

The landing page lives in `src/pages/index.astro`. The guides below are generated from the repository on each `dev` and `build` by `integrations/repo-docs.mjs`.

| Site page | Source |
| --- | --- |
| `/docs/`, `/guides/`, `/compare/`, `/developers/` | [Page list](src/docs-meta.mjs) and [directory layout](src/components/DocsDirectory.astro) |
| Individual guides, app setup, comparisons and technical references | [Guides](../docs/guides/), [agents](../docs/agents/), [comparisons](../docs/compare/) and [developers](../docs/developers/) |
| `/markdown/` | [Writing Markdown for Neon Ink](../Sources/NeonInkDesktop/MarkdownGuide.md), also bundled with the app |
| `/roadmap/` | `ROADMAP.md` |
| `/install/`, `/releases/`, `/accessibility/`, `/themes/`, `/mcp/`, `/architecture/`, `/research/` | `docs/*.md` |
| `/research/reader-study` | `docs/reader-study.html` |

Edit the originals. The generated copies are ignored by Git. Repo-relative links to published pages become site URLs. Other repository links go to GitHub. The README and [feature ideas](../docs/features.md) live on GitHub.

### Add a guide

1. Write one task in `docs/guides/<slug>.md` and register it in the appropriate group in [docs-meta.mjs](src/docs-meta.mjs). Use lowercase words separated by hyphens. The path after `docs/` determines the URL. A short label can differ from the search title.
2. Follow [Copy and tone](../PRODUCT.md#copy-and-tone). Start with the action and name the control. Show what gets sent, changed or deleted before the step that does it. Put less common cases in `<details>`. Keep headings descriptive because site search gives them extra weight. The [editing guide](../docs/design/docs-site/voice.md) includes examples and research on common prose patterns.
3. Link to related guides with relative Markdown paths. Keep the same paths in [release notes](../docs/releases.md). The [Mac app](../Sources/NeonInkCore/WhatsNewReleaseNotes.swift) and [update feed](../script/appcast.py) recognize new slugs in the four published folders. Update both if you add a new folder.
4. Run `pnpm test` and `pnpm build`. The build follows links from the homepage, checks headings, titles and canonical URLs, and looks for each page in the sitemap and `llms.txt`. Check the built search results for the words a reader would type. Pagefind runs on the production build.

### Add a comparison

Pair a page in `docs/compare/` with a practical guide. Register the pair under `COMPARISONS` in [docs-meta.mjs](src/docs-meta.mjs). The directories use the app name, guide and one-sentence result from that entry. Link both articles to each other.

Show a decision someone can make before downloading. Give a reason to keep using the other app. Cite its own help beside each claim, name the version of Neon Ink, and date the check. Show the result of a reproducible example with synthetic notes. Check price, device and sync details again when a relevant release ships. Keep the [research and examples](../docs/design/docs-site/comparisons.md) with the site design.

### Reuse an example

Only use a clip when the sequence matters. [GuideExample](src/components/GuideExample.astro) loads the tag and voice demos on request. Keep the steps readable without playing them. Include a description, local English captions and an entry for the source file in the [Site workflow](../.github/workflows/site.yml). The vault screenshots come from a pinned [pr-assets snapshot](src/pages/examples/%5Bshot%5D.png.ts) at build time. Fetch that branch before building a shallow clone.

The homepage is a product page. Say what the app does and show it with real captures. Keep steps, shortcuts and settings in the guides. The voice section links to one clip from [10 days of demos](../demo/media/ten-days/README.md).

The images in `src/assets/home/` use the Neon theme and synthetic notes. The editor, 3D model, checklist and Smart Collection are window captures. The Inbox, autocomplete and rewrite images are frames from the demo clips.

The reader previews in `public/readers/<theme-id>.webp` are 1920 × 1239 captures of the same Iceland journal, taken from a 1240 × 800 point window at 17 pt. Recapture all of them when the app window changes noticeably. Keep the window size and pane positions consistent because the phone layout crops to the reading pane.

### Design archive

The [design archive](https://neonink.app/audit/) is public by direct link. It stays out of the site navigation, Pagefind and the sitemap. Copy the address of a finding to share the exact screenshot and comparison.

| Permanent link | Contents |
| --- | --- |
| [Beta 1](https://neonink.app/audit/beta-1/) | Original interface audit. Bookmarks such as `/audit/#s/reader/1/2/0` still open the same comparison. |
| [M7 workspace](https://neonink.app/audit/m7/) | The first M7 build, including file operations, tags and vaults. |
| [Creating notes and folders](https://neonink.app/audit/m7-creation/) | Bear, Obsidian, Todoist and Neon Ink, with a [draft prototype](https://neonink.app/audit/m7-creation/#try). |
| [M7 fixes](https://neonink.app/audit/m7-fixes/) | A retrospective on 13 merged changes, ten checks and their limits. |

After Starlight finishes indexing, `pnpm build` extracts the reviewed reports from a pinned commit on `pr-assets`. Each new report is a single `audits/<slug>/index.html` with embedded screenshots. The index template in `src/audit/` reuses four of the creation study’s images. Only Beta 1 has separate images, and the build appends redirects for their original addresses to `dist/_redirects` without modifying the release redirects in `public/_redirects`.

A full clone includes the snapshot. For a shallow or single-branch clone, run `git fetch origin pr-assets` before testing, starting the dev server or building. Use `pnpm preview` after building.

For a new study, follow the [audit publishing checklist](../.agents/skills/neon-ink-audit/references/publishing.md). Give it a new slug, set its permanent URL and publish only the reviewed HTML report. Keep the original captures, sample libraries and working files private. Update `AUDIT_COMMIT` and `REPORTS` in `integrations/interface-audit.mjs` and add a link in `src/audit/index.html`. Keep existing destinations and their evidence intact.

## Themes

The site previews the built-in palettes from the Mac app’s source, including themes coming in the next beta. At build time the integration reads names, descriptions and colors from `Sources/NeonInkCore/ThemeCatalog.swift` and writes:

- `src/styles/generated/palettes.css`: one rule per theme, with every palette color as a `--ni-*` custom property
- `src/data/generated/themes.json`: the same data for the theme picker and the landing page gallery

The build fails if it cannot read the catalog, so a renamed field never ships stale colors. Change a palette in Swift and the site follows on its next build.

Like Settings → Appearance in the app, visitors choose System, Light or Dark and pick one theme for each appearance, from the header picker (`src/components/ThemePicker.astro`) or the gallery on the landing page. `src/styles/theme.css` maps the palette onto Starlight, so the docs follow the same choice. The site opens in Daybreak and Neon (`SITE_DEFAULTS` in `integrations/repo-docs.mjs`).

## Commands

Run from `site/`:

| Command | Action |
| --- | --- |
| `pnpm install` | Install dependencies |
| `pnpm dev` | Start the dev server at `localhost:4321`. Repo docs resync on save. |
| `pnpm test` | Check guide metadata, content generation, themes, videos and Worker behavior |
| `pnpm build` | Build and check the static site in `dist/` |
| `pnpm preview` | Serve the built site locally |
| `pnpm run deploy:dry-run` | Build and check the Worker without uploading |
| `pnpm run deploy` | Build and deploy to Cloudflare (`pnpm deploy` is a pnpm built-in, so include `run`) |

## Deployment

The Mac download, checksum and review samples use `/download`,
`/download/checksum` and `/download/samples`. The [release script](../RELEASING.md#sparkle-updates)
stages the signed Sparkle feed after publication. It updates `public/_redirects`
for stable releases and for betas before the first stable release. Keep both in every deploy. Check the public
files against the release artifacts after deployment.

`cloudflare.config.ts` defines the `neonink-site` Worker. `integrations/package-worker.mjs` packages the prerendered site and the standalone signup module for `cf deploy --prebuilt`. Static assets still serve the update feed, redirects and Starlight’s `404.html`. Requests for `.mp4` files go through the Worker, which answers the byte ranges that Safari on iPhone needs for playback and Chrome needs for seeking. The domain's zone must be in the same Cloudflare account.

### Optional email updates

After writing setup, **Get email updates** submits the address to `POST /api/onboarding/signup`. Skip and Escape open the library without submitting anything. This is single opt-in. The Worker limits requests by IP, recipient and overall volume per Cloudflare location. It checks global unsubscribes and existing segment membership before triggering `neonink.mac_updates_requested` with the signup source and consent wording.

The Resend automation skips repeats, adds the contact to **Neon Ink updates – Mac onboarding** and sends the welcome email. Keep the wording in the event and app in sync. Use this segment for updates and include an unsubscribe link.

Set `RESEND_API_KEY` in the GitHub `production` environment. The publish job binds it to `neonink-site`. Contact management requires a dedicated full-access key. Missing credentials return HTTP 503 on signup and leave the site available. Keep secrets out of Astro, app bundles and logs.

### Search indexing, `llms.txt` and zone redirects

The What’s New panel in beta 23 and earlier opens `/features/` and `/overview/`. Two rules in `public/_redirects` send those copies of the app to the guide indexes. New release notes link directly to the relevant guide.

- **Sitemap and `robots.txt`**: Starlight generates `/sitemap-index.xml` and `/sitemap-0.xml` (excluding `/audit/`). `public/_redirects` redirects `/sitemap.xml` to `/sitemap-index.xml` (301), and `public/robots.txt` declares crawl rules, disallows `/audit/`, and points crawlers to `https://neonink.app/sitemap-index.xml`.
- **`llms.txt` and JSON-LD**: `src/pages/llms.txt.ts` builds `/llms.txt` from `src/docs-meta.mjs` and the current release in `public/_redirects`. `src/structured-data.mjs` supplies Schema.org JSON-LD (`WebSite` + `SoftwareApplication` on `/`, `CollectionPage` for directories, `Article` for comparisons and `TechArticle` for guides, each with a `BreadcrumbList`).
- **HTTPS and `www` redirects**: Because `_redirects` does not support host- or scheme-level rules, handle canonical redirects in the Cloudflare `neonink.app` zone:
  1. Enable **Always Use HTTPS** (**SSL/TLS → Edge Certificates**) so `http://neonink.app/*` redirects to `https://neonink.app/*`.
  2. Add a proxied DNS record for `www` (for example `AAAA` `100::`, proxied) and a **Redirect Rule** matching `(http.host eq "www.neonink.app")` with a dynamic `301` target `concat("https://neonink.app", http.request.uri.path)` and **Preserve query string** enabled.

To publish locally from `site/`, sign in with `pnpm exec cf auth login` and run `pnpm run deploy`. Use `pnpm run deploy:dry-run` to check the build without uploading it.

### GitHub Actions publishing

The [Site workflow](../.github/workflows/site.yml) builds pull requests that change `site/`, `README.md`, `ROADMAP.md`, `docs/`, the featured demo clips, `Sources/NeonInkCore/ThemeCatalog.swift`, `Sources/NeonInkDesktop/MarkdownGuide.md` or the workflow itself. These builds use no deployment credentials. On `main`, changes to those same paths publish the build to [neonink.app](https://neonink.app/) with `pnpm exec cf deploy --prebuilt`. To republish without a commit, choose **Actions → Site → Run workflow** and select `main`. Manual runs on other refs only build.

The publish job runs in the `production` GitHub environment, which only protected branches can use. In **Settings → Environments → production**, set the two required deployment secrets in addition to the signup secret above:

- `CLOUDFLARE_API_TOKEN`: an account-owned API token with **Workers › Individual Workers › `neonink-site` › Editor** and **Zone › `neonink.app` › Workers Routes › Write**. Workers Routes Write lets the deploy keep the `neonink.app` Custom Domain attached. It needs no other permissions.
- `CLOUDFLARE_ACCOUNT_ID`: the account that owns `neonink-site`. A per-Worker token cannot list accounts, so `cf` needs the ID.

If either Cloudflare secret is missing, the publish job fails and the live site stays unchanged.
