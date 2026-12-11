## Opening files

### Open a file

- **Choose File ▸ Open…** (⌘O), or click **Open…** in the controls.
- **Drag a file** from the Finder onto the picture. It replaces what that window was showing.
- **Choose File ▸ Open Recent** to open a file you've played before. **Clear Menu** empties the list.

An empty window is always used first. Otherwise, File ▸ Open… opens the file in the window you're using. To open
each file in a window of its own, choose **Manifold ▸ Settings…**, click **Files** and set **Open files in** to
**A new window**. Dragging a file onto a window always replaces that window's file.

#### Make Manifold the app that opens a type of file

1. Choose **Manifold ▸ Settings…** and click **Files**.
2. Under **Opening Files**, find the type, for example **MXF files** or **QuickTime movies**.
3. Click **Use Manifold**.

![Settings ▸ Files: Open files in, the Opening Files rows with their Use Manifold buttons, and Frame Export](images/settings-files.png)

Manifold can take a file type but can't hand it back. To change it later, select a file of that type in the Finder,
choose **File ▸ Get Info** (⌘I) and change **Open with**.

### What Manifold opens

- **Movies:** QuickTime (.mov), MP4 and MXF files, and other movie formats macOS can play.
- **Audio files:** WAV, AIFF, MP3, M4A and AAC.
- **Still images:** PNG, JPEG, TIFF, HEIC, AVIF, EXR, camera raw and other formats macOS can read. DPX isn't
  supported.

Some professional formats, such as AVC-Intra, XAVC, IMX, DVCPRO HD and ProRes RAW, need Apple's **Pro Video
Formats**. To check whether you have them, choose **Manifold ▸ Settings…** and click **Sources**. If they aren't
installed, click **Download Pro Video Formats…**, install them and open Manifold again. MXF and DNxHR files don't
need them.

In an MXF file, Manifold plays ProRes, DNxHD and DNxHR video. JPEG 2000 isn't supported yet, so DCPs and IMF packages
don't play. H.264 and H.265 in an MXF file (XAVC, AVC-Intra or AS-11 files, for example) aren't supported yet either;
the same video in a .mov or MP4 file plays. If a file's video uses a format Manifold can't play, the window says so and
names the format, for example "This file uses JPEG 2000, which Manifold doesn't play yet." The message stays until you
close it or open another file.

### Still images and audio files

**A still image** shows without a scrubber: the controls read "Still image" with its size and whether it's SDR or
HDR. Play, loop, the audio track, captions, Export Frame and Share Frame aren't available, and the color controls are
dimmed. The scopes measure the image. SDI and HDMI output send black while a still is open.

![A still image open: the controls read "Still image" with its size and SDR, and the scrubber is gone](images/files-still.png)

**An audio-only file** shows a card with its name, format, channels, sample rate and length. It plays like a movie,
with the scrubber, play, loop, volume and the audio track. The video scopes are blank, and the **Audio Meters** scope
shows its levels. The time readout can't show frames, and the arrow keys don't step frames. With SDI or HDMI output
on, the card and the sound go to your monitor too.

![An audio-only file: the card with its name, format, channels (here 7.1), sample rate and length](images/files-audio-card.png)

### See details about a file

Click **Inspector** in the controls, or press **⌘I** (**View ▸ Show/Hide Inspector**). The Inspector shows:

- the file name, in full (a long name wraps onto more lines), codec, size, frame rate and scan (progressive or
  interlaced);
- the start timecode, and where it came from when it isn't the file's timecode track;
- the color the file says it is, and HDR information when the file has it;
- each audio track, and any captions or chapters in the file;
- when the file was made and changed.

![The Inspector over the picture: file name, codec, size, frame rate, timecode, color and audio tracks](images/files-inspector.png)

Values the file doesn't actually state are shown in gray italics. An orange line means the file can't be shown
perfectly on this Mac, and says why.

### Measure a file's audio

The Inspector can measure every channel of every audio track in a file. Click **Scan Audio** in the Inspector's
**Audio** section. The scan runs in the background, so you can keep working while it reads the file. A bar shows how
far it has got, and **Cancel** stops it.

When the scan finishes, each track's channels appear under it, each with three readings:

- **Present** or **Silent**. A channel is silent when its peak is below −90 dBFS, that is, when no sample anywhere
  in the file reaches −90 dBFS. One click in an otherwise empty channel is enough to make it Present.
- **Peak**: the largest single sample in the channel, in dBFS. 0 is full scale. −∞ means every sample is zero. A
  reading with a + is over full scale, which only floating-point audio can hold.
- **RMS**: the average level of the whole channel (its root mean square), in dBFS. A full-scale sine wave reads −3.0,
  not 0. RMS is a level, not loudness (LUFS).

A silent channel still shows its peak, in gray, so digital silence (−∞) and very low noise can be told apart.

The scan always covers the whole file, whatever In and Out points are set. Channels are named from the file's channel
layout (L, R, C, LFE and so on); when the file doesn't name them, they are numbered (an MXF usually doesn't name them).
If a track uses an audio format Manifold can't decode, that track reads "Can't measure" and the others are measured.

