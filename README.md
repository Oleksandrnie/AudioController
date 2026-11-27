# AudioController

A native macOS menu bar utility for selecting audio devices and adjusting device and application volume.

## Features

- Switch between available output devices and microphones.
- Adjust supported device volume and microphone input gain.
- Control application volume independently of the selected output device's master volume.
- Discover active Core Audio sources, including supported browser helper processes.
- Pause and resume Music using a single contextual playback button.
- Hide and pin devices, configure a global shortcut, and navigate with the keyboard.
- Launch at login and save per-application volume preferences locally.
- Operates offline without telemetry or audio-file recording.

## Requirements

- macOS **27.2.1 or later** (the current deployment target).
- Apple Silicon is the tested platform. Other configurations have not been verified.
- Xcode or Command Line Tools with Swift 6 and a compatible macOS SDK.
- System build tools: `codesign`, `hdiutil`, `sips`, `iconutil`, and `SetFile`.

## Build and install

Clone the repository, then open `setup_environment.command` to check prerequisites and `build_dmg.command` to build the app and installer. You can also run:

```sh
bash Scripts/setup-environment.sh
bash Scripts/build-installer.sh
```

Outputs are generated inside the project:

- `build/AudioController.app`
- `installers/AudioController-<version>-build<number>-macOS.dmg`

Open the DMG, drag AudioController into Applications, and launch it from there. Local builds use an available Apple Development identity or an ad-hoc signature. They are not notarized; successful packaging does not establish runtime behavior on every Mac.

The semantic version is stored in `VERSION`. A local ignored build counter increments for each package build. Both values appear in the app's Settings and installer filename.

## Usage

Click the menu bar icon to open the panel. Output and Input list currently connected devices. Expand the live-device inventory to hide or pin devices. App Audio lists active output clients and automatically connects separate volume controls after macOS grants system-audio access.

Default keyboard controls:

| Key | Action |
| --- | --- |
| Fn + Control + F10 | Open or close the panel; editable in Settings |
| Tab / Shift+Tab | Switch Output and Input |
| Up / Down | Move between devices and app sources |
| Enter | Select the focused device or perform the available app action |
| Left / Right | Adjust supported volume by 5 percentage points |
| Escape | Close the panel or cancel shortcut recording |

## Permissions

macOS controls authorization for System Audio Recording, which is needed for Core Audio taps used by per-app volume. Source discovery itself does not capture audio. Music playback commands require a separate Automation grant for Music. Denied access can be restored in System Settings → Privacy & Security. The app does not capture the microphone for per-app volume.

## Limitations

- Per-app volume currently requires a physical output with a supported single stereo stream and compatible PCM format. Unsupported routes leave native playback available.
- HAL output activity can remain registered during silence; this is not an audible-level meter or a list of browser tabs.
- Browser Play/Pause is not implemented. Music supports native playback control.
- Simultaneous output to multiple devices is not implemented.
- Some devices do not expose writable volume or gain controls.
- Process ownership and permission checks use private macOS APIs with fallbacks; future macOS changes can affect them.
- Changing the default output or source process releases the old route and attempts recovery with the saved level. Cleanup failures are reported in the interface.

## Development

The app is a Swift package. UI, device control, source discovery, app-audio routing, and Music playback are kept in separate source files under `Sources/AudioController`. Build scripts resolve paths relative to the project folder.

```sh
swift build
```

Build products, local environments, signing material, and installers must stay out of Git. Repository safety tooling is documented in `.repo-safety/`. No prebuilt binary is included in the repository.

## License

Copyright (c) 2026 Oleksandr Niemchenko.

Licensed under the GNU General Public License version 3. See [LICENSE](LICENSE).
