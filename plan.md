# CerealGrain plan

Current state, decisions on record, and open work. This file replaces the
11,000-line rewrite plan and verification log kept during the May-July 2026
Zig port; that history is in git (`git show f3fb3e3:plan.md`; the port's
MVP at 8ad63d6, the checkpoint before the Wasm work at aec863e).

Agents: work on what the owner asks, not on the next backlog item. Add new
findings to the backlog; do not add phases or progress logs here.

## Current state

As of 2026-09-28, on `master`, the only branch:

- Zig CLI and native SDL3/Nuklear UI cover scanning, frame detection,
  inversion, IR dust removal, export, and the Library. Linux scanning was
  exercised on a V600 in May 2026.
- macOS: scanning works on a V600 from Apple Silicon through Epson's
  Interpreter bundle over libusb, with per-channel gamma LUTs fitted to the
  film. CLI, native UI, and tests build there. `zig build app-bundle`
  makes a shareable, ad hoc signed CerealGrain.app (Apple Silicon, macOS 14+)
  that works in `~/Pictures/CerealGrain`.
- Other Epson film scanners: ten more models are in `scanner/models.zig`
  from Epson's driver tables, untested and awaiting beta testers' reports
  (`docs/CROSS_PLATFORM.md`, Scanner models).
- Rolls: `cerealgrain roll ...` and the Scan view's roll controls scan a film
  roll strip by strip (preview, film area, one LUT per roll, full scan) and
  export each strip in the background with a review page. Exercised on the
  V600 from the CLI and the UI's Scan Strip at 800 dpi.
