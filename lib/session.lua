-- Alignus Sapiens: everything that talks to REAPER.
--   * pick the guide and the dubs from the item selection
--   * read a take's audio (as it plays, mixed to mono) for the range being aligned
--   * keep each dub's original stretch markers and sound settings in the project (on the take itself), the first
--     time Alignus Sapiens changes it, so they can be heard again (A/B) or put back (Reset), even after the window
--     was closed or the project reopened
--   * write the new stretch markers
-- The only things this changes in the project are the dub takes' stretch markers, stretch engine and marker crossfade.

local FE = require("features")
local DTW = require("dtw")
local WP = require("warp")

local S = {}

-- The script was first called Realign Takes. These two internal names stay, so saved settings and the
-- originals stored on takes aligned before the rename keep working (Reset to original included).
S.EXT = "RealignTakes"

-- ---------------------------------------------------------------------------------------------------------------
-- Settings (saved between runs)

S.defaults = {
  tightness = 100,   -- %
  max_shift = 200,   -- ms: how far the dub may be from the guide
  tolerance = 6,     -- ms: timing error at word starts allowed before another marker is added
  max_stretch = 25,  -- %: fastest / slowest a sung piece may play (gaps may go further)
  smooth = 50,       -- ms: smoothing of the timing path
  held = 70,         -- %: how much held notes are kept at normal speed (0 = as v0.4, 100 = smoothest)
  consonants = 1,    -- 1: take timing changes up in consonants and breaths where possible
  engine = 2,        -- index into S.ENGINES
  fade = 20,         -- ms: stretch marker crossfade on the aligned takes
}

