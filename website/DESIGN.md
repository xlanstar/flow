# Website design

> The design and rules of `website/`, deployed to `https://flow.lanstar.dev`.

## 1. Goals

- Home introduces Flow and offers the download.
- Docs are the files of `docs/`, with a sidebar of their own. Internal technical documents go in its last section, `Reference`.
- The benchmark page charts each machine's history from `Benchmarks/History/`. The comparison with other players is a doc, `docs/compete.md` (§7.7).
- The modules page lists `community/modules.json`, and the site publishes the `/modules.json` that Flow reads (§6.6).
- Docs, benchmark, and modules pages have a Markdown version for AI, plus `llms.txt` and `llms-full.txt` (§8).
- Everything is static on Cloudflare Workers Static Assets, with one small Worker for Markdown negotiation.

**Languages.** The site is in English and Traditional Chinese, picked by the browser's languages (§11). The docs, their titles, and the sidebar's section and page names are in English at every locale.

Out of scope: a blog, analytics, and a server-side rendering runtime.

## 2. Technology

Bun, TanStack Start and Router, Lingui, fumadocs, valibot, Tailwind CSS v4, coss ui (Base UI), TanStack Charts, Shiki, oxlint, oxfmt, Playwright, and Wrangler. Versions are in `package.json` and `.tool-versions`.

- TanStack Redact replaces the React runtime at build time, which cuts the first load's JS by about 25-47% (gzip).
- Only `fumadocs-core` and `fumadocs-mdx` are used. All UI is coss ui, so there is one design system.
- Dependencies sent to the browser must be MIT, Apache-2.0, BSD, ISC, or OFL. Tools used only at build time are listed in `THIRD_PARTY_NOTICES.md`.

## 3. Output

The whole site is prerendered to `dist/client`. Every output file has an extension (such as `api/search.json`), so static files get the right Content-Type.

## 4. Content sources

### 4.1 Loading

- `src/lib/docs.ts` is the collection of `../docs`, and `source.config.ts` has the options of its compiler. Files are `.md`, not MDX, so `<` and `{` never break parsing.
- The collection is async: a page loads only the doc it shows. The title and description come from the compiled doc (`docInfo()`), as §4.3 takes them from the body.
- `includeProcessedMarkdown` feeds the `.md` routes and `llms-full.txt`. It comes from the source text, not from mdast, so the changes of §4.3, §4.4, and §4.7 are applied to it separately with `replaceSource()`.
- Vite's `server.fs.allow` includes the repo root, so changes to `docs/` hot reload in dev.
- `docs/` holds no file made for the website, such as `meta.json`.

### 4.2 Slugs

File and directory names are kebab-case, and the slug is the path without `.md`: `getting-started.md` becomes `/docs/getting-started`, `architecture/engine.md` becomes `/docs/architecture/engine`. Any other name fails the build.

### 4.3 Frontmatter and titles

Docs need no frontmatter; `title` and `description` are optional.

- Without `title`, the first H1 is the title and is removed from the body. A doc without either fails the build.
- Without `description`, the blockquote right after the H1 is used as plain text in the page header, `<meta>`, `llms.txt`, and the overview. It is removed from the HTML body only; the Markdown output keeps it.

### 4.4 Link rewriting (remark plugin)

| Link in the doc | HTML | Markdown output |
| --- | --- | --- |
| `requirements.md#perf-performance` | `/docs/requirements#perf-performance` | Same |
| `../AGENTS.md#principles` | `https://github.com/xlanstar/flow/blob/<ref>/AGENTS.md#principles` | Same |
| `../brand/flow-mark.svg` | `https://raw.githubusercontent.com/xlanstar/flow/<ref>/brand/flow-mark.svg` | Same |
| `https://...` | Unchanged, with `rel="noopener noreferrer"` in a new tab | Unchanged |

