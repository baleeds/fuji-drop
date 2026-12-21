# Lightsmith website

Static pages for the App Store listing:

| App Store Connect field | Page |
| --- | --- |
| Marketing URL | `index.html` |
| Support URL | `support.html` |
| Privacy Policy URL | `privacy.html` |

Plain HTML and CSS, no build step. Preview with `python3 -m http.server -d site` and open
http://localhost:8000.

Cloudflare Workers Builds deploys this folder to https://getlightsmith.app on every push to
`main` that touches `site/` (`wrangler.jsonc` at the repo root serves `site/` as static assets;
deploy command `npx wrangler deploy`, build watch paths `site/*` and `wrangler.jsonc`).
`.assetsignore` keeps this README off the site.

Before/after images: `LIGHTSMITH_SAMPLES=1 LIGHTSMITH_ONLY=DSCF2063,DSCF0176 tools/kit-tests.sh
WebsiteSheetTests` renders the camera JPEG, Auto and the owner's edit at 1600 px into
`build/site-sheets/<photo>/`; `testWebsiteMerge` merges `samples/bracket/glacier/` and writes the camera JPEG and Auto on the
merge into `build/site-sheets/glacier/` (the site crops both to the area they share: camera `1597x1056+0+3`, merge `+3+0`); the portrait is `testWebsitePortraits` with `LIGHTSMITH_PORTRAIT=/path/to/_DSC5565.ARW`, the Play Raw "summer portrait" by fwolny (https://discuss.pixls.us/t/summer-portrait/14077, CC BY-SA 4.0: keep the credit, and the crops stay CC BY-SA); the site uses `face-strong` cropped `1000x1000+2750+2050`. Strip metadata before adding one (`magick in.jpg -strip out.jpg`). Keep
recognisable people off the public pages unless they've agreed.
