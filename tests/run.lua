-- Alignus Sapiens: tests for the parts that do not need REAPER. Run from the AlignusSapiens folder:
--   lua5.4 tests/run.lua
-- Builds a synthetic guide "vocal" (syllables: a consonant noise burst, then a pitched vowel) and a sloppier dub
-- of it (each syllable moved and resized, detuned, quieter, different tone, with a noise floor), where the true
-- timing is known, and checks that the timing path and the stretch markers put the dub back on the guide.

package.path = "lib/?.lua;tests/?.lua;" .. package.path
local FE = require("features")
local DTW = require("dtw")
local WP = require("warp")

local SR = FE.SR
local failures = 0
local function check(cond, what)
  print((cond and "  ok    " or "  FAIL  ") .. what)
  if not cond then failures = failures + 1 end
end

local SY = require("synth")
local make_pair, lead = SY.make_pair, SY.lead

-- Piecewise-linear map through markers: dub time (frames) playing at guide frame g.
local function marker_map(markers, g)
  for k = 1, #markers - 1 do
    local a, b = markers[k], markers[k + 1]
    if g >= a.g and g <= b.g then
      if b.g == a.g then return a.s end
      return a.s + (g - a.g) * (b.s - a.s) / (b.g - a.g)
    end
  end
  return g
end

local function interp(map, g)
  local i = math.floor(g)
  local f = g - i
  local a, b = map[i + 1], map[i + 2] or map[i + 1]
  return a + f * (b - a)
end

local function stats(errs)
  local c = {}
  for i, v in ipairs(errs) do c[i] = math.abs(v) end
  table.sort(c)
  local sum = 0
  for _, v in ipairs(c) do sum = sum + v end
  return sum / #c, c[math.max(1, math.floor(#c * 0.5 + 0.5))], c[#c]
end

print("fft")
do
  local F = require("fft")
  local x, out = {}, {}
  for i = 1, 256 do x[i] = math.sin(i * 0.3) + 0.2 * math.cos(i * 1.7) end
  F.power_spectrum(x, 256, out)
  local worst = 0
  for k = 0, 128 do
    local r, im = 0, 0
    for t = 0, 255 do
      r = r + x[t + 1] * math.cos(2 * math.pi * k * t / 256)
      im = im - x[t + 1] * math.sin(2 * math.pi * k * t / 256)
    end
    worst = math.max(worst, math.abs(r * r + im * im - out[k + 1]) / (1 + r * r + im * im))
  end
  check(worst < 1e-9, string.format("real-input power spectrum matches a direct DFT (worst %.1e)", worst))
end

