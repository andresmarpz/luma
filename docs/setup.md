# Setup and tuning

## Use Luma Virtual Camera instead of OBS

The signed build includes a Core Media I/O camera extension. You'll need an Apple signing identity and provisioning profiles for the host (`com.andresmarpz.Luma`) and extension (`com.andresmarpz.Luma.Camera`). Both use the same app group. Check [the signing script](../scripts/extension.sh) for the entitlements.

Set `SIGN_IDENTITY` and `TEAM_ID` in your shell. Set `APP_PROFILE` and `CAMERA_PROFILE` to the corresponding profile paths. Run `./scripts/build.sh install` from the repository root. The signed app goes in `/Applications`.

Open Luma, approve the extension in System Settings and choose **Luma Virtual Camera** in your meeting app.

## Tune the picture

Luma sets exposure, shutter timing and anti-flicker on the camera. Some changes can persist after you quit. Set anti-flicker to your local power frequency (50 or 60 Hz) in Settings.

Luma reloads `~/Library/Application Support/Luma/settings.json` as you edit it. Change `profile` to switch presets or `grade` to adjust individual values. Invalid settings leave the last valid values in place.

To save a pair of frames while the camera is running:

```sh
touch "$HOME/Library/Application Support/Luma/capture"
```

Luma writes `source.png` and `output.png` in the same folder, replacing any previous pair. Check both images for private details before sharing them.

For camera, USB, rendering or output errors, see `~/Library/Logs/Luma/Luma.log`. Luma logs exposure, light balance, face clipping and camera ISO twice a second in `~/Library/Logs/Luma/Meter.log`. Compare it with a screen recording to see what the automatic adjustments did.

## Test lighting offline

Record 30 seconds of the camera's source frames while Luma is running:

```sh
touch "$HOME/Library/Application Support/Luma/record"
```

Luma writes `source.mov` in the same folder, replacing any previous recording. Replay it through the real meter and renderer offline:

```sh
./scripts/replay.sh "$HOME/Library/Application Support/Luma/source.mov"
```

The replay writes `output.mp4` and `meter.csv` to `source-replay` next to the recording. `source.mov` contains your camera image; delete it when you are done.
