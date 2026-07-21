# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project overview

Personal tech blog built with [Hugo](https://gohugo.io/) + [Hextra](https://imfing.github.io/hextra/) theme, deployed to GitHub Pages at `https://outsider-persl.github.io/blog/`.

- **Source**: https://github.com/outsider-persl/blog
- **Live**: https://outsider-persl.github.io/blog/
- **Hugo version**: 0.164.0 (extended), Go 1.26

## Common commands

```bash
./scripts/setup.sh          # First-time: check deps, download theme, verify build
./scripts/dev.sh            # Local preview at http://localhost:1313/blog/ (includes drafts)
./scripts/build.sh          # Production build → public/
./scripts/new-post.sh <slug> ["Title"]  # Create a draft post
./scripts/update-theme.sh   # Bump Hextra theme to latest
```

Direct Hugo usage:

```bash
hugo mod tidy               # Sync Hugo modules (theme)
hugo server --buildDrafts   # Dev server
hugo --gc --minify           # Production build
```

Local preview always at `http://localhost:1313/blog/` — the `/blog/` subpath is required because `baseURL` includes it.

## Architecture

### Hugo module setup

Hextra is pulled as a Hugo module (`github.com/imfing/hextra v0.12.3`), declared in `hugo.yaml` under `module.imports` and tracked in `go.mod`. There is no git submodule or vendored theme copy — `hugo mod tidy` fetches it.

### Content model

| Directory | Purpose |
|-----------|---------|
| `content/_index.md` | Homepage content |
| `content/about.md` | About page (single page, not a section) |
| `content/archives.md` | Archives listing |
| `content/blog/` | Blog posts (section with `_index.md`) |
| `content/blog/<slug>/index.md` | Each post is a **page bundle** — article + cover image live together |
| `content/tags/` | Tag taxonomy pages |

### Post structure

Each post is a Hugo page bundle:

```
content/blog/<slug>/
├── index.md    # Article with front matter (title, slug, date, draft, tags, categories, authors)
└── cover.svg   # 56×56 cover image (auto-detected, or override via front matter `cover:`)
```

Post URLs are flat: `/blog/<slug>/` (driven by `permalinks.blog: /:slug/` in `hugo.yaml`). The `slug` in front matter determines the URL; without it, Hugo falls back to the directory name.

### Layout overrides

Custom layouts in `layouts/` override Hextra's defaults. The key ones:

| File | What it renders |
|------|----------------|
| `layouts/home.html` | Homepage: profile header + recent 3 posts |
| `layouts/blog/list.html` | Blog index: tag filter bar + paginated post list (5/page) |
| `layouts/single.html` | Single pages (about, archives, etc.) + about links partial |
| `layouts/archives.html` | Year-grouped timeline of all blog posts |
| `layouts/taxonomy.html` | Tags overview (tag cloud) |
| `layouts/term.html` | Posts filtered by tag (reuses tag filter bar + post list) |

### Partials

Custom partials live under `layouts/partials/`, organized by area:

- `home/` — profile header, recent posts module
- `blog/` — tag filter bar (active-state highlighting on blog list + tag pages)
- `site/` — page header with label/title/description
- `utils/` — post cover image resolver (`cover.*` auto-detection from page bundle), icon helper
- `about/` — contact links (GitHub, email, repo)

Hextra theme component override in `layouts/_partials/components/blog-pager.html` — pagination rail with prev/next buttons.

### Custom CSS

All custom styles live in `assets/css/custom.css` (~16KB). Hextra loads this via Hugo's asset pipeline — no separate build step needed.

### Static assets

`static/images/` — logo SVGs (light/dark variants) and `avatar.png`. Referenced in `hugo.yaml` navbar config and the profile partial.

### Permalinks

Blog posts use flat URLs: `/:slug/` → resolves to `/blog/<slug>/` because the blog section prefix applies. The `slug` front matter field is the canonical URL key.

### CI/CD (GitHub Actions)

`.github/workflows/deploy.yaml` — on push to `main`: checks out repo, installs Hugo Extended 0.164.0, runs `hugo --gc --minify`, deploys to GitHub Pages via `actions/deploy-pages@v4`. The `baseURL` is set from Pages' `base_url` output so it adapts to the environment.

## Key conventions

- **Drafts**: posts have `draft: true` in front matter; remove it to publish. `dev.sh` includes drafts; production build does not.
- **Covers**: place `cover.svg` or `cover.png` in the post's page bundle. The `utils/post-cover.html` partial resolves it via `Resources.GetMatch "cover.*"`. Override with `cover: custom-name.svg` in front matter.
- **Tags**: defined in post front matter as `tags: [Rust, Macro]`. The tag filter bar on blog/tag pages reads from `site.Taxonomies.tags`.
- **Markdown extensions**: LaTeX math delimiters (`$$...$$`, `$...$`, `\[...\]`, `\(...\)`) enabled via Goldmark passthrough extension. `unsafe: true` allows raw HTML in markdown.
- **Subpath deployment**: everything lives under `/blog/`. Internal links must be relative or use Hugo's `relURL`/`RelPermalink` — never hardcode absolute paths without the subpath.
- **CJK**: `hasCJKLanguage: true` in config for proper Chinese/Japanese/Korean handling.
