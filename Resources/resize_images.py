#!/usr/bin/env python3
"""
Batch image processing using ImageMagick. Three modes:

  resize   Shrink images whose width or height exceeds --max-size to fit within
           --target-size x --target-size, in-place (preserving aspect ratio).
  crop     Center-crop images to the --aspect W:H ratio, in-place.
  convert  Write a copy of each image as --format next to the original,
           carrying over its Finder tags. Originals are never modified.

Emits structured JSON lines when --json is passed so the macOS host app can
display live progress, counts, and per-file results.
"""

import argparse
import ctypes
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
from collections import namedtuple

IMAGE_EXTENSIONS = (".jpg", ".jpeg", ".png", ".webp", ".gif", ".tiff", ".tif", ".bmp")
CONVERT_EXTENSIONS = IMAGE_EXTENSIONS + (".heic", ".heif", ".avif")

OutputFormat = namedtuple("OutputFormat", "label extensions options alpha icc")

# The first extension is the one given to new files. Lossy formats use a high
# quality setting and, where configurable, full-resolution (4:4:4) color.
FORMATS = {
    "jpeg": OutputFormat("JPEG", (".jpg", ".jpeg"), ["-quality", "95", "-sampling-factor", "4:4:4"], False, True),
    "png": OutputFormat("PNG", (".png",), [], True, True),
    "webp": OutputFormat("WebP", (".webp",), ["-quality", "95", "-define", "webp:method=6"], True, True),
    "heic": OutputFormat("HEIC", (".heic", ".heif"), ["-quality", "95"], True, True),
    "avif": OutputFormat("AVIF", (".avif",), ["-quality", "90"], True, True),
    "tiff": OutputFormat("TIFF", (".tiff", ".tif"), ["-compress", "Zip"], True, True),
    "gif": OutputFormat("GIF", (".gif",), [], True, False),
    "bmp": OutputFormat("BMP", (".bmp",), [], False, False),
}
ANIMATED_EXTENSIONS = (".gif", ".webp")
CMYK_FORMATS = ("jpeg", "tiff")

# EXIF orientations that display the image rotated by 90 degrees.
ROTATED_ORIENTATIONS = ("LeftTop", "RightTop", "RightBottom", "LeftBottom")

SRGB_PROFILE = "/System/Library/ColorSync/Profiles/sRGB Profile.icc"
FINDER_TAGS_XATTR = b"com.apple.metadata:_kMDItemUserTags"
FINDER_INFO_XATTR = b"com.apple.FinderInfo"
COPYFILE_METADATA = 0x7  # ACL | STAT | XATTR, from <copyfile.h>

ImageInfo = namedtuple("ImageInfo", "width height rotated colorspace frames")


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


def load_libsystem():
    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    lib.getxattr.restype = ctypes.c_ssize_t
    lib.getxattr.argtypes = [
        ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int,
    ]
    lib.setxattr.restype = ctypes.c_int
    lib.setxattr.argtypes = lib.getxattr.argtypes
    lib.copyfile.restype = ctypes.c_int
    lib.copyfile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_uint32]
    return lib


def raise_errno(path):
    code = ctypes.get_errno()
    raise OSError(code, os.strerror(code), path)


def read_xattr(lib, path, name):
    """Returns the attribute's bytes, or None if the file does not have it."""
    raw_path = os.fsencode(path)
    size = lib.getxattr(raw_path, name, None, 0, 0, 0)
    if size <= 0:
        return None
    buf = ctypes.create_string_buffer(size)
    size = lib.getxattr(raw_path, name, buf, size, 0, 0)
    return buf.raw[:size] if size > 0 else None


def write_xattr(lib, path, name, value):
    if lib.setxattr(os.fsencode(path), name, value, len(value), 0, 0) != 0:
        raise_errno(path)


def copy_finder_tags(lib, src, dst):
    """Copies Finder tags, including the legacy color label, to another file."""
    tags = read_xattr(lib, src, FINDER_TAGS_XATTR)
    if tags:
        write_xattr(lib, dst, FINDER_TAGS_XATTR, tags)
    info = read_xattr(lib, src, FINDER_INFO_XATTR)
    if info and len(info) == 32 and info[9] & 0x0E:
        # Only the label bits: the rest holds the old file's type and icon flags.
        label = bytearray(32)
        label[9] = info[9] & 0x0E
        write_xattr(lib, dst, FINDER_INFO_XATTR, bytes(label))


def copy_all_metadata(lib, src, dst):
    """Copies permissions, ACLs and extended attributes (tags, comments, ...)."""
    if lib.copyfile(os.fsencode(src), os.fsencode(dst), None, COPYFILE_METADATA) != 0:
        raise_errno(dst)
    os.utime(dst)  # the contents did change, so don't keep the old modification date