- `<ref>` is `v<version>`, or `main` while the version is `0.0.0`. The site deploys with each release, so links and docs point at the same version.
- Images (`png`, `jpg`, `jpeg`, `gif`, `svg`, `webp`) go to `raw.githubusercontent.com`, because a `blob` URL does not load as an image.
- The build fails on a link to a missing file or heading in `docs/`, to a file outside the repo or missing from it, or to `roadmap/`.

### 4.5 Heading anchors

github-slugger, so anchors match GitHub's. Headings are in English and anchors are ASCII, such as `#perf-performance`. Code comments cite them, and `bun test` checks those references (§10.6).

### 4.6 Mermaid

- Rendered in the browser. Mermaid loads once a diagram is within a screen of the viewport, and diagrams follow the light or dark theme. If rendering fails, the source stays.
- `fontFamily` must name the fonts, not `inherit`: Mermaid measures the labels in a canvas.
- Do not add `@mermaid-js/layout-elk`: its `elkjs` is EPL-2.0 OR GPL-3.0-or-later (§2).
- The Markdown output keeps the ` ```mermaid ` block.

### 4.7 Charts

The table is the data. A comment right above a GFM table makes the website draw a chart; GitHub and the Markdown output still show the table.

```md
<!-- chart bar scale=row ref=Flow -->

| Metric    |    Flow |     mpv |
| --------- | ------: | ------: |
| CPU power |   15 mW |   97 mW |
| Memory    | 273 MiB | 881 MiB |
```

- Syntax: `<!-- chart <type> [key=value...] -->`. Quote values with spaces; a bare `key` means `key=true`.
- Table: the first column holds the labels, and every other column is a series. A cell is a number with an optional unit (`1,215 MiB`); an empty cell, `-`, or an em dash is a missing value.
- `bar`, the only type, draws a group of bars per row with the values as written:

    | Option | Effect |
    | --- | --- |
    | `scale=shared` (default), `scale=row` | One scale for the table, or one per row |
    | `ref=<column>` | Emphasizes that series; the others show their ratio to it |
    | `sort=asc`, `sort=desc` | Orders each row by value, missing values last. Default: column order |

- The build fails on an unknown type or option, a comment without a table, a cell that is not a number, mixed units on one scale, or a `ref` that is not a column.
- The HTML has tabs for the chart and the table, and the table is there without JavaScript. The Markdown output keeps only the table. All other HTML comments are removed from both.
- To add a type, add its schema and checks to `lib/chart/spec.ts` and a renderer to `components/mdx/chart/`. A renderer gets only the parsed data.

## 5. Sidebar

### 5.1 Definition

`src/lib/sidebar.ts` is the only source of the sidebar, the reading order (previous and next), and the sections of `llms.txt`.

- `title` optionally shortens a page's name. `pages` optionally nests pages, which come right after their parent in reading order.
- `Reference` is always the last section.
- The build fails unless every file in `docs/` appears exactly once and every slug has a file, so a new doc needs a section.

### 5.2 Layout

The overview link to `/docs` is at the top, outside any section. `Reference` sits at the bottom, below a divider. An item with nested pages has a toggle and opens by itself while the current page is in it.

## 6. Pages

### 6.1 Home `/`

Left-aligned, without glows or gradients. Thin lines separate the sections, and headings carry a number. Outline means planned and solid means implemented, throughout the page.

**Motion.** These rules hold for the whole page:

- The prerendered frame is complete without JavaScript, and animations continue from it, so nothing jumps on load.
- Animations run only on screen. The two that loop, the Hero and the pipeline simulation, start paused under `prefers-reduced-motion`, have a pause control, and keep the visitor's choice in `localStorage`. They write the DOM directly from `requestAnimationFrame`.
- Sections below the Hero play once when they scroll into view (`components/home/reveal.ts`), only with `transform`, `opacity`, and colors. Content already in view at hydration does not play, so nothing visible disappears. Nothing plays under reduced motion.

**Hero** (`components/home/signal-path.tsx`). The 24 volume bars of og.png, with their geometry from `brand/flow-mark.json`, below the tagline, buttons, and brew command.

- A water line runs through the bars as a slit-scan: each bar shows the level one frame (1/24 s) before the bar to its right. The first 20 draw the waveform of the last second, and the last 4, the mark, fill up to the level as meters. The timecodes and a dimension line below say that the bars are 24 frames, 1 second.
- It is drawn, not a video, because 24 fps looks rough. The level is a sum of sines without a short common period, so it does not visibly repeat.
- The mark is a play button (`docs/brand.md`): pressing it pauses on that frame, and the dashed envelope turns solid.
- The version is `MARKETING_VERSION` of `project.yml`, and the download links to that release's DMG. At `0.0.0` the page says the app is not released and has no download button.

**Comparison** (`lib/benchmark/compete-hero.ts`). The heaviest clip of the latest `History/Compete/` record: each metric's ratio to IINA, the closest player in features, and a bar per player from lowest to highest. QuickTime Player is marked as a reference. The metrics are those of `docs/compete.md` without instructions per frame. Without a record the section is hidden.

**Data flow** (`components/home/pipeline.tsx`). The video path of `docs/architecture.md#data-flow` on three lanes, CPU, Media Engine, and GPU, dropping one lane at a time and never climbing back. Planned Frame Graph nodes are outlined, and the first three design principles below are numbered on the diagram. Below `xl` it is a list, which stays for screen readers from `xl`.

