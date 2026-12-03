# Manifold (next version), draft

**Version and build to be set at release**

## New

- **The Manifold User Guide is in the Help menu.** Choose **Help ▸ Manifold User Guide** for the whole guide in one
  window. It opens on a welcome page, a sidebar lists every chapter and highlights where you are, chapters link to the
  others they mention, and ⌘F searches every chapter at once. The Sync and Color Guide is below it, in its own window,
  with the same sidebar.

- **Markers go to and from Avid Media Composer.** In **File ▸ Export Markers…**, choose **Avid Media Composer (XML)**
  and import the file in Media Composer's Markers window onto a sequence that starts at the timecode Manifold shows.
  Markers keep their timecode, duration, comment and color; a marker's name goes at the start of its comment.
  **File ▸ Import Markers…** now also reads Media Composer's XML marker exports, as well as Resolve's marker EDLs.

## Known limitations

### SDI/HDMI output

- **With output on, the window can drop frames playing 100 or 119.88 fps files on a 120 Hz display.** SDI and HDMI
  aren't affected.
- **Very rarely, one frame can repeat on SDI at 59.94,** at the start of a Play.