def run_magick(args, work_dir):
    result = subprocess.run(args, cwd=work_dir, capture_output=True, text=True, errors="replace")
    if result.returncode != 0:
        raise RuntimeError((result.stderr or result.stdout).strip() or f"ImageMagick exited with {result.returncode}")
    return result.stdout


def link_input(path, work_dir):
    """Gives ImageMagick a plain name to read, so that characters it treats as
    special in file names (%, [, :, *) are harmless."""
    name = "input" + os.path.splitext(path)[1].lower()
    os.symlink(path, os.path.join(work_dir, name))
    return name


def read_image_info(identify_bin, name, work_dir):
    out = run_magick(
        [identify_bin, "-ping", "-format", "%w %h %[orientation] %[colorspace]\n", name], work_dir
    )
    lines = [line.split() for line in out.splitlines() if line.strip()]
    if not lines or len(lines[0]) < 4:
        raise RuntimeError("could not read image dimensions")
    width, height, orientation, colorspace = lines[0][:4]
    return ImageInfo(int(width), int(height), orientation in ROTATED_ORIENTATIONS, colorspace, len(lines))


def publish(work_file, dest, apply_metadata, replace):
    """Moves a finished file into place in one step, so that a crash or cancel
    never leaves a half-written image at dest."""
    fd, tmp = tempfile.mkstemp(prefix=".imageresizer-", dir=os.path.dirname(dest))
    os.close(fd)
    try:
        shutil.copyfile(work_file, tmp)
        apply_metadata(tmp)
        if not replace and os.path.lexists(dest):
            raise FileExistsError(f"{os.path.basename(dest)} already exists")
        os.replace(tmp, dest)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def center_crop_size(width, height, ratio_w, ratio_h):
    """Largest size with the given ratio that fits inside width x height."""
    if width * ratio_h > height * ratio_w:
        return max(1, (2 * height * ratio_w + ratio_h) // (2 * ratio_h)), height
    return width, max(1, (2 * width * ratio_h + ratio_w) // (2 * ratio_w))


def crop_image(tools, path, display_name, ratio):
    """Returns (status, message)."""
    path = os.path.realpath(path)  # edit the file itself, don't replace a symlink to it
    ext = os.path.splitext(path)[1].lower()
    with tempfile.TemporaryDirectory(prefix="imageresizer-") as work_dir:
        name = link_input(path, work_dir)
        info = read_image_info(tools.identify, name, work_dir)
        # The ratio applies to the image as displayed; the pixels may be stored sideways.
        ratio_w, ratio_h = reversed(ratio) if info.rotated else ratio
        new_w, new_h = center_crop_size(info.width, info.height, ratio_w, ratio_h)

        def shown(w, h):
            return f"{h}×{w}" if info.rotated else f"{w}×{h}"

        old_size = shown(info.width, info.height)
        if (new_w, new_h) == (info.width, info.height):
            return "skipped", f"{display_name}: {old_size} (already {ratio[0]}:{ratio[1]}, skipped)"

        animated = info.frames > 1 and ext in ANIMATED_EXTENSIONS
        args = [tools.magick, name]
        if animated:
            args.append("-coalesce")
        args += ["-gravity", "center", "-crop", f"{new_w}x{new_h}+0+0", "+repage"]
        if ext == ".webp":
            args += FORMATS["webp"].options
        if animated and ext == ".gif":
            args += ["-layers", "optimize"]
        output = "output" + ext
        run_magick(args + [output], work_dir)
        publish(
            os.path.join(work_dir, output), path,
            lambda tmp: copy_all_metadata(tools.lib, path, tmp), replace=True,
        )
    return "processed", f"{display_name}: {old_size} → {shown(new_w, new_h)}"


def convert_image(tools, path, display_name, format_key):
    """Returns (status, message)."""
    fmt = FORMATS[format_key]
    stem, ext = os.path.splitext(path)
    ext = ext.lower()
    if ext in fmt.extensions:
        return "skipped", f"{display_name}: already {fmt.label}, skipped"
    dest = stem + fmt.extensions[0]
    dest_name = os.path.basename(dest)
    if os.path.lexists(dest):
        return "skipped", f"{display_name}: {dest_name} already exists, skipped"

    with tempfile.TemporaryDirectory(prefix="imageresizer-") as work_dir:
        name = link_input(path, work_dir)
        info = read_image_info(tools.identify, name, work_dir)
        output = "output" + fmt.extensions[0]
        keep_frames = info.frames > 1 and ext in ANIMATED_EXTENSIONS and output.endswith(ANIMATED_EXTENSIONS)

        args = [tools.magick, name if keep_frames else name + "[0]"]
        if keep_frames:
            args.append("-coalesce")
        args.append("-auto-orient")
        cmyk = info.colorspace == "CMYK"
        if not fmt.icc or (cmyk and format_key not in CMYK_FORMATS):
            # The target can't carry the source's color profile, so convert the
            # colors to sRGB instead of letting them shift.
            has_profile = subprocess.run(
                [tools.magick, name + "[0]", "icc:profile.icc"], cwd=work_dir, capture_output=True
            ).returncode == 0
            if has_profile and os.path.exists(SRGB_PROFILE):
                args += ["-profile", SRGB_PROFILE]
            elif cmyk:
                args += ["-colorspace", "sRGB"]
        if not fmt.alpha:
            args += ["-background", "white", "-alpha", "remove", "-alpha", "off"]
        args += fmt.options
        run_magick(args + [output], work_dir)

        notes = []

        def apply_metadata(tmp):
            os.chmod(tmp, os.stat(path).st_mode & 0o666)
            try:
                copy_finder_tags(tools.lib, path, tmp)
            except OSError as e:
                notes.append(f"Finder tags not copied: {e.strerror}")

        publish(os.path.join(work_dir, output), dest, apply_metadata, replace=False)

    if info.frames > 1 and not keep_frames:
        notes.append(f"first of {info.frames} frames only")
    suffix = f" ({'; '.join(notes)})" if notes else ""
    return "processed", f"{display_name} → {dest_name}{suffix}"


Tools = namedtuple("Tools", "identify magick lib")


def run_crop_or_convert(args, process_one, extensions, verb):
    """Runs process_one(tools, path, display_name) on every image, reporting progress."""
    # Exit through the normal cleanup path when the app cancels the job.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))

    identify_bin = find_tool("identify")
    magick_bin = find_tool("magick") or find_tool("convert")
    if not identify_bin or not magick_bin:
        emit("error", args.json, message="ImageMagick was not found. Install it with: brew install imagemagick")
        return 1
    tools = Tools(identify_bin, magick_bin, load_libsystem())

    image_paths = collect_images(args.paths, extensions)
    total = len(image_paths)
    base_dir = os.path.commonpath([os.path.dirname(p) for p in image_paths]) if image_paths else None
    emit("start", args.json, total=total, message=f"Found {total} image(s) to check.")

    counts = {"processed": 0, "skipped": 0, "failed": 0}
    for idx, path in enumerate(image_paths, start=1):
        display_name = os.path.relpath(path, base_dir)
        try:
            status, message = process_one(tools, path, display_name)
        except Exception as e:
            status, message = "failed", f"{display_name}: {args.mode} failed ({e})"
        counts[status] += 1
        emit("item", args.json, index=idx, total=total, status=status, name=display_name, path=path, message=message)

    emit(
        "summary",
        args.json,
        total=total,
        message=f"Done — {counts['processed']} {verb}, {counts['skipped']} skipped, "
        f"{counts['failed']} failed (out of {total}).",
        **counts,
    )
    return 0


def parse_aspect(value):
    match = re.fullmatch(r"([1-9]\d*)[:x]([1-9]\d*)", value)
    if not match:
        raise argparse.ArgumentTypeError("expected W:H, for example 16:9")
    return int(match.group(1)), int(match.group(2))


def collect_images(targets, extensions=IMAGE_EXTENSIONS):
    image_paths = []
    seen = set()

    def add_if_image(path):
        real = os.path.abspath(path)
        if real in seen:
            return
        ext = os.path.splitext(real)[1].lower()
        if ext in extensions:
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
    parser = argparse.ArgumentParser(description="Batch resize, crop or convert images using ImageMagick.")
    parser.add_argument("--mode", choices=("resize", "crop", "convert"), default="resize")
    parser.add_argument("--aspect", type=parse_aspect, help="Crop mode: target aspect ratio as W:H, e.g. 16:9")
    parser.add_argument("--format", choices=sorted(FORMATS), help="Convert mode: output format")
    parser.add_argument("--max-size", type=int, default=None, help="Optional maximum allowed width or height in px (defaults to --target-size)")
    parser.add_argument("--target-size", type=int, default=1376, help="Target bounding box size in px")
    parser.add_argument("--json", action="store_true", help="Emit JSON-lines progress events")
    parser.add_argument("paths", nargs="+", help="Image files or folders to process")
    args = parser.parse_args()

    if args.mode == "crop":
        if args.aspect is None:
            parser.error("--mode crop requires --aspect")
        return run_crop_or_convert(
            args, lambda tools, path, name: crop_image(tools, path, name, args.aspect), IMAGE_EXTENSIONS, "cropped"
        )
    if args.mode == "convert":
        if args.format is None:
            parser.error("--mode convert requires --format")
        return run_crop_or_convert(
            args, lambda tools, path, name: convert_image(tools, path, name, args.format), CONVERT_EXTENSIONS, "converted"
        )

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
                    status="processed",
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
        processed=resized_count,
        skipped=skipped_count,
        failed=failed_count,
        message=f"Done — {resized_count} resized, {skipped_count} skipped, {failed_count} failed (out of {total}).",
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
