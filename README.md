# People Finder

A native macOS app that finds every photo of a specific person in a huge photo
library — entirely offline, on your own machine.

Give it 5–10 sample photos of someone, point it at a folder (e.g. an external
drive with tens of thousands of images), and it scans every photo, shows you
the matches sorted by confidence, and copies them to a folder of your choice.
**Originals are never modified or moved.**

Built for a personal reason: my dad was a prolific wildlife photographer who
passed away, and my brother and I had very few photos *of him* — they were
scattered among 90,000 wildlife shots on his SSD. This app found them.
Published in case it helps someone else in the same situation.

## Features

- **Drag-and-drop samples** — 5–10 reference photos of the person; the app
  shows how many faces it found in each.
- **Fast scanning** — runs on the Apple Neural Engine; roughly 1–3 hours for
  90k JPEGs on Apple Silicon.
- **Resumable** — every result is cached as it goes. Quit anytime; the next
  scan skips everything already processed.
- **Instant threshold tuning** — a Strictness slider re-filters cached results
  live, no re-scan. Lower it to catch older/blurrier shots, raise it to cut
  false positives.
- **Several people** — add a group of sample photos per person, then find
  photos where *any* of them appears, or only photos where they are *all
  together* (each person must match a different face in the photo).
- **Copy filter** — after the scan, choose to copy only matches at or above a
  confidence level (for example 50%). Default is all matches.
- **Duplicate skipping** — after the scan, find and skip exact copies
  (byte-identical files) or also near-identical copies (resized, re-saved or
  lightly edited). The highest-confidence copy of each photo is kept.
- **Pause or Stop** — Pause keeps scan progress; Stop deletes the saved
  progress for that folder so the next scan starts from zero.
- **Non-destructive** — matches are *copied* to the destination, never moved;
  filename collisions get `-1`, `-2` suffixes.
- **100% private** — no network access, no cloud, no telemetry. Photos never
  leave your Mac.

Supported formats: JPEG, PNG, HEIC/HEIF, TIFF, BMP.

## How it works

The pipeline runs four stages per photo:

### 1. Face detection — Apple Vision

Each image is decoded at a downsampled resolution (max 1800 px, honoring EXIF
orientation) and passed to Apple's Vision framework
(`VNDetectFaceLandmarksRequest`), which returns a bounding box and facial
landmarks (eyes, nose, mouth) for every face. Faces smaller than ~36 px are
skipped — too little signal to identify reliably.

### 2. Alignment — Umeyama similarity transform

Recognition accuracy depends heavily on standardized inputs. Five landmark
points (both eye centers, nose tip, both mouth corners) are least-squares
fitted to the canonical ArcFace 112×112 template with a similarity transform
(rotation + uniform scale + translation, no shear), and the photo is warped
through that transform into a 112×112 crop where eyes and mouth always land in
the same pixel positions.

### 3. Identity embedding — ArcFace (InsightFace `w600k_r50`)

The aligned crop feeds a ResNet-50 trained with ArcFace loss on millions of
face images (the open-source InsightFace `buffalo_l` recognition model,
converted to Core ML — see below). It outputs a 512-dimensional embedding: a
numerical fingerprint of facial identity that is largely invariant to
lighting, expression, eyewear, and (to a fair degree) age. The vector is
L2-normalized. The model is frozen — nothing is ever trained on your photos.

### 4. Matching — cosine similarity

Comparing two faces is a dot product of their unit embeddings. Same person
typically scores 0.4–0.8; strangers score below ~0.25. In **Any of them**
mode, each photo's score is the **max** over (every face in the photo × every
sample face of every person), so adding samples from different life stages
directly improves recall. In **All together** mode, every person must be
assigned a *different* face in the photo; the score is the weakest of those
per-person matches, maximized over all face assignments. The Strictness
slider is simply the cutoff applied to these scores, which is why adjusting
it is instant. Faces are kept in memory after a scan, so changing samples or
mode re-scores every photo without re-scanning.

### Duplicate detection

Runs after the scan, only on the matches that pass the copy filter, highest
confidence first. *Exact* duplicates share a SHA-256 of the file bytes.
*Near-identical* duplicates share a 64-bit difference hash (dHash) of a 9×8
grayscale thumbnail within 4 bits — this survives resizing, re-compression and
small edits, but can also group burst shots taken a moment apart.

Embeddings are cached in an append-only binary file under
`~/Library/Application Support/DadFinder/`, keyed by source folder — this is
what makes scans resumable and re-thresholding free.

### Tips for best results

- Use sharp, front-ish photos of the person; include different ages, with and
  without glasses/hats if their look varied.
- Prefer samples where they're the only person in frame (any face in a sample
  becomes a reference).
- After the main pass at the default threshold (0.35), do a skim at ~0.25 —
  sunglasses, profile, and distant shots of your person live in that band,
  mixed with some false positives.

## Building from source

Requirements: macOS 14+, Xcode 15+ (Swift 6 toolchain), Homebrew Python 3.12
(for the one-time model conversion only).

```sh
git clone <this repo>
cd people-finder

# 1. One-time: fetch and convert the recognition model (~166 MB download)
brew install python@3.12
/opt/homebrew/opt/python@3.12/bin/python3.12 -m venv tools/venv
tools/venv/bin/pip install coremltools onnx onnx2torch torch numpy pillow
curl -L -o tools/recognition.onnx \
  https://huggingface.co/immich-app/buffalo_l/resolve/main/recognition/model.onnx
tools/venv/bin/python tools/convert.py   # verifies the conversion numerically

# 2. Build the app bundle
./DadFinder/build_app.sh
cp -R build.noindex/PeopleFinder.app /Applications/
```

The build writes the app to `build.noindex/` (Spotlight and Launchpad skip
folders ending in `.noindex`, so only the installed copy shows up). The app
icon is rendered from `DadFinder/Icon/AppIcon.svg` by `DadFinder/Icon/make_icns.swift`
during the build.

The conversion script bridges ONNX → PyTorch (`onnx2torch`) → Core ML
(`coremltools`), bakes the `(x−127.5)/127.5` preprocessing into the model, and
asserts the Core ML output matches the original network before saving.

## Installing from a release DMG

Open the DMG and drag **People Finder** to Applications. Because releases are
not notarized with an Apple Developer account, macOS Gatekeeper will block the
first launch of a downloaded copy: **right-click the app → Open → Open** (or
`xattr -dr com.apple.quarantine /Applications/PeopleFinder.app`). Building
from source avoids this entirely.

## Privacy

Everything runs locally. The app makes no network requests, and the
recognition model runs on-device via Core ML. The only things written outside
the app are the embedding cache in `~/Library/Application Support/DadFinder/`
and the photo copies you explicitly request.

## Acknowledgements

- [InsightFace](https://github.com/deepinsight/insightface) — the `buffalo_l`
  ArcFace recognition model (see their repo for model license terms;
  the model weights are for non-commercial research use).
- Mirror of the ONNX weights: [immich-app/buffalo_l](https://huggingface.co/immich-app/buffalo_l).
- Apple Vision framework for face detection and landmarks.

## License

MIT for the code in this repository. The InsightFace model weights are **not**
covered by this license — they are distributed by InsightFace for
non-commercial research purposes, which is why they are downloaded separately
rather than bundled here.
