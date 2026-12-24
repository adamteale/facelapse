# Contributing

Issues and pull requests are welcome. **Don't attach photos, videos or databases
from your Photos library** unless everyone in them agrees to it being public.

## Layout

| Folder | What's in it |
| --- | --- |
| `Sources/FacelapseCore` | Reading the Photos index, choosing and lining up photos, morphing, exporting |
| `Sources/facelapse-player` | The app |
| `Sources/facelapse` | A command-line tool for the same steps; run it without arguments for help |
| `tools` | Python for the optional extras. `setup.sh` installs what they need |
| `scripts` | Packaging |

Each photo is saved as a 512-pixel crop in "tiers", folders under
`~/Library/Application Support/Facelapse/cache`: `raw`, `fixed` (colour),
`frontal` (straightened), `even`, `relit-<light>`. The player shows the best tier
that exists for a photo.

## Tests

```bash
swift test
python3 -m unittest discover -s tools
```

Tests make their own small Photos database and never open yours. A few read
existing crops when there are any and are skipped otherwise. The Python tests
that need OpenCV are skipped without it.

`FACELAPSE_DEBUG=1` logs what the app decides to `/tmp/facelapse-select-debug.log`.
The log has people's names in it, so check it before sharing.

## Releases

Every push to `main` and every pull request runs the tests and builds the app,
which can be downloaded from the run's page. To publish a release, push a tag:

```bash
git tag v0.1.0 && git push origin v0.1.0
```

That tests, builds and publishes the app on the Releases page. To have it signed
and notarized, so macOS opens it without a warning, add these repository secrets
(they need a paid Apple Developer account):

| Secret | What it is |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | A "Developer ID Application" certificate exported as .p12, then `base64 -i cert.p12` |
| `DEVELOPER_ID_P12_PASSWORD` | The password chosen when exporting it |
| `APPLE_ID` | The Apple Account's email |
| `APPLE_TEAM_ID` | The team ID |
| `APPLE_APP_PASSWORD` | An app-specific password from account.apple.com |