From `xl` the diagram runs a simulation (`lib/pipeline-sim.ts`) of 1080p 23.976p H.264 on the 120 Hz display of an M4 Max, slowed down 8 times:

- Queues follow the engine's rules (`docs/architecture/engine.md#batched-wakeups`, `#decoding`, `#frame-budget`, `#clock-and-av-sync`). Their limits are read at build time from `EngineConfiguration.swift` and `FrameSubmitter.swift` (`lib/engine.ts`), and the build fails if one is missing.
- The content is like the benchmark clip `bench-1080p24-h264.mp4`, and the timings were measured on an M4 Max, as the page says: about 2 ms in VideoToolbox for a P or B frame and 6 ms for an I frame, 95-190 µs of GPU time, and 8 decoded surfaces.
- Packets and surfaces show their frame number and type, so `FrameReorder` visibly turns decode order into display order. A surface goes from the pool through the decoder and queues to the screen and back, and is never copied.
- `components/home/choreography.ts` replays the simulation's events, so a surface visits every stop in straight moves even when the simulation is faster than the eye. Under reduced motion, surfaces jump to their places.
- Charts and counters show the queue depth and decode time of the last 10 s, timecode, bitrate, GPU time, wakeups per thread, dropped frames, and the bytes that passed through the CPU or stayed in IOSurfaces.
- It is a pure function with integer randomness, so prerendering (JSC) and the browser (V8) agree. `bun test` holds its invariants: queue limits, each surface in one place, no drops, one wakeup per batch, frame order, and the measured timings.

**Progress** (`components/home/progress.tsx`). The checkboxes of `docs/requirements.md`: a row per category and a bar per requirement. Done is solid, not done is an outline, and `— unplanned` is a dashed outline. A bar shows its requirement in a tooltip and links to its category. Each category is one tab stop, with the arrow keys, Home, and End to move between bars.

### 6.2 Doc page `/docs/<slug>`

Previous and next follow the sidebar. The page actions copy the Markdown, open the `.md`, and edit on GitHub.

### 6.3 Docs overview `/docs`

Generated from the sidebar. Its Markdown is `/docs/index.md`.

### 6.4 Markdown elements

`components/mdx/` maps Markdown elements to coss ui components.

### 6.5 Shared