print("smooth / blend / invert")
do
  local J = { 0, 0.5, 1, 2, 4, 5, 6, 6.5, 7, 9 }
  local S = WP.smooth(J, 2)
  local rising = true
  for i = 2, #S do if S[i] < S[i - 1] then rising = false end end
  check(rising and S[1] == 0 and S[#S] == 9, "smoothing keeps the map rising and the ends fixed")
  local half = WP.blend(S, 0.5)
  check(math.abs(half[5] - (4 + 0.5 * (S[5] - 4))) < 1e-12, "tightness blends between no change and the path")
  local g = WP.invert(S, S[6] + 0.25 * (S[7] - S[6]))
  check(math.abs(g - 5.25) < 1e-9, "inverting the map finds the guide frame")
end

local function run_case(name, nsyl, sd)
  SY.reseed(sd)
  print(name)
  local guide, dub, G, D, len = make_pair(nsyl)
  local nframes = math.floor(len / FE.HOP)
  local t0 = os.clock()
  local gf = FE.analyse(lead(guide), SR, nframes)
  local df = FE.analyse(lead(dub), SR, nframes)
  local t1 = os.clock()
  local J = DTW.align(gf, df, math.floor(0.2 / FE.HOP), {})
  local t2 = os.clock()
  local prep = WP.prepare(gf, df, J, {})
  local markers, map = WP.markers(prep, 1.0, {})
  local t3 = os.clock()

  -- Before: how far the dub syllables are from the guide's.
  local before = {}
  for k = 1, #G do before[k] = (D[k] - G[k]) * 1000 end
  local bavg, _, bmax = stats(before)

  -- Path: dub position at each guide syllable start vs the true dub syllable start.
  local perr = {}
  for k = 1, #G do perr[k] = (interp(map, G[k] / FE.HOP) * FE.HOP - D[k]) * 1000 end
  local pavg, pmed, pmax = stats(perr)

  -- Markers: the same, through the straight lines between markers.
  local merr = {}
  for k = 1, #G do merr[k] = (marker_map(markers, G[k] / FE.HOP) * FE.HOP - D[k]) * 1000 end
  local mavg, mmed, mmax = stats(merr)

  print(string.format("        %d syllables, %.1f s. Dub off by %.0f ms on average (up to %.0f ms) before.", #G,
    len, bavg, bmax))
  print(string.format("        timing path: off by %.1f ms avg, %.1f median, %.1f worst", pavg, pmed, pmax))
  print(string.format("        %d markers: off by %.1f ms avg, %.1f median, %.1f worst", #markers, mavg, mmed, mmax))
  print(string.format("        analysis %.2f s, alignment %.2f s, markers %.3f s (plain Lua 5.4)", t1 - t0, t2 - t1,
    t3 - t2))
  check(pavg < 8 and pmax < 25, "timing path follows the true syllable timing")
  -- The planner trades some tightness for fewer, smoother seams (speed changes in sung parts are limited), so
  -- where syllables run together without a gap a start can stay a little off.
  check(mavg < 8 and mmax < 40, "markers keep the syllables in time")
  check(#markers <= 2 * #G + 4, "uses a modest number of markers")

  -- Refined markers must not land inside a dub attack (first 30 ms of a syllable).
  local inside = 0
  local dlead = lead(dub)
  for k = 2, #markers - 1 do
    local s = markers[k].s * FE.HOP
    local r = WP.refine_time(dlead, SR, s + FE.LEAD, WP.REFINE_BACK, WP.REFINE_FWD) - FE.LEAD
    for q = 1, #D do
      if r > D[q] + 0.002 and r < D[q] + 0.03 then inside = inside + 1 print(string.format("        DEBUG marker %d onset=%s s=%.3f refined=%.3f dub start=%.3f prev start=%.3f", k, tostring(markers[k].onset), s, r, D[q], D[q-1] or -1)) end
    end
  end
  check(inside == 0, string.format("no marker lands inside an attack (%d did)", inside))
  return markers
end

run_case("aligning a 16-syllable phrase", 16, 777)
run_case("aligning a 40-syllable verse", 40, 4242)
run_case("aligning a 40-syllable verse (other random take)", 40, 99)
for _, sd in ipairs({ 1, 2, 3, 4, 5, 6 }) do run_case("aligning a 30-syllable take, seed " .. sd, 30, sd) end

print("identical takes")
do
  SY.reseed(5)
  local guide, _, _, _, len = make_pair(20)
  local nframes = math.floor(len / FE.HOP)
  local gf = FE.analyse(lead(guide), SR, nframes)
  local J = DTW.align(gf, gf, 20, {})
  local prep = WP.prepare(gf, gf, J, {})
  local markers = WP.markers(prep, 1.0, {})
  check(#markers == 2, string.format("an identical take gets no markers beyond the two ends (%d)", #markers))
end

print("speed")
do
  SY.reseed(31)
  local guide, dub, _, _, len = make_pair(120)
  local nframes = math.floor(len / FE.HOP)
  local t0 = os.clock()
  local gf = FE.analyse(lead(guide), SR, nframes)
  local df = FE.analyse(lead(dub), SR, nframes)
  local t1 = os.clock()
  local J = DTW.align(gf, df, 20, {})
  local t2 = os.clock()
  print(string.format("        %.0f s of audio: analysis %.2f s (both takes), alignment %.2f s", len, t1 - t0, t2 - t1))
  check(t2 - t0 < 15, "a minute or so of audio takes seconds, not minutes")
end

print(failures == 0 and "\nall passed" or ("\n" .. failures .. " FAILED"))
os.exit(failures == 0 and 0 or 1)
