# Alignus Sapiens: notes for working on this repo

A REAPER ReaScript (Lua 5.4, ReaImGui 0.10 window). It lines up vocal doubles to a guide vocal with take stretch
markers, VocAlign-style: features every 10 ms, DTW timing path, then a cost-based planner that writes few,
well-placed markers. Called Realign Takes up to 0.6.0.

## Layout
| Path | What it does |
| --- | --- |
| `AlignusSapiens.lua` | Entry point and the ImGui window. Its header (`@version`, `@changelog`, `@about`, `@provides`) feeds ReaPack. |
| `lib/fft.lua` | Pure Lua: complex FFT and real power spectrum. |
| `lib/features.lua` | Pure Lua: per-frame band levels, onset strength (`flux`), loudness (`energy`) and noise-likeness (`noise`, from spectral tilt: consonants and breaths). |
| `lib/dtw.lua` | Pure Lua: banded DTW, guide frame → dub frame. |
| `lib/warp.lua` | Pure Lua: path smoothing, onsets, candidate marker points, the marker planner (`plan`), `refine_time`. |
| `lib/session.lua` | Everything that calls REAPER: tracks, reading audio, writing markers, originals, settings. |
| `tests/run.sh` | Syntax check plus `tests/run.lua` (pure parts, synthetic sung syllables) and `tests/session_test.lua` (whole flow against a fake REAPER). Uses `lua5.4` from PATH, or `~/.local/bin/lua5.4`. |
| `tests/real_bench.lua` | Planner on two real takes (16-bit mono 22050 Hz WAVs, not in the repo): marker count, speed changes, vowel stretch, timing at word starts. Uses the same settings mapping as the window (`S.warp_opts`). |
| `tools/install_local.sh` | Copies the script into this Mac's `REAPER/Scripts/AlignusSapiens`. |
| `tools/make_index.py` | Writes the ReaPack `index.xml`. |
| `builds/` | Local snapshots of every version (not in git). Never delete them. |

## How the user works (keep it this way)
- Same window pattern as their Phase Align script: launched from the **guide** track; a dropdown of tracks to
  line up with the track directly **under** the guide ticked by default; any number of tracks can be ticked.
- **Nothing is aligned on launch.** Align works on the whole take; the time selection only with its checkbox.
- One window at a time: a newer window closes the older one (ExtState `RealignTakes/instance`).
- Sound quality matters more than the tightest timing. Their complaints so far were pops/blobs at markers and
  warble in held notes. Judge planner changes with `tests/real_bench.lua` (marker count, the `vowels:` line,
  speed jumps at sung markers), not only timing error.

## REAPER facts this relies on
- Internal names kept from Realign Takes on purpose: ExtState section `RealignTakes` (settings, instance token)
  and take key `P_EXT:RealignTakes_original` (the take's markers / engine / crossfade before the first Align).
  Renaming them breaks Reset to original on takes aligned earlier.
- Stretch marker maths: `pos = (guide_time - item_pos) * playrate`, `srcpos = startoffs + (dub_time - item_pos) * playrate`;
  the two end markers are identity mappings so audio outside the aligned range plays at normal speed.
- Stretch engines are found by name (`EnumPitchShiftModes` / `EnumPitchShiftSubModes`), not by number.
- Running the same .lua again from outside terminates the running window (`set_action_options(1|4)`).

## Checks before handing over a change
1. `tests/run.sh` must pass.
2. Check that every `reaper.*` and `ImGui.*` name exists:
   - REAPER: in `strings` of `/Applications/REAPER.app/Contents/MacOS/REAPER`;
   - ImGui: in `Scripts/ReaTeam Extensions/API/ReaImGui_Demo.lua`.
3. Snapshot the version in `builds/vX.Y.Z/`, then `tools/install_local.sh`; the user closes and reopens the
   window. The script is registered in the user's action list as "Custom: AlignusSapiens.lua".

## Release (only when the user asks to publish)
1. Raise `@version` and `@changelog` in `AlignusSapiens.lua`, add the version to `CHANGELOG.md`, commit, and push
   to `teebs-12/alignus-sapiens` (branch `main`).
2. Run `python3 -I tools/make_index.py`, then commit and push `index.xml`.
3. ReaPack URL: `https://github.com/teebs-12/alignus-sapiens/raw/main/index.xml`.

## Ideas not done yet
- Own pitch-synchronous render instead of REAPER's stretch engines (copy untouched audio where timing is fine,
  repeat/drop whole pitch periods elsewhere) as a "Render" mode.
- Stretch-marker slopes so speed glides between pieces.
- Pitch matching (maybe a separate tool; name idea: Australopitch).