- The theme follows the system, and the visitor's choice is kept in `localStorage`. An inline script in `<head>` applies it before the first paint, so the page does not flash.
- Colors follow `docs/brand.md`. `scripts/generate-brand.py` generates the favicon, apple-touch-icon, `og.png` and `og-zh-TW.png`, and the logo's geometry; do not edit them by hand. The text of the og images is `taglines` in `src/lib/site.ts`.
- `lib/seo.ts` gives every page Open Graph tags and an X card with the same title, description, and the og image of the locale. Docs use the English one, as their content is English.

### 6.6 Modules `/modules`

Lists `community/modules.json` (Community Modules, `docs/architecture/modules.md#community-modules`), a card per module sorted by name, or an empty state. A card shows the name, description, version, and repository, with buttons to install in Flow (a `flow://install` link, `docs/cli.md#install-a-module`) and to download the `.flowmodule`; id, license, and SHA-256 are only in `/modules.md` and `/modules.json`. The header says that modules are reviewed and run with Flow's permissions, and links to `/docs/module-sdk#community-modules` and to the list on GitHub.

- `lib/modules/catalog.ts` checks the list, and a violation fails the build. Its rules are those of `ModuleCatalog` in `FlowModuleFormat`, so change both together. Only the website rejects unknown keys, so that a misspelled key fails the PR.
- Static Assets serves `/modules.json` to Flow, which revalidates it with its ETag.

## 7. Benchmark

`docs/benchmark.md` defines the method and the metrics. The page only shows results, and links to `/docs/benchmark` and `/docs/compete`.

### 7.1 Data sources

| File in `Benchmarks/` | Content | Used for |
| --- | --- | --- |
| `History/<baseline>.jsonl` | One file per machine (such as `m4-max`), one line per `scripts/bench.sh baseline` | The page |
| `History/Compete/<baseline>.jsonl` | One line per `scripts/bench.sh compete --record`. Adds `players` (versions by test prefix, without players not installed) and `display` (the main display). Tests are named `<player>-<clip>` | `docs/compete.md` (§7.7) and the home page (§6.1) |
| `History/Launch/<baseline>.jsonl` | One line per `scripts/bench.sh launch --record`. Adds `display` | Highlights (§7.3) |
| `Thresholds/<target>.<test>.p90.json` | The p90 thresholds | Threshold lines. Only series with a threshold draw p90 |

- `scripts/bench/summarize.jq` defines the format, which the website never changes. `bench.sh` may add fields; a missing or mistyped required field fails the build with `<file>:<line>`.
- package-benchmark names its built-in metrics differently in thresholds and in History. `lib/benchmark/thresholds.ts` maps them, and the build warns about thresholds that match nothing.
- Without any History the page shows an empty state, and the build passes.

### 7.2 Build output

| Path | Content |
| --- | --- |
| `/benchmark` | Prerendered HTML: the machines, and the environment and highlights of the default machine |
| `/benchmark/<baseline>/<target>.json` | One target of one machine in columns, downloaded when selected |
| `/benchmark.md` | Markdown tables of each machine's latest results (§8) |

Columns avoid repeating every key in every run; one line of History is over 200 KB.

### 7.3 Page `/benchmark`

- The machine defaults to the gate machine `m4-max`, or the first one without it.
- Highlights (`lib/benchmark/highlights.ts`) show the latest p50 and its change from the previous record (§7.5). The `Launch` target reads `History/Launch/`.
- The environment and highlights are prerendered; charts render in the browser from the JSON of §7.2.
- Filters live in the URL's search params, so a view can be shared. Defaults stay out of the URL, and changes add no history entries.

**Trend charts**

- Records are spaced equally, since their dates are irregular and would bunch up. A chart starts at the series' first value.
- Only p50 and the p25-p75 band are drawn: p50 shows regressions, and p90 only matters against a threshold (`docs/benchmark.md`). Series with a threshold also draw p90 and the threshold.
- A change of macOS, Xcode, Swift, or model is a dashed vertical line, so a jump caused by the toolchain is not read as a regression. The tooltip has the details, because labels would overlap.
- Dirty records are hollow points.
- Only series in the latest shown record appear; renamed or removed scenarios stay in History. Series that never change are hidden by default, which takes at least two records.

