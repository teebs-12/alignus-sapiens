# Alignus Sapiens

REAPER script: line up vocal doubles and backing vocals to a guide vocal, VocAlign-style, with few well-placed
stretch markers (in gaps, breaths and consonants; sung notes kept near normal speed).

You record a lead vocal and a double. Some words in the double come in a little early, others a little late,
and the two flam and smear. Alignus Sapiens listens to both, works out where every word of the double should
be, and moves it there with a small number of well-placed stretch markers. It does this for as many tracks as
you like at once.

## Use

1. Select the **guide**: the vocal track the others should follow.
2. Run **Alignus Sapiens**. The window shows the guide at the top. Under it, the **Line up** dropdown lists the
   other tracks with a tickbox each. The track directly under the guide comes first and is already ticked.
   Tick any others too: harmonies, octaves, a third double. Tracks with no audio are greyed out.
3. Click **Align**. Every audio item on every ticked track is lined up to the guide, over the whole take.
4. When the window says **Done**, press play and listen.

**Use selected track** makes the track currently selected in REAPER the guide.

For each take the window shows how far off it was and a small curve of how much it was moved along the take.

| Control | What it does |
| --- | --- |
| **Only the time selection** | Shown when there is a time selection. Off (the default): the whole take is aligned. On: only the part inside the time selection; the rest is left as it is. |
| **Reset to original** | Puts the takes back exactly as they were before Alignus Sapiens first changed them: their own stretch markers, stretch engine and marker crossfade. Works after closing the window or reopening the project too. |
| **Tightness** | How closely the dubs follow the guide. 100 % = as close as the settings allow, 50 % = halfway, 0 % = as recorded. Updates live while you drag. |
| **Hearing: aligned / original** | A/B. Whatever you hear when you close the window is what stays. |
| **Undo** | Steps back through what you did in the window. REAPER's own undo works too: each change is one undo point. |

### Settings

| Setting | What it does |
| --- | --- |
| **Max shift** | How far apart the dub and the guide may be at any point (default 200 ms). Takes effect on the next Align. |
| **Marker precision** | How far off a word start may stay before it is worth another marker (default 6 ms). Higher = fewer markers, looser timing. |
| **Max stretch** | The most a sung piece between two markers may be sped up or slowed down (default 25 %). Gaps and breaths may go further. |
| **Smoothing** | Evens out small wobbles in the measured timing before markers are placed. |
| **Smooth held notes** | How much sung notes are kept at their normal speed (default 70 %). Stretching a held vowel, or changing its speed at a marker inside it, is heard as a warble. Higher = smoother notes, word starts a little less tight. |
| **Put timing changes in consonants and breaths** | On by default. s, sh, f, t, k and breaths are noise, and stretching noise is hard to hear, so they take up as much of the timing change as they can and the vowels around them stay at normal speed. |
| **Stretch engine** | How REAPER stretches the aligned takes. Default: élastique Soloist Monophonic, made for a single voice. "Leave as it is" keeps each take's own setting. |
| **Marker crossfade** | How long REAPER crossfades at each stretch marker (default 20 ms; REAPER's own default of 2.5 ms can click). |

All settings except Max shift update the sound live after an Align.

## How it works

- **Listening.** Both takes are read at 22 kHz and turned into a picture of how they sound over time: the level
  in 20 frequency bands every 10 ms, how sharply the sound starts (word and note starts), and how noise-like it
  is (consonants and breaths).
- **Matching.** Dynamic time warping finds the timing path that bends the dub onto the guide, within the Max
  shift.
- **Placing markers.** Each stretch marker is a seam you might hear, so the script picks the set of markers with
  the lowest total cost: timing errors cost most at the guide's word starts, markers cost more the louder the
  dub is at that point, and stretching or changing speed inside a sung vowel costs more than doing it in a gap,
  a breath or a consonant. Markers never split an attack. Each marker is then moved to the quietest point
  nearby and onto a zero crossing.
- **Writing.** Only the dub takes' stretch markers, stretch engine and marker crossfade are changed. Items don't
  move. The original is stored on the take, which is what Reset to original and the A/B button use.

**Limits.** A stretch marker can only make audio faster or slower, so where a singer holds a note much longer
than the guide, the vowel has to be stretched. Smooth held notes trades timing against how much that happens.
Pitch is not touched.

## Install

Requires REAPER 6.20 or later and ReaImGui 0.10 or later.

**With [ReaPack](https://reapack.com)** (later updates arrive with Extensions → ReaPack → Synchronize packages):

1. **Extensions → ReaPack → Import repositories…**, paste
   `https://github.com/teebs-12/alignus-sapiens/raw/main/index.xml` and click OK.
2. **Extensions → ReaPack → Browse packages**: install **ReaImGui** (if you don't have it yet) and
   **Alignus Sapiens**, then click Apply. Restart REAPER if ReaImGui was new.
3. Run **"Script: AlignusSapiens.lua"** from the action list (type `alignus` in its filter). Give it a
   shortcut or a toolbar button if you like.

**By hand:** copy `AlignusSapiens.lua` and the `lib` folder to a folder in REAPER's `Scripts` folder (on macOS
`~/Library/Application Support/REAPER/Scripts/`, on Windows `%APPDATA%\REAPER\Scripts\`). On the Mac that runs
REAPER, `tools/install_local.sh` does this. Then **Actions → Show action list → New action… → Load ReaScript…**
and pick `AlignusSapiens.lua`.

## Releasing (for the maintainer)

Raise `@version` (and `@changelog`) in the header of `AlignusSapiens.lua` and add the version to
`CHANGELOG.md`, commit and push, then run `python3 -I tools/make_index.py` and commit and push `index.xml`.

## Tests

`tests/run.sh` runs the offline tests (plain Lua 5.4, no REAPER needed):

- `tests/run.lua`: the FFT, the timing-path maths and alignment of synthetic sung syllables with known timing.
- `tests/session_test.lua`: the whole script against a small fake REAPER, from picking tracks to Reset to
  original.

`tests/real_bench.lua` runs the marker planner on two real takes exported as 16-bit mono 22050 Hz WAV files
and reports what affects the sound: marker count, speed changes inside vowels and timing at word starts.

## Licence

MIT, see `LICENSE`.
