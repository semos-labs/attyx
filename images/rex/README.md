# Rex session icon

`dinosaur.svg` is the editable source, derived from the supplied Rex dinosaur
reference. It has a solid white fill and transparent background, eye and mouth.
`dinosaur.png` is a transparent preview.

The macOS and Linux glyph caches use a bundled mask instead of an installed font.
The rasterizer keeps the fill opaque and antialiases only the edges. It reserves
U+F0000 and uses the following spacer to fit the icon without distorting it.

Regenerate the preview and mask with ImageMagick:

```sh
magick -background none images/rex/dinosaur.svg -resize 256x256 images/rex/dinosaur.png
magick -background none images/rex/dinosaur.svg -resize 128x128 -gravity center -background none -extent 128x128 -alpha extract -threshold 50% -depth 8 gray:src/render/rex_icon_mask.bin
```