**Needs attention** (`lib/benchmark/flags.ts`): p90 is over the threshold, or the latest p50 is worse than each of the last 5 and more than 1% off their median. Comparing only with the previous record would flag dozens of Playback series for noise.

**Micro** is a table with a row per test and a column per metric: the latest p50, its change, a sparkline, and an icon on values that need attention. A row opens to its trend charts. A sparkline spans at least 5% of the value, so noise does not look like a swing.

**Playback** has a card per metric, grouped by test and then by `lib/benchmark/category.ts`. Series that need attention are listed first, most severe at the top, with links to their cards. Only the first category of each test starts open, and cards draw their charts when they come into view, because there are hundreds of series.

**Size** (`lib/benchmark/size.ts`) is deterministic and mostly shows what the app is made of:

- Composition: `totalBytes` split into the main executable, frameworks, resources, metallibs, and the rest.
- Recent changes: the records in which something changed, with the commit, the change in total size, and the items that changed. Metrics that are sums of others are left out.
- A table per category, with module symbols split into Flow modules, FFmpeg and C libraries, and the system and Swift runtime. Tables sort by size, change from the previous record, or change from the earliest one, and rows open to their trend.
- Charts are step lines without a band, because values change only at commits.

### 7.4 Number formats

`lib/benchmark/format.ts` picks the unit from the metric's name. `formatValues` gives a group of values, such as a table row, the unit of the smallest one.

### 7.5 Direction

`lib/benchmark/direction.ts` picks the direction from the metric's name; most metrics are costs, so the default is lower is better. Better is green and worse is red. Metrics without a direction and changes under 1% stay uncolored, but any change from 0 is colored, because counters must stay 0.

### 7.6 Local viewing

`/benchmark` is the only trend chart. `bun --cwd website run dev` reads `History/` from the working tree, including records not committed. The deployed site shows the History of its ref, so new records appear with the next deployment.

### 7.7 Comparison with other players

`docs/compete.md` is a doc and not a page of its own: it holds only the latest results, and GitHub shows it too.

- `bun run compete-doc` generates everything between `<!-- compete:start -->` and `<!-- compete:end -->` from `History/Compete/`; `scripts/bench.sh compete --record` runs it. The text outside the markers is written by hand. `bun test` checks that the two match.
- Each machine has its environment, player versions, display, date, and commit, then a table per clip under `<!-- chart bar scale=row sort=asc ref=Flow -->`. The rows are the key metrics of `lib/benchmark/compete.ts`, p50 only; the chart works out the ratios.
- `public/_redirects` sends the old URLs `/benchmark/compete` and `/benchmark/compete.md` to `/docs/compete` and `/docs/compete.md` (301).

## 8. AI friendliness

