# Luma

A Rune Kit desktop app with a Swift camera engine for the Insta360 Link 2C. It requests 4K at 30 fps, converts the camera's processed video to 1080p SDR and applies a Metal grade. Nothing is uploaded or recorded.

## First use

- Quit Link Controller so both apps won't write to the same camera. Open Luma and allow camera access. The camera starts and sends to the virtual camera automatically on launch. The menu bar and Controls show the running version and build. Closing the window leaves the camera running. Stop it from the menu bar or quit Luma.
- Select **Source**. **Automatic** starts at 50 Hz, 1/50 s and ISO 250. It adjusts ISO when your face stays too bright or dark. The grade follows faster changes on each frame. Manual exposure settings disable camera automation. **Restore previous exposure** recalls the settings from before the first automatic change in this session.
- In **Manual**, choose shutter based on the room lighting and lower ISO until skin detail returns. Try 1/60 s under 60 Hz lighting or 1/50 s under 50 Hz lighting. Hardware changes may persist on the camera.
- The default **Rich** grade is under Controls → Grade. Choose **Compare** to see the difference. The grade is saved locally. Monitor mode never changes the output.
- **Controls → Grade → Portrait** softens the background using a local Vision person mask. The default is 20/100. Set it to zero to disable it. **Natural skin** (`grade.skin`, 0–100) turns skin hue from red toward beige and leaves other colors alone. The live settings key is `grade.portrait`. Source stays sharp. If Vision falls behind, the grade continues without blur.
- The Preview photo button lets you preview an image without starting video. It crops to 16:9. Photo preview stops camera publishing.

## Live tuning

To share a live frame for tuning, run `touch ~/Library/Application\ Support/Luma/capture`. Within a second Luma saves `source.png` and `output.png` in that folder.


Edit `~/Library/Application Support/Luma/settings.json` and save. Luma checks the file every half second, so in-place saves and atomic replacement both apply. Invalid values leave the last valid profile active. Grade and Automatic changes in the app also update this file. In Automatic, changing `mainsHz`, `shutter` (denominator) or `initialISO` reapplies the hardware profile on the next available frame. Changing only the grade leaves the current ISO alone.

The footer measures the incoming frame dimensions and cadence after startup and flags input below 4K. Luma uses Lanczos downsampling to produce 1920 × 1080 SDR before grading. The render counter measures completed frames. Zoom can reduce resolution independently; check the sending resolution in Zoom's video statistics.

## Meetings

In the signed build, click **Send video**. Approve the camera extension in System Settings when prompted, then select **Luma Virtual Camera** in Zoom. Luma retries the connection while sending is enabled.

The unsigned build uses the signed OBS Studio camera extension. Start Virtual Camera once in OBS. Approve the extension under System Settings → General → Login Items & Extensions → Camera Extensions. Stop the virtual camera in OBS and quit OBS. Click **Send video** in Luma. Select **OBS Virtual Camera** in the meeting app. Sending is off on every launch.

If direct publishing fails, turn sending off, open **Clean output**, capture the **Luma Output** window in OBS as a macOS Screen Capture source in Window mode and start OBS Virtual Camera. Keep the output window visible. OBS may request screen recording access for this fallback.

## Build

Apple Silicon, macOS 15+, Rust, Command Line Tools and Homebrew `libusb`. Run `./build.sh install` to build and install in `~/Applications`. The local build uses ad hoc signing. macOS may ask for camera access again after a rebuild.

The optional Luma Virtual Camera system extension needs an Apple signing identity, matching app and camera profiles and system extension approval. Set `SIGN_IDENTITY`, `TEAM_ID`, `APP_PROFILE` and `CAMERA_PROFILE` for a signed build installed in `/Applications`. Use a clean build directory when switching signing modes.

## Camera protocol

Luma targets USB 2e1a:4c03. The standard UVC controls cover focus, white balance, flicker and image adjustments. The vendor controls follow [CamDeck's Link 2C protocol notes](https://github.com/thevrus/camdeck/blob/main/docs/link2c-protocol.md). HDR shares a bit field, so Luma reads it before changing only bit 2. The USB queue serializes changes and checks readback. The camera delivers processed video, so clipped color channels cannot be recovered in the grade.

## Diagnostics

Choose **Show Logs in Finder** from the Luma menu bar icon. `~/Library/Logs/Luma/Luma.log` records startup, camera and USB events, output status, render failures and recovery. Luma keeps one previous 1 MiB log. It does not log images, face measurements or photo paths.
