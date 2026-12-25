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

### The whole app

```bash
scripts/build_app.sh
scripts/test_app.sh dist/Facelapse-0.0.0.zip
```

This opens the packaged app on a pretend library of drawn people, picks one,
plays, jumps around and exports, and checks that the right photos come out in
the right colours. It takes a few minutes, its window stays invisible, and your
library and settings aren't touched.

`FACELAPSE_DEBUG=1` logs what the app decides to `/tmp/facelapse-select-debug.log`.
The log has people's names in it, so check it before sharing.

## Releases

Every push to `main` and every pull request runs the tests and builds the app,
which can be downloaded from the run's page.

Release a commit whose run passed. Some things only a person with a real library
can check. Before a release, on the downloaded app:

- [ ] Open it on a Mac that hasn't had it before. macOS asks for Photos access,
      and people appear after you allow it.
- [ ] Refuse Photos access and pick someone. The app says what to turn on, and
      the photos come once you have.
- [ ] Pick someone whose originals are partly in iCloud. They download.
- [ ] Watch a timeline of 50 photos or more. Faces stay in place and it's smooth.
- [ ] Turn on Same room for someone with many photos. They're cut out cleanly, and
      the background stays still.
- [ ] Put the macOS and Photos versions you checked with in the README's table.
- [ ] Export square, portrait and story, and play them in QuickTime and on a phone.
- [ ] If you changed the extras: install them with `setup.sh`, then straighten and
      relight one person.

To publish a release, push a tag:

```bash
git tag v0.1.0 && git push origin v0.1.0
```

That runs every test, builds the app, uses that same file from end to end and
publishes it on the Releases page. If a test fails, nothing is published. To have it signed
and notarized, so macOS opens it without a warning, add these repository secrets
(they need a paid Apple Developer account):

| Secret | What it is |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | A "Developer ID Application" certificate exported as .p12, then `base64 -i cert.p12` |
| `DEVELOPER_ID_P12_PASSWORD` | The password chosen when exporting it |
| `APPLE_ID` | The Apple Account's email |
| `APPLE_TEAM_ID` | The team ID |
| `APPLE_APP_PASSWORD` | An app-specific password from account.apple.com |
