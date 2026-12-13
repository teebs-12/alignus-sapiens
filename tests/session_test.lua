-- Alignus Sapiens: end-to-end test of lib/session.lua against a small fake REAPER. Run from the AlignusSapiens folder:
--   lua5.4 tests/session_test.lua
-- The fake REAPER plays takes through their stretch markers the way REAPER does (straight lines between markers,
-- normal speed outside them), so the test can check where each dub syllable plays after Alignus Sapiens has
-- written its markers. Items start at different times and the dub has a start offset, to check that the take /
-- project time conversions are right.

package.path = "lib/?.lua;tests/?.lua;" .. package.path
local FE = require("features")
local SY = require("synth")

local failures = 0
local function check(cond, what)
  print((cond and "  ok    " or "  FAIL  ") .. what)
  if not cond then failures = failures + 1 end
end

-- ---------------------------------------------------------------------------------------------------------------
-- Fake project

local P = { items = {}, tracks = {}, selected = {}, seltrack = nil, ts = { 0, 0 }, ext = {}, state = 0 }

local function track(no, name)
  local tr = P.tracks[no]
  if not tr then
    tr = { no = no, name = name or ("Track " .. no), items = {}, guid = "{track-" .. no .. "}" }
    P.tracks[no] = tr
  end
  return tr
end

