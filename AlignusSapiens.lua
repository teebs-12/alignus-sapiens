-- @description Alignus Sapiens: line up doubles and backing vocals to a guide vocal with stretch markers
-- @version 0.6.1
-- @author teebs-12
-- @link https://github.com/teebs-12/alignus-sapiens
-- @changelog
--   First ReaPack release. Select the guide vocal track and run Alignus Sapiens; the track under it is ticked to
--   line up, and any other tracks can be ticked in the dropdown.
--   - Timing found by comparing how the takes sound over time, written as few, well-placed stretch markers:
--     in gaps, breaths and consonants where possible, with sung notes kept close to normal speed.
--   - Tightness, Smooth held notes and other settings update the sound live after an Align.
--   - Stretch engine and marker crossfade per aligned take; A/B, Undo and Reset to original.
--   Full history: CHANGELOG.md.
-- @about
--   Select the guide track (the vocal to follow) and run Alignus Sapiens. The track under it is ticked to line
--   up; tick any other tracks in the dropdown. Every audio item on a ticked track is lined up to the guide.
--   It compares how the guide and each dub sound over time (20 frequency bands, every 10 ms), finds the timing
--   path that bends the dub onto the guide, and writes as few stretch markers as it can: in gaps, breaths and
--   consonants where possible, never splitting an attack, with sung notes kept close to normal speed. Tightness
--   sets how closely the dub follows, and the A/B button compares with how it was.
--   Only the dubs' stretch markers, stretch engine and marker crossfade change, and "Reset to original" puts them
--   back. The whole take is aligned unless "Only the time selection" is ticked.
--   Requires REAPER 6.20+ and ReaImGui 0.10+ (ReaPack: ReaTeam Extensions).
-- @provides
--   [nomain] lib/*.lua

local SCRIPT_NAME = "Alignus Sapiens"

local function fail(msg) reaper.ShowMessageBox(msg, SCRIPT_NAME, 0) end

if not reaper.ImGui_GetBuiltinPath then
  fail(SCRIPT_NAME .. " needs the ReaImGui extension.\n\n" ..
    "Install it: Extensions → ReaPack → Browse packages → search “ReaImGui” → right-click → Install → Apply,\n" ..
    "then restart REAPER.")
  return
end
local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "lib/?.lua;" .. reaper.ImGui_GetBuiltinPath() .. "/?.lua;" .. package.path
local ok, ImGui = pcall(function() return require("imgui")("0.10") end)
if not ok then
  fail(SCRIPT_NAME .. " needs ReaImGui 0.10 or newer (update it with Extensions → ReaPack → Synchronize packages).\n\n" ..
    tostring(ImGui))
  return
end

-- Re-running the action closes the window; the action shows as on while the window is open (REAPER 7.03+).
if reaper.set_action_options then reaper.set_action_options(1 | 4) end
reaper.atexit(function()
  if reaper.set_action_options then reaper.set_action_options(8) end
end)

local S = require("session")
local WP = require("warp")

local OK_COL, WARN_COL, ERR_COL, DIM_COL = 0x7FD17FFF, 0xE8B04BFF, 0xE06C6CFF, 0x9A9A9AFF

-- One window at a time: a newer Alignus Sapiens window takes over and this one closes.
local INSTANCE = string.format("%.6f", reaper.time_precise())
reaper.SetExtState(S.EXT, "instance", INSTANCE, false)

local ctx = ImGui.CreateContext(SCRIPT_NAME)
local set = S.load_settings()
local st = {
  guide_tr = nil,    -- the guide track
  targets = {},      -- track GUID -> true for the tracks to line up
  cands = {},        -- dropdown entries
  results = {},
  status = "",
  status_col = DIM_COL,
  pending = nil,
  wait = 0,
  hearing = "fixed",
  undo_stack = {},
  dragging = false,
}

local function set_status(s, col) st.status, st.status_col = s, col or DIM_COL end

local function copy(t)
  local c = {}
  for k, v in pairs(t) do c[k] = v end
  return c
end
st.committed = copy(set)  -- the settings as of the last undo point this window made

-- Remember an undo point this window made, with the settings it replaced (so Undo can put the sliders back too).
local function pushed(name, kind)
  if name and reaper.Undo_CanUndo2(0) == name then
    st.undo_stack[#st.undo_stack + 1] = { name = name, kind = kind, prev = st.committed }
    st.committed = copy(set)
  end
end

-- Smoothing is applied to the stored timing path; redo it when the setting differs from what a result used.
local function resmooth()
  for _, r in ipairs(st.results) do
    if r.status == "done" and r.prep_smooth ~= set.smooth then
      r.prep.S = WP.smooth(r.prep.J, math.floor(set.smooth / 1000 / S.HOP / 2 + 0.5))
      r.prep_smooth = set.smooth
      r.curve_key = nil
    end
  end
end

local function ms(v) return string.format("%d ms", math.floor(v + 0.5)) end
local function tpos(t) return reaper.format_timestr_pos(t, "", -1) end

-- ---------------------------------------------------------------------------------------------------------------

local function valid_tr(tr) return tr and reaper.ValidatePtr(tr, "MediaTrack*") end

local function refresh_candidates()
  st.cands = valid_tr(st.guide_tr) and S.candidates(st.guide_tr) or {}
end

-- The tracks ticked in the dropdown that still exist, in track order.
local function target_tracks()
  local out = {}
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    if st.targets[S.track_guid(tr)] and tr ~= st.guide_tr then out[#out + 1] = tr end
  end
  return out
end

-- Every audio item on the ticked tracks.
local function dub_items()
  local out = {}
  for _, tr in ipairs(target_tracks()) do
    for _, it in ipairs(S.audio_items(tr)) do out[#out + 1] = it end
  end
  return out
end

local function ready_status()
  local trs = target_tracks()
  if not valid_tr(st.guide_tr) then
    set_status("Select the guide track in REAPER, then click \"Use selected track\".", WARN_COL)
  elseif #S.audio_items(st.guide_tr) == 0 then
    set_status("The guide track has no audio items.", WARN_COL)
  elseif #trs == 0 then
    set_status("Tick the tracks to line up in the dropdown.", WARN_COL)
  else
    local n = #dub_items()
    set_status(string.format("Click Align to line up %d item%s on %d track%s.", n, n == 1 and "" or "s", #trs,
      #trs == 1 and "" or "s"))
  end
end

-- The guide is the track Alignus Sapiens was opened from (the selected one); the track under it is ticked to line up.
local function pick_guide()
  st.guide_tr = S.guide_from_selection()
  st.targets = {}
  if valid_tr(st.guide_tr) then
    local below = S.track_below(st.guide_tr)
    if below and #S.audio_items(below) > 0 then st.targets[S.track_guid(below)] = true end
  end
  refresh_candidates()
  ready_status()
end

local function apply_all()
  reaper.PreventUIRefresh(1)
  for _, r in ipairs(st.results) do S.apply(r, set) end
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
end

local function run_align()
  st.pending = nil
  local guide = st.guide_tr
  if not valid_tr(guide) then
    set_status("The guide track is gone. Select it again.", ERR_COL)
    return
  end
  local dubs = dub_items()
  if st.hearing ~= "fixed" then
    for _, r in ipairs(st.results) do S.hear(r, "fixed", set) end
    st.hearing = "fixed"
  end
  local name = string.format("Alignus Sapiens: align %d take%s", #dubs, #dubs == 1 and "" or "s")
  local results = {}
  local t0 = reaper.time_precise()
  reaper.Undo_BeginBlock2(0)
  reaper.PreventUIRefresh(1)
  S.new_run()
  local skipped = 0
  local good, err = pcall(function()
    for _, dub in ipairs(dubs) do
      if reaper.ValidatePtr(dub, "MediaItem*") then
        local r = S.align_one(guide, dub, set)
        if r.status == "done" then S.apply(r, set) end
        if r.skipped then skipped = skipped + 1 else results[#results + 1] = r end
      end
    end
  end)
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock2(0, name, 4)
  if not good then
    set_status("Error: " .. tostring(err), ERR_COL)
    reaper.ShowConsoleMsg("Alignus Sapiens error: " .. tostring(err) .. "\n")
  end
  pushed(name, "align")
  -- Re-aligning a take replaces its row; other rows stay.
  for _, r in ipairs(results) do
    r.prep_smooth = set.smooth
    local placed = false
    for i, old in ipairs(st.results) do
      if old.take_guid == r.take_guid then st.results[i], placed = r, true end
    end
    if not placed then st.results[#st.results + 1] = r end
  end
  if good then
    local bad = 0
    for _, r in ipairs(results) do if r.status ~= "done" then bad = bad + 1 end end
    local note = skipped > 0 and string.format(" (%d item%s outside the guide%s left alone)", skipped,
      skipped == 1 and "" or "s", set.only_ts and " or the time selection" or "") or ""
    if bad > 0 then
      set_status("Finished, but not every take could be aligned: see below." .. note, WARN_COL)
    elseif #results == 0 then
      set_status("Nothing to align" .. note .. ".", WARN_COL)
    else
      set_status(string.format("Done in %.1f s. Press play and listen.", reaper.time_precise() - t0) .. note, OK_COL)
    end
  end
end

local function queue_align()
  st.pending, st.wait = true, 2
  set_status("Analysing… (long takes can take a few seconds)", WARN_COL)
end

-- Every item this window knows about: the dubs to line up and any aligned earlier in this window.
local function known_items()
  local out, seen = {}, {}
  local function add(it)
    if it and reaper.ValidatePtr(it, "MediaItem*") and not seen[it] then
      seen[it] = true
      out[#out + 1] = it
    end
  end
  for _, d in ipairs(dub_items()) do add(d) end
  for _, r in ipairs(st.results) do add(S.item_by_guid(r.item_guid)) end
  return out
end

local function can_reset()
  for _, it in ipairs(known_items()) do
    local take = reaper.GetActiveTake(it)
    if take and S.has_original(take) then return true end
  end
  return false
end

local function reset_to_original()
  local name = "Alignus Sapiens: reset to original"
  reaper.Undo_BeginBlock2(0)
  reaper.PreventUIRefresh(1)
  local n = S.reset(known_items())
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock2(0, name, 4)
  pushed(name, "reset")
  st.results, st.hearing = {}, "fixed"
  set_status(string.format("Reset: %d take%s back to how %s before Alignus Sapiens.", n, n == 1 and "" or "s",
    n == 1 and "it was" or "they were"), OK_COL)
end

local function set_hearing(which)
  reaper.PreventUIRefresh(1)
  for _, r in ipairs(st.results) do S.hear(r, which, set) end
  reaper.PreventUIRefresh(-1)
  st.hearing = which
  reaper.UpdateArrange()
end

local function undo()
  local top = reaper.Undo_CanUndo2(0)
  local last = st.undo_stack[#st.undo_stack]
  if last and top == last.name then
    if st.hearing ~= "fixed" then set_hearing("fixed") end
    reaper.Undo_DoUndo2(0)
    table.remove(st.undo_stack)
    if last.kind == "align" then
      -- Results from before this Align no longer match the project; start over.
      st.results, st.undo_stack = {}, {}
      set_status("Undone: the takes are back as they were.", OK_COL)
    elseif last.kind == "reset" then
      st.results, st.undo_stack = {}, {}
      set_status("Undone: the reset. The takes have their aligned markers again (Align again to adjust them).", OK_COL)
    else
      -- The markers are back to what they were; put the sliders back to match.
      set = copy(last.prev)
      st.committed = copy(set)
      S.save_settings(set)
      resmooth()
      set_status("Undone: " .. last.name:gsub("^Alignus Sapiens: ", ""), OK_COL)
    end
  else
    set_status("Nothing to undo here: other changes came after Alignus Sapiens (use REAPER's undo).", WARN_COL)
  end
end

-- ---------------------------------------------------------------------------------------------------------------
-- Drawing

local function tip(text)
  if ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, text) end
end

-- Correction over time, in ms (positive: the dub was late and is pulled earlier).
local function curve(r)
  local key = set.tightness .. "|" .. set.smooth
  if r.curve_key ~= key then
    local Sx = r.prep.S
    local n = #Sx
    local pts = math.min(n, 480)
    local arr = reaper.new_array(pts)
    local t = set.tightness / 100
    local lo, hi = 0, 0
    for k = 0, pts - 1 do
      local i = math.floor(k * (n - 1) / math.max(1, pts - 1)) + 1
      local v = t * (Sx[i] - (i - 1)) * S.HOP * 1000
      arr[k + 1] = v
      if v < lo then lo = v end
      if v > hi then hi = v end
    end
    r.curve, r.curve_key, r.curve_lim = arr, key, math.max(10, -lo, hi)
  end
  return r.curve, r.curve_lim
end

local function result_row(i, r)
  ImGui.PushID(ctx, i)
  ImGui.Text(ctx, r.label)
  if r.status == "done" then
    local was_avg, was_max = S.report(r, set)
    ImGui.TextColored(ctx, OK_COL, string.format("  Was off by %s on average (up to %s). %d stretch marker%s.",
      ms(was_avg), ms(was_max), r.markers or 0, r.markers == 1 and "" or "s"))
    if r.hit_limit then
      ImGui.TextColored(ctx, WARN_COL, "  Some parts hit the max shift: they may be further off than it allows. " ..
        "Raise Max shift in Settings and Align again.")
    end
    if r.used_ts then
      ImGui.TextColored(ctx, DIM_COL, string.format("  Only the time selection: %s to %s", tpos(r.r0), tpos(r.r1)))
    end
    local arr, lim = curve(r)
    ImGui.Text(ctx, "  ")
    ImGui.SameLine(ctx)
    ImGui.PlotLines(ctx, "##curve", arr, 0, string.format("timing change (±%d ms)", math.floor(lim + 0.5)), -lim, lim,
      470, 40)
    tip("How much the dub is moved along the take: above the middle = pulled earlier, below = pushed later")
  else
    ImGui.TextColored(ctx, ERR_COL, "  Not changed: " .. (r.message or r.status))
  end
  ImGui.PopID(ctx)
end

local function settings()
  if not ImGui.CollapsingHeader(ctx, "Settings") then return end
  local changed_live, released = false, false
  local function slider(label, key, lo, hi, fmt, help)
    ImGui.SetNextItemWidth(ctx, 220)
    local ch, v = ImGui.SliderInt(ctx, label, math.floor(set[key] + 0.5), lo, hi, fmt)
    if ch then set[key] = v end
    tip(help)
    if ImGui.IsItemDeactivatedAfterEdit(ctx) then released = true end
    return ch
  end
  slider("Max shift", "max_shift", 50, 500, "%d ms",
    "How far the dub may be from the guide at any point. Bigger values find bigger mistakes but can also " ..
    "match the wrong word. Takes effect when you Align again.")
  if slider("Marker precision", "tolerance", 2, 20, "%d ms",
    "How far off a word start may stay before it is worth another marker. Lower = tighter but more markers " ..
    "(each marker is a seam you might hear).") then
    changed_live = true
  end
  if slider("Max stretch", "max_stretch", 10, 100, "%d %%",
    "The most a sung piece between two markers may be sped up or slowed down. Gaps and breaths may go further " ..
    "(that is where big corrections go). Lower = more natural, but big timing differences are only partly fixed.") then
    changed_live = true
  end
  if slider("Smoothing", "smooth", 0, 100, "%d ms",
    "Evens out small wobbles in the timing path before markers are placed.") then
    changed_live = true
  end
  if slider("Smooth held notes", "held", 0, 100, "%d %%",
    "How much sung notes are kept at their normal speed. Stretching a held vowel, or changing its speed at a " ..
    "marker, is heard as a warble. Higher = smoother notes, word starts a little less tight. 0 = as in version 0.4.") then
    changed_live = true
  end
  do
    local ch, v = ImGui.Checkbox(ctx, "Put timing changes in consonants and breaths", (set.consonants or 1) ~= 0)
    if ch then
      set.consonants = v and 1 or 0
      changed_live, released = true, true
    end
    tip("s, sh, f, t, k and breaths are noise, and stretching noise is hard to hear. With this on, markers may go " ..
      "inside them and they take up as much of the timing change as they can, so the vowels around them can stay " ..
      "at normal speed.")
  end
  ImGui.SeparatorText(ctx, "Sound of the aligned takes")
  ImGui.SetNextItemWidth(ctx, 300)
  local cur = S.ENGINES[set.engine] and S.ENGINES[set.engine].label or S.ENGINES[1].label
  if ImGui.BeginCombo(ctx, "Stretch engine", cur) then
    for i, e in ipairs(S.ENGINES) do
      local available = i == 1 or S.engine_value(i) ~= nil
      ImGui.BeginDisabled(ctx, not available)
      if ImGui.Selectable(ctx, e.label .. (available and "" or "  (not in this REAPER)") .. "##eng" .. i,
          i == set.engine) then
        set.engine = i
        changed_live, released = true, true
      end
      ImGui.EndDisabled(ctx)
    end
    ImGui.EndCombo(ctx)
  end
  tip("How REAPER stretches the aligned takes. élastique Soloist is made for a single voice and usually " ..
    "blurs least. \"Leave as it is\" keeps each take's own setting (often the project default).\n" ..
    "Original (A/B) and Undo put each take's own setting back.")
  if slider("Marker crossfade", "fade", 3, 50, "%d ms",
    "How long REAPER crossfades at each stretch marker. Very short (REAPER's default is 2.5 ms) can click; " ..
    "longer is smoother but can blur a marker that sits on a loud note.") then
    changed_live = true
  end
  if ImGui.Button(ctx, "Restore defaults") then
    for k, v in pairs(S.defaults) do if k ~= "tightness" then set[k] = v end end
    changed_live, released = true, true
  end
  if changed_live and st.hearing == "fixed" and #st.results > 0 then
    resmooth()
    apply_all()
  end
  if released then
    S.save_settings(set)
    if #st.results > 0 and st.hearing == "fixed" then
      local name = "Alignus Sapiens: change settings"
      reaper.Undo_OnStateChange2(0, name)
      pushed(name, "settings")
    end
  end
end

local function frame()
  ImGui.SetNextWindowSize(ctx, 560, 0, ImGui.Cond_FirstUseEver)
  local visible, open = ImGui.Begin(ctx, SCRIPT_NAME, true, ImGui.WindowFlags_AlwaysAutoResize)
  if visible then
    ImGui.BeginDisabled(ctx, st.pending ~= nil)

    ImGui.AlignTextToFramePadding(ctx)
    if valid_tr(st.guide_tr) then
      local n = #S.audio_items(st.guide_tr)
      ImGui.Text(ctx, string.format("Guide: %s  (%d item%s)", S.track_label(st.guide_tr), n, n == 1 and "" or "s"))
      tip("The track the others follow (all its audio items). It is never changed.")
    else
      ImGui.TextColored(ctx, WARN_COL, "Guide: none")
    end
    ImGui.SameLine(ctx)
    if ImGui.Button(ctx, "Use selected track") then pick_guide() end
    tip("Make the track selected in REAPER the guide. The track under it is ticked to line up.")

    ImGui.AlignTextToFramePadding(ctx)
    ImGui.Text(ctx, "Line up:")
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 360)
    local trs = target_tracks()
    local preview = #trs == 0 and "choose tracks" or (#trs == 1 and S.track_label(trs[1]) or
      string.format("%d tracks: %s, …", #trs, S.track_label(trs[1])))
    if ImGui.BeginCombo(ctx, "##targets", preview, ImGui.ComboFlags_HeightLarge) then
      if ImGui.IsWindowAppearing(ctx) then refresh_candidates() end
      for i, c in ipairs(st.cands) do
        if valid_tr(c.tr) then
          ImGui.BeginDisabled(ctx, not c.audio)
          local ch, v = ImGui.Checkbox(ctx, c.label .. (c.audio and "" or "   (no audio)") .. "##t" .. i,
            st.targets[c.guid] == true)
          if ch then
            st.targets[c.guid] = v or nil
            ready_status()
          end
          ImGui.EndDisabled(ctx)
        end
      end
      ImGui.EndCombo(ctx)
    end
    tip("Tick every track to line up to the guide. The track under the guide comes first.\n" ..
      "Every audio item on a ticked track is aligned on its own.")

    local ts0, ts1 = S.time_selection()
    if ts0 then
      local ch, v = ImGui.Checkbox(ctx, string.format("Only the time selection (%s to %s)", tpos(ts0), tpos(ts1)),
        set.only_ts == true)
      if ch then set.only_ts = v end
      tip("Off: the whole of each take (where it overlaps the guide) is aligned.\n" ..
        "On: only the part inside the time selection; the rest of the take is left as it is.")
    else
      set.only_ts = false
    end

    ImGui.BeginDisabled(ctx, not (valid_tr(st.guide_tr) and #trs > 0))
    if ImGui.Button(ctx, #st.results > 0 and "Align again" or "Align", 120, 0) then queue_align() end
    ImGui.EndDisabled(ctx)
    ImGui.SameLine(ctx)
    ImGui.BeginDisabled(ctx, not can_reset())
    if ImGui.Button(ctx, "Reset to original") then reset_to_original() end
    ImGui.EndDisabled(ctx)
    tip("Put the takes back exactly as they were before Alignus Sapiens changed them: their own stretch markers, " ..
      "stretch engine and marker crossfade. Works after closing the window or reopening the project too.")
    ImGui.TextColored(ctx, st.status_col, st.status)

    if #st.results > 0 then
      ImGui.Separator(ctx)
      for i, r in ipairs(st.results) do
        if i > 1 then ImGui.Spacing(ctx) end
        result_row(i, r)
      end
      ImGui.Separator(ctx)

      ImGui.AlignTextToFramePadding(ctx)
      ImGui.Text(ctx, "Tightness")
      ImGui.SameLine(ctx)
      ImGui.SetNextItemWidth(ctx, 300)
      ImGui.BeginDisabled(ctx, st.hearing ~= "fixed")
      local ch, v = ImGui.SliderInt(ctx, "##tight", math.floor(set.tightness + 0.5), 0, 100, "%d %%")
      if ch then
        set.tightness = v
        apply_all()
      end
      tip("How closely the dubs follow the guide. 100 % = as close as the settings allow; 50 % = halfway; " ..
        "0 % = as recorded.\nCtrl+click to type a value.")
      if ImGui.IsItemDeactivatedAfterEdit(ctx) then
        S.save_settings(set)
        local name = string.format("Alignus Sapiens: tightness %d %%", set.tightness)
        reaper.Undo_OnStateChange2(0, name)
        pushed(name, "tightness")
      end
      ImGui.EndDisabled(ctx)
    end

    settings()

    if #st.results > 0 then
      ImGui.Separator(ctx)
      local label = st.hearing == "fixed" and "Hearing: aligned  (click for original)###ab"
        or "Hearing: ORIGINAL  (click for aligned)###ab"
      if ImGui.Button(ctx, label) then set_hearing(st.hearing == "fixed" and "orig" or "fixed") end
      ImGui.SameLine(ctx)
      if ImGui.Button(ctx, "Undo") then undo() end
      ImGui.SameLine(ctx)
      if ImGui.Button(ctx, "Close") then open = false end
      ImGui.TextColored(ctx, DIM_COL, "Whatever you hear when you close the window is what stays.")
    end
    ImGui.EndDisabled(ctx)
    ImGui.End(ctx)
  end

  if st.pending then
    st.wait = st.wait - 1
    if st.wait <= 0 then run_align() end
  end
  return open
end

local function loop()
  if reaper.GetExtState(S.EXT, "instance") ~= INSTANCE then return end
  local good, open = pcall(frame)
  if not good then
    reaper.ShowConsoleMsg("Alignus Sapiens error: " .. tostring(open) .. "\n")
    return
  end
  if open then reaper.defer(loop) end
end

pick_guide()
reaper.defer(loop)
