# Apple Notes Exporter

[![License: GPL-3.0-or-later](https://img.shields.io/badge/License-GPL--3.0--or--later-blue.svg)](LICENSE)
[![macOS 27.0.1 tested](https://img.shields.io/badge/macOS-27.0.1%20tested-brightgreen.svg)](https://www.apple.com/macos/)
[![Latest release](https://img.shields.io/github/v/release/SimoGatti04/apple-notes-exporter?include_prereleases)](https://github.com/SimoGatti04/apple-notes-exporter/releases)
[![Downloads](https://img.shields.io/github/downloads/SimoGatti04/apple-notes-exporter/total)](https://github.com/SimoGatti04/apple-notes-exporter/releases)

**Export Apple Notes to customizable PDFs with live preview, multiple layouts, and embedded PDF attachments.** Free and open source for macOS.

This release is an experimental beta (`v0.1.0-beta.1`) focused exclusively on the Notes-to-PDF macOS app. Always review exported PDFs before relying on them; the app is not a lossless conversion or a backup of your Notes library.

## Features

- Select one or more notes; export each selected note as its own standalone PDF.
- Choose between **Faithful** and **Study** (default) layouts.
- Preview the PDF live before exporting.
- Organize exported PDFs **All together** or **Like in Notes**.
- Embed original PDF attachments without appending their pages to the note PDF, using **Preview + embed** (default) or **Embed only**.

## Download & Install

1. Download `Apple-Notes-Exporter-v0.1.0-beta.1.dmg` and its `.sha256` file from the [v0.1.0-beta.1 prerelease](https://github.com/SimoGatti04/apple-notes-exporter/releases/tag/v0.1.0-beta.1).
2. Verify the checksum:

   ```sh
   shasum -a 256 -c Apple-Notes-Exporter-v0.1.0-beta.1.dmg.sha256
   ```

3. Open the disk image and drag **Apple Notes Exporter.app** to **Applications**.
4. Eject the disk image.

### First launch (Gatekeeper)

This beta is ad-hoc signed and not notarized. After verifying the checksum, use **Open Anyway** in **System Settings → Privacy & Security** if you choose to proceed. Do not disable Gatekeeper or SIP globally.

### Permissions

Reading the local Notes database may require **Full Disk Access** for Apple Notes Exporter. Quit and reopen the app after granting the permission.

## Requirements & known limitations

- Built for Apple Silicon (`arm64`); verified on **macOS 27.0.1**.
- Some emoji may appear visually but be absent or reordered in copied/extracted PDF text.
- Some multiline **Monostile** blocks may fragment rather than preserving original boundaries.
- Opening/extracting embedded PDFs depends on the PDF reader (Preview on the tested system did not expose an extraction action).
- Cancelling while AppKit is handling a blocked print operation may not stop it immediately.
- Two Release UI checks remain **not run** for `v0.1.0-beta.1` (two-note **All together** export and end-to-end embedded PDF extraction).

## Development

```sh
make build   # Build the macOS app (Debug, unsigned)
make test    # Run unit tests (unsigned Debug)
make run     # Build and launch the app
```

## Documentation

- [Project brief](docs/notes-to-pdf/README.md)
- [Roadmap](docs/notes-to-pdf/ROADMAP.md)
- [Architecture notes](docs/notes-to-pdf/ARCHITECTURE.md)
- [Integration report](docs/notes-to-pdf/INTEGRATION_REPORT.md)
- [v0.1.0-beta.1 release notes](docs/notes-to-pdf/RELEASE_NOTES_v0.1.0-beta.1.md)

## License & attribution

Licensed under **GPL-3.0-or-later**. Originally based on [apple-notes-exporter](https://github.com/kzaremski/apple-notes-exporter) by **Konstantin Zaremski**. Copyright notices and full attribution remain in [`LICENSE`](LICENSE) and [`CONTRIBUTORS.txt`](CONTRIBUTORS.txt).
