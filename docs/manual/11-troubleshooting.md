## Troubleshooting

### Send a report to support

Choose **Help ▸ Export Diagnostics…**. Manifold writes a plain text file you can send to support@graviton.tools.
With no window open, Manifold opens one to show the report's options in.

1. Choose your **Connection**: **Wired (ethernet)**, **Wi-Fi** or **Other / not sure**. Manifold won't export
   without it.
2. Optionally, add your **City or region** (nothing more precise) and **What were you doing?**: what you were
   watching, what went wrong, and roughly when.
3. Turn on **Include file names** if the problem is with a particular file. Folder names are never included.
4. Click **Export…** and choose where to save the file.

![The Export Diagnostics sheet: Connection, City or region and What were you doing? empty, Include file names off](images/support-diagnostics.png)

The file holds your Manifold version, your Mac and display details, and Manifold's log. Stream passphrases, the
private parts of stream addresses, IP addresses, folder paths, file names (unless you include them), display serial
numbers and your Mac's name are removed. Markers are never included.

If the problem is with the picture itself, also choose **Help ▸ Export Frame for Support…** while the frame is on
screen. It includes the picture, so share it only with people allowed to see the footage.

### Files

| Problem | What to do |
|---|---|
| A professional format won't open (AVC-Intra, XAVC, IMX, DVCPRO HD, ProRes RAW) | Install Apple's Pro Video Formats: **Settings ▸ Sources ▸ Download Pro Video Formats…**, then open Manifold again. |
| A DPX image won't open | DPX isn't supported. |
| "This file uses JPEG 2000, which Manifold doesn't play yet." | JPEG 2000 isn't supported yet, including DCPs and IMF packages. Use a ProRes or DNxHR version of the file. |
| "This file uses H.264 in MXF, which Manifold doesn't play yet." (or H.265) | H.264 and H.265 in an MXF file, such as XAVC, AVC-Intra or AS-11, aren't supported yet. Use a .mov or MP4 version of the file. |
| "Manifold couldn't open this file." | The message says why and what to try when Manifold can tell, for example a drive that isn't connected or a file that's still being copied. If it can't tell, choose **Help ▸ Export Diagnostics…** and send that file to support. |
| "This file uses (a format), which Manifold doesn't play." | The file's video is in a format Manifold can't decode. In an MXF file, Manifold plays ProRes, DNxHD and DNxHR. Use a version in one of those, or in a .mov or MP4. |
| "This file uses (a format), which this Mac can't decode." or "This Mac can't decode this file's video." | The file isn't damaged. This Mac has no decoder for that kind of video, such as H.264 4:2:2 10-bit on some Macs. Use a ProRes version of the file, or open it on another Mac. |
| "Manifold couldn't read this file's picture past (a position)." | The file is damaged or cut short there: often a copy that didn't finish, or a drive that was disconnected. The picture stops at that point, and the sound carries on if it can be read. Copy the file again from the original, or export it again. If only part of the file is damaged, you can still go to a later point and play from there. |
| "Manifold couldn't read this file's picture." | No picture could be read from the file. Copy it again from the original, or export it again. |
| "Manifold couldn't read this file's sound past (a position)." | The sound is damaged or cut short there. The picture carries on without it. Copy the file again from the original, or export it again. |
| "Manifold couldn't read this file's sound." | No sound could be read from the file. The picture still plays. Copy the file again from the original, or export it again. |
| An orange line in the Inspector, or an orange message about color resolution or 8-bit color | This Mac can't show that file perfectly. The message says what's affected. |
| "This file's audio track couldn't be read — playing video only." | The picture plays without sound. Send a diagnostics report with the file name included. |
| A Dolby Vision message | Some Dolby Vision files have no picture Manifold can show correctly. |

### Color

- **"It looks different in QuickTime."** Switch to **macOS** (⌥⌘1). Very saturated PQ colors can still
  differ slightly from QuickTime; colors your display can show match.
- **"The scopes didn't change when I switched modes."** That's right: scopes measure the picture, not your screen.
- **"An override is grayed out."** PQ and HLG need Rec. 2020 or P3-D65 primaries, so other combinations can't be
  shown as stated.
- **"A LUT won't load."** Manifold says why. It loads .cube LUTs only, and not LUTs made to calibrate one monitor.

For more, see the Sync and Color Guide's *Quick answers*.

### Live streams