Manifold remembers the results for each file, even after it is renamed or moved, so opening the file again shows them
with no new scan. Click **Scan Again** to measure it afresh. Audio stats are for files only, not live streams.

![The Inspector's Audio section after a scan: each track's channels with Present or Silent, Peak and RMS, and the footer with the silence rule](images/files-audio-stats.png)

**Flip's Audio Stats decide silence differently.** Flip calls a channel silent when its average (RMS) is −90 dB or
lower; Manifold, when its peak is below −90 dBFS. A channel that is empty except for a short click can read Silent in
Flip and Present in Manifold. Flip also measures a 16-bit copy of the audio, so readings below about −85 dBFS can
differ slightly between the two.

### Choose the audio track you hear

When a file has more than one audio track, click **Audio track** in the controls and choose one. You can also click
a track in the Inspector. The speakers, the audio meters and SDI output all follow the track you choose.

### Interlaced files

For an interlaced file, a **Fields** control appears beside the display control, and **Color ▸ Fields** has the same
choices:

- **Both fields (Weave)** shows both fields together, as stored.
- **Field 1** and **Field 2** show one field at a time.
- **Deinterlace** shows a deinterlaced picture.

![An interlaced file with the Fields control open: Both fields (Weave), Field 1, Field 2 and Deinterlace](images/files-fields-menu.png)

These change only how the window shows the file. The scopes, SDI output and exported frames always use the frame as
stored. While a single field is showing, the picture is labeled, for example "FIELD 1 · DISPLAY ONLY".

### Subtitles

1. Click **Subtitles** in the controls (or choose **More ▸ Subtitles ▸ Load Subtitles…**).
2. Choose an .srt file.

Click **Subtitles** again to hide or show them. The arrow beside it has **Load different subtitles…**, **Clear
subtitles** and the position: **Title-safe** or **Bottom edge**.

![Subtitles showing over the picture, with the menu beside the Subtitles button open: Load different subtitles…, Clear subtitles, Title-safe and Bottom edge](images/files-subtitles-menu.png)

### Window size and full screen

- **View ▸ 100%** (⌘1), **75%** (⌘2), **50%** (⌘3) and **25%** (⌘4) size the picture against the file's own size.
  **Fit to Screen** (⌘0) makes it as large as the screen allows. Drag the window's edge for any other size.
- **Press ⌘F** to enter or leave full screen.
- **Press N** to show or hide the file name over the picture (**View ▸ Show/Hide File Name**). It also shows Bypass, a tag correction and a range setting when one is on. A name too long for the window is shortened in the middle.

To choose the size new windows open at, choose **Manifold ▸ Settings…**, click **General** and set **Window size for
new windows**.

#### Same as last window

Choose **Same as last window** in **Window size for new windows** to keep every window the same size, whatever file is
in it.

![Settings ▸ General ▸ Windows with the Window size for new windows menu open: Fit when opened, Same as last window (checked), 100%, 75%, 50%, 25% and Fit to Screen](images/window-size-menu.png)


- **Every new window opens at the same picture size.** A file loaded into a window that's already open keeps the
  window's size. A picture of a different shape gets black bars: above and below for a wider picture (letterbox), at
  the sides for a taller one (pillarbox).
- **It works however you open a file:** a Finder double-click, **File ▸ Open…** (⌘O) with **Open files in** set to
  either option, **File ▸ Open Recent**, and dragging a file onto a window. A Finder double-click always opens a new
  window, or uses an empty one, and it opens at the same size.
- **The size comes from the last window you sized.** The first window after you choose the setting opens as **Fit when
  opened** would, and its size becomes the one the others use. To set a different size, drag a window's edge (the
  window snaps to that picture's shape), or press ⌘1–⌘4 or ⌘0. The next windows open at that size.
- **The picture can be shown larger than 100%.** The scale appears over the picture each time the file changes, for
  example "Fit · 142%", and the window's title shows the percentage while it's above 100%, for example
  "shot_042.mov — Fit 142%". The scopes, SDI and HDMI output and Export Frame always use the file's own size, so
  they aren't affected.
- **Opening the scopes or docking the controls changes only the window's height.** The picture keeps its size.
- **Changing the setting affects new windows and windows that haven't opened a file yet.** A window already showing a
  file keeps its sizing until you close it.
- **Pressing ⌘1–⌘4 doesn't change the setting.** It resizes that window, and the next windows open at the new size.

### When the file changes

If the file changes on disk while it's open, the **Refresh metadata** button turns to the highlight color. Click it to
read the file's metadata again: its tags, timecode and the Inspector. If the color tags changed, the picture follows
them. A file whose picture or sound was rewritten needs opening again.

**Edit in Flip** opens the file in Flip, which edits a file's color tags, timecode, audio layout and other metadata and
writes them back to the file. If Flip isn't installed, Manifold offers to get it. When you come back, click **Refresh
metadata** to see the changes.
