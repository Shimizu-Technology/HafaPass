# Public display font

`bricolage-public-latin.woff2` is derived from `bricolage-grotesque-latin-wdth-normal.woff2` in `@fontsource-variable/bricolage-grotesque@5.3.2`. It fixes the width axis at 82 and fixes the weight at 700. Characters outside the subset use the existing font stack.

To reproduce with FontTools and its WOFF2 extra, instantiate the width and weight axes, then subset the glyphs.

```sh
fonttools varLib.instancer bricolage-grotesque-latin-wdth-normal.woff2 wdth=82 wght=700 -o compact.woff2
pyftsubset compact.woff2 --output-file=bricolage-public-latin.woff2 --flavor=woff2 \
  --unicodes=U+0020-007E,U+00A0-00FF,U+0131,U+0152-0153,U+02BB-02BC,U+0304,U+2000-206F,U+20AC,U+2122,U+2212 \
  --layout-features=kern,liga
```

The font is distributed under the SIL Open Font License in `OFL-Bricolage.txt`.
