# Bundled user handbook

[Read the handbook source](guide.md). In a running dashboard, **User guide** opens
`<mount>/guide`; the header's **Help for this page** opens the relevant chapter.
The guide inherits the dashboard router's browser pipeline, preserves a valid
workspace selector and opens in a separate tab so readers keep their current view.

This is the canonical end-user handbook. It explains concepts and dashboard tasks;
package READMEs own API contracts, and the other public guides own developer setup
and deployment procedures. Do not maintain another copy of these chapters by hand.

## Edit and build

Edit `guide.md`, `template.html`, `guide.css`, `guide.js` and the adjacent SVGs.
Keep chapter titles/anchors stable when possible because product help links and
saved bookmarks target them. Update `Loom.Dashboard.Guide.chapter/2` when changing
a target. Illustrations are original editable SVGs; they describe concepts, not
live measurements or screenshots.

The checked-in rendering was generated with Pandoc 3.10.2. Install Pandoc in the
documentation development environment (use that version for exact reproduction),
then run from the
repository root:

```sh
python3 scripts/build_user_guide.py
python3 scripts/build_user_guide.py --check
python3 scripts/check_docs.py
```

The build commits rendered HTML, styles, scripts and diagrams under
`packages/loom_dashboard/priv/guide`. Runtime serving needs no Pandoc, CDN, remote
font, JavaScript framework or external documentation service. Search and print
controls progressively enhance a complete document that also works without JavaScript.

## Verify

From `packages/loom_dashboard`, run
`mix test test/guide_test.exs test/navigation_test.exs` for scoped routing,
authentication inheritance, asset restrictions and contextual chapter targets.
Against a running updated preview:

```sh
LOOM_DASHBOARD_URL=http://127.0.0.1:4116 node scripts/check_user_guide.cjs
```

The browser check reads existing pages without submitting work. It verifies guide
entry points, search, deep links, images, mobile layout, keyboard use, the
no-JavaScript fallback and print output. `CHROMIUM_PATH` can select an installed
browser and `LOOM_SCREENSHOTS` changes its `/tmp/loom-user-guide` evidence directory.
