# Manifold (next version), draft

**Version and build to be set at release**

## New

## Improved

## Fixed

- **NDI has sound on SDI again, in sync.** It was silent since 0.9.3.
- **HLS sound on SDI is in sync.** It was about 190 ms late.
- With sound on SDI, an NDI or HLS picture goes out about 0.2 seconds later than before, so its sound can go with it. Mute the
  sound if you need the earliest picture.
- **Web stream (WHEP) sound on SDI is in sync with the computer's,** on every connection. **If you set a web stream's audio
  offset by watching SDI, calibrate that stream again:** the old offset made up for this fault, and is now wrong.
- **Picking another saved web stream while one is playing no longer changes the one that's playing.** The pick is still
  refused, but the running stream keeps its own audio offset, color override and name.