| Problem | What to do |
|---|---|
| No NDI sources appear, or "No NDI source found on this network within 5 seconds." | Check that an NDI sender is running on the same network, that **Settings ▸ Sources** shows the NDI runtime installed, and that Manifold is allowed in System Settings ▸ Privacy & Security ▸ Local Network. |
| "Couldn't connect to “…”." (NDI) | Check that the NDI sender is still running, then choose it again. |
| "The NDI source “…” stopped sending" (NDI) | The source closed or left the network after it connected. When it's back, choose it again. |
| "Couldn't reach …" (web stream) | The server didn't answer. Check that the stream server is running and the address is right, then connect again. |
| "Nothing answered at …" (SRT) | The sender isn't running, or a firewall is blocking it. Check the address and port. |
| "Connected, but no video is arriving from the sender." | The connection works, but the sender isn't sending yet. |
| "Connected, but waiting for the sender's first full picture." (SRT or web stream) | The picture starts at the sender's next keyframe. If this takes long every time, set the sender's keyframe interval to 1 second. |
| "Part of the stream was lost. The picture will continue at the sender's next keyframe." (web stream) | Nothing to do; it continues by itself. If it happens often, check the network, and set the sender's keyframe interval to 1 second for shorter pauses. |
| "The sender changed from H.264 to HEVC." (or from HEVC to H.264; web stream) | Connect again. |
| "Connected, but the server isn't sending video Manifold can play." (web stream) | Set the sender to H.264 or HEVC, then connect again. |
| "That stream uses B-frames — Manifold can't play HEVC with B-frames over WHEP." (web stream) | Turn off B-frames in the encoder, then connect again. |
| "That stream is …-bit HEVC — Manifold plays up to 10-bit." (web stream) | Set the sender to 10-bit or less, then connect again. |
| "That stream is … — Manifold's SRT support is H.264 and HEVC only." | Set the sender to H.264 or HEVC. |
| "The stream server refused the connection (HTTP …)." (web stream) | The server turned Manifold away. Often the broadcast hasn't started. When the server gave a reason, it follows in quotes, shortened. |
| "Couldn't find a network route to the stream (it may be behind a firewall)." | Check your network and firewall. |
| A message disappeared before you read it | Errors stay until you close them. Notices, such as a file playing without its audio, close after a few seconds; open the file again to see one again. |
| Sound and picture are out of sync | Calibrate the stream. See [*Live streams*](#live-streams). |
| "Can move sound earlier by at most … ms on this stream right now." | Correct the rest at the sender. |

Interlaced streams go out over SDI as progressive, with both fields in each frame.

### SDI and HDMI output

| Problem | What to do |
|---|---|
| "Desktop Video not installed" or "too old" | Install or update Blackmagic Desktop Video from **Settings ▸ DeckLink Output**, then open Manifold again. |
| "No device detected" | Connect the device and check Blackmagic's Desktop Video Setup sees it. |
| "DeckLink output is in use by another application" | Stop output in the other app, such as DaVinci Resolve. |
| "… isn't active in the card's current setup" | Choose another device, or change the card's setup in Blackmagic Desktop Video Setup. |
| "SDI sound stopped; restart output" | Stop output and start it again. |
| The DeckLink button is dimmed | Another window has the output, or Desktop Video needs attention. Hold the pointer over the button to see why. |
| The monitor shows black | A still image sends black. Otherwise, check the Signal section of the DeckLink menu for a warning. |

Known limitations:

- Over HDMI, an HLG picture goes out without its HLG signal. SDI carries HLG.
- 2160p above 60 needs dual-link SDI. In a single-link setup, use a 1080p mode for 100 and 119.88.
- Very rarely, one frame can repeat at the start of playback at 59.94, or the picture can pause for a moment.
- Not tested with a genlocked DeckLink card (house reference).

### License

| Message | What it means |
|---|---|
| "Your Manifold trial has ended" | Enter a license key to keep using Manifold. |
| "This license key was not recognized. Check it and try again." | Check you pasted the whole key, including "MNFL-". |
| "This license is already active on … of … machines." | Every Mac on your license is used. Contact support@graviton.tools to free one. |
| "Could not reach the license server. Check your connection and try again." | Check your internet connection. |
| "Activated. Manifold will finish registering this Mac the next time it can reach the license server." | You're activated. Nothing to do. |
| "Your license couldn't be read" | macOS refused Manifold access to its keychain item, or didn't answer within 20 seconds. Your license isn't lost. Manifold keeps working for up to 7 days after it last read the license (never past the end of a trial). Click **Try Again** in Settings ▸ License, or quit and reopen Manifold. If it keeps happening, send a diagnostics report. |
| "Manifold can't read its license" | Those 7 days have run out, or Manifold has never read the license on this Mac. Unlock your login keychain, or allow Manifold's access when macOS asks, then click **Try Again**. Don't re-enter your key: that can't fix a keychain problem. |
| "This license is no longer valid." | Contact support@graviton.tools. |

### Updates

- **"Couldn't check for updates"**: Manifold couldn't reach the update server. Check your connection, or try
  **Manifold ▸ Check for Updates…** later.
