# Native article collection

The M8 Collect implementation in NeonInkKit previews one static HTML page without an API key. It contacts the source site directly. A preview returns a research source in memory and leaves the library untouched.

## What the preview keeps

The extractor prefers the first article, then the main region, then the body. It reads the page title, author, publisher and publication date when available. It resolves links against the final page URL and keeps headings, paragraph breaks, simple lists and code. It skips scripts, embedded media, forms, navigation and hidden elements. It never loads page assets or runs JavaScript. Pages that rely on scripts or a signed-in session may yield only a bookmark or an incomplete preview. Check the preview before saving.

The Markdown renderer writes a title, source link and available credits. Tags go in YAML front matter. Pass a safe Markdown selection or article as the body. A nil body always produces a bookmark, even when the preview has the full text. The renderer treats body Markdown as trusted, so callers must sanitize content from other providers before passing it in.

## Request boundaries

- The shared URL check accepts HTTP and HTTPS domain names on standard ports. It rejects embedded credentials, IP literals, single-label hosts and common private suffixes. Query strings and fragments can contain secrets. Paid providers should exclude them before dispatch.
- The address check rejects a host if any resolved address falls outside the permitted public ranges. Native extraction repeats the check before each request, follows up to four redirects and rejects HTTPS downgrades. DNS preflight cannot guarantee the address a later URLSession connection or a separate provider will use.
- The ephemeral session disables cookies, credential storage and caching. Each request has a 12-second inactivity timeout and a 25-second resource timeout. The extractor accepts up to 2 MiB of HTML and limits document depth and node count. It expects UTF-8.
- Run `swift test --filter NativeArticleTests` to exercise the parser, URL checks and note output offline.
