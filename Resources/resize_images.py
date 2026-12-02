#!/usr/bin/env python3
"""
Resize images whose width or height exceeds --max-size down to fit within
--target-size x --target-size (preserving aspect ratio) using ImageMagick.

Emits structured JSON lines when --json is passed so the macOS host app can
display live progress, counts, and per-file results.
"""

import argparse
import json
import os
import shutil
import subprocess
import sys

IMAGE_EXTENSIONS = (".jpg", ".jpeg", ".png", ".webp", ".gif", ".tiff", ".tif", ".bmp")


def emit(event_type, use_json, **payload):
    if use_json:
        record = {"event": event_type, **payload}
        print(json.dumps(record, ensure_ascii=False), flush=True)
    else:
        msg = payload.get("message")
        if msg:
            print(msg, flush=True)


def find_tool(name):
    found = shutil.which(name)
    if found:
        return found
    for candidate in (f"/opt/homebrew/bin/{name}", f"/usr/local/bin/{name}", f"/usr/bin/{name}"):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def get_image_dimensions(identify_bin, file_path):
    """Returns (width, height) of an image using ImageMagick 'identify', or (None, None)."""
    try:
        result = subprocess.run(
            [identify_bin, "-format", "%w %h", f"{file_path}[0]"],
            capture_output=True,
            text=True,
            check=True,
        )
        parts = result.stdout.strip().split()
        if len(parts) >= 2:
            return int(parts[0]), int(parts[1])
    except Exception as e:
        print(f"Error identifying {file_path}: {e}", file=sys.stderr, flush=True)
    return None, None


def resize_image(mogrify_bin, file_path, target_size):
    """Resizes the image in-place using 'mogrify -resize {target_size}x{target_size}>'."""
    try:
        subprocess.run(
            [mogrify_bin, "-resize", f"{target_size}x{target_size}>", file_path],
            capture_output=True,
            text=True,
            check=True,
        )
        return True, None
    except subprocess.CalledProcessError as e:
        err = (e.stderr or e.stdout or str(e)).strip()
        return False, err
    except Exception as e:
        return False, str(e)


def collect_images(targets):
    image_paths = []
    seen = set()

    def add_if_image(path):
        real = os.path.abspath(path)
        if real in seen:
            return
        ext = os.path.splitext(real)[1].lower()
        if ext in IMAGE_EXTENSIONS:
            seen.add(real)
            image_paths.append(real)

    for target in targets:
        if os.path.isdir(target):
            for root, dirs, files in os.walk(target):
                dirs[:] = sorted(d for d in dirs if not d.startswith("."))
                for fname in sorted(files):
                    if fname.startswith("."):
                        continue
                    add_if_image(os.path.join(root, fname))
        elif os.path.isfile(target):
            add_if_image(target)

    return image_paths


def main():
    parser = argparse.ArgumentParser(description="Resize large images in-place using ImageMagick.")
    parser.add_argument("--max-size", type=int, default=None, help="Optional maximum allowed width or height in px (defaults to --target-size)")
    parser.add_argument("--target-size", type=int, default=1376, help="Target bounding box size in px")
    parser.add_argument("--json", action="store_true", help="Emit JSON-lines progress events")
    parser.add_argument("paths", nargs="+", help="Image files or folders to process")
    args = parser.parse_args()

    if args.target_size <= 0 or (args.max_size is not None and args.max_size <= 0):
        emit("error", args.json, message="Max size and target size must be positive integers.")
        return 1

    max_size = args.max_size if args.max_size is not None else args.target_size

    identify_bin = find_tool("identify")
    mogrify_bin = find_tool("mogrify")
    if not identify_bin or not mogrify_bin:
        emit(
            "error",
            args.json,
            message="ImageMagick ('identify' and 'mogrify') was not found. Install it with: brew install imagemagick",
        )
        return 1

    image_paths = collect_images(args.paths)
    total = len(image_paths)
    base_dir = None
    if total > 1:
        try:
            base_dir = os.path.commonpath(image_paths)
        except ValueError:
            base_dir = None
    elif total == 1:
        base_dir = os.path.dirname(image_paths[0])

    emit("start", args.json, total=total, max_size=max_size, target_size=args.target_size, message=f"Found {total} image(s) to check.")

    large_count = 0
    resized_count = 0
    skipped_count = 0
    failed_count = 0

    for idx, path in enumerate(image_paths, start=1):
        display_name = os.path.relpath(path, base_dir) if base_dir else os.path.basename(path)
        width, height = get_image_dimensions(identify_bin, path)

        if width is None or height is None:
            failed_count += 1
            emit(
                "item",
                args.json,
                index=idx,
                total=total,
                status="failed",
                name=display_name,
                path=path,
                message=f"Failed to read dimensions: {display_name}",
            )
            continue

        if width > max_size or height > max_size:
            large_count += 1
            ok, err = resize_image(mogrify_bin, path, args.target_size)
            if ok:
                new_w, new_h = get_image_dimensions(identify_bin, path)
                resized_count += 1
                if new_w and new_h:
                    msg = f"{display_name}: {width}×{height} → {new_w}×{new_h}"
                else:
                    msg = f"{display_name}: {width}×{height} → resized"
                emit(
                    "item",
                    args.json,
                    index=idx,
                    total=total,
                    status="resized",
                    name=display_name,
                    path=path,
                    old_width=width,
                    old_height=height,
                    new_width=new_w,
                    new_height=new_h,
                    message=msg,
                )
            else:
                failed_count += 1
                emit(
                    "item",
                    args.json,
                    index=idx,
                    total=total,
                    status="failed",
                    name=display_name,
                    path=path,
                    message=f"{display_name}: resize failed ({err})",
                )
        else:
            skipped_count += 1
            emit(
                "item",
                args.json,
                index=idx,
                total=total,
                status="skipped",
                name=display_name,
                path=path,
                old_width=width,
                old_height=height,
                message=f"{display_name}: {width}×{height} (within {max_size}px, skipped)",
            )

    emit(
        "summary",
        args.json,
        total=total,
        large=large_count,
        resized=resized_count,
        skipped=skipped_count,
        failed=failed_count,
        message=f"Done — {resized_count} resized, {skipped_count} skipped, {failed_count} failed (out of {total}).",
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
