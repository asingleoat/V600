# Native UI Verification

How to check the SDL3/Nuklear UI. Headless smokes catch crashes and blank
renders; they do not replace looking at the real window.

## Headless smokes

Build steps (run with `-Dui=true`): `ui-smoke`, `native-scanner-connect-smoke`,
`native-process-worker-smoke`, `native-process-dump-smoke`,
`native-process-export-smoke`, `native-frame-render-smoke` (the Frame
view renders its frame, then again live when the frame's look changes),
`native-frame-render-smoke` also checks that the filmstrip's thumbnail
follows the frame's look, and that Tab hides the panel and gives the
canvas and filmstrip its width.
`native-frame-print-smoke` (the Print view lists the system's printers
and reads the first one's options; with a driver that ships paper
profiles it soft-proofs the frame, then scrolls to the Paper pulldown,
opens it, and picks another paper through SDL mouse events, saving to a
scratch config, and checks the frame is laid out on a sheet; it never
prints. Nuklear windows have one
popup, so a tooltip on a pulldown keeps its list from opening: pulldowns
put their help on their labels),
`native-roll-smoke` (opening a roll points
the Scan and Strip views at it), `native-roll-name-input-smoke` (clicking,
typing, Backspace, and Cmd+A/C/V through SDL events and the clipboard),
`native-scan-sweep-smoke` (the scan progress line draws at the reported
position over the scanned selection), `native-roll-reframe-smoke` (frames
placed in the Strip view re-export a roll strip under the roll's names and
are saved as its framing; a settled edit saves and Undo saves the earlier
frames back, and the Scan view's strip list shows the strip exported and
its Edit Frames names it), `native-roll-close-smoke` (Close Roll returns at
once while a strip exports, the top bar shows the export and the strip
queued behind it, the panel reports the export finishing and the
queued strip it dropped, and reopening the roll exports that strip), and the hardware-skip
checks
`native-preview-worker-smoke-skip`, `native-scan-worker-smoke-skip`,
`native-roll-strip-smoke-skip`.

With the scanner connected, `CEREALGRAIN_HARDWARE_SMOKE=1 cerealgrain-ui
--roll-strip-smoke` clicks Scan Strip in a temporary 800 dpi roll and waits
until the strip is exported.

Also `native-preview-render-smoke`, `native-scan-interaction-smoke`,
`native-process-render-smoke`, `native-process-interaction-smoke`
(drawing, moving, resizing, rotating, and deleting frames and the rebate
with SDL events), `native-process-selector-smoke`,
`native-process-confirm-smoke`, `native-process-worker-screenshot-smoke`,
`native-positive-smoke` (a scratch folder with one 8-bit TIFF opened as
digital positives: it renders As Shot in the Edit view as one whole
frame, Export This Frame writes it through the positives' worker with its
greys unchanged, and the Library reads it, draws it, and counts it
exported), `native-develop-smoke` (on a scratch scan with two frames: a roll look
applies under a frame's own, Cmd+Z undoes the frame's edit, Cmd+C and
Cmd+V copy its look to the other frame, C renders the other frame beside
it, holding `\` renders the frame without its look, and the roll look is
saved as `look.json`), and `native-library-smoke` (in a scratch folder of two scans, one framed
by hand and one with a frame's own look, the Library reads both and draws
every thumbnail; a double click on a frame opens it in the Edit view,
Edit Frames opens a scan in the Strip view, and Esc goes back).
Every smoke flag is a build step (`zig build -Dui=true -l` lists them):
one left unregistered broke unnoticed. One smoke runs alone as

```sh
env SDL_VIDEODRIVER=dummy SDL_RENDER_DRIVER=software \
  zig build -Dui=true run-ui -- --process-render-smoke
```

Smokes trash into a `.trash` folder beside the file, never the system
Trash, write nothing beside the fixture scans, and read and write a
scratch `processing.toml` of their own, never the one in the folder they
run from (they expect the default settings).

Add `--screenshot PATH` to any smoke to save the last rendered frame as a
BMP, for looking at a change without a display, and `--window-size WxH`
for a size other than the dummy display's. To look at real scans, run
`--smoke --view frame --smoke-hold-ms 30000 --screenshot PATH` (`--view`
opens `scan`, `library`, `frame`, or `strip`) from a scratch folder with
the scans, or links to them, in its `scans/`: the run reads and writes
`processing.toml` and sidecars there, not beside the real scans.

These show that the UI builds, a frame renders through the SDL dummy driver
with non-background pixels, preview textures load from fixture
data, and interaction handlers run. They do not show readability, pointer
feel, monitor scaling, or overlapping controls.

## Manual pass

```sh
zig build -Dui=true run-ui
CEREALGRAIN_UI_THEME=lighttable CEREALGRAIN_UI_SCALE=1.35 zig build -Dui=true run-ui
zig build -Dui=true run-ui -- --ui-theme graphite --ui-scale 1.45
```

Themes: `darkroom`, `lighttable`, `graphite`.

The window renders at the display's full pixel density (Retina included)
while the UI draws in window points. The requested scale (default 1.4,
0.85 to 2.0) is snapped up so each pixel of the 13 px built-in font covers a
whole number of device pixels: on a 2x display 1.4 becomes 1.5 (a 39 px
font), on a 1x display 2.0 (26 px; use `1.0` for 13 px). Moving the window
to a display of another density rebakes the font. Headless smokes run at
density 1, so only a real window shows the high-density path.

Look at:

- Scan, Library, Edit, Print, and the Strip view (framing) at the default size, at scale `1.0` and `1.45`,
  and after resizing narrower, wider, and shorter, with the panel shown
  and hidden (Tab, or Hide Panel in the top bar). As a new user: every
  control's job readable from its name and place, no label cut off, no
  instructions in a panel; tooltips only after resting on a control;
  Advanced folds closed until opened; nothing in a panel moving as
  settings change.
- The top bar while a scan, a roll's exports, and a frame export run: it
  names each, and Cancel stops a scan from any view.
- Library on a real roll: every strip's frames appear as they are read
  (the top bar says which scan it reads), each thumbnail with its look; a
  frame's look edited in Edit shows in its thumbnail on return; a strip's
  state says exported or needs export; reopening the Library is quick (the
  cache); arrow keys and Enter, a double click, Edit Frames with Done or
  Esc, Trash, Show Exports, and the selected frame's Edit and Edit Frames.
- In Edit, Apply to: This Frame and the roll's look, with a frame's own
  settings over the roll's; each setting's mark (a reset arrow for its
  own value, a blue dot for the roll's, nothing for the default) and a
  click on the arrow dropping it; Cmd+Z and Cmd+Shift+Z per frame;
  Cmd+C and Cmd+V between frames and in the Library; holding `\` for the
  frame without its look; P pinning the look, the pinned and current
  looks side by side, labelled, the pinned one unchanged by later edits,
  and Esc.
- Scan: the scanner's error and Reconnect with the scanner off; with a
  roll open, Scan Strip and Cancel Scan, each strip's row (frames,
  export, rings) added at the end, and Edit Frames; Preview and Scan and
  Scan Settings folding; Preview on the empty canvas.
- Print: the sheet to scale for each paper size, the printable area, the
  frame turned when its long side runs the other way, Fill trimming it,
  a print size smaller than the sheet, borderless sizes to the edges; the
  soft proof and Paper white changing the frame on the sheet; Print
  exporting and then sending the frame.
- Digital positives: Open Photos and Open Photo Folder in the Library (the
  system's dialogs), a folder's images in one grid, an unreadable file
  marked amber with its error, Back to Scans; in Edit, As Shot first among
  the presets reproducing the file, Film contrast, Film toe, and Make
  Default greyed, Prev,
  Next, and the arrow keys stepping through the files; Export This Frame
  and Export All into `frames/<folder>/`.
- In Frame, the filmstrip: every frame's thumbnail with its look, the
  frame shown highlighted and scrolled into view as the arrow keys step
  through the frames, the wheel scrolling it, a click showing that frame,
  and a dot on frames with their own look.
- The footer status bar in each view, including Strip while a worker or
  export is running.
- In Frame, dragging a slider or the colour pad updates the preview as it
  moves; a frame given its own look says so in the frame list and keeps it
  after switching scans and back.

Check that:

- The top bar's views switch on a click and on Cmd+1 to Cmd+4 (Ctrl on
  Linux), not while a text field is being edited; text fits at every
  scale; nothing covers the canvas.
- The footer stays at the bottom, the control panel docks to the right
  between the top bar and the footer, and status text is not repeated in
  the view bodies.
- Control-panel scrollbars appear only when the panel is actually
  constrained.
- Wheel over the image zooms or pans only the image; wheel over the footer
  does nothing; wheel over the panel scrolls it only when needed.
- Trash moves the file to the system Trash at once (Finder's Put Back
  restores it on macOS); Delete changes nothing until its confirmation, and
  Cancel leaves the list unchanged.
- Wheel zooms around the cursor, middle-drag pans, double-click and resizing
  refit.

## Status

On 2026-05-23 an agent captured screenshots of these views on the Linux
desktop (xmonad, which tiles windows, so requested window sizes were not
honored) and judged them free of obvious overlap or layout defects. No owner-reviewed
pass against this checklist is recorded.
