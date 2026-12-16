# Luma

Luma adjusts exposure and color on the Insta360 Link 2C and sends 1080p video to your meeting apps on macOS.

![Luma with a still landscape preview and the Daylight controls open](docs/images/luma.png)

- Compare the original and adjusted video side by side.
- Start with Daylight, Overcast or Evening and tune the picture as the light changes.
- Soften the background or adjust skin tones independently.

## Build and install

You'll need an Apple silicon Mac running macOS 15 or later, the Xcode command line tools, Rust with Cargo, and Homebrew. Luma supports only the **Insta360 Link 2C**.

From the repository root:

```sh
brew install libusb
./scripts/build.sh install
```

This installs Luma in `~/Applications`. Omit `install` to build only the app in `.build/Luma.app`.

## Use it in a call

1. In [OBS Studio](https://obsproject.com/), start **Virtual Camera** once. Approve the camera extension in System Settings, then stop the virtual camera and quit OBS.
2. Quit Insta360 Link Controller so it won't change the same camera settings. Open Luma and allow camera access.
3. Choose **OBS Virtual Camera** in your meeting app.

**Luma starts the camera and sends video on launch.** Closing the window keeps it running. Use the camera switch or quit Luma to stop. You can turn off automatic startup in Settings.

## How it works

The Rust interface uses Rune Kit. The Swift engine controls the Link over USB, captures frames with AVFoundation and scales them to 1920 × 1080. Metal adjusts color, and Vision separates the person from the background for blur. Processing stays on your Mac.

See [setup and tuning](docs/setup.md) for the signed Luma Virtual Camera extension, live settings and diagnostics.