-- Stretch engines offered for the aligned takes, found by name (REAPER's mode numbers can change between versions).
S.ENGINES = {
  { label = "Leave as it is" },
  { label = "élastique Soloist: Monophonic (voice)", mode = "Soloist", sub = "^Monophonic$" },
  { label = "élastique Soloist: Speech", mode = "Soloist", sub = "^Speech$" },
  { label = "élastique Pro: Normal", mode = "Pro", sub = "^Normal$" },
  { label = "Rubber Band: Default", mode = "Rubber Band", sub = "^Default$" },
  { label = "Rubber Band: Smooth transients", mode = "Rubber Band", sub = "^Transients: Smooth$" },
}

-- I_PITCHMODE value for an engine entry, or nil for "leave as it is" / not available in this REAPER.
local engine_cache = {}
function S.engine_value(idx)
  local e = S.ENGINES[idx]
  if not e or not e.mode then return nil end
  if engine_cache[idx] ~= nil then return engine_cache[idx] or nil end
  -- élastique engines are "élastique <version> Pro" etc.; when REAPER lists several versions, the last (newest) wins.
  local want_elastique = e.mode ~= "Rubber Band"
  local val = false
  for m = 0, 64 do
    local ok, name = reaper.EnumPitchShiftModes(m)
    if ok and name and name:find(e.mode, 1, true) and (not want_elastique or name:find("lastique", 1, true)) then
      for sub = 0, 255 do
        local sname = reaper.EnumPitchShiftSubModes(m, sub)
        if not sname or sname == "" then break end
        if sname:match(e.sub) then
          val = (m << 16) | sub
          break
        end
      end
    end
  end
  engine_cache[idx] = val
  return val or nil
end

function S.load_settings()
  local t = {}
  for k, v in pairs(S.defaults) do
    local s = reaper.GetExtState(S.EXT, k)
    t[k] = tonumber(s) or v
  end
  return t
end

function S.save_settings(t)
  for k in pairs(S.defaults) do reaper.SetExtState(S.EXT, k, tostring(t[k]), true) end
end

local function warp_opts(set)
  local h = (set.held or S.defaults.held) / 100
  return {
    tolerance = set.tolerance / 1000 / FE.HOP,
    max_stretch = set.max_stretch / 100,
    smooth_frames = math.floor(set.smooth / 1000 / FE.HOP / 2 + 0.5),
    -- Smooth held notes: smaller speed changes at markers inside notes, a higher price on stretching a sung
    -- vowel, and less weight on the (unreliable) timing in the middle of notes. Tuned on real takes
    -- (tests/real_bench.lua): 70 % with consonants on beats 0.5 on timing and on vowel stretch; 85 % is smoother still
    -- but lets a syllable that really is held longer stay up to ~35 ms off.
    max_jump_held = 0.12 - 0.10 * h,
    stretch_cost = 100 * 300 ^ h,
    hold_weight = 0.5 - 0.45 * h,
    consonants = (set.consonants or 1) ~= 0,
  }
end

S.warp_opts = warp_opts

-- ---------------------------------------------------------------------------------------------------------------
-- Items

local function valid_item(it) return it and reaper.ValidatePtr(it, "MediaItem*") end
local function valid_take(tk) return tk and reaper.ValidatePtr(tk, "MediaItem_Take*") end

local function audio_take(item)
  local take = reaper.GetActiveTake(item)
  if take and not reaper.TakeIsMIDI(take) then return take end
end

function S.item_by_guid(guid)
  for i = 0, reaper.CountMediaItems(0) - 1 do
    local it = reaper.GetMediaItem(0, i)
    local _, g = reaper.GetSetMediaItemInfo_String(it, "GUID", "", false)
    if g == guid then return it end
  end
end

local function item_guid(it)
  local _, g = reaper.GetSetMediaItemInfo_String(it, "GUID", "", false)
  return g
end

local function track_number(tr) return math.floor(reaper.GetMediaTrackInfo_Value(tr, "IP_TRACKNUMBER")) end

function S.item_label(it)
  if not valid_item(it) then return "(item gone)" end
  local tr = reaper.GetMediaItem_Track(it)
  local _, tname = reaper.GetTrackName(tr)
  local n = track_number(tr)
  local track = (tname == "Track " .. n) and ("Track " .. n) or string.format("Track %d \"%s\"", n, tname)
  local take = reaper.GetActiveTake(it)
  local name = take and reaper.GetTakeName(take) or ""
  if name ~= "" then return track .. ": " .. name end
  return track
end

function S.item_span(it)
  local pos = reaper.GetMediaItemInfo_Value(it, "D_POSITION")
  return pos, pos + reaper.GetMediaItemInfo_Value(it, "D_LENGTH")
end

-- Tracks. The guide is a whole track (every unmuted audio item on it); each unmuted audio item on a dub track is
-- aligned to it separately.

function S.track_label(tr)
  if not tr or not reaper.ValidatePtr(tr, "MediaTrack*") then return "(track gone)" end
  local _, name = reaper.GetTrackName(tr)
  local n = track_number(tr)
  if name == "Track " .. n then return "Track " .. n end
  return string.format("Track %d \"%s\"", n, name)
end

function S.track_guid(tr) return reaper.GetTrackGUID(tr) end

function S.track_by_guid(guid)
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    if reaper.GetTrackGUID(tr) == guid then return tr end
  end
end

-- Unmuted items with an audio take, in time order.
function S.audio_items(tr)
  local out = {}
  for j = 0, reaper.CountTrackMediaItems(tr) - 1 do
    local it = reaper.GetTrackMediaItem(tr, j)
    if reaper.GetMediaItemInfo_Value(it, "B_MUTE") == 0 and audio_take(it) then out[#out + 1] = it end
  end
  table.sort(out, function(a, b)
    return reaper.GetMediaItemInfo_Value(a, "D_POSITION") < reaper.GetMediaItemInfo_Value(b, "D_POSITION")
  end)
  return out
end

-- The track directly under tr (for the last track, the one above it).
function S.track_below(tr)
  local n = track_number(tr)
  return reaper.GetTrack(0, n) or (n > 1 and reaper.GetTrack(0, n - 2)) or nil
end

-- Dropdown entries for the tracks to line up: the one under the guide first, then every other track in order.
function S.candidates(guide_tr)
  local out = {}
  local below = S.track_below(guide_tr)
  local function add(tr)
    out[#out + 1] = { tr = tr, guid = S.track_guid(tr), label = S.track_label(tr), audio = #S.audio_items(tr) > 0 }
  end
  if below then add(below) end
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    if tr ~= guide_tr and tr ~= below then add(tr) end
  end
  return out
end

-- The guide track from the selection: the first selected track, or else the highest track with a selected item.
function S.guide_from_selection()
  local tr = reaper.GetSelectedTrack(0, 0)
  if tr then return tr end
  local best, bn
  for i = 0, reaper.CountSelectedMediaItems(0) - 1 do
    local t = reaper.GetMediaItem_Track(reaper.GetSelectedMediaItem(0, i))
    local n = track_number(t)
    if not bn or n < bn then best, bn = t, n end
  end
  return best
end

-- Where the guide track has audio: from its first item's start to its last item's end.
function S.guide_span(guide_tr)
  local a, b
  for _, it in ipairs(S.audio_items(guide_tr)) do
    local p0, p1 = S.item_span(it)
    a = a and math.min(a, p0) or p0
    b = b and math.max(b, p1) or p1
  end
  return a, b
end

-- The project's time selection, or nil if there is none.
function S.time_selection()
  local ts0, ts1 = reaper.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
  if ts1 > ts0 then return ts0, ts1 end
end

-- The time range to align for one dub item: where it overlaps the guide track's audio; with only_ts, also within
-- the time selection.
function S.range_for(guide_tr, dub, only_ts)
  local g0, g1 = S.guide_span(guide_tr)
  local d0, d1 = S.item_span(dub)
  if not g0 then return d0, d0, false end
  local r0, r1 = math.max(g0, d0), math.min(g1, d1)
  local ts0, ts1 = S.time_selection()
  local used_ts = false
  if only_ts and ts0 and ts1 > r0 and ts0 < r1 then
    r0, r1 = math.max(r0, ts0), math.min(r1, ts1)
    used_ts = true
  elseif only_ts and ts0 then
    r1 = r0   -- outside the time selection: nothing to do
  end
  return r0, r1, used_ts
end

-- ---------------------------------------------------------------------------------------------------------------
-- Audio

-- Mono samples of a take as it plays, at the analysis rate, from project time t0 to t1.
function S.read_take(item, take, t0, t1)
  local acc = reaper.CreateTakeAudioAccessor(take)
  local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
  -- Take accessors count time from the item start; the start time REAPER reports covers either convention.
  local base = reaper.GetAudioAccessorStartTime(acc)
  local src = reaper.GetMediaItemTake_Source(take)
  local nch = math.max(1, math.min(2, reaper.GetMediaSourceNumChannels(src)))
  local sr = FE.SR
  local total = math.floor((t1 - t0) * sr + 0.5)
  local chunk = sr
  local buf = reaper.new_array(chunk * nch)
  local out = {}
  local done = 0
  while done < total do
    local n = math.min(chunk, total - done)
    local t = t0 + done / sr - item_pos + base
    buf.clear()
    reaper.GetAudioAccessorSamples(acc, sr, nch, t, n, buf)
    local v = buf.table(1, n * nch)
    if nch == 1 then
      for i = 1, n do out[done + i] = v[i] end
    else
      for i = 1, n do out[done + i] = (v[2 * i - 1] + v[2 * i]) * 0.5 end
    end
    done = done + n
  end
  reaper.DestroyAudioAccessor(acc)
  return out
end

-- Mono samples of the guide track from t0 to t1: each of its audio items where it plays, silence in between.
function S.read_guide(guide_tr, t0, t1)
  local sr = FE.SR
  local total = math.floor((t1 - t0) * sr + 0.5)
  local out = {}
  for i = 1, total do out[i] = 0 end
  for _, it in ipairs(S.audio_items(guide_tr)) do
    local p0, p1 = S.item_span(it)
    local a, b = math.max(t0, p0), math.min(t1, p1)
    if b > a then
      local part = S.read_take(it, audio_take(it), a, b)
      local off = math.floor((a - t0) * sr + 0.5)
      for i = 1, #part do
        local k = off + i
        if k <= total then out[k] = out[k] + part[i] end
      end
    end
  end
  return out
end

-- ---------------------------------------------------------------------------------------------------------------
-- Stretch markers

function S.get_markers(take)
  local out = {}
  for i = 0, reaper.GetTakeNumStretchMarkers(take) - 1 do
    local _, pos, srcpos = reaper.GetTakeStretchMarker(take, i)
    out[#out + 1] = { pos = pos, srcpos = srcpos, slope = reaper.GetTakeStretchMarkerSlope(take, i) }
  end
  return out
end

function S.set_markers(take, list)
  local n = reaper.GetTakeNumStretchMarkers(take)
  if n > 0 then reaper.DeleteTakeStretchMarkers(take, 0, n) end
  for _, m in ipairs(list) do
    local idx = reaper.SetTakeStretchMarker(take, -1, m.pos, m.srcpos)
    if m.slope and m.slope ~= 0 and idx >= 0 then reaper.SetTakeStretchMarkerSlope(take, idx, m.slope) end
  end
  reaper.UpdateItemInProject(reaper.GetMediaItemTake_Item(take))
end

-- Stretch markers for one dub result at a tightness (0..1).
function S.build_markers(r, set)
  local item, take = S.item_by_guid(r.item_guid), nil
  if item then take = reaper.GetMediaItemTakeByGUID(0, r.take_guid) end
  if not (valid_item(item) and valid_take(take)) then return nil end
  local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
  local rate = reaper.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE")
  local offs = reaper.GetMediaItemTakeInfo_Value(take, "D_STARTOFFS")
  local chosen = WP.markers(r.prep, set.tightness / 100, warp_opts(set))
  local list = {}
  local last_pos, last_src = -math.huge, -math.huge
  for k, m in ipairs(chosen) do
    local g_t = r.r0 + m.g * FE.HOP
    local s_t = r.r0 + m.s * FE.HOP
    if k > 1 and k < #chosen then
      -- Move the marker to the quietest point just before, on a zero crossing; shift where it plays by the same
      -- amount so the timing stays.
      local rel = s_t - (r.r0 - FE.LEAD)
      local back = m.cons and WP.REFINE_BACK_CONS or WP.REFINE_BACK
      local d = WP.refine_time(r.dub_samples, FE.SR, rel, back, WP.REFINE_FWD) - rel
      s_t, g_t = s_t + d, g_t + d
    end
    local pos = (g_t - item_pos) * rate
    local srcpos = offs + (s_t - item_pos) * rate
    if pos > last_pos + 1e-4 and srcpos > last_src + 1e-4 then
      list[#list + 1] = { pos = pos, srcpos = srcpos }
      last_pos, last_src = pos, srcpos
    end
  end
  return take, list, #chosen - 2
end

-- ---------------------------------------------------------------------------------------------------------------
-- Aligning

-- Originals: the take's stretch markers and sound settings from before Alignus Sapiens first changed it, kept in the
-- project as take extension data (saved with the project, and part of REAPER's undo like the markers themselves).
local ORIG_KEY = "P_EXT:RealignTakes_original"

local function fmt(v) return string.format("%.17g", v) end

function S.load_original(take)
  local ok, str = reaper.GetSetMediaItemTakeInfo_String(take, ORIG_KEY, "", false)
  if not ok or not str or str == "" then return nil end
  local parts = {}
  for p in (str .. ";"):gmatch("([^;]*);") do parts[#parts + 1] = p end
  if parts[1] ~= "v1" then return nil end
  local o = { sound = { pitchmode = tonumber(parts[2]), fade = tonumber(parts[3]) }, markers = {} }
  for i = 4, #parts do
    local a, b, c = parts[i]:match("^([^,]+),([^,]+),([^,]+)$")
    if a then o.markers[#o.markers + 1] = { pos = tonumber(a), srcpos = tonumber(b), slope = tonumber(c) } end
  end
  return o
end

-- Store the take's current state as its original, unless one is stored already.
function S.save_original(take)
  if S.load_original(take) then return end
  local snd = S.get_sound(take)
  local parts = { "v1", fmt(snd.pitchmode), fmt(snd.fade) }
  for _, m in ipairs(S.get_markers(take)) do parts[#parts + 1] = fmt(m.pos) .. "," .. fmt(m.srcpos) .. "," .. fmt(m.slope or 0) end
  reaper.GetSetMediaItemTakeInfo_String(take, ORIG_KEY, table.concat(parts, ";"), true)
end

function S.has_original(take) return S.load_original(take) ~= nil end

-- Put the original back. forget = true also removes the stored original (Reset: the take is as it was).
function S.restore_original(take, forget)
  local o = S.load_original(take)
  if not o then return false end
  S.set_markers(take, o.markers)
  S.set_sound(take, o.sound)
  if forget then reaper.GetSetMediaItemTakeInfo_String(take, ORIG_KEY, "", true) end
  return true
end

-- Reset every take in the list (items) that Alignus Sapiens has changed. Returns how many were reset.
function S.reset(items)
  local n = 0
  for _, it in ipairs(items) do
    if valid_item(it) then
      local take = audio_take(it)
      if take and S.restore_original(take, true) then n = n + 1 end
    end
  end
  return n
end

-- The take settings Alignus Sapiens may change: stretch engine and stretch marker crossfade.
function S.get_sound(take)
  return {
    pitchmode = reaper.GetMediaItemTakeInfo_Value(take, "I_PITCHMODE"),
    fade = reaper.GetMediaItemTakeInfo_Value(take, "F_STRETCHFADESIZE"),
  }
end

function S.set_sound(take, snd)
  reaper.SetMediaItemTakeInfo_Value(take, "I_PITCHMODE", snd.pitchmode)
  reaper.SetMediaItemTakeInfo_Value(take, "F_STRETCHFADESIZE", snd.fade)
end

-- The aligned take's sound: the chosen engine (or its own, for "leave as it is") and the chosen crossfade.
local function apply_sound(take, set)
  local orig = S.load_original(take)
  local pm = S.engine_value(set.engine) or (orig and orig.sound.pitchmode) or -1
  S.set_sound(take, { pitchmode = pm, fade = set.fade / 1000 })
end

-- Guide analysis is shared by every dub with the same range within one Align run.
local guide_cache = {}
function S.new_run() guide_cache = {} end

-- Analyse and align one dub to the guide. Clears the dub's stretch markers first (the analysis must hear the dub
-- as recorded). Returns a result table; on failure, result.status = "error" and the markers are put back.
function S.align_one(guide_tr, dub, set)
  local r = { item_guid = item_guid(dub), label = S.item_label(dub) }
  local take = audio_take(dub)
  local _, tg = reaper.GetSetMediaItemTakeInfo_String(take, "GUID", "", false)
  r.take_guid = tg

  local r0, r1, used_ts = S.range_for(guide_tr, dub, set.only_ts)
  r.r0, r.r1, r.used_ts = r0, r1, used_ts
  if r1 - r0 < 1 then
    r.status, r.skipped = "skipped", true
    r.message = set.only_ts and "not in the time selection (or less than a second of it)"
      or "overlaps the guide's audio by less than a second"
    return r
  end

  S.save_original(take)
  local good, err = pcall(function()
    S.set_markers(take, {})
    local nframes = math.floor((r1 - r0) / FE.HOP) + 1
    local key = S.track_guid(guide_tr) .. "|" .. r0 .. "|" .. r1
    local gf = guide_cache[key]
    if not gf then
      local gs = S.read_guide(guide_tr, r0 - FE.LEAD, r1 + FE.LEAD)
      gf = FE.analyse(gs, FE.SR, nframes)
      guide_cache[key] = gf
    end
    local ds = S.read_take(dub, take, r0 - FE.LEAD, r1 + FE.LEAD)
    local df = FE.analyse(ds, FE.SR, nframes)
    local W = math.max(2, math.floor(set.max_shift / 1000 / FE.HOP + 0.5))
    local J = DTW.align(gf, df, W, {})
    r.prep = WP.prepare(gf, df, J, warp_opts(set))
    r.dub_samples = ds
    -- A path that runs along the edge of the allowed shift for a while means the real offset may be bigger.
    local edge = 0
    for i = 1, #J do if math.abs(J[i] - (i - 1)) >= W - 1 then edge = edge + 1 end end
    r.hit_limit = edge > 0.02 * #J
  end)
  if not good then
    S.restore_original(take, false)
    r.status, r.message = "error", tostring(err)
    return r
  end
  r.status = "done"
  return r
end

-- Write markers for a result at the current settings. Returns the number of markers placed (excluding the ends).
function S.apply(r, set)
  if r.status ~= "done" then return 0 end
  local take, list, count = S.build_markers(r, set)
  if not take then
    r.status, r.message = "error", "the item is gone"
    return 0
  end
  S.set_markers(take, list)
  apply_sound(take, set)
  r.markers = count
  return count
end

-- Put the original markers back (hearing = "orig") or the aligned ones (hearing = "fixed").
function S.hear(r, which, set)
  if r.status ~= "done" then return end
  if which == "orig" then
    local take = reaper.GetMediaItemTakeByGUID(0, r.take_guid)
    if valid_take(take) then S.restore_original(take, false) end
  else
    S.apply(r, set)
  end
end

-- What is left to fix at this tightness, against the measured path (frames -> ms).
function S.report(r, set)
  local t = set.tightness / 100
  local was_avg, was_max = r.prep.was_avg * FE.HOP * 1000, r.prep.was_max * FE.HOP * 1000
  return was_avg, was_max, (1 - t) * was_avg
end

S.HOP = FE.HOP

return S
