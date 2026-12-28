# Furtive live viewer

Read-only Dart Web application. It shares `packages/furtive_share` with the
mobile app and uses Leaflet directly through JS interop; Flutter, CanvasKit,
MapLibre, storage, and sensors are intentionally absent.

On Android and iOS, Directions opens an external maps app with the last known position, without sharing the link or accessing your location.

## Build

From the repository root:

```sh
fvm exec dart run melos run viewer:build
```

The static output in `build/viewer/` includes Leaflet 1.9.4 and its images, verified by SHA-256, and its BSD-2-Clause license (`vendor/leaflet.LICENSE`). The digest-pinned Protomaps Leaflet renderer ships with its BSD-3-Clause license and bundled dependencies' `THIRD_PARTY_NOTICES`. The locally hosted Space Grotesk font ships with its own OFL license. The application JS and CSS use content-hashed filenames; the packager removes superseded versions when the output directory is reused.

## Hosting contract

The host must serve:

- Protomaps-schema Mapbox Vector Tiles (MVT) at `/tiles/{z}/{x}/{y}.mvt` (XYZ), the same-origin default. To use another endpoint, set `VIEWER_TILE_URL` when running `fvm exec dart run melos run viewer:build`. A cross-origin endpoint must use HTTPS and return `Access-Control-Allow-Origin` for the viewer's origin (or `*` for public tiles). The packager adds only that host to `connect-src`, not to `img-src`. Serve protobuf, not PNGs or HTML; for example, use `Content-Type: application/vnd.mapbox-vector-tile`.
- the viewer over HTTPS so links containing `wss://` relays are not downgraded;
- `index.html` without long-lived caching and content-hashed static assets with
  compression;
- a CSP that permits same-origin scripts/styles/images and `wss:` connections,
  while refusing frames, objects, sensors, and referrers.

**Migrating from raster:** replace the old `.png` source with a compatible vector tile endpoint and rebuild/redeploy the viewer. Packaging rejects raster URLs; renaming PNG files is not a migration. Existing share links still work, and the encrypted track does not depend on the basemap.

Individual MVT responses are limited to 8 MiB, checked against `Content-Length` when available and again against the decoded body size. Ten sampled public z15 tiles around Hyde Park were 21,311–169,973 bytes decoded; the cap leaves room for dense tiles.

The HTML sends `no-referrer`, and tile fetches enforce it too. The tile host still sees the visitor's IP address and viewed tile coordinates; for cross-origin requests it also receives the viewer's CORS `Origin`. It never receives the link fragment or the decrypted positions. Never move the key material in the fragment to a query parameter or send it in logs or telemetry.

The production server must send a CSP with the same directives plus `frame-ancestors 'none'`, as well as `Permissions-Policy` and HSTS. `frame-ancestors` is ignored in a meta element.

The current Pages deployment sends none of them — measured, not assumed, in
`docs/SHARE-TRACKING.md`. Enforcing HTTPS there yields the redirect but no HSTS
header, and no `x-frame-options` fallback covers the missing `frame-ancestors`.

## GitHub Pages deployment

`.github/workflows/deploy-viewer.yml` publishes the viewer to
`https://furtive.ethicnology.com/share/`, and the presentation page at the root
of that domain. It exists to check a real link end to end — fragment parsing,
key derivation, relay connection, decryption, drawing — against a real browser.

The dedicated domain is the point of indirection the links need: the viewer
origin is compiled into the app, so hosting can later move from Pages to a host
that satisfies the contract above without invalidating a single emitted link.
A `CNAME` record points the subdomain at `ethicnology.github.io`, and
`site/CNAME` ships in the artifact so the custom domain survives a cleared
repository setting.

The site root is deliberately script-free. A share key lives in the fragment of
a `/share/` URL, so nothing outside the audited viewer bundle should ever be in
a position to read one — which also rules out routing to the viewer from a
script at the root.

It runs on pushes to the default branch that touch the viewer, the shared
package, the site root, the packager or the font assets, and can be dispatched manually — a
`workflow_dispatch` entry only works from the default branch, which is also why
the paths filter is safe here: forcing a redeployment is a click, not a commit.

It is not a production deployment, and it does not satisfy the contract above:

- Pages cannot proxy tiles, so that build uses the public, keyless endpoint `https://maps.bullbitcoin.com/planet/{z}/{x}/{y}.mvt`. Its only extra CSP source is `https://maps.bullbitcoin.com` in `connect-src`. The observer can turn off the map without affecting the encrypted route.
- Pages sends no custom headers, so `frame-ancestors`, `Permissions-Policy` and
  a header-delivered CSP are unavailable; the `meta` CSP in `index.html` is all
  there is, and `frame-ancestors` does not work from a `meta` element.

Three things are set outside this repository:

1. Pages source must be `GitHub Actions`, not a branch. A branch source makes
   Pages serve the tree through Jekyll, which never compiles the viewer.
2. The `github-pages` environment restricts deployments by branch, and the
   default branch has to be among them under Settings → Environments →
   `github-pages`, or the run is refused.
3. The app only produces links once built with the matching viewer origin:
   `SHARE_VIEWER_URL=https://furtive.ethicnology.com/share/ fvm exec dart run melos run apk`, which
   the release workflow reads from the `SHARE_VIEWER_URL` repository variable.
