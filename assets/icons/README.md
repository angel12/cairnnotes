# Cairn Notes — app icon assets

The master artwork is the approved golden folded-paper cairn, on an ivory paper background.

## Apple platforms

- `CairnNotes-Master-1024.png`: square, opaque 1024 × 1024 base artwork.
- `iOS/Assets.xcassets/AppIcon.appiconset/`: universal iOS 1024 × 1024 asset catalog entry. CairnMobile uses this icon for both iPhone and iPad.
- `macOS/Assets.xcassets/AppIcon.appiconset/`: CairnMac uses these 10 macOS icon slots (16–512 pt at 1× and 2×).
- `macOS/CairnNotes.icns`: multi-resolution macOS bundle icon.
- `macOS/AppIcon.iconset/`: source PNG sizes for the legacy ICNS.
- `macOS/CairnNotes-macOS-1024.png`: transparent padded rounded tile for legacy/desktop packaging.

## Icon Composer (recommended for modern Apple platforms)

Open Icon Composer and create an icon supporting macOS and iOS. Use the system-provided 1024 × 1024 canvas.

Import in back-to-front order:
1. `IconComposer-Layers/01-Ivory-Background.png` — opaque parchment texture. Use as a background layer.
2. `IconComposer-Layers/02-Golden-Paper-Cairn.png` — transparent isolated foreground, centered on the same full square canvas.

Keep both layers aligned and unmasked. Group or lock the background if useful. The foreground is shaded by design; start with subtle or disabled glass/shadow effects, then preview on light/dark backgrounds, including tinted and small-size representations. Let Icon Composer apply the platform enclosure. Save your project as CairnNotes.icon and add the file to your Xcode target. The generated raster layers are separately reconstructed from the approved artwork and may differ slightly from the flattened master. No native .icon project or custom dark/tinted variants are included.

Apple reference:
https://developer.apple.com/documentation/xcode/creating-your-app-icon-using-icon-composer

## Windows

- `Windows/CairnNotes.ico`: 9 PNG-compressed entries from 16 to 256 px.
- `Windows/PNG/`: matching transparent raster sources.

## Linux

- `Linux/hicolor/<size>x<size>/apps/cairn-notes.png`: transparent icon tiles in 9 common hicolor sizes, from 16 to 512 px.
- Install these under your package's hicolor icon theme directory, and use `Icon=cairn-notes` in the desktop entry. If your package requires a reverse-DNS filename, rename the images and update that key accordingly.

## Menu bar

- `MenuBar/CairnNotesMenuBar.svg`: original simplified monochrome vector symbol.
- `MenuBar/CairnNotesMenuBar@1x.png`, `@2x.png`, `@3x.png`: black transparent template PNGs (18/36/54 px).
- `MenuBar/CairnNotesMenuBar.imageset/`: Xcode template-mode asset.

For AppKit, set the NSImage size to 18 × 18 points and its isTemplate property to true. SwiftUI can use Image("CairnNotesMenuBar").renderingMode(.template). The system can tint the template to match the menu bar.

## Verification

Checked icon PNG dimensions, alpha channels, asset catalog JSON, ICNS and ICO container formats and the ZIP archive. The Apple targets select their own AppIcon catalog through [project.yml](../../project.yml). Run `xcodegen generate` after changing the project configuration. Only the two Apple asset catalogs are bundled with the apps. The legacy macOS tile uses an approximate rounded mask, and Windows and Linux share the same desktop tile.