local function new_item(track_no, pos, len, src_samples, offs, name, guid)
  local tr = track(track_no)
  local src = { samples = src_samples, sr = FE.SR, nch = 1 }
  local take = { src = src, offs = offs or 0, rate = 1, markers = {}, name = name, guid = "{take-" .. guid .. "}",
    pitchmode = -1, fade = 0.0025 }
  local it = { track = tr, pos = pos, len = len, take = take, guid = "{item-" .. guid .. "}" }
  take.item = it
  P.items[#P.items + 1] = it
  tr.items[#tr.items + 1] = it
  return it
end

-- Source position played at take position `pos` (item time * rate), through the stretch markers.
local function src_at(take, pos)
  local m = take.markers
  if #m == 0 then return take.offs + pos end
  if pos <= m[1].pos then return m[1].srcpos + (pos - m[1].pos) end
  for k = 1, #m - 1 do
    local a, b = m[k], m[k + 1]
    if pos <= b.pos then return a.srcpos + (pos - a.pos) * (b.srcpos - a.srcpos) / (b.pos - a.pos) end
  end
  return m[#m].srcpos + (pos - m[#m].pos)
end

-- Inverse: take position where source position `sp` plays.
local function pos_of(take, sp)
  local lo, hi = -10, 1000
  for _ = 1, 80 do
    local mid = (lo + hi) / 2
    if src_at(take, mid) < sp then lo = mid else hi = mid end
  end
  return (lo + hi) / 2
end

local function sample(src, t)
  local x = t * src.sr
  local i = math.floor(x)
  local f = x - i
  local a, b = src.samples[i + 1] or 0, src.samples[i + 2] or 0
  return a + f * (b - a)
end

local array_mt = {}
array_mt.__index = function(self, k)
  if k == "clear" then return function() for i = 1, self._n do self._v[i] = 0 end end end
  if k == "table" then
    return function(off, size)
      off, size = off or 1, size or self._n
      local t = {}
      for i = 1, size do t[i] = self._v[off + i - 1] end
      return t
    end
  end
  return self._v[k]
end
array_mt.__newindex = function(self, k, v) self._v[k] = v end

local function sort_markers(take) table.sort(take.markers, function(a, b) return a.pos < b.pos end) end

reaper = {
  GetExtState = function(sec, k) return P.ext[sec .. "/" .. k] or "" end,
  SetExtState = function(sec, k, v) P.ext[sec .. "/" .. k] = v end,
  ValidatePtr = function(p) return p ~= nil end,
  GetActiveTake = function(it) return it.take end,
  TakeIsMIDI = function() return false end,
  CountMediaItems = function() return #P.items end,
  GetMediaItem = function(_, i) return P.items[i + 1] end,
  CountSelectedMediaItems = function() return #P.selected end,
  GetSelectedMediaItem = function(_, i) return P.selected[i + 1] end,
  GetSetMediaItemInfo_String = function(it, key) assert(key == "GUID") return true, it.guid end,
  GetSetMediaItemTakeInfo_String = function(tk, key, val, set)
    if key == "GUID" then return true, tk.guid end
    local ext = key:match("^P_EXT:(.+)$")
    assert(ext, "take string " .. key)
    tk.ext = tk.ext or {}
    if set then
      tk.ext[ext] = (val ~= "") and val or nil
      return true, val
    end
    return tk.ext[ext] ~= nil, tk.ext[ext] or ""
  end,
  CountTracks = function() return #P.tracks end,
  GetTrack = function(_, i) return P.tracks[i + 1] end,
  GetTrackGUID = function(tr) return tr.guid end,
  GetSelectedTrack = function(_, i) if i == 0 then return P.seltrack end end,
  CountTrackMediaItems = function(tr) return #tr.items end,
  GetTrackMediaItem = function(tr, j) return tr.items[j + 1] end,
  GetMediaItemInfo_Value = function(it, key)
    if key == "B_MUTE" then return it.mute and 1 or 0 end
    if key == "D_POSITION" then return it.pos end
    if key == "D_LENGTH" then return it.len end
    error("item value " .. key)
  end,
  GetMediaItemTakeInfo_Value = function(tk, key)
    if key == "D_PLAYRATE" then return tk.rate end
    if key == "D_STARTOFFS" then return tk.offs end
    if key == "I_PITCHMODE" then return tk.pitchmode end
    if key == "F_STRETCHFADESIZE" then return tk.fade end
    error("take value " .. key)
  end,
  SetMediaItemTakeInfo_Value = function(tk, key, v)
    if key == "I_PITCHMODE" then tk.pitchmode = v
    elseif key == "F_STRETCHFADESIZE" then tk.fade = v
    else error("set take value " .. key) end
    return true
  end,
  -- REAPER 7.61's list (abridged).
  EnumPitchShiftModes = function(m)
    local names = { [0] = "SoundTouch", [2] = "Simple windowed (fast)", [9] = "élastique 3.3.3 Pro",
      [10] = "élastique 3.3.3 Efficient", [11] = "élastique 3.3.3 Soloist", [13] = "Rubber Band Library" }
    if names[m] then return true, names[m] end
    return false, ""
  end,
  EnumPitchShiftSubModes = function(m, i)
    local subs = { [9] = { "Normal", "Preserve Formants (Lowest Pitches)" },
      [11] = { "Monophonic", "Monophonic [Mid/Side]", "Speech" },
      [13] = { "Default", "Preserve Formants" } }
    local t = subs[m]
    return t and t[i + 1] or nil
  end,
  GetMediaItem_Track = function(it) return it.track end,
  GetMediaTrackInfo_Value = function(tr, key) assert(key == "IP_TRACKNUMBER") return tr.no end,
  GetTrackName = function(tr) return true, tr.name end,
  GetTakeName = function(tk) return tk.name end,
  GetSet_LoopTimeRange2 = function() return P.ts[1], P.ts[2] end,
  GetMediaItemTake_Source = function(tk) return tk.src end,
  GetMediaSourceNumChannels = function(src) return src.nch end,
  GetMediaItemTake_Item = function(tk) return tk.item end,
  GetMediaItemTakeByGUID = function(_, g)
    for _, it in ipairs(P.items) do if it.take.guid == g then return it.take end end
  end,
  UpdateItemInProject = function() end,
  GetProjectStateChangeCount = function() return P.state end,
  new_array = function(n)
    local a = setmetatable({ _n = n, _v = {} }, array_mt)
    for i = 1, n do a._v[i] = 0 end
    return a
  end,
  -- Take accessor: time 0 = item start; plays through the stretch markers.
  CreateTakeAudioAccessor = function(tk) return { take = tk } end,
  GetAudioAccessorStartTime = function() return 0 end,
  DestroyAudioAccessor = function() end,
  GetAudioAccessorSamples = function(acc, sr, nch, t, n, buf)
    local tk = acc.take
    assert(sr == tk.src.sr, "fake source only plays at its own rate")
    for i = 0, n - 1 do
      local tau = t + i / sr
      local v = 0
      if tau >= 0 and tau < tk.item.len then v = sample(tk.src, src_at(tk, tau * tk.rate)) end
      for c = 1, nch do buf[i * nch + c] = v end
    end
    return 1
  end,
  GetTakeNumStretchMarkers = function(tk) return #tk.markers end,
  GetTakeStretchMarker = function(tk, i) local m = tk.markers[i + 1] return i, m.pos, m.srcpos end,
  GetTakeStretchMarkerSlope = function(tk, i) return tk.markers[i + 1].slope or 0 end,
  SetTakeStretchMarkerSlope = function(tk, i, s) tk.markers[i + 1].slope = s return true end,
  DeleteTakeStretchMarkers = function(tk, idx, cnt)
    for _ = 1, cnt or 1 do table.remove(tk.markers, idx + 1) end
    P.state = P.state + 1
    return cnt
  end,
  SetTakeStretchMarker = function(tk, idx, pos, srcpos)
    assert(idx == -1)
    tk.markers[#tk.markers + 1] = { pos = pos, srcpos = srcpos or (src_at(tk, pos)) }
    sort_markers(tk)
    P.state = P.state + 1
    for k, m in ipairs(tk.markers) do if m.pos == pos then return k - 1 end end
    return -1
  end,
}

local S = require("session")

-- ---------------------------------------------------------------------------------------------------------------
-- Scenario: the guide on track 1, split into two items (10.0 s to the middle, then on to the end);
-- dub item at 9.5 s on track 2 with a 0.3 s start offset; track 3 is a bus with no items; track 4 has a second dub,
-- the same performance 40 ms later, starting at 10.0 s.
-- Dub syllable k is meant to play at project time 10 + D[k] (track 4: 10.04 + D[k]); the guide's at 10 + G[k].

local function scenario(sd, nsyl)
  P.items, P.tracks, P.selected, P.seltrack, P.ts = {}, {}, {}, nil, { 0, 0 }
  SY.reseed(sd)
  local guide, dub, G, D, len = SY.make_pair(nsyl)
  local dsrc = {}
  local pad = math.floor(0.8 * FE.SR + 0.5)
  for i = 1, pad do dsrc[i] = 0 end
  for i = 1, #dub do dsrc[pad + i] = dub[i] end
  local d2src = {}
  local pad2 = math.floor(0.04 * FE.SR + 0.5)
  for i = 1, pad2 do d2src[i] = 0 end
  for i = 1, #dub do d2src[pad2 + i] = dub[i] end
  track(1, "lead"); track(2, "double"); track(3, "bus"); track(4, "double 2")
  local half = math.floor(len / 2 * 100) / 100
  local gi = new_item(1, 10.0, half, guide, 0, "lead", "g")
  new_item(1, 10.0 + half, len - half, guide, half, "lead", "g2")
  local di = new_item(2, 9.5, len + 0.5, dsrc, 0.3, "double", "d")
  local d2 = new_item(4, 10.0, len + 0.04, d2src, 0, "double 2", "d2")
  -- Some old stretch markers on the dub, to check they are kept for A/B and replaced on Align.
  di.take.markers = { { pos = 1.0, srcpos = 1.3 }, { pos = 2.0, srcpos = 2.25 } }
  P.selected = { di, gi }
  return track(1), di, G, D, len, d2
end

-- Where (project time) the dub audio that played at project time t (before aligning) plays now.
local function plays_at_item(it, t)
  local tk = it.take
  local sp = tk.offs + (t - it.pos) * tk.rate
  return it.pos + pos_of(tk, sp) / tk.rate
end
-- Track 2's dub: syllable k was at 10 + D[k] (here D is the time within the dub performance).
local function plays_at(di, d) return plays_at_item(di, 10 + d) end

print("picking tracks")
do
  local gtr, di, _, _, len = scenario(3, 6)
  check(S.guide_from_selection() == gtr, "with no track selected, the guide is the highest track with a selected item")
  P.seltrack = track(2)
  check(S.guide_from_selection() == track(2), "a selected track is the guide")
  P.seltrack = gtr
  check(S.track_below(gtr) == track(2), "the track under the guide is offered first")
  check(S.track_below(track(4)) == track(3), "under the last track, the one above is offered")
  local c = S.candidates(gtr)
  check(#c == 3 and c[1].tr == track(2) and c[2].tr == track(3) and not c[2].audio and c[3].tr == track(4),
    "the dropdown lists the other tracks, the one under the guide first, a track without audio marked")
  local g0, g1 = S.guide_span(gtr)
  check(math.abs(g0 - 10.0) < 1e-9 and math.abs(g1 - (10.0 + len)) < 1e-9, "the guide spans all its items")
  local r0, r1, ts = S.range_for(gtr, di)
  check(math.abs(r0 - 10.0) < 1e-9 and math.abs(r1 - (10.0 + len)) < 1e-9 and not ts,
    "the range is where the guide's audio and the dub overlap")
  P.ts = { 10.5, 11.5 }
  r0, r1, ts = S.range_for(gtr, di, false)
  check(math.abs(r1 - (10.0 + len)) < 1e-9 and not ts, "a time selection is ignored unless asked for")
  r0, r1, ts = S.range_for(gtr, di, true)
  check(r0 == 10.5 and r1 == 11.5 and ts, "a time selection narrows the range when asked")
  P.ts = { 30, 31 }
  r0, r1 = S.range_for(gtr, di, true)
  check(r1 <= r0, "with the time selection elsewhere, there is nothing to align")
  P.ts = { 0, 0 }
  local d2 = track(4).items[1]
  d2.mute = true
  check(#S.audio_items(track(4)) == 0, "muted items are left alone")
  d2.mute = nil
end

print("reading a take")
do
  local gtr, _, _, _, len = scenario(3, 6)
  local gi = gtr.items[1]
  -- The guide is two items; reading across the join must give the recording without a gap or a doubled bit.
  local whole = S.read_guide(gtr, 10.0, 10.0 + len)
  local same_g = true
  for i = 1, #whole, 7 do
    if math.abs(whole[i] - (gi.take.src.samples[i] or 0)) > 1e-6 then same_g = false end
  end
  check(same_g, "reads the guide track across its two items as one recording")
  local s = S.read_take(gi, gi.take, 10.5, 10.6)
  local want = math.floor(0.1 * FE.SR + 0.5)
  local same = #s == want
  for i = 1, #s do
    if math.abs(s[i] - (gi.take.src.samples[math.floor(0.5 * FE.SR) + i] or 0)) > 1e-6 then same = false end
  end
  check(same, "reads the right samples for a project time range")
end

local function align_case(sd, nsyl)
  local gi, di, G, D, _, d2 = scenario(sd, nsyl)
  local set = {}
  for k, v in pairs(S.defaults) do set[k] = v end
  local before = { table.unpack(di.take.markers) }
  local r = S.align_one(gi, di, set)
  check(r.status == "done", "aligns: " .. tostring(r.message or "ok"))
  if r.status ~= "done" then return end
  local placed = S.apply(r, set)
  check(di.take.pitchmode == ((11 << 16) | 0) and math.abs(di.take.fade - 0.020) < 1e-9,
    "the aligned take plays with élastique Soloist (Monophonic) and a 20 ms marker crossfade")
  local errs, was = {}, {}
  for k = 1, #G do
    errs[k] = math.abs(plays_at(di, D[k]) - (10 + G[k])) * 1000
    was[k] = math.abs(D[k] - G[k]) * 1000
  end
  local function avg_max(t)
    local s, m = 0, 0
    for _, v in ipairs(t) do s, m = s + v, math.max(m, v) end
    return s / #t, m
  end
  local wa, wm = avg_max(was)
  local ea, em = avg_max(errs)
  print(string.format("        %d syllables: off by %.0f ms avg (max %.0f) before, %.1f ms avg (max %.1f) after, %d markers",
    #G, wa, wm, ea, em, placed))
  check(ea < 10 and em < 30, "after the markers, the dub syllables play with the guide's")

  -- A second dub track, aligned to the same guide in the same run.
  local r2 = S.align_one(gi, d2, set)
  S.apply(r2, set)
  local e2 = {}
  for k = 1, #G do e2[k] = math.abs(plays_at_item(d2, 10.04 + D[k]) - (10 + G[k])) * 1000 end
  local a2, m2 = avg_max(e2)
  print(string.format("        second dub track: %.1f ms avg (max %.1f) after", a2, m2))
  check(r2.status == "done" and a2 < 10 and m2 < 40, "a second dub track lines up to the same guide")

  -- Ends: outside the aligned range the dub must play exactly as recorded.
  local m = di.take.markers
  local first, last = m[1], m[#m]
  check(math.abs(first.srcpos - (0.3 + first.pos)) < 1e-9 and math.abs(last.srcpos - (0.3 + last.pos)) < 1e-9,
    "the first and last markers leave the rest of the take untouched")

  -- Markers rise in both position and source position.
  local rising = true
  for k = 2, #m do if not (m[k].pos > m[k - 1].pos and m[k].srcpos > m[k - 1].srcpos) then rising = false end end
  check(rising, "markers never run backwards")

  -- A/B: original back, then aligned again.
  S.hear(r, "orig", set)
  local same = #di.take.markers == #before
  for k = 1, #before do
    if not (di.take.markers[k] and di.take.markers[k].pos == before[k].pos and di.take.markers[k].srcpos == before[k].srcpos) then same = false end
  end
  check(same, "Original puts the dub's old stretch markers back")
  check(di.take.pitchmode == -1 and di.take.fade == 0.0025, "Original puts the take's own engine and crossfade back")
  S.hear(r, "fixed", set)
  check(#di.take.markers == placed + 2, "Aligned puts the new markers back")

  -- Tightness 0: as recorded (only the two end markers, no change).
  set.tightness = 0
  S.apply(r, set)
  local e0 = 0
  for k = 1, #G do e0 = math.max(e0, math.abs(plays_at(di, D[k]) - (10 + D[k])) * 1000) end
  check(e0 < 0.5, string.format("tightness 0 %% plays the dub as recorded (moved up to %.2f ms)", e0))
  set.tightness = 50
  S.apply(r, set)
  local half = {}
  for k = 1, #G do half[k] = math.abs(plays_at(di, D[k]) - (10 + (G[k] + D[k]) / 2)) * 1000 end
  local ha = avg_max(half)
  check(ha < 10, string.format("tightness 50 %% lands about halfway (%.1f ms avg from halfway)", ha))
end

print("aligning through REAPER's stretch markers (fake REAPER)")
align_case(11, 24)
align_case(2024, 40)

print("time selection")
do
  local gi, di, G, D = scenario(7, 30)
  P.ts = { 13.0, 19.0 }
  local set = {}
  for k, v in pairs(S.defaults) do set[k] = v end
  set.only_ts = true
  local r = S.align_one(gi, di, set)
  S.apply(r, set)
  local inside, outside, n_in = 0, 0, 0
  for k = 1, #G do
    local g = 10 + G[k]
    local at = plays_at(di, D[k])
    if g > 13.2 and g < 18.8 then
      inside = math.max(inside, math.abs(at - g) * 1000)
      n_in = n_in + 1
    elseif g < 12.9 or g > 19.1 then
      outside = math.max(outside, math.abs(at - (10 + D[k])) * 1000)
    end
  end
  check(n_in > 5 and inside < 40, string.format("inside the time selection, syllables line up (worst %.1f ms)", inside))
  check(outside < 0.5, string.format("outside it, nothing moves (moved up to %.2f ms)", outside))
end

print("reset to original")
do
  local gi, di = scenario(11, 12)
  local before = {}
  for k, m in ipairs(di.take.markers) do before[k] = { pos = m.pos, srcpos = m.srcpos } end
  local set = {}
  for k, v in pairs(S.defaults) do set[k] = v end
  local r = S.align_one(gi, di, set)
  S.apply(r, set)
  check(#di.take.markers ~= #before and di.take.pitchmode ~= -1, "aligned: markers and engine changed")
  -- Align again (as a second window or a re-run would): the stored original must still be the first one.
  local r2 = S.align_one(gi, di, set)
  S.apply(r2, set)
  -- A fresh window knows nothing about earlier runs; Reset must still work from what is stored on the take.
  package.loaded["session"] = nil
  local S2 = require("session")
  check(S2.has_original(di.take), "the original is stored on the take, for any later window")
  local n = S2.reset({ di, gi })
  local same = #di.take.markers == #before
  for k = 1, #before do
    if not (di.take.markers[k] and math.abs(di.take.markers[k].pos - before[k].pos) < 1e-12
        and math.abs(di.take.markers[k].srcpos - before[k].srcpos) < 1e-12) then same = false end
  end
  check(n == 1 and same and di.take.pitchmode == -1 and di.take.fade == 0.0025,
    "Reset puts the take back exactly as it was before the first Align (markers, engine, crossfade)")
  check(not S2.has_original(di.take), "after Reset, the take is treated as never touched")
  check(S2.reset({ di, gi }) == 0, "Reset on untouched takes changes nothing")
end

print(failures == 0 and "\nall passed" or ("\n" .. failures .. " FAILED"))
os.exit(failures == 0 and 0 or 1)
