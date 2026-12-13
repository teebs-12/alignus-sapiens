-- Alignus Sapiens tests: synthetic guide / dub "vocals" with known timing. See tests/run.lua.

package.path = "lib/?.lua;" .. package.path
local FE = require("features")

local M = {}
local SR = FE.SR

-- Small seeded random generator (same results everywhere).
local seed = 12345
function M.reseed(s) seed = s end
local function rnd()
  seed = (seed * 1103515245 + 12345) % 2147483648
  return seed / 2147483648
end
local function urand(a, b) return a + (b - a) * rnd() end

-- One syllable written into buf starting at time t0 (seconds).
local function syllable(buf, t0, dur, f0, amp, tone, cons)
  local i0 = math.floor(t0 * SR)
  local cn = math.floor(cons * SR)
  -- consonant: noise burst with a fast decay
  local lp = 0
  for k = 0, cn - 1 do
    local env = (1 - k / cn) ^ 2
    local v = (rnd() * 2 - 1)
    lp = lp + 0.5 * (v - lp)        -- slightly darker noise
    local idx = i0 + k + 1
    buf[idx] = (buf[idx] or 0) + amp * 0.6 * env * (v - lp)
  end
  -- vowel: harmonics, 10 ms attack, 30 ms release, a little vibrato
  local vn = math.floor(dur * SR)
  local ph = 0
  local start = i0 + math.floor(cn * 0.6)
  for k = 0, vn - 1 do
    local t = k / SR
    local env = math.min(1, t / 0.01) * math.min(1, (dur - t) / 0.03)
    if env < 0 then env = 0 end
    local f = f0 * (1 + 0.006 * math.sin(2 * math.pi * 5.5 * t))
    ph = ph + 2 * math.pi * f / SR
    local s = 0
    for h = 1, 6 do s = s + tone[h] * math.sin(h * ph) end
    local idx = start + k + 1
    buf[idx] = (buf[idx] or 0) + amp * env * s * 0.25
  end
end

function M.make_pair(nsyl)
  local guide, dub = {}, {}
  local G, D = {}, {}
  local tone_g = { 1, 0.7, 0.5, 0.35, 0.2, 0.1 }
  local tone_d = { 1, 0.5, 0.6, 0.25, 0.25, 0.05 }
  local tg = 0.5
  local drift = 0
  for s = 1, nsyl do
    local dur = urand(0.15, 0.45)
    local f0 = urand(150, 300)
    local cons = urand(0.02, 0.045)
    -- dub timing: a wandering offset (people drift, not just jitter), limited to +-60 ms
    drift = math.max(-0.06, math.min(0.06, drift + urand(-0.03, 0.03)))
    local td = math.max(tg + drift, (D[#D] or -1) + 0.12)
    local ddur = dur * urand(0.85, 1.15)
    syllable(guide, tg, dur, f0, 0.8, tone_g, cons)
    syllable(dub, td, ddur, f0 * urand(0.97, 1.03), 0.45, tone_d, cons * urand(0.8, 1.2))
    G[#G + 1], D[#D + 1] = tg, td
    tg = tg + cons * 0.6 + dur + (rnd() < 0.3 and 0 or urand(0.03, 0.25))
  end
  local len = tg + 0.5
  local n = math.floor(len * SR)
  for i = 1, n do
    guide[i] = guide[i] or 0
    dub[i] = (dub[i] or 0) + (rnd() * 2 - 1) * 0.002   -- about -55 dB noise floor
  end
  return guide, dub, G, D, len
end

-- Prepend LEAD seconds of silence, as the REAPER side does by reading from before the range start.
function M.lead(buf)
  local out = {}
  local pad = math.floor(FE.LEAD * SR + 0.5)
  for i = 1, pad do out[i] = 0 end
  for i = 1, #buf do out[pad + i] = buf[i] end
  return out
end

return M
