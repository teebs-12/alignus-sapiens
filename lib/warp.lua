-- Alignus Sapiens: from a timing path to a few well-placed stretch markers. No REAPER calls (tested in tests/run.lua).
--
-- Times here are in analysis frames (10 ms) from the start of the aligned range, unless named *_s (seconds).
--   map:   M[i + 1] = dub position (frames) that plays at guide frame i. Rising, M[1] = 0, M[n] = n - 1.
--   marker {g, s}: the dub audio at s plays at g.
--
-- Marker placement, aimed at avoiding the "blob" and click artifacts stretch markers cause. REAPER plays each
-- stretch-marker segment at its own speed and crossfades at the marker, so every marker is a seam. Seams are least
-- audible where the dub is quiet and where the speed hardly changes. plan() therefore picks the set of markers with
-- the lowest total cost, where:
--   * timing error beyond the tolerance costs: most at the guide's word / note starts (where timing is heard and
--     the measurement is reliable), less inside held notes, hardly at all in silence,
--   * every marker costs, more the louder the dub is at that point (gaps and breaths are cheap, held notes dear),
--   * every change of speed between neighbouring segments costs, scaled by how loud the dub is at that marker
--     (a speed change in silence is inaudible), including at the two ends (outside the aligned range the audio
--     plays at normal speed),
--   * playing sung audio faster or slower than normal costs, scaled by how much of the segment is sung,
--   * segments shorter than min_seg are not allowed; nor are speeds outside max_stretch in segments that are
--     mostly sung (mostly-silent segments may play at 1/2 to 2x: that is where big corrections happen), nor speed
--     jumps above max_jump at loud markers.
-- Candidates are the dub's quiet points (local minima of loudness) and the moments just before word / note starts,
-- plus points inside consonants (s, sh, f, t, k) and breaths: noise stretches without being heard, so with
-- opts.consonants the planner counts them like gaps and takes timing changes up there instead of in vowels.
-- refine_time() then moves each chosen marker to the quietest point nearby and onto a zero crossing.

local M = {}

-- Smoothing that keeps the map rising and its ends fixed: the average of J over a window centred on each frame,
-- narrowed near the ends so the window stays symmetric.
local function use_consonants(opts) return opts.consonants ~= false and opts.consonants ~= 0 end

function M.smooth(J, half)
  local n = #J
  local pre = { [0] = 0 }
  for i = 1, n do pre[i] = pre[i - 1] + J[i] end
  local S = {}
  for i = 1, n do
    local w = math.min(half, i - 1, n - i)
    S[i] = (pre[i + w] - pre[i - w - 1]) / (2 * w + 1)
  end
  return S
end

-- Tightness 0..1: 0 leaves the dub as it is, 1 follows the (smoothed) path fully.
function M.blend(S, t)
  local out = {}
  for i = 1, #S do
    local g = i - 1
    out[i] = g + t * (S[i] - g)
  end
  return out
end

-- Guide frame (fractional) where dub frame s plays, for a rising map.
function M.invert(map, s)
  local n = #map
  if s <= map[1] then return 0 end
  if s >= map[n] then return n - 1 end
  local lo, hi = 1, n
  while hi - lo > 1 do
    local mid = (lo + hi) // 2
    if map[mid] <= s then lo = mid else hi = mid end
  end
  local a, b = map[lo], map[hi]
  local f = (b > a) and (s - a) / (b - a) or 0
  return (lo - 1) + f
end