- Printing: colour-managed printing from the Edit view and `cerealgrain
  print` on macOS (the app converts to the paper's ICC profile and sends
  raster with the driver's colour adjustment off); checked against an
  ET-8500's queue by writing the raster to a file, with a header matching
  macOS's own; no page has been printed yet.
- Linux: `nix build .#cli-static` makes a fully static x86-64 CLI (musl);
  the native UI is not static.
- Windows: not wired.
- Python: frozen at 2026-04-17, kept for reference only. Its fixtures are
  now regression baselines. A 2026-09-28 check found that the native UI
  covers every scanning, GUI, and processing workflow the Python app had;
  the smaller gaps it found have since been closed.
- All Zig tests and UI smokes pass in the dev shell. The real-scan
  detection tests need the local `scans/` directory. GitHub Actions
  (`.github/workflows/build.yml`) runs the Zig tests on macOS and builds the
  app's zip and the static Linux CLI on every push; the flake check runs the
  Zig tests, the UI build, and the hardware-skip smokes.

## Decisions

Confirmed by the owner, 2026-09-28:

- Python parity is not a requirement. The Python app was a work in progress
  that drove the port; the Zig app may change behavior, defaults, and
  thresholds to improve results. Fixture tests are regression baselines and
  are updated deliberately when output changes on purpose.
- The render display range uses a sampled percentile (16,384 samples) for
  previews and exports, for performance.
- Dust removal covers only defects on the film when it is scanned. Dust on
  the film plane at exposure time is part of the picture (dark specks in
  the positive, invisible to the IR); removing it belongs in downstream
  image editing, not in scanning or scan processing. (2026-10-02)
- Frame orientation stays manual (per roll, edited by hand): whether a frame
  is portrait or landscape needs the picture's content recognized, which is
  more trouble than it is worth to automate. (2026-10-02)
- UNKNOWNSTOCK_0 is from a disposable camera whose film stock is unknown; it
  keeps the Kodak Gold profile and automatic white balance handles its
  balance (its blue range is about green's, against Gold's 1.2x). (2026-10-02)

Confirmed by the owner, 2026-10-24:

- With no film stock selected, exports invert as Kodak Gold. The stock
  profiles are an eyeballed starting point, so Gold is as good a default as
  any.
- An Intel Mac build is low priority.
- Trash is the one-click way to remove a scan or export, into the system
  Trash; Delete, smaller beside it, asks first.
- Dust removal stays on for deeply underexposed frames: with the coarse
  fill grain their fills blend in (KODAKGOLD_200_3), so no suggestion to
  turn it off for now.
- The native app is the product. The browser webapp and the scanner
  companion that let it scan are dropped; they are in git history (last at
  0091678).

Confirmed by the owner, 2026-11-15, reviewing the UI redesign (a written
design in Claude Docs):

- Design for one screen, usually a MacBook's.
- Collections are folders: a roll, or a folder of positives. No catalogue
  or library database for now; Trash and Delete stay for scans.
- Digital positives (TIFF, JPEG, JPEG XL, and camera raw, Sony's ARW
  first, from an A7R III) are graded through the same look chain as inverted frames, without the
  film-only steps (inversion, dust removal, Newton's rings). They are read
  where they are, picked as a file, files, or a folder from other photo
  software; `scans/` holds only scans. A positive starts from an As Shot
  look.
- Image formats live in `codecs/`, each file the only code touching its
  library, so codecs can later be replaced by our own (in this project or
  a library shared with other projects) or dropped, one file at a time.
  External libraries for now: libtiff, libjpeg-turbo, libjxl, LibRaw.
- A roll can have its own look, which its frames' own looks override.
- Four workspaces: Scan, Library (a grid of every frame, the Gallery
  merged into it, with framing a mode opened from a strip), Develop, and
  Print. Prints are single frames; no contact sheets.

Recorded in the May-July log; correct anything that is wrong:

- 2026-05-18: use the ambient Nix shell; no Nix evaluations in ordinary
  build/test loops.
- 2026-05-19: the f32 `invert_negative` preview hotspot is deferred.
- 2026-05-23: macOS work paused; reopened 2026-09-28 to scan from a Mac.
- GPU processing stays opt-in and off by default; measured whole-workflow
  runs were slower than the CPU path.

## Backlog

### UI redesign

All seven phases agreed with the owner are done: the bugs the review
found; the shell (top bar with the views and background work, the panel
docked right and hideable, the Edit view's filmstrip, view and frame
keys); the Library (every frame of a roll or folder with its look and its
strip's state, framing opened from a strip, a disk cache, the Gallery
retired); Develop (the roll look under each frame's, Edit choosing which,
value-source dots, undo and redo per frame, copy and paste of looks,
before on a held `\`, a pinned look beside the edited one); digital positives (TIFF:
open files or a folder, As Shot, exports and prints); Print as its own
view (the frame on the sheet, soft-proofed); the Scan view's roll session
first, with each strip's state and Edit Frames; a new-user pass on names, placement, tooltips, and Advanced folds. Left over:

- Positives: CMYK JPEGs; crop and straighten; a Recents list. A TIFF's
  alpha is dropped, not composited: transparent areas show the colour
  stored under them.
- Raws: the +1.2 stop baseline exposure was measured on three A7R III
  frames in APS-C crop mode; check it on full-frame shots and other
  cameras (DNG's BaselineExposure tag could supply it per file). Highlights
  clip to white (LibRaw's highlight mode 0); recovery or reconstruction is
  untried. The Edit view decodes a raw whole (its preview size, 8192,
  is over half an A7R III's 7952 px), about 1.3 s in ReleaseFast.
- Library: a printed mark (needs a record of prints), export
  state for scans outside a roll (only rolls record their exports), and
  thumbnails at Display P3 (they are sRGB).
- Develop: pasting a look onto several frames at once. (Comparing frames
  with each other was dropped at the owner's call: looks are compared on
  one frame.)

### Bugs

- The Newton's rings check misses the rings in underexposed, noisy frames:
  KODAKGOLD_200_3 s05_03, and KODAKGOLD_200_2 s05_01, which the owner
  judges out of reach for an inexpensive check. Its threshold also leaves
  the weakest plain rings (KODAKGOLD_200_2 s04_04) unflagged, for a margin
  above the faint ones (owner's call). The owner's verdicts to
  judge changes against (other frames are unreviewed): visible rings in
  KODAKGOLD_200_0 s01_01, s01_03, s02_03, s03_03; KODAKGOLD_200_1 s01_02,
  s01_03, s01_04; KODAKGOLD_200_2 s02_04, s04_04, s05_04; KODAKGOLD_200_3
  s02_04, s03_05, s04_03, s04_04, s05_02; KODAKGOLD_200_120_0 s03_02
  (faint, but plain). Faint or none: KODAKGOLD_200_0 s01_04, s04_03;
  KODAKGOLD_200_1 s01_06; KODAKGOLD_200_2 s01_06 (leader), s02_03, s03_03;
  KODAKGOLD_200_3 s03_04; KODAKPORTRA_400_0 s01_02; UNKNOWNSTOCK_0 s05_01
  (leader).
- Newton's ring reduction leaves some rings, and a mark: a small vivid
  spot where a fibre lies at a ring centre (KODAKGOLD_200_3 s02_04: the fit
  stays off the fibre and the dust removal fills it in from ringed
  surroundings); the faint centre disc of KODAKGOLD_200_2 s02_04; the
  middle of contact-ring systems and of irregular IR rings, where the fine
  pass does not run. Also left:
  rings within 0.29 mm of strong picture edges, and rings whose
  centres score under the warning level, often beside strong picture
  content (the ring by the peony in KODAKGOLD_200_2 s05_04 scores 0.029).
  Weighting the score away from picture edges inflates ring-free frames'
  scores, so it is not the fix. The Strip and Edit views' previews
  do not show the reduction.
- IR dust fills in textured picture still read as smooth patches
  (KODAKGOLD_200_0 s04_03, the patch in the green wall): the fills
  reproduce grain, not picture texture, and that frame's flattest tiles
  are sky, whose coarse grain is weaker than its midtones'. Copying texture
  from a clean nearby patch (a healing brush: the source plus the
  biharmonic fill of the difference at the edge) would carry both. Fills
  that bridge a bright object and a dark background show some dark speckle
  in the dark part (KODAKGOLD_200_2 s02_03). The fills' finest grain runs
  10-20% strong at 6400 dpi, from the coarse octaves' overlap with it.

- Colour tuning has no repeatable check on real frames, the way framing has
  `roll check-frames`: a `roll check-colour` reporting casts per tone band,
  channel density ratios, and dust-fill statistics would replace the
  one-off scripts used so far.
- The Kodak Portra balance comes from two frames; re-measure it once more
  Portra is scanned.
- IR dust removal, open points from its audit:
  - Alignment applies whatever translation ECC returns:
    `AlignOptions.max_offset` is never used and the correlation is not
    checked, so a failed fit would move the whole mask off the dust.
  - The hair detector runs at a fixed quarter of the IR's resolution with
    ridge widths of 1-8 px there, so it does not follow the IR's dpi (it
    suits a 3200 dpi IR pass).
  - Closing merges specks closer than twice its radius (0.38 mm) into one
    fill; it could close hair detections only.
  - Dense picture areas show in the IR (the dyes absorb some infrared) and
    can pass the threshold, so real detail gets filled (foliage on
    KODAKGOLD_200_0 strip 1). Removing the IR's correlation with the red
    channel before thresholding would stop it.
  - Above 3% coverage the cap drops all cleaning for the frame.
  - Faint surface dust is missed: a speck must lie 25 local standard
    deviations below its IR background, about 70 levels on the 8-bit
    3200 dpi IR. A speck 14 levels deep, 7 times the pixel noise, in the
    sky of KODAKGOLD_200_120_0 strip 1 frame 2 passed the ratio test but
    not that one. `ir_threshold` sets both tests and moves them opposite
    ways.
- Loading an image, auto-detect, and export in the Strip view copy the
  cached RGB page on the UI thread before starting their worker
  (`getCachedRgbPage`, `rgb_pages.getClone`). Pages over the 1 GiB cache
  budget (6400 dpi strips) are never cached, so this bites at 3200 dpi and
  below: a pause of a second or so per action. Sharing the cached page
  read-only with workers (reference-counted) would remove the copy.
- Medium-format frame detection is weak on real strips. The first real 6x7
  strip (6400 dpi, two frames) got frame 2 right but cut frame 1 to
  60x49 mm, missing picture on the left and bottom, and its rebate box
  overlapped the bottom of frame 1. Every format moved off the DTW pitch
  alignment to a fixed-length fit (one frame length per strip, gaps within
  the format's `gap_range_mm`, width measured within `width_variation`,
  scale from the scan's DPI). 35mm and 6x7 are measured with `roll
  check-frames` against the owner's frames: KODAKGOLD_200_0 (hand framings
  on strips 3-5, verified exports of strips 1-2) and KODAKGOLD_200_120_0
  (hand framings on strips 1, 3, 4, 5). Hand frames are drawn at a locked
  aspect, so their widths are approximate (the 6x7 gate is wider than the
  56:69 lock); measured widths were checked by eye against the picture
  edges. 645, 6x6, and 6x9 use the 6x7 settings unchecked: measure them
  once strips in those formats are hand-framed.
- A 35mm strip with blank film at one end gets an extra frame on the blank
  part: the frame count comes from the strip's length (KODAKGOLD_200_1 and
  _2, strip 1). Needs a per-frame evidence test before dropping frames, and
  edge strength is not it: those blank frames' edges are 0.01-0.02 of the
  strip's typical edge, but real frames reach as low as 0.10-0.18
  (KODAKGOLD_200_0 strip 4 frame 5, placed by hand; KODAKGOLD_200_3 strip
  2 frame 1). Picture content inside the frame may tell them apart.

- Linux custom film LUTs are not applied, but scans are marked as if they
  were. `src/scanner/linux.zig` sets `CEREALGRAIN_LUT_FILE` and writes
  `custom_luts_applied=true` and TIFF tag 50000; nothing installed reads the
  variable (only the unbuilt `lut_dispatcher.c` shim does). Decide whether to
  package the shim in `nixos/` or stop setting the marker, then verify on
  hardware with a non-identity LUT. Applying them also means writing tag
  50001 so loaders linearize (the macOS backend does). The frozen Python has
  a related break: `v600/core/backends/sane.py` looks for `lut_dispatcher.c`
  next to itself.
- Linux scans come out with about gamma 1.8 applied, macOS scans linear:
  film-base Dmin of one Gold 200 strip was 0.28/0.42/0.60 on Linux and
  0.50/0.76/1.09 on macOS, a ratio of 1.8. The epkowa backend's default
  gamma is the likely cause; `sane.zig` passes no gamma option. Processing
  treats both as linear, so Linux densities are compressed. Decide which to
  standardize on (the film profiles are hand-tuned either way).
- A saved Dmin does not carry across LUT scans outside a roll: linearization
  scales each channel so its white point is 65535, a per-LUT density offset.
  Within a roll every strip shares one LUT, so the roll's Dmin fallback
  holds; a Dmin saved from another roll or plain scan is off by the
  difference in LUT gains.

- Printing has not yet put ink on paper: the first prints should compare
  the soft proof with the sheet, on the owner's ET-8500 and a paper with a
  driver profile.
- The Edit view shows Display P3 on macOS through
  SDL's extended linear sRGB output; no one has looked at it on a screen
  yet (the headless smokes run the software renderer, which stays sRGB).
  The Strip view's preview is still sRGB.
- Printing on Linux: CUPS there takes raster too, but Epson's ICC profiles
  describe its macOS driver, not escpr2 or driverless printing; it needs
  profiles measured through that path.
- A print's job state after it is sent (the panel says only that it was
  sent).

### Native code cleanup

- Dead code kept for decisions: the darktable sigmoid in `color.zig` lives
  only for the parked WebGPU `apply_sigmoid` kernel and `bench-color`, and
  goes if WebGPU goes. No test reads `test/fixtures/tiff/export-metadata.json`
  or `rgb-thumb-ir.json`.
- Remove the reference paths only the removed benchmark comparisons used:
  benchmark-only `invertNegative*` variants in `inversion.zig`. The f64
  adaptive dust detector stays as the reference for `f32_down4_coarse`.
- Decide WebGPU's future: keep and trim (the adapter setup is copied five
  times), or move it to a branch (~3.7k lines).
- Shared helpers: JSON string escaping (5 copies), spinlocks (3), small
  numeric helpers.
- A generic job type for the six UI workers and a generic LRU for the four
  caches in `src/ui/process_cache.zig`.
- Move the smoke harness out of `src/ui/main.zig`; wire or delete the smoke
  modes that are not build steps.
- Finish the file splits the July pass left partial: `frames.zig` (drop the
  alias facade, move stranded helpers), `ir.zig` with `ir_native.zig` (now
  just ECC over row bands) and `ir_pure.zig`, `ui/main.zig`, `ui/state.zig`,
  `processing/workflow.zig`.
- Collapse `*Timed`/`*Breakdown` function pairs into optional timing
  outputs.
- Layering: LUT generation out of `ui/scan_worker.zig` into the scanner
  layer, one TOML lexer for both configs,
  `selection_geometry.zig` into the root module so it can be unit-tested.

### Repo, Nix, tests

- Remove orphaned files once the LUT decision is made: `lut_dispatcher.c`,
  `unified_dispatcher.c`, `test_unified_dispatcher.sh`, the Python files in
  `scripts/` (the macOS app bundle script there stays),
  `lut_capturexhc1.pcapng` (cited by `docs/SCANNER_INTERNALS.md`),
  `test/test-combined-features.sh`.
- macOS app bundle: no icon yet. Intel Macs would need an `x86_64-darwin`
  build (low priority).
- The macOS app is ad hoc signed, so testers must allow it in Privacy &
  Security on first launch; notarization needs a paid Apple Developer
  account.
- Film holders (the V600's and the V700-V850's): untried with the strip
  split and auto-select. The holder is darker than film, so the split
  against clear glass would see a holder and its strips as one region; the
  holder's frame needs telling from film first. Strips scanned together
  number left to right as one roll strip, while film order may run the
  other way (the edge numbers say which).
- Other scanner models, from testers' reports: the resolutions each accepts
  (the 4800 dpi and interpreter-less ones are guesses), whether IR and the
  IR challenge work beyond the V600, whether their film scans need a TPU
  calibration sequence like the V600's (a USB capture of Epson Scan on the
  model), and whether the interpreter-less ESC/I path runs at all. The
  scan area comes from the scanner, but some defaults follow the V600:
  auto-select takes the largest film region on the preview (one strip of a
  holder with several side by side), a roll's default frame rotation
  assumes strips loaded as in the V600's holder, and scan-time estimates
  use the V600's line times.
- With parity dropped, decide whether the Python tree stays in HEAD or only
  in history (commit 48a4c79). `docs/PYTHON_PORT_MAP.md` line references
  would then point at that commit.
- Add `build.zig.zon` with `minimum_zig_version`.
- Flake checks: make sure the gate builds from git-tracked sources.

### Needs the scanner

- Verify custom LUT application on Linux (after the LUT fix).
- A full 3200 dpi roll through `roll scan` or Scan Strip; the hardware runs
  so far used 800 dpi strips.
- 6400 dpi RGB on Linux. The hardware supports it and the `scanimage-v600`
  wrapper and patched epkowa backend claim 16-bit up to 6400, but the Zig
  SANE path stops at 3200 (`sane.zig` TPU list, `linux.zig` `film_dpis`).
  Try a 6400 `scanimage-v600` scan; if epkowa or the interpreter rejects or
  degrades it, patch them in `nixos/` as was done for IR. Then add 6400 to
  both lists; RGB+IR keeps IR at 3200 as on macOS.

### Parked

- Windows builds and scanner support.
- GPU `render_to_display`.
- The f32 `invert_negative` preview hotspot.
