# Suggestion icons

The glyph set the popup draws beside each suggestion, taken from
`icons/` in [withfig/autocomplete](https://github.com/withfig/autocomplete)
(MIT). These are the icons Fig itself used, so a `fig://icon?type=git` renders
exactly what it always did.

Upstream served these from a CDN over https. figless serves them from the app
bundle through the `fig:` scheme, so drawing a suggestion list never causes a
network request. See `host/Sources/FiglessKit/AssetProvider.swift`.
