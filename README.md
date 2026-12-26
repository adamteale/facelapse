# Facelapse

Facelapse turns the photos you already have of someone into a timelapse of them
growing up. It's a Mac app: pick a person from your Photos library and it finds
their face in every photo, lines the faces up, chooses photos spread evenly over
the years, and morphs from one to the next.

**[Download Facelapse for Mac](https://github.com/adamteale/facelapse/releases/latest)** · Free and open source · Apple silicon · macOS 14+

> **Security note:** The current release is not notarized by Apple, so macOS may warn before opening it. Only proceed if you trust the source and have checked the download against the release's `SHA256SUMS.txt`. See [installation steps](#install) below.

<p align="center"><a href="https://github.com/adamteale/facelapse/blob/main/images/facelapse-demo.mp4"><img src="images/lifetime-demo.gif" width="360" alt="A fictional woman ages from childhood to old age in a Facelapse timelapse"></a></p>

<p align="center"><strong><a href="https://github.com/adamteale/facelapse/blob/main/images/facelapse-demo.mp4">Watch the 17-second video with sound</a></strong> · <a href="https://raw.githubusercontent.com/adamteale/facelapse/main/images/facelapse-demo.mp4">Download MP4</a></p>

![Ten synthetic portraits of a fictional person from childhood to old age](images/lifetime-portraits.jpg)

*The demo uses AI-generated portraits of a fictional person. The face alignment and morphing are rendered by Facelapse itself.*

Everything happens on your Mac. No account, no uploads, no tracking.

- **Picks the photos for you.** Even spacing through time, faces towards the
  camera, eyes open, neighbours that look alike. Swap or leave out any photo.
- **Morphs, not just fades.** Eyes, nose, mouth and jaw move from one photo to the next.
- **Exports ready to share.** Square, Instagram portrait (4:5) and story or reel
  (9:16), with the date and age if you like.
- **Optional extras.** Straighten turned faces, and put every photo in the same light.

![The player: the timelapse, a strip of the photos in it, and controls for pace, photos and look](images/player.jpg)

*The app screenshots use Maya, a fictional drawn character. No family's private photos were used.*

## Install

You need macOS 14 or later and a Mac with Apple silicon.

| | macOS | Photos |
| --- | --- | --- |
| Last tested with a real library | 27.3 | 12.0 |
| Should work, but not tested | 14 to 27.2 | The version that comes with that macOS |
| Won't run | 13 and earlier, or any Intel Mac | |

Photos comes with macOS, and Facelapse reads its private database, so a newer macOS
than the one tested may need an update to Facelapse. If you use it on another version,
please [open an issue](https://github.com/adamteale/facelapse/issues) to say whether it works.

1. Download `Facelapse-<version>.zip` from the [latest release](https://github.com/adamteale/facelapse/releases/latest),
   unzip it and move Facelapse to Applications.
2. Try opening Facelapse. If macOS cannot verify the developer or says it cannot check
   the app for malware, and you're confident the download is genuine, go to
   **System Settings → Privacy & Security**, scroll to Security, then choose
   **Open Anyway**. Authenticate if prompted and confirm **Open**. This creates an
   exception for Facelapse only; leave Gatekeeper enabled. If macOS says the app
   is damaged or contains malware, don't override the warning. See Apple's
   [official guidance](https://support.apple.com/en-us/102445).
3. Allow access to Photos when asked.
4. If Facelapse says it can't read your library, turn it on in **System Settings →
   Privacy & Security → Full Disk Access** and reopen it. It finds people through
   the index Photos keeps on disk, which macOS protects separately.

The people you see are the ones you have named in Photos under **People & Pets**.
If nobody is there, name someone first.

## Use

Pick a person. Facelapse prepares their photos in the background, and you can
start watching before it finishes. If your originals are in iCloud, the first run
downloads what it needs and can take a while. The sidebar sets the pace, which
photos are used and how they look. **Export** saves the video to your Movies folder.

**Photos** shows everything it found, with the ones in the timelapse outlined.
Click a photo to leave it out or make it the one used for its month.

![The Photos screen: every photo by year, with the chosen ones outlined](images/photos.jpg)

### Same room

**Same room**, in the sidebar, takes the person out of every photo and sits them in one
place for the whole video: a living room, a library or a plain studio backdrop. The
background stays still and the light on them stays the same, so only they change. It
shows their head and shoulders, needs no extras, and is made on your Mac.

It leaves out photos where they can't be cut out cleanly, such as when someone covers
part of them, or when the sun is too harsh to even out, and picks others instead. The
face itself is never redrawn.

## Optional extras

Two features use open research models that are too big, or licensed too
differently, to ship with the app. Install
[uv](https://docs.astral.sh/uv/getting-started/installation/), then run one of these in Terminal:

```bash
/Applications/Facelapse.app/Contents/Resources/tools/setup.sh straighten
```

```bash
/Applications/Facelapse.app/Contents/Resources/tools/setup.sh relight
```

| Extra | What it does | Needs |
| --- | --- | --- |
| `straighten` | Turns faces that look away towards the camera | about 2.5 GB |
| `relight` | Gives every face the same light, to hide jumps between photos | about 6.5 GB, 16 GB of memory or more recommended, several seconds a photo |

**The relighting model is for non-commercial use only.** See [Licence](#licence).

They redraw faces with AI, so the result is an interpretation, not a record. Both can be switched off in the sidebar.

### Relighting

Photos taken years apart rarely share the same light, and the jumps show when they
play one after another. With the `relight` extra installed, click **Choose a light…** in
the sidebar to see your own photos in Window, Shade, Softbox and Golden light, next
to the originals, and pick the one you like. Shade is the gentlest and a good place to start.

![Choose a light: one photo without relighting and in each of the four lights](images/relight.jpg)

The photos you're looking at are relit first, and the rest follow in the
background. Each takes several seconds, so a long timelapse can take a while.
It suits some photos better than others, so compare before you commit to one.

## Privacy

- Facelapse only reads your Photos library. It never changes it.
- It works on a copy of the Photos index and keeps the face crops it makes in
  `~/Library/Application Support/Facelapse`. A big library makes a big copy,
  up to several GB.
- The app talks to Apple only to download your own originals from iCloud. The
  extras' setup script downloads models from GitHub, Google, PyPI and Hugging Face.
- To remove everything, delete the app and that folder.

## Limits

- It reads the Photos app's private database, which Apple can change in any
  macOS update. If a new macOS breaks it, please open an issue.
- It uses the library in `~/Pictures/Photos Library.photoslibrary`. Libraries
  kept elsewhere aren't supported yet.
- Black and white photos aren't relit.

## Build it yourself

With Xcode 27 or a matching Swift toolchain:

```bash
swift run facelapse-player
```

`scripts/build_app.sh` makes the app itself. [CONTRIBUTING.md](CONTRIBUTING.md)
covers tests, how the code is laid out and how releases are made.

## Licence

Facelapse is under the [MIT License](LICENSE). The extras are separate projects
with their own terms, and none of them is included here:

| Project | Used for | Licence |
| --- | --- | --- |
| [LivePortrait](https://github.com/KwaiVGI/LivePortrait) | Straightening | MIT |
| [InsightFace](https://github.com/deepinsight/insightface) models, used by LivePortrait | Finding faces | Non-commercial research use |
| [LBM relighting](https://github.com/gojasper/LBM) | Relighting | CC BY-NC 4.0, non-commercial |
| [Stable Diffusion XL](https://huggingface.co/stabilityai/stable-diffusion-xl-base-1.0) image encoder, used by LBM | Relighting | CreativeML Open RAIL++-M |
| [MediaPipe](https://github.com/google-ai-edge/mediapipe) | Face landmarks | Apache 2.0 |

Please only make videos of people who would be happy with it.

## Feedback & suggestions

I'd love to hear what you make with Facelapse, what works and what doesn't. Email
[facelapse@icloud.com](mailto:facelapse@icloud.com), or [open a GitHub issue](https://github.com/adamteale/facelapse/issues).
Please don't include private photos or unredacted logs.

## Buy me a beer 🍺

If Facelapse made you smile and you'd like to support the project, sats are always appreciated. Completely optional — the app is free and open source.

**Bitcoin Lightning:** `facelapse@blink.sv`
