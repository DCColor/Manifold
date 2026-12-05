# Manifold (next version), draft

**Version and build to be set at release**

## New

- **Audio stats in the Inspector.** Click **Scan Audio** to measure every channel of every audio track in a file: whether
  it is Present or Silent (peak below −90 dBFS), its peak and its RMS, in dBFS. The scan runs in the background and can
  be canceled, and the results are remembered for the file. Files only, not live streams.

## Changed

- **When the keychain won't give Manifold its license.** Manifold used to keep working without limit when macOS refused
  it access to its license in the keychain. Now it keeps working for up to 7 days after it last read the license, and
  never past the end of a trial. After that it shows "Manifold can't read its license" with a **Try Again** button. A
  keychain dialog left unanswered now counts after 20 seconds. Your license is never removed or changed by any of this.
