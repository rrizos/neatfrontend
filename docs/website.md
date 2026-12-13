# Website (neatapp.gr)

neatapp.gr is served by the same server as the API. Static pages come from
this repository's [`landing/`](../landing) folder; anything dynamic is rendered
by the backend.

| URL | Served from |
|---|---|
| `/` | `landing/index.html` — the landing page |
| `/terms`, `/privacy` | `landing/terms.html`, `landing/privacy.html`, generated from `landing/legal/*.txt` |
| `/.well-known/apple-app-site-association` | `landing/well-known/` — which links open the iOS app |
| `/brand/*`, favicons, `robots.txt`, `sitemap.xml` | `landing/` |
| `/post/<id>` | backend (`web` app) — a server-rendered post with Open Graph tags, so a shared link previews properly and opens in the app when it is installed |
| `/safetyportal`, `/deleteaccount` | backend — the support page and the account-deletion request form |
| `/api/*`, `/media/*` | backend API and uploaded media |

## Publishing

```sh
tools/deploy_web.sh --dry-run   # show what would change
tools/deploy_web.sh             # regenerate the legal pages, then publish landing/
```

The script regenerates the legal pages, copies `landing/` to the server's web
root over SSH (`rsync --delete`, so files removed here are removed there),
publishes `well-known/` as `/.well-known/`, and fetches every page back to check
it. It needs SSH access to the server; the host and key come from
`NEAT_DEPLOY_HOST` and `NEAT_DEPLOY_KEY`.

It publishes the website only. The backend deploys separately — see the
[backend operations guide](https://github.com/rrizos/neatbackend/blob/main/docs/operations.md).

## The landing page

`landing/index.html` is a single self-contained file with an EL/EN switch that
swaps the Greek markup for text from an English dictionary in the page itself.
English is the default; a saved choice of Greek is honoured. The language is
picked before first paint. The page's images are in `landing/img/`.

## Store clicks

Tapping a store button requests `/t/appstore` or `/t/googleplay`, and the
desktop QR code opens `/?get`, so all three show up in nginx's access log.
`tools/store_clicks.sh` counts them.

## Terms and Privacy

`landing/legal/{terms,privacy}.{el,en}.txt` are the single source of truth.
The app does not ship its own copy — Settings and sign-up link to `/terms` and
`/privacy` ([`legal_links.dart`](../lib/src/core/legal_links.dart)) — so
changing the text and publishing updates every installed app, with no release.

```sh
$EDITOR landing/legal/privacy.el.txt     # edit both languages
tools/deploy_web.sh
```

The plain-text format is load-bearing: the first line is the title, the second
the "last updated" line, then numbered `1. HEADING` sections whose bodies are
paragraphs and `•` bullets. [`generate_legal.py`](../landing/generate_legal.py)
renders each document as one bilingual page.

## Universal links

`landing/well-known/apple-app-site-association` lists which neatapp.gr paths
open the app on iOS (`/post/*`); the matching Android intent filters are in
`android/app/src/main/AndroidManifest.xml`. Add a path to both when the app
learns to handle a new kind of link.

## Generated images

Two image sets are generated from `landing/brand/logo-dark.png` and committed.
Both scripts need Pillow; re-run them after a logo change.

```sh
python3 landing/generate_og_default.py   # landing/brand/og-default.png — the social
                                         # card for shared posts with no image
python3 tools/generate_web_icons.py      # favicons and touch icons, into web/
```

`generate_web_icons.py` writes into `web/`, but the site publishes the copies in
`landing/` (`favicon.png`, `favicon.ico`, `icons/Icon-192.png`,
`icons/Icon-512.png`) — copy the new files across after regenerating.

The mark is a near-white script "n" on transparency, so the icons put it on the
brand's dark background; left bare it would vanish on a light browser tab.
