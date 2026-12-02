# Image Resizer for macOS

A lightweight, native macOS SwiftUI utility for batch-resizing large images in-place using drag-and-drop and ImageMagick.

<p align="center">
  <img src="Resources/screenshot.png" alt="Image Resizer for macOS" width="520" />
</p>

## Features

- **Drag & Drop Support**: Drop individual images or entire folders onto the app window—or directly onto `ImageResizer.app` in Finder or the Dock. Folders are scanned recursively (skipping hidden files and folders).
- **Separate Max Size & Target Size Controls**:
  - **Max Size (Optional)**: Empty by default (defaults to **Target Size**). When set, only images whose width or height exceeds this pixel threshold are resized; smaller images are left untouched.
  - **Target Size**: Resizes matching images to fit within the target bounding box while preserving aspect ratio (`mogrify -resize {TARGET}x{TARGET}>`).
  - Both values are persisted across launches.
- **Quick Target Size Presets**: One-click menu for `1024px`, `1376px`, `1920px`, `2560px`, `3840px`, `5120px`, and `5504px` (updates **Target Size** only).
- **Live Progress & Activity Log**: Real-time progress bar, cancel support, resized/skipped/failed counters, and a filterable per-file log showing before-and-after dimensions.
- **Supported Formats**: JPG, JPEG, PNG, WebP, GIF, TIFF, TIF, and BMP.

## Requirements

- **macOS 14.0 (Sonoma)** or later
- **ImageMagick** (`identify` and `mogrify`):
  ```bash
  brew install imagemagick
  ```
- **Python 3** (standard macOS or Homebrew installation)

## Usage

1. Open `ImageResizer.app` (optionally move it to `/Applications`).
2. Set your desired **Target Size** in pixels (or choose one from **Presets**), and optionally set a **Max Size** threshold.
3. Drag and drop images or folders into the drop zone, or click **Choose Files or Folders…**.
4. Review the resized, skipped, and failed results in the live log.

> **Note:** Images are resized **in-place**. Make a backup first if you need to preserve the original files.

## Building from Source

Requires Xcode Command Line Tools (`swiftc`, `iconutil`, `codesign`):

```bash
./build.sh
```

This compiles `Sources/ImageResizerApp.swift`, generates `AppIcon.icns` from `Resources/AppIconSource.png`, bundles `Resources/resize_images.py` and `Resources/Info.plist`, and ad-hoc signs `ImageResizer.app`.

## Project Structure

```text
ImageResizer/
├── ImageResizer.app          # Built macOS application bundle
├── Sources/
│   └── ImageResizerApp.swift # Native SwiftUI + AppKit interface
├── Resources/
│   ├── Info.plist            # App bundle metadata & document types
│   ├── resize_images.py      # Bundled ImageMagick resize script
│   ├── AppIconSource.png     # Active 1024×1024 app icon artwork
│   ├── screenshot.png        # App screenshot for README
│   └── IconVariants/         # Alternative icon designs
├── Scripts/
│   └── generate_icon.swift   # macOS squircle iconset generator
└── build.sh                  # Build and signing script
```

## Support

If you find this app useful, you can support its development here:

☕ https://buymeacoffee.com/waikiki.com