| Path | Content | Content-Type |
| --- | --- | --- |
| `/docs/<slug>.md` | `# <title>`, `URL: https://flow.lanstar.dev/docs/<slug>`, and the processed Markdown | `text/markdown; charset=utf-8` |
| `/docs/index.md` | The docs overview | Same |
| `/benchmark.md` | For each machine, its environment and the latest direction, p50, p90, and change per target, test, and metric, with a link to the raw file on GitHub | Same |
| `/modules.md` | A table of Community Modules: name and id, description, version, ABI, license, source, download, and SHA-256 | Same |
| `/llms.txt` | In the [llmstxt.org](https://llmstxt.org) format: `# Flow`, a summary, `.md` links with descriptions by sidebar section, then Benchmark and Community Modules | `text/plain; charset=utf-8` |
| `/llms-full.txt` | All docs in sidebar order, without the benchmark results | Same |
| `/docs`, `/docs/<slug>`, `/benchmark`, `/modules` with `Accept: text/markdown` | The matching `.md`, with `Vary: Accept` | `text/markdown; charset=utf-8` |

- Processed Markdown has §4.3, §4.4, and §4.7 applied: no H1, rewritten links, no comments.
- `isMarkdownPreferred` of `fumadocs-core/negotiation` decides. Markdown is returned only when it ranks above HTML, so browsers always get HTML.

- The Markdown is in English at every locale; a prefixed page returns the same file (§11).

## 9. Search

`api/search.json` is generated at build time from the docs only. It is downloaded when search first opens, and the search UI and engine load when the search button is hovered or focused, so neither is in the entry chunk. The sort index is off, because results rank by score only; this makes the file about 40% smaller.

## 10. Build and deployment

### 10.1 Vite

- `autoSubfolderIndex: false` writes pages as `docs/<slug>.html` and `404.html`. The default `<path>/index.html` would make Workers redirect `/docs/<slug>` to a trailing slash, and there would be no `404.html`. `prerender.filter` drops `/benchmark/`, which discovery adds for `benchmark/index.tsx`.
- `failOnError: true`: a page that fails to prerender fails the build.
- `lingui()` transforms the macros natively, without Babel, and fails the build on a missing translation (§11).
- Prerendering finds pages only through links, so `extraPages` in `vite.config.ts` must list every route that nothing links to, such as the `.md` and `.json` files.
- `redact()` uses the default preset with nothing turned off, since Dialog and Sheet need portals.
- Hydration keeps the attributes of the prerendered HTML, as in React, so the first render must match it:
    - Pages are prerendered without search params. What comes from them applies only after `useHydrated()`, and links that compare the whole path set `includeSearch: false`.
    - `404.html` is prerendered at `/404` but hydrates at the missing URL, where anything taken from the path differs. The root route mounts the page anew after hydration there.
    - A route must not match a URL that has no page. It would suspend while hydrating `404.html`, and Redact, unlike React, leaves the server's nodes that the client does not render in a Suspense boundary, so the page would show twice.
- The `build` script is `bun --bun vite build`. Vite's shebang is Node, so without `--bun` prerendering would run on the runner's Node.

### 10.2 Data loading

A static deployment has no server, so an ordinary server function fails during client navigation.

- Server functions called by route loaders use `staticFunctionMiddleware`, always last, which saves their results as static JSON while prerendering.
- Files of the repo are read only in server functions, server routes, and `vite.config.ts`. `lib/file-memo.ts` caches the parsed `History/` and `docs/` until a file changes, so prerendering parses them once and `vite dev` still sees edits.
- Large data (benchmark series, the search index) skips loaders; the browser fetches the static files.
- Doc pages use no server function: the loader loads the page's compiled chunk (`lib/doc-modules.ts`), so navigation is one request. `lib/vite-docs.ts` removes the server-only half of each chunk from the client and adds a `modulepreload` to the prerendered page.

### 10.3 Cloudflare

`public/_headers` also applies to what `worker.ts` fetches from `ASSETS`:

- `/assets/*` is cached forever, as file names carry a hash. Everything else keeps the default `max-age=0, must-revalidate`.
- Every response has the security headers. `script-src` in the CSP needs `'unsafe-inline'`, because TanStack Start inlines different hydration data in every page and hashes cannot be fixed; `style-src` needs it for inline styles. `img-src` allows `raw.githubusercontent.com` for the images of §4.4.

`worker.ts`, where a page is `/`, `/docs`, `/docs/<slug>`, `/benchmark`, or `/modules`:

1. `*.md` and `/llms*.txt`: sets the Content-Type of §8.
2. A page at any locale when Markdown is preferred: returns the matching `.md` with `Vary: Accept`.
3. A page without a prefix, for a visitor whose language is not English (§11): redirects to the prefixed one with a 302 that is never cached.
4. Otherwise: returns the HTML, with `Link: <the .md>; rel="alternate"; type="text/markdown"` if it has one, and `Vary` on what was negotiated.

`run_worker_first` in `wrangler.jsonc` lists the paths that reach the Worker. Static Assets answers all others, and `public/_redirects` works only for those (§7.7).

### 10.4 CI

The flow and the secrets are in `.agents/skills/release/references/ci.md`.

- The `website` job of Check builds before it runs prek, because the typecheck needs the generated `routeTree.gen.ts`. The build runs the checks of §4, §5, §6.6, and §7.1, so a mistake in `docs/` or `Benchmarks/History/` fails the PR. `bun test` and the e2e tests follow.
- Only `website.yml` deploys, called by Release with the tag or started by hand. Only the latest version deploys, so a backport never replaces the site with older docs.
- `concurrency: website-deploy` does not cancel a running deployment, so an older one cannot finish last and replace a newer one.
- PR previews (`website-preview.yml`) are only for PRs from the same repo, since forks get no secrets.

### 10.5 prek (`website/prek.toml`)

- `src/components/ui/` and `routeTree.gen.ts` are neither formatted nor linted.
- `lingui extract` rewrites the catalogs, so a commit that leaves them out of date fails.
- `package.json` must not define a `check` script, because `bun check` would run it instead.

### 10.6 Tests

- `bun test`: `bunfig.toml` preloads `scripts/lingui-macro.ts`, which transforms the macros outside Vite. Unit tests, and that `docs/compete.md` matches `History/Compete/`, `community/modules.json` fits the schema, and the links of `roadmap/` and the `docs/` references in code comments resolve.
- `bun run e2e`: Playwright against the built site under `wrangler dev`, in light and dark. No page may log a console error, CSP violations included. It also covers diagrams, charts, search, the home page's animations, the negotiation of §8 and §11, and the headers of §10.3. Files are named `*.e2e.ts` so that `bun test` does not load them.

## 11. Languages

### 11.1 URLs

English, the default, has no prefix; Traditional Chinese is under `/zh-TW`. `src/lib/locale.ts` is the only list of locales.

- **Routes** know nothing of the prefix: the router's `rewrite` strips it from incoming URLs and adds it to every `Link` and navigation. A router has one locale for life, so a link to another language loads the page.
- **Choosing**: for a page without a prefix, the Worker takes the `locale` cookie, else the first language of `Accept-Language` that the site has. Every kind of Chinese gets `/zh-TW`, and any other language gets English. A URL with a prefix is served as it is, so shared links keep their language. `vite dev` has no Worker, so open `/zh-TW` there.
- **Switching**: the header links to the same page in the other language, and following the link sets the cookie. The link keeps the search and hash.
- **Search engines** send no `Accept-Language` and get English at the unprefixed URL. Translated pages name each other with `hreflang`. Docs are in English at every locale, so theirs name the unprefixed URL as canonical, and `sitemap.xml` lists only that one.
- Each locale has its own `404.html`; Static Assets serves the nearest.

### 11.2 Messages

- Texts are written in English in the source with the Lingui macros (`Trans`, `t`, `msg`), and `src/locales/<locale>.po` holds the translations. After changing a text, run `bun run extract` and translate the new entries of `zh-TW.po`.
- Lists outside components hold `msg` descriptors, which the component resolves with `i18n._()`. Server functions return no messages, only keys, as their results are shared by all locales.
- The I18n instance belongs to the router, not to the module, because prerendering draws several locales at once.
- A page loads only the catalog of its locale, with a `modulepreload` (`lib/vite-chunks.ts`).
- Files that `vite.config.ts`, `source.config.ts`, or `scripts/` import must not use the macros, since Vite does not transform them.
- Dates follow the locale (`lib/date.ts`). Numbers and units look the same in both.

To add a language: extend the tables of `locale.ts`, `date.ts`, `seo.ts`, and `site.ts`, add its paths to `run_worker_first`, its image to `scripts/generate-brand.py`, and its catalog.
