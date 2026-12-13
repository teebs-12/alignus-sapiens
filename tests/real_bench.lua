-- Alignus Sapiens: run the planner on real takes and report what affects sound quality. Run from AlignusSapiens/:
--   lua5.4 tests/real_bench.lua guide.wav guide_item_pos dub.wav dub_item_pos [key=value settings...]
-- The WAVs must be 16-bit mono at 22050 Hz (e.g. afconvert -f WAVE -d LEI16@22050 -c 1 in.wav out.wav) and start
-- where the item starts (no take start offset). Settings use the session.lua names (tolerance=12, smooth=80, ...).

package.path = "lib/?.lua;tests/?.lua;" .. package.path
local FE = require("features")
local DTW = require("dtw")
local WP = require("warp")

local function read_wav(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("a")
  f:close()
  assert(data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WAVE", "not a WAV file")
  local p = 13
  local fmt_ok
  while p < #data do
    local id = data:sub(p, p + 3)
    local size = string.unpack("<I4", data, p + 4)
    if id == "fmt " then
      local audio, ch, sr, _, _, bits = string.unpack("<I2I2I4I4I2I2", data, p + 8)
      assert(audio == 1 and ch == 1 and sr == FE.SR and bits == 16, "need 16-bit mono 22050 Hz PCM")
      fmt_ok = true
    elseif id == "data" then
      assert(fmt_ok, "data before fmt")
      local out = {}
      local n = size // 2
      for i = 0, n - 1 do out[i + 1] = string.unpack("<i2", data, p + 8 + 2 * i) / 32768 end
      return out
    end
    p = p + 8 + size + (size % 2)
  end
  error("no data chunk")
end

local gpath, gpos, dpath, dpos = arg[1], tonumber(arg[2]), arg[3], tonumber(arg[4])
assert(gpath and gpos and dpath and dpos, "usage: guide.wav guide_pos dub.wav dub_pos [key=value ...]")

local S_defaults = {
  tightness = 100, max_shift = 200, tolerance = 5, max_stretch = 35, smooth = 30,
}
-- Use the current defaults from session.lua when it can be loaded without REAPER.
do
  reaper = setmetatable({}, { __index = function() return function() end end })
  local ok, S = pcall(require, "session")
  if ok and S.defaults then for k, v in pairs(S.defaults) do S_defaults[k] = v end end
  reaper = nil
end
local set = {}
for k, v in pairs(S_defaults) do set[k] = v end
for i = 5, #arg do
  local k, v = arg[i]:match("^([%w_]+)=(.+)$")
  if k then set[k] = tonumber(v) or v end
end

local guide = read_wav(gpath)
local dub = read_wav(dpath)
local glen, dlen = set.glen or #guide / FE.SR, set.dlen or #dub / FE.SR
set.glen, set.dlen = nil, nil
local r0 = math.max(gpos, dpos)
local r1 = math.min(gpos + glen, dpos + dlen)

local function slice(buf, item_pos, t0, t1)
  local out = {}
  local i0 = math.floor((t0 - item_pos) * FE.SR + 0.5)
  local n = math.floor((t1 - t0) * FE.SR + 0.5)
  for i = 1, n do out[i] = buf[i0 + i] or 0 end
  return out
end

local t0 = os.clock()
local nframes = math.floor((r1 - r0) / FE.HOP) + 1
local gs = slice(guide, gpos, r0 - FE.LEAD, r1 + FE.LEAD)
local ds = slice(dub, dpos, r0 - FE.LEAD, r1 + FE.LEAD)
local gf = FE.analyse(gs, FE.SR, nframes)
local df = FE.analyse(ds, FE.SR, nframes)
local W = math.floor(set.max_shift / 1000 / FE.HOP + 0.5)
local J = DTW.align(gf, df, W, {})
local t1 = os.clock()

-- The same options the window uses (session.warp_opts); any other key=value on the command line overrides them.
local opts
do
  reaper = setmetatable({}, { __index = function() return function() end end })
  local ok, S = pcall(require, "session")
  reaper = nil
  if ok and S.warp_opts then
    opts = S.warp_opts(set)
  else
    opts = {
      tolerance = set.tolerance / 1000 / FE.HOP,
      max_stretch = set.max_stretch / 100,
      smooth_frames = math.floor(set.smooth / 1000 / FE.HOP / 2 + 0.5),
    }
  end
end
local own = { tolerance = 1, max_stretch = 1, smooth = 1, held = 1, consonants = 1, tightness = 1, max_shift = 1,
  engine = 1, fade = 1, win0 = 1, win1 = 1, regions = 1 }
for k, v in pairs(set) do if not own[k] then opts[k] = v end end
local prep = WP.prepare(gf, df, J, opts)
local markers = WP.markers(prep, set.tightness / 100, opts)
local t2 = os.clock()

-- Refine like session.build_markers does, then measure the segments.
local pts = {}
for k, m in ipairs(markers) do
  local g, s = m.g * FE.HOP, m.s * FE.HOP
  if k > 1 and k < #markers then
    local rel = s + FE.LEAD
    local back = m.cons and WP.REFINE_BACK_CONS or WP.REFINE_BACK
    local d = WP.refine_time(ds, FE.SR, rel, back, WP.REFINE_FWD) - rel
    g, s = g + d, s + d
  end
  pts[#pts + 1] = { g = g, s = s }
end
local rates, lens = {}, {}
for k = 2, #pts do
  local dg = pts[k].g - pts[k - 1].g
  rates[#rates + 1] = (pts[k].s - pts[k - 1].s) / dg
  lens[#lens + 1] = dg
end
local rmin, rmax, minlen = math.huge, -math.huge, math.huge
for k, r in ipairs(rates) do
  rmin, rmax = math.min(rmin, r), math.max(rmax, r)
  minlen = math.min(minlen, lens[k])
end
local jumps10, jumps20, maxjump = 0, 0, 0
for k = 2, #rates do
  local j = math.abs(rates[k] - rates[k - 1])
  if j > 0.10 then jumps10 = jumps10 + 1 end
  if j > 0.20 then jumps20 = jumps20 + 1 end
  maxjump = math.max(maxjump, j)
end
-- Speed jumps at markers where the dub is sung (where they can be heard).
local loud_j10, loud_max, loud_markers = 0, 0, 0
for k = 2, #pts - 1 do
  local e = df.energy[math.floor(pts[k].s / FE.HOP + 0.5) + 1] or 0
  if e > 0.55 then
    loud_markers = loud_markers + 1
    local j = math.abs(rates[k] - rates[k - 1])
    if j > 0.10 then loud_j10 = loud_j10 + 1 end
    loud_max = math.max(loud_max, j)
  end
end
local short = 0
for _, l in ipairs(lens) do if l < 0.1 then short = short + 1 end end
-- Wobble: how much the speed differs from 1 where the dub is sung, and how much it changes at sung markers.
local sung_t, dev2, jsum = 0, 0, 0
for k = 2, #pts do
  local a, b = pts[k - 1], pts[k]
  local f0, f1 = math.floor(a.s / FE.HOP) + 1, math.floor(b.s / FE.HOP)
  local cnt, tot = 0, 0
  for f = f0, f1 do
    tot = tot + 1
    if (df.energy[f] or 0) > 0.55 then cnt = cnt + 1 end
  end
  local u = tot > 0 and cnt / tot or 0
  local dur = b.g - a.g
  sung_t = sung_t + u * dur
  dev2 = dev2 + u * dur * (rates[k - 1] - 1) ^ 2
end
for k = 2, #pts - 1 do
  local e = df.energy[math.floor(pts[k].s / FE.HOP + 0.5) + 1] or 0
  if e > 0.55 then jsum = jsum + math.abs(rates[k] - rates[k - 1]) end
end

-- How well the markers follow the measured timing (lightly smoothed path), where the guide is sounding.
local truth = WP.smooth(J, 2)
local function at(g)
  for k = 2, #pts do
    if g <= pts[k].g then
      local a, b = pts[k - 1], pts[k]
      return a.s + (g - a.g) * (b.s - a.s) / (b.g - a.g)
    end
  end
  return g
end
local errs = {}
for i = 1, #truth do
  if gf.energy[i] > 0.4 then
    local g = (i - 1) * FE.HOP
    errs[#errs + 1] = math.abs(at(g) - truth[i] * FE.HOP) * 1000
  end
end
table.sort(errs)
local sum = 0
for _, e in ipairs(errs) do sum = sum + e end

print(string.format("range %.1f s to %.1f s (%.0f s). analysis+DTW %.1f s, markers %.2f s", r0, r1, r1 - r0, t1 - t0, t2 - t1))
local parts = {}
for k, v in pairs(set) do parts[#parts + 1] = k .. "=" .. tostring(v) end
table.sort(parts)
print("settings: " .. table.concat(parts, " "))
print(string.format("dub was off by %.1f ms avg, %.0f ms max (measured path)", prep.was_avg * 10, prep.was_max * 10))
print(string.format("markers: %d (%.2f per second)", #pts - 2, (#pts - 2) / (r1 - r0)))
print(string.format("segments: shortest %.0f ms, %d shorter than 100 ms", minlen * 1000, short))
print(string.format("speed: %.3f .. %.3f; neighbour jumps >10%%: %d, >20%%: %d, biggest %.0f%%", rmin, rmax, jumps10,
  jumps20, maxjump * 100))
print(string.format("markers in sung parts: %d; their speed jumps >10%%: %d, biggest %.0f%%", loud_markers, loud_j10,
  loud_max * 100))
print(string.format("wobble: sung stretch RMS %.1f%%, speed change at sung markers %.1f%% per sung second",
  math.sqrt(dev2 / sung_t) * 100, jsum / sung_t * 100))
-- Vowels only (sung and not noise-like): how much of that time plays untouched, and where the timing change goes.
do
  local function vowel(f) return (df.energy[f] or 0) > 0.55 and (df.noise[f] or 0) < 0.5 end
  local vt, vdev2, v_exact, moved_v, moved_all, vj = 0, 0, 0, 0, 0, 0
  for k = 2, #pts do
    local a, b = pts[k - 1], pts[k]
    local f0, f1 = math.floor(a.s / FE.HOP) + 1, math.floor(b.s / FE.HOP)
    local cnt, tot = 0, 0
    for f = f0, f1 do
      tot = tot + 1
      if vowel(f) then cnt = cnt + 1 end
    end
    local u = tot > 0 and cnt / tot or 0
    local dur, r = b.g - a.g, rates[k - 1]
    vt = vt + u * dur
    vdev2 = vdev2 + u * dur * (r - 1) ^ 2
    if math.abs(r - 1) < 0.02 then v_exact = v_exact + u * dur end
    moved_v = moved_v + u * dur * math.abs(r - 1)
    moved_all = moved_all + dur * math.abs(r - 1)
  end
  for k = 2, #pts - 1 do
    if vowel(math.floor(pts[k].s / FE.HOP + 0.5) + 1) then vj = vj + math.abs(rates[k] - rates[k - 1]) end
  end
  print(string.format("vowels: stretch RMS %.1f%%, %.0f%% of vowel time within 2%% of normal speed, " ..
    "speed change at vowel markers %.1f%%/s; share of timing change made inside vowels %.0f%%",
    math.sqrt(vdev2 / vt) * 100, v_exact / vt * 100, vj / vt * 100, moved_v / moved_all * 100))
end
-- At the guide's word / note starts: where the path is reliable and timing is heard.
local on_errs = {}
for _, o in ipairs(WP.onsets(gf, {})) do
  local i = o + 1
  if truth[i] then on_errs[#on_errs + 1] = math.abs(at(o * FE.HOP) - truth[i] * FE.HOP) * 1000 end
end
table.sort(on_errs)
local on_sum = 0
for _, e in ipairs(on_errs) do on_sum = on_sum + e end
print(string.format("at %d guide word/note starts: avg %.1f ms, 75%% within %.1f, 90%% within %.1f ms, worst %.1f ms",
  #on_errs, on_sum / #on_errs, on_errs[math.floor(#on_errs * 0.75)], on_errs[math.floor(#on_errs * 0.9)], on_errs[#on_errs]))
print(string.format("timing vs measured: avg %.1f ms, 90%% within %.1f ms, 99%% within %.1f ms, worst %.1f ms",
  sum / #errs, errs[math.floor(#errs * 0.9)], errs[math.floor(#errs * 0.99)], errs[#errs]))

-- Where the measured offset is large (possible different phrasing between the takes), and how the plan does there.
if set.regions then
  local inreg, start = false, 0
  local function report(a, b)
    local mx, emx = 0, 0
    for i = a, b do
      mx = math.max(mx, math.abs(truth[i] - (i - 1)))
      emx = math.max(emx, math.abs(at((i - 1) * FE.HOP) - truth[i] * FE.HOP) * 1000)
    end
    print(string.format("  %7.2f - %7.2f s: measured offset up to %3.0f ms, plan off by up to %3.0f ms",
      r0 + (a - 1) * FE.HOP, r0 + (b - 1) * FE.HOP, mx * 10, emx))
  end
  for i = 1, #truth do
    local big = math.abs(truth[i] - (i - 1)) > 6 and gf.energy[i] > 0.3
    if big and not inreg then inreg, start = true, i end
    if not big and inreg then
      inreg = false
      if i - start > 5 then report(start, i - 1) end
    end
  end
end

-- win0= / win1= (project seconds): list the pieces in that window.
if set.win0 then
  for k = 2, #pts do
    local a, b = pts[k - 1], pts[k]
    local ta, tb = r0 + a.g, r0 + b.g
    if tb > set.win0 and ta < set.win1 then
      local f0, f1 = math.floor(a.s / FE.HOP) + 1, math.floor(b.s / FE.HOP)
      local v, nz, tot = 0, 0, 0
      for f = f0, f1 do
        tot = tot + 1
        if (df.energy[f] or 0) > 0.55 and (df.noise[f] or 0) < 0.5 then v = v + 1 end
        if (df.noise[f] or 0) >= 0.5 then nz = nz + 1 end
      end
      print(string.format("  %.3f-%.3f %4.0f ms speed %.3f  vowel %3.0f%% noise %3.0f%%%s", ta, tb, (tb - ta) * 1000,
        rates[k - 1], v / tot * 100, nz / tot * 100, markers[k - 1].cons and "  (from consonant)" or ""))
    end
  end
end
