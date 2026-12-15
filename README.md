# Luma

A Rune Kit desktop app with a Swift camera engine for the Insta360 Link 2C. It renders the camera to 1920 × 1080, applies a light Metal color grade with optional background blur and natural skin, and sends it to the OBS Virtual Camera (or Luma Virtual Camera in signed builds).

## First use

- Quit Link Controller so both apps won't write to the same camera. Open Luma and allow camera access. The camera starts and sends to the virtual camera automatically on launch unless **Start camera when Luma opens** is turned off in Settings.
- The titlebar switch turns the camera and virtual camera output on or off together. Off stops the camera and frees the Link for other apps. Closing the window leaves the camera running; use the switch, the menu bar (**Open Luma**, **Camera: On/Off**, **Quit Luma**) or quit Luma.
- The preview fills the window. Below it, pick **Original**, **Compare** or **Luma** with the icon control (default **Luma**). Compare shows the source beside the graded result. One quiet status line reports live output and frame rate, Off, or any camera or output error.
- The **Image** pane on the right tunes the picture live while watching the preview. The titlebar inspector button shows or hides it, and Luma remembers the choice. **Profile** picks a look by the room lighting: **Daylight** (default), **Overcast** (brighter for dull days) or **Evening** (warmer for lamp light). Sliders customise the current profile and mark it **edited** until **Reset** restores the profile.
- **Automatic** has **Auto exposure** (`grade.adaptive`) and **Even window light** (`grade.evenLight`). **Camera** at the bottom of the pane holds hardware white balance when the camera exposes it; its controls disable while the camera is off.
- **Background blur** softens the background using a local Vision person mask. **Natural skin** (`grade.skin`) turns skin hue from red toward beige and leaves other colours alone. The live settings key is `grade.portrait`. Source stays sharp. If Vision falls behind, the grade continues without blur.
- The gear opens **Settings**: version 0.6.0 (build 11), start camera on launch, open at login, anti-flicker 50/60 Hz (`mainsHz`), virtual camera status (with **Set Up** for signed builds or **Open OBS** for unsigned builds when it is missing), revealing the settings file, and loading a preview photo.

## Live tuning

To share a live frame for tuning, run `touch ~/Library/Application\ Support/Luma/capture`. Within a second Luma saves `source.png` and `output.png` in that folder.

Edit `~/Library/Application Support/Luma/settings.json` and save. Luma checks the file every half second, so in-place saves and atomic replacement both apply. Invalid values leave the last valid profile active. Changing `profile` alone applies that profile while keeping automatic switches; changing `grade` customises it. Settings changes in the app also update this file, including the selected `profile`, the grade values, `startCamera` and `paneOpen`. `--snap` runs use built-in defaults unless `LUMA_SNAP_SETTINGS` names a separate file, so previews never read or write the live settings file. Changing `mainsHz`, `shutter` (denominator) or `initialISO` reapplies the hardware profile on the next available frame. Changing only the grade leaves the current ISO alone. Luma applies its hardware profile and highlight trimming whenever the camera is on; the legacy `automatic` key is still written for settings compatibility.

Luma uses Lanczos downsampling to produce 1920 × 1080 SDR before grading. Zoom can reduce resolution independently; check the sending resolution in Zoom's video statistics.

## Meetings

Luma sends to the virtual camera whenever the camera is on.

In the signed build, approve the camera extension in System Settings when prompted, then select **Luma Virtual Camera** in Zoom. Luma retries the connection while the camera is on.

The unsigned build uses the signed OBS Studio camera extension. Start Virtual Camera once in OBS. Approve the extension under System Settings → General → Login Items & Extensions → Camera Extensions. Stop the virtual camera in OBS and quit OBS. Open Luma and select **OBS Virtual Camera** in the meeting app.

## Build

`./build.sh` builds `.build/Luma.app`. `./build.sh install` copies the app to `~/Applications` (or `/Applications` when signed). `SIGN_IDENTITY` selects the signing identity.

## Camera

Luma targets USB 2e1a:4c03. The standard UVC controls cover focus, white balance and anti-flicker; the Link 2C extension unit carries exposure, ISO, shutter, HDR and white balance. Luma automatically sets anti-flicker, manual exposure timing, initial ISO and highlight trimming. Changes on the camera may persist after Luma quits.

## Diagnostics

`~/Library/Logs/Luma/Luma.log` records startup, camera and USB events, output status, render failures and recovery. Luma keeps one previous 1 MiB log. It does not log images, face measurements or photo paths.
