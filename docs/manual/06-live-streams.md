## Live streams

Manifold plays live sources as well as files:

- **NDI** sources on your network.
- **SRT** streams (addresses that start with srt://).
- **Web streams** (https:// addresses): low-delay streams over the web. The standard they use is called WHEP; in OBS,
  the matching output is called WHIP.
- **HLS** streams (addresses that contain .m3u8).

A live stream has no scrubber, and markers aren't available on it.

### Connect an NDI source

1. Click the arrow beside **Streaming** (the antenna button) in the controls. In an empty window, click **Connect
   Stream…**.
2. Choose **NDI**, then the source.

![The Streaming menu with NDI open, listing a test source](images/streams-ndi-menu.png)

While Manifold connects, the antenna pulses and its tooltip says "Connecting to …" with the source's name. It turns
green once the source is connected, and the NDI menu puts a checkmark beside it. "Searching for NDI sources…" means
Manifold is still looking.

The first time, macOS asks whether Manifold can find devices on your local network. Click **Allow**: Manifold uses it
only to find NDI sources. If you clicked Don't Allow, turn it on in macOS System Settings ▸ Privacy & Security ▸
Local Network.

**NDI needs the NDI runtime.** If the menu says "NDI runtime not installed", choose **Manifold ▸ Settings…**, click
**Sources**, click **Install NDI Runtime…**, install it and open Manifold again.

### Connect an SRT, web or HLS stream

**To save a stream so you can connect with one click:**

1. Click the arrow beside **Streaming** and choose **Stream URL…** (or **Manage…** once you have saved streams).
2. Under **Add a stream**, paste the stream's address in **Stream URL**. Manifold tells the type from the address.
3. Give it a **Name** if you like. Without one, it's named after the server.
4. For an SRT stream with a passphrase, type it in **Passphrase**.
5. Click **Save**, then **Connect**.

![The Stream Sources window: two saved streams by name, and Add a stream with its fields empty](images/streams-sources-sheet.png)

Saved streams then appear in the Streaming menu, under **Streams**. Click one to connect. While it connects, the
antenna pulses and its tooltip says "Connecting to …" with the stream's name; it turns green once the connection is
made.

**To connect once without saving,** paste the address under **Connect without saving** and click **Paste & Connect**.

**To edit or delete a saved stream,** choose **Manage…** in the Streaming menu and use the buttons beside it. Saved
addresses and passphrases are kept in your Mac's keychain.

**To disconnect,** choose **Disconnect** in the Streaming menu, or press **⌥⌘⌫** (**File ▸ Disconnect Live Source**).

#### Web streams: H.264, HEVC and HDR

A web stream can be H.264 or HEVC (also called H.265). There's nothing to choose in Manifold: it plays whichever the
sender sends. HEVC carries 10-bit color, which HDR (PQ or HLG) needs to stay free of banding.

Set the sender like this:

| Setting | Use |
|---|---|
| Video codec | **HEVC** for 10-bit or HDR, **H.264** for 8-bit |
| HEVC profile | **Main 10** for 10-bit and HDR |
| Keyframe interval | **1 second** |
| B-frames | **Off** |
| Audio codec | **Opus** |

- **Why 1 second:** the picture can start only at a keyframe. If part of an HEVC stream is lost and can't be resent, the
  picture also holds until the next one. H.264 may show damage instead of holding.
- **Why no B-frames:** Manifold can't play HEVC with B-frames on a web stream, and says so.
- **For HDR in OBS,** also set **Settings ▸ Advanced ▸ Video** to color format **P010** and color space **Rec. 2100 (PQ)** or
  **Rec. 2100 (HLG)**. Manifold reads the color from the stream; the Transform chain panel shows what it found.
- **Your streaming server must accept HEVC too.** If it doesn't, use H.264.
- **If you change the codec on the sender while Manifold is connected,** connect again.

#### When a stream doesn't play

An orange message at the top of the picture says what went wrong and what to try next, for example:

- "Nothing answered at …" (SRT): the sender isn't running, or a firewall is in the way. Check the address and port,
  and that the sender is on.
- "Connected, but no video is arriving from the sender.": the connection works, but the sender isn't sending yet.
- "Connected, but waiting for the sender's first full picture." (SRT or web stream): video is arriving, but the picture can't start
  until the sender's next keyframe. The message goes away by itself. If the wait is long every time, set the sender's
  keyframe interval to 1 second.
- "Part of the stream was lost. The picture will continue at the sender's next keyframe." (web stream): the network lost
  something that couldn't be resent in time. The last good picture stays up until then. You see this only when the
  picture has been held for about 5 seconds, and at most once a minute.
- "The sender changed from H.264 to HEVC." (or from HEVC to H.264; web stream): connect again to keep watching.
- "Connected, but the server isn't sending video Manifold can play." (web stream): set the sender to H.264 or HEVC, then
  connect again. You may still hear the sound.
- "That stream uses B-frames — Manifold can't play HEVC with B-frames over WHEP." (web stream): turn off B-frames in the
  encoder, then connect again.
- "The stream server refused the connection (HTTP …)." (web stream): the server turned Manifold away. When the server
  gave a reason, it follows in quotes, shortened, for example “Live broadcast not started yet.”
- "The stream stopped sending video (the broadcaster may have ended it).": the stream ended at the sender.
- "The connection to the stream was lost. Check your network, then connect again." (SRT): the network dropped
  while the stream played.
- "Couldn't reach …" (web stream): the server didn't answer. Check that the stream server is running and the address
  is right, then connect again.
- "That stream is not playing yet — it connected, but no video has started after … seconds. Still trying." (HLS).
- "No NDI source found on this network within 5 seconds." or "Couldn't connect to “…”." (NDI): check that the NDI
  sender is running and on the same network.
- "The NDI source “…” stopped sending (it may have been closed or left the network)." (NDI): the source went away
  after it connected. Manifold disconnects after 5 seconds without it, as it does for a stream that stops. Connect to
  it again when it's back.

![An orange message at the top of the picture: "The connection to the stream was lost. Check your network, then connect again."](images/streams-error-banner.png)

An error stays until you close it or try again. See [*Troubleshooting*](#troubleshooting) for more.

### Sound and picture sync

A live stream can arrive with its sound slightly early or late. Manifold plays sound and picture exactly as the stream
stamps them, and doesn't guess at a correction. If a stream is out of sync, measure it and set the **audio offset**.

The sender (OBS, an encoder, an NDI source) decides how far apart sound and picture are. You measure and correct it
in Manifold; nothing on the sender changes.

*Detail: the Sync and Color Guide's "Why a live stream can be out of sync" and "Two sides: the sender and Manifold".*

#### Set the audio offset

While a stream plays, the controls have an **A/V** menu:

- **Sound later** and **Sound earlier** move the sound by 1 ms or 10 ms.
- **Reset to 0 ms** removes the offset.
- **Save … to “stream name”** stores the offset with a saved stream, so it's used every time you connect. **Revert to
  Saved** goes back to the stored value.

![The A/V menu while a stream plays, with an offset on: Sound later, Sound earlier, Reset to 0 ms, Save and Revert to Saved](images/streams-av-menu.png)

From the keyboard: **⌥]** moves the sound 1 ms later and **⌥[** 1 ms earlier. Add **⇧** to move 10 ms.

- **Positive means later.** +40 ms plays the sound 40 ms later.
- **The range is −250 to +500 ms.** A change takes effect at once.
- When an offset is on, the A/V menu and the window title show it, for example "A/V +40 ms".

You can also type an offset in **Audio offset** when you edit a saved stream. On an NDI source or a stream you didn't
save, the offset lasts until you disconnect.

Sound can always be made later. Making it earlier is limited by how much of the stream Manifold has received, so on
some streams you'll see "Can move sound earlier by at most … ms on this stream right now." If the sound needs to be
earlier than that, correct it at the sender. *Detail: the guide's "Why sound can only be made a little earlier on some
streams".*

**HLS streams have no audio offset.** macOS plays their sound, so Manifold can't move it.

#### Calibrate a stream

Calibration measures the offset for you, from a sync clip played through the sender.

1. With the stream connected, choose **A/V ▸ Save Sync Clip…** and save the clip for the stream's frame rate.
2. On the sender, play the clip on a loop as part of the stream, with every other sound muted.
3. Wait about a minute, then choose **A/V ▸ Calibrate…** and click **Start**.
4. When it shows a result, such as "Sound is heard 40 ms late", click **Apply and Save** (or **Apply for Session**).
5. Click **Start** again to check. It should read close to 0 ms.
6. Stop the clip on the sender.

![The calibration sheet with a result: "Sound is heard 3 ms early", the proposed offset, and Apply and Save, Apply for Session, Cancel and Measure Again](images/streams-calibration.png)

Manifold never applies a result by itself. On NDI and streams you didn't save, a result lasts for the session only.
Calibrate again whenever anything changes on the sender. Calibration isn't available on HLS.

**Help ▸ Download Sync Clips…** downloads the full set of sync clips, including ProRes masters.

*Detail: the guide's "Calibrating, step by step", "The sync clips", and how to play a clip from OBS or DaVinci Resolve.*

#### When sync was right and now it isn't

Calibrate again after any change on the sender: a new frame rate, new encoder settings, a restarted encoder, or a
different sender. *Detail: the guide's "When sync was right and now it isn't".*

### Color on a live stream

A stream that doesn't say what its color is is shown as Rec. 709, and the Transform chain panel says so. To correct
it, see [*Color and display modes*](#color-and-display-modes). On a saved stream, the correction can be saved with the stream.