-- Dub word / note starts: peaks in onset strength that clearly rise above their surroundings and lead into sound.
function M.onsets(feat, opts)
  opts = opts or {}
  local thr = opts.onset_threshold or 0.12
  local flux, energy = feat.flux, feat.energy
  local n = feat.n
  local out = {}
  local last = -math.huge
  for k = 1, n do
    local f = flux[k]
    local peak = true
    for d = -3, 3 do
      local v = flux[k + d]
      if d ~= 0 and v and v > f then peak = false break end
    end
    if peak then
      local sum, c = 0, 0
      for d = -10, 10 do
        local v = flux[k + d]
        if v then sum, c = sum + v, c + 1 end
      end
      local after = math.max(energy[k] or 0, energy[k + 1] or 0, energy[k + 2] or 0, energy[k + 3] or 0)
      if f > sum / c + thr and after > 0.35 and (k - 1) - last >= 5 then
        -- The peak is where the level rises fastest; the start is earlier. Step back while the frame before is
        -- still part of the same rise (at least a quarter of the peak and lower than the frame after it).
        local j = k
        while j > 1 and k - j < 5 and flux[j - 1] >= 0.25 * f and flux[j - 1] < flux[j] do j = j - 1 end
        local start = j - 1
        if start - last >= 5 or last < 0 then
          out[#out + 1] = start
          last = start
        end
      end
    end
  end
  return out
end

-- Candidate marker positions in dub frames: before each onset, plus the quietest frame of each stretch of
-- FILL frames that has no onset (so long notes and phrases without clear starts can still be adjusted).
function M.candidates(feat, onsets, opts)
  opts = opts or {}
  local pre = opts.preroll or 1.5          -- frames before the detected start
  local fill = opts.fill or 30
  local n = feat.n
  local list = {}
  for _, o in ipairs(onsets) do
    local s = o - pre
    if s > 2 and s < n - 3 then list[#list + 1] = { s = s, w = 1.0, onset = true } end
  end
  -- Gap fill.
  local marks = { 0 }
  for _, o in ipairs(onsets) do marks[#marks + 1] = o end
  marks[#marks + 1] = n - 1
  for m = 1, #marks - 1 do
    local a, b = marks[m], marks[m + 1]
    local k = a + fill
    while k < b - fill / 2 do
      local best, bk = math.huge, nil
      for q = math.floor(k - fill / 2), math.floor(k + fill / 2) do
        local e = feat.energy[q + 1]
        if e and q > a + 3 and q < b - 3 and e < best then best, bk = e, q end
      end
      if bk then list[#list + 1] = { s = bk, w = 0.6, onset = false } end
      k = k + fill
    end
  end
  table.sort(list, function(x, y) return x.s < y.s end)
  return list
end

-- Choose markers. map: blended map. cands: from candidates(). Returns a sorted list of {g, s} including both ends.
-- opts.tolerance (frames), opts.min_gap (frames), opts.max_stretch (e.g. 0.35 = speed between 1/1.35 and 1.35).
function M.choose(map, cands, opts)
  opts = opts or {}
  local tol = opts.tolerance or 0.5
  local gap = opts.min_gap or 4
  local ms = opts.max_stretch or 0.35
  local rmin, rmax = 1 / (1 + ms), 1 + ms
  local n = #map
  local pts = { { g = 0, s = 0 } }
  for _, c in ipairs(cands) do
    pts[#pts + 1] = { g = M.invert(map, c.s), s = c.s, w = c.w, onset = c.onset }
  end
  pts[#pts + 1] = { g = n - 1, s = n - 1 }
  local P = #pts
  local chosen = { [1] = true, [P] = true }

  local function ok_rate(a, c)
    local dg = pts[c].g - pts[a].g
    if dg <= 0 then return false end
    local r = (pts[c].s - pts[a].s) / dg
    return r >= rmin and r <= rmax
  end

  local stack = { { 1, P } }
  while #stack > 0 do
    local seg = table.remove(stack)
    local a, b = seg[1], seg[2]
    if b - a >= 2 then
      local A, Bp = pts[a], pts[b]
      local slope = (Bp.g - A.g) / (Bp.s - A.s)
      local best, bi = tol, nil
      for c = a + 1, b - 1 do
        local C = pts[c]
        if C.g - A.g >= gap and Bp.g - C.g >= gap then
          local lin = A.g + (C.s - A.s) * slope
          local err = math.abs(C.g - lin) * C.w
          if err > best and ok_rate(a, c) and ok_rate(c, b) then best, bi = err, c end
        end
      end
      if bi then
        chosen[bi] = true
        stack[#stack + 1] = { a, bi }
        stack[#stack + 1] = { bi, b }
      end
    end
  end

  local out = {}
  for i = 1, P do
    if chosen[i] then out[#out + 1] = { g = pts[i].g, s = pts[i].s, onset = pts[i].onset } end
  end
  return out
end


-- Candidate marker positions for plan(): quiet points (local loudness minima) and just before each onset, with
-- extra quiet-as-possible points wherever two candidates are more than max_gap frames apart.
function M.candidates_quiet(feat, onsets, opts)
  opts = opts or {}
  local pre = opts.preroll or 1.5
  local max_gap = opts.max_gap or 20
  local n = feat.n
  local e = feat.energy
  local list = {}
  for _, o in ipairs(onsets) do
    local s = o - pre
    if s > 2 and s < n - 3 then list[#list + 1] = { s = s, onset = true } end
  end
  -- Keep attacks whole: no quiet-point candidates in the first 40 ms after a start (the dip between a consonant
  -- and its vowel is quiet, but a marker there would split the word).
  local in_attack = {}
  for _, o in ipairs(onsets) do
    for d = 0, 4 do in_attack[o + d] = true end
  end
  -- Consonants (s, sh, f, t, k ...) and breaths: noise, which stretches without being heard. Candidates just
  -- inside each end of every noisy stretch and through it, so timing can be taken up there instead of in vowels.
  local noise = feat.noise
  if noise and use_consonants(opts) then
    local k = 1
    while k <= n do
      if noise[k] >= 0.5 and (e[k] or 0) > 0.05 then
        local a = k
        while k <= n and noise[k] >= 0.5 do k = k + 1 end
        local b = k - 1                               -- frames a..b (1-based) are noisy
        if b - a >= 2 then
          for q = a + 1, b - 1, 3 do list[#list + 1] = { s = q - 1, cons = true } end
          list[#list + 1] = { s = b - 2, cons = true }
        end
      else
        k = k + 1
      end
    end
  end
  for k = 4, n - 5 do
    local v = e[k + 1]
    local is_min = not in_attack[k]
    for d = 1, 5 do
      local a, b = e[k + 1 - d], e[k + 1 + d]
      if (a and a < v) or (b and b < v) then is_min = false break end
    end
    if is_min then list[#list + 1] = { s = k } end
  end
  table.sort(list, function(x, y) return x.s < y.s end)
  -- Merge candidates closer than 2 frames (keep the quieter one, or the onset one).
  local merged = {}
  for _, c in ipairs(list) do
    local last = merged[#merged]
    if last and c.s - last.s < 2 then
      if (c.onset and not last.onset) or (c.cons and not last.onset and not last.cons) then merged[#merged] = c end
    else
      merged[#merged + 1] = c
    end
  end
  -- Fill long stretches without candidates.
  local out = {}
  local prev = 0
  local function fill(a, b)
    while b - a > max_gap do
      local best, bk = math.huge, nil
      for q = math.floor(a + max_gap / 2), math.floor(a + max_gap) do
        local v = e[q + 1]
        if v and v < best then best, bk = v, q end
      end
      if not bk then return end
      out[#out + 1] = { s = bk }
      a = bk
    end
  end
  for _, c in ipairs(merged) do
    fill(prev, c.s)
    out[#out + 1] = c
    prev = c.s
  end
  fill(prev, n - 1)
  return out
end

-- Choose markers by dynamic programming over the candidates (see the top of this file).
--   map: blended map; cands: from candidates_quiet(); gE / dE: guide / dub loudness per frame (0..1).
--   opts: tolerance (frames), min_seg (frames), max_stretch (0.2 = speeds 1/1.2 .. 1.2), max_jump (largest
--   speed change between neighbours), jump_cost, marker_cost, loud_cost, lookback (candidates).
-- Returns a sorted list of {g, s} including both ends.
function M.plan(map, cands, gE, dE, opts, g_onsets)
  opts = opts or {}
  local tol = opts.tolerance or 0.6
  local min_seg = opts.min_seg or 10
  local ms = opts.max_stretch or 0.25
  local rmin, rmax = 1 / (1 + ms), 1 + ms
  local max_jump = opts.max_jump or 0.12
  -- Inside a held, loud vowel a speed change is heard as a warble, so only a small one is allowed there.
  local HELD = opts.held_level or 0.75
  local max_jump_held = opts.max_jump_held or max_jump
  local jump_cost = opts.jump_cost or 800
  local marker_cost = opts.marker_cost or 4
  local loud_cost = opts.loud_cost or 40
  local stretch_cost = opts.stretch_cost or 100
  local free_cost = opts.free_cost or 5          -- stretching gaps and consonants: nearly free
  local min_seg_free = opts.min_seg_free or 5
  local K = opts.lookback or 24
  local n = #map

  -- Sung frames of the dub (loud enough to be singing rather than a gap, breath or noise), counted cumulatively
  -- so the sung fraction of any segment is quick to get.
  local SUNG = 0.55
  local sung = { [0] = 0 }
  for f = 1, #dE do sung[f] = sung[f - 1] + ((dE[f] > SUNG) and 1 or 0) end
  local function sung_frac(s0, s1)
    local a = math.max(0, math.floor(s0))
    local b = math.min(#dE, math.max(a + 1, math.floor(s1)))
    return (sung[b] - sung[a]) / (b - a)
  end

  local P = { { g = 0, s = 0, cost = 0 } }
  for _, c in ipairs(cands) do
    local g = M.invert(map, c.s)
    local e = dE[math.floor(c.s + 0.5) + 1] or 0
    P[#P + 1] = { g = g, s = c.s, cost = marker_cost + loud_cost * e * e, loud = e, cons = c.cons }
  end
  P[1].loud = dE[1] or 0
  P[#P + 1] = { g = n - 1, s = n - 1, cost = 0, loud = dE[n] or 0 }
  local NP = #P

  -- Weight of timing error at each guide frame: a little where the guide is sounding, a lot around its starts.
  local onset_w = opts.onset_weight or 6
  local hold_w = opts.hold_weight or 0.5
  local wf = {}
  for f = 1, n do
    local e = gE[f] or 0
    wf[f] = 0.05 + hold_w * e * e
  end
  for _, o in ipairs(g_onsets or {}) do
    for d = -1, 4 do
      local f = o + d + 1
      if wf[f] then wf[f] = wf[f] + onset_w end
    end
  end

  local function seg_cost(a, b)
    local A, B = P[a], P[b]
    local dg = B.g - A.g
    if dg <= 0 then return nil end
    local r = (B.s - A.s) / dg
    if r < 0.5 or r > 2 then return nil end
    local u = sung_frac(A.s, B.s)
    if u > 0.25 and (r < rmin or r > rmax) then return nil end
    -- Short pieces only where nothing is sung (a gap, a breath or a consonant): there a marker pair can take up
    -- a timing change without touching the vowels on either side.
    if dg < (u <= 0.25 and min_seg_free or min_seg) and not (a == 1 and b == NP) then return nil end
    local sum = stretch_cost * u * (r - 1) * (r - 1) * dg / min_seg
      + free_cost * (1 - u) * (r - 1) * (r - 1) * dg / min_seg
    for f = math.ceil(A.g), math.floor(B.g) do
      local lin = A.s + (f - A.g) * r
      local d = lin - map[f + 1]
      if d < 0 then d = -d end
      d = d - tol
      if d > 0 then sum = sum + wf[f + 1] * d * d end
    end
    return sum, r
  end

  -- best[b][a] = lowest cost of a plan ending with the segment a -> b; rate[b][a] = that segment's speed.
  local best, rate, from = {}, {}, {}
  for b = 2, NP do
    best[b], rate[b], from[b] = {}, {}, {}
    for a = math.max(1, b - K), b - 1 do
      local E, r = seg_cost(a, b)
      if E then
        -- A speed change at a marker costs by how loud the dub is there; above max_jump only in quiet spots.
        local function jc(p) return jump_cost * (0.05 + p.loud * p.loud) end
        local function allowed(p, j)
          if p.loud < SUNG then return true end
          if p.loud >= HELD then return j <= max_jump_held end
          return j <= max_jump
        end
        local add = E + P[b].cost
        if b == NP then
          local j = r - 1
          if j < 0 then j = -j end
          if not allowed(P[b], j) then add = math.huge end
          add = add + jc(P[b]) * j * j
        end
        local v, src = math.huge, nil
        if a == 1 then
          local j = r - 1
          if j < 0 then j = -j end
          if allowed(P[1], j) then v = add + jc(P[1]) * j * j end
        else
          local ba, ra = best[a], rate[a]
          local ja = jc(P[a])
          for c, prev in pairs(ba) do
            local j = r - ra[c]
            if j < 0 then j = -j end
            if allowed(P[a], j) then
              local cand = prev + add + ja * j * j
              if cand < v then v, src = cand, c end
            end
          end
        end
        if v < math.huge then
          best[b][a], rate[b][a], from[b][a] = v, r, src
        end
      end
    end
  end

  -- Best way into the end point.
  local v, a = math.huge, nil
  for aa, val in pairs(best[NP]) do
    if val < v then v, a = val, aa end
  end
  if not a then return { { g = 0, s = 0 }, { g = n - 1, s = n - 1 } }, false end

  local chain = { NP }
  local b = NP
  while a do
    chain[#chain + 1] = a
    local c = from[b][a]
    b, a = a, c
  end
  local raw = {}
  for i = #chain, 1, -1 do
    local p = P[chain[i]]
    raw[#raw + 1] = { g = p.g, s = p.s, cons = p.cons }
  end
  -- Drop markers with the same speed on both sides: they change nothing but are still seams.
  local out = { raw[1] }
  for i = 2, #raw - 1 do
    local a, b, c = out[#out], raw[i], raw[i + 1]
    local r1 = (b.s - a.s) / (b.g - a.g)
    local r2 = (c.s - b.s) / (c.g - b.g)
    if math.abs(r1 - r2) > 0.002 then out[#out + 1] = b end
  end
  out[#out + 1] = raw[#raw]
  return out, true
end

-- How far apart guide and dub are along a map, over frames where the guide is sounding: average and largest
-- distance in frames, for "was off by" / "now off by" reports.
function M.offset_stats(map_from, map_to, gfeat)
  local sum, cnt, mx = 0, 0, 0
  for i = 1, #map_from do
    if (gfeat.energy[i] or 0) > 0.4 then
      local d = math.abs(map_from[i] - map_to[i])
      sum, cnt = sum + d, cnt + 1
      if d > mx then mx = d end
    end
  end
  return cnt > 0 and sum / cnt or 0, mx
end

-- How far refine_time may move a marker: mostly earlier (into the gap before the start), barely later.
M.REFINE_BACK = 0.025
M.REFINE_FWD = 0.003
-- Inside a consonant the marker is already in a good place: only nudge it to a zero crossing nearby.
M.REFINE_BACK_CONS = 0.004

-- Sample-level refinement of a marker time (seconds, in the dub samples' own time): the quietest 1 ms within
-- [t - back_s, t + fwd_s], then the nearest zero crossing within 1 ms of it. Returns the new time.
function M.refine_time(samples, sr, t, back_s, fwd_s)
  local n = #samples
  local w = math.max(2, math.floor(sr * 0.001))
  local i0 = math.max(1, math.floor((t - back_s) * sr))
  local i1 = math.min(n - w, math.floor((t + fwd_s) * sr))
  if i1 <= i0 then return t end
  local best, bi = math.huge, nil
  local sum = 0
  for i = i0, i0 + w - 1 do sum = sum + samples[i] * samples[i] end
  for i = i0, i1 do
    if sum < best then best, bi = sum, i end
    local out_v, in_v = samples[i], samples[i + w] or 0
    sum = sum - out_v * out_v + in_v * in_v
  end
  local c = bi + w // 2
  -- nearest sign change within 1 ms
  local lim = w
  for d = 0, lim do
    for _, i in ipairs({ c + d, c - d }) do
      local a, b = samples[i], samples[i + 1]
      if a and b and ((a <= 0 and b > 0) or (a >= 0 and b < 0)) then
        local frac = (a ~= b) and a / (a - b) or 0
        return (i - 1 + frac) / sr
      end
    end
  end
  return (c - 1) / sr
end

-- Everything that depends only on the audio, done once per dub. gfeat/dfeat from features.analyse,
-- J from dtw.align. opts.smooth_frames: smoothing half-width.
function M.prepare(gfeat, dfeat, J, opts)
  opts = opts or {}
  local S = M.smooth(J, opts.smooth_frames or 3)
  local on = M.onsets(dfeat, opts)
  local function with(v)
    local o = {}
    for k, x in pairs(opts) do o[k] = x end
    o.consonants = v
    return o
  end
  local ident = {}
  for i = 1, #S do ident[i] = i - 1 end
  local avg0, max0 = M.offset_stats(ident, S, gfeat)
  -- Both ways of planning are prepared, so switching "timing changes in consonants" on and off is instant.
  -- With it, the planner works with sung (tonal) loudness only, so a loud "s" counts like a gap.
  local dE_tonal = dfeat.energy
  if dfeat.noise then
    dE_tonal = {}
    for f = 1, #dfeat.energy do dE_tonal[f] = dfeat.energy[f] * (1 - dfeat.noise[f]) end
  end
  return { J = J, S = S, onsets = on, n = #S, was_avg = avg0, was_max = max0,
    cands = M.candidates_quiet(dfeat, on, with(false)), dE = dfeat.energy,
    cands_cons = M.candidates_quiet(dfeat, on, with(true)), dE_tonal = dE_tonal,
    gE = gfeat.energy, g_onsets = M.onsets(gfeat, opts) }
end

-- Markers for a tightness (0..1). Cheap: run again each time the tightness slider moves.
function M.markers(prep, t, opts)
  opts = opts or {}
  local map = M.blend(prep.S, t)
  local cons = use_consonants(opts) and prep.cands_cons
  return M.plan(map, cons or prep.cands, prep.gE, cons and prep.dE_tonal or prep.dE, opts, prep.g_onsets), map
end

return M
