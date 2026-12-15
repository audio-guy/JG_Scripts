-- @description Set hardware outputs on selected tracks
-- @author Julius Gass
-- @version 1.0.0
-- @about
--   Assigns hardware outputs to the selected tracks, for example to prepare a
--   Virtual Soundcheck project before the target interface is connected.
--
--   Outputs beyond the current audio device's channel count are allowed. REAPER
--   keeps them in the project; they become audible once an interface with
--   enough outputs is connected. The preview marks them as not on the current device.
--
--   Assignment
--     Sequential: consecutive outputs starting at a chosen output, in track order.
--     Match record input: each track plays back to the output number of its
--     record input (In 5 -> Out 5, In 7/8 -> Out 7/8).
--
--   Width
--     Auto uses a stereo pair for tracks with a stereo record input, otherwise mono.
--     Mono outputs send track channel 1; stereo outputs send channels 1/2.
--
--   Existing hardware outputs of the selected tracks are replaced or kept.
--   Optionally disables the master send of the selected tracks and removes the
--   master track's hardware outputs. Settings are remembered. One undo step.
--   Requires ReaImGui.

local r = reaper
local M = {}

local TITLE = "JG Set HW Outputs To Selected Tracks"
local EXT = "JG_Set_HWOutputs_To_Selected_Tracks"
local MAX_OUTPUTS = 512 -- hardware output index bit 512 means ReaRoute
local SEND_MODES = { { value = 0, label = "Post-fader" },
                     { value = 3, label = "Post-FX (pre-fader)" },
                     { value = 1, label = "Pre-FX" } }
local WIDTHS = { { key = "auto", label = "Auto (from record input)" },
                 { key = "mono", label = "Mono" },
                 { key = "stereo", label = "Stereo" } }

M.MAX_OUTPUTS, M.SEND_MODES, M.WIDTHS = MAX_OUTPUTS, SEND_MODES, WIDTHS

-- ─── Pure logic ─────────────────────────────────────────────────────────────
function M.parse_input(value)
  local v = math.floor(tonumber(value) or -1)
  if v < 0 then return { kind = "none", label = "None" } end
  if v & 4096 ~= 0 then return { kind = "midi", label = "MIDI" } end
  local channel = v & 511
  if v & 512 ~= 0 then return { kind = "loopback", label = "Loopback " .. (channel + 1) } end
  if v & 2048 ~= 0 then return { kind = "multi", channel = channel, label = "Multichannel " .. (channel + 1) } end
  local stereo = v & 1024 ~= 0
  return { kind = "audio", channel = channel, stereo = stereo,
           label = stereo and string.format("In %d/%d", channel + 1, channel + 2)
                          or string.format("In %d", channel + 1) }
end

function M.output_label(first, stereo)
  if stereo then return string.format("Out %d/%d", first + 1, first + 2) end
  return string.format("Out %d", first + 1)
end

-- tracks: list of { track, number, name, rec_input }
-- opts: { mode = "sequential"|"match", start = 1-based, width = "auto"|"mono"|"stereo" }
function M.build_plan(tracks, opts, device_outputs)
  local rows, used = {}, {}
  local summary = { assigned = 0, skipped = 0, offline = 0, shared = 0 }
  local next_out = math.max(1, math.floor(opts.start or 1)) - 1
  for _, t in ipairs(tracks) do
    local input = M.parse_input(t.rec_input)
    local row = { track = t.track, number = t.number, name = t.name, input = input.label }
    local stereo
    if opts.width == "stereo" then stereo = true
    elseif opts.width == "mono" then stereo = false
    else stereo = input.kind == "audio" and input.stereo or false end
    local first
    if opts.mode == "match" then
      if input.kind == "audio" then first = input.channel
      else row.skip = "No audio record input" end
    else
      first = next_out
      next_out = next_out + (stereo and 2 or 1)
    end
    if first and first + (stereo and 2 or 1) > MAX_OUTPUTS then
      row.skip = string.format("Beyond output %d", MAX_OUTPUTS)
    end
    if row.skip then
      summary.skipped = summary.skipped + 1
    else
      row.first, row.stereo = first, stereo
      row.output = M.output_label(first, stereo)
      local last = first + (stereo and 1 or 0)
      row.offline = last >= (device_outputs or 0)
      for ch = first, last do
        if used[ch] then row.shared = true end
        used[ch] = true
      end
      summary.assigned = summary.assigned + 1
      if row.offline then summary.offline = summary.offline + 1 end
      if row.shared then summary.shared = summary.shared + 1 end
    end
    rows[#rows + 1] = row
  end
  return rows, summary
end

local function dst_value(row) return row.stereo and row.first or (1024 | row.first) end
local function src_value(row) return row.stereo and 0 or 1024 end

-- Applies a plan through the given REAPER API table. Returns counts and errors.
-- opts: { replace, send_mode, disable_main_send, clear_master }
function M.apply(api, rows, opts)
  local result = { assigned = 0, kept = 0, errors = {} }
  api.Undo_BeginBlock()
  api.PreventUIRefresh(1)
  if opts.clear_master then
    local master = api.GetMasterTrack(0)
    for i = api.GetTrackNumSends(master, 1) - 1, 0, -1 do api.RemoveTrackSend(master, 1, i) end
  end
  for _, row in ipairs(rows) do
    if not row.skip then
      local tr, dst, src = row.track, dst_value(row), src_value(row)
      local exists = false
      if opts.replace then
        for i = api.GetTrackNumSends(tr, 1) - 1, 0, -1 do api.RemoveTrackSend(tr, 1, i) end
      else
        for i = 0, api.GetTrackNumSends(tr, 1) - 1 do
          if math.floor(api.GetTrackSendInfo_Value(tr, 1, i, "I_DSTCHAN")) == dst
            and math.floor(api.GetTrackSendInfo_Value(tr, 1, i, "I_SRCCHAN")) == src then
            exists = true
          end
        end
      end
      if exists then
        result.kept = result.kept + 1
      else
        local idx = api.CreateTrackSend(tr, nil)
        if not idx or idx < 0 then
          result.errors[#result.errors + 1] = row.name .. ": could not create a hardware output"
        else
          api.SetTrackSendInfo_Value(tr, 1, idx, "I_SRCCHAN", src)
          api.SetTrackSendInfo_Value(tr, 1, idx, "I_DSTCHAN", dst)
          api.SetTrackSendInfo_Value(tr, 1, idx, "I_SENDMODE", opts.send_mode or 0)
          local actual = math.floor(api.GetTrackSendInfo_Value(tr, 1, idx, "I_DSTCHAN"))
          if actual ~= dst then
            result.errors[#result.errors + 1] = string.format(
              "%s: REAPER kept destination %d instead of %s", row.name, actual, row.output)
          else
            result.assigned = result.assigned + 1
          end
        end
      end
      if opts.disable_main_send then api.SetMediaTrackInfo_Value(tr, "B_MAINSEND", 0) end
    end
  end
  api.PreventUIRefresh(-1)
  api.Undo_EndBlock("Set hardware outputs on selected tracks", -1)
  api.TrackList_AdjustWindows(false)
  api.UpdateArrange()
  return result
end

if ({...})[1] == "__test" then return M end

-- ─── REAPER UI ──────────────────────────────────────────────────────────────
if not r.ImGui_CreateContext then
  r.ShowMessageBox("This script requires the ReaImGui extension.\nInstall it via ReaPack: ReaTeam Extensions.", TITLE, 0)
  return
end

local function load_setting(key, default)
  local v = r.GetExtState(EXT, key)
  return v ~= "" and v or default
end
local settings = {
  mode = load_setting("mode", "sequential"),
  start = tonumber(load_setting("start", "1")) or 1,
  width = load_setting("width", "auto"),
  replace = load_setting("replace", "1") == "1",
  send_mode = tonumber(load_setting("send_mode", "0")) or 0,
  disable_main_send = load_setting("disable_main_send", "0") == "1",
  clear_master = load_setting("clear_master", "0") == "1",
}
local function save_settings()
  r.SetExtState(EXT, "mode", settings.mode, true)
  r.SetExtState(EXT, "start", tostring(settings.start), true)
  r.SetExtState(EXT, "width", settings.width, true)
  r.SetExtState(EXT, "replace", settings.replace and "1" or "0", true)
  r.SetExtState(EXT, "send_mode", tostring(settings.send_mode), true)
  r.SetExtState(EXT, "disable_main_send", settings.disable_main_send and "1" or "0", true)
  r.SetExtState(EXT, "clear_master", settings.clear_master and "1" or "0", true)
end

local function selected_tracks()
  local list = {}
  for i = 0, r.CountSelectedTracks(0) - 1 do
    local tr = r.GetSelectedTrack(0, i)
    local _, name = r.GetTrackName(tr)
    list[#list + 1] = { track = tr, name = name,
                        number = math.floor(r.GetMediaTrackInfo_Value(tr, "IP_TRACKNUMBER")),
                        rec_input = r.GetMediaTrackInfo_Value(tr, "I_RECINPUT") }
  end
  return list
end

local function index_of(list, pred)
  for i, v in ipairs(list) do if pred(v) then return i end end
  return 1
end
local function combo_items(list)
  local labels = {}
  for _, v in ipairs(list) do labels[#labels + 1] = v.label end
  return table.concat(labels, "\0") .. "\0"
end

local ctx = r.ImGui_CreateContext(TITLE)
local WARN = 0xE0A040FF
local status, status_is_error = "", false

local function draw_options()
  local changed = false
  r.ImGui_AlignTextToFramePadding(ctx); r.ImGui_Text(ctx, "Assign"); r.ImGui_SameLine(ctx, 90)
  if r.ImGui_RadioButton(ctx, "Sequential from", settings.mode == "sequential") then
    settings.mode, changed = "sequential", true
  end
  r.ImGui_SameLine(ctx)
  if settings.mode ~= "sequential" then r.ImGui_BeginDisabled(ctx, true) end
  r.ImGui_SetNextItemWidth(ctx, 90)
  local rv, start = r.ImGui_InputInt(ctx, "##start", settings.start, 1, 8)
  if rv then settings.start, changed = math.max(1, math.min(MAX_OUTPUTS, start)), true end
  if settings.mode ~= "sequential" then r.ImGui_EndDisabled(ctx) end
  r.ImGui_SameLine(ctx, 0, 16)
  if r.ImGui_RadioButton(ctx, "Match record input", settings.mode == "match") then
    settings.mode, changed = "match", true
  end

  r.ImGui_AlignTextToFramePadding(ctx); r.ImGui_Text(ctx, "Width"); r.ImGui_SameLine(ctx, 90)
  r.ImGui_SetNextItemWidth(ctx, 220)
  local wi = index_of(WIDTHS, function(w) return w.key == settings.width end)
  local wrv, wsel = r.ImGui_Combo(ctx, "##width", wi - 1, combo_items(WIDTHS))
  if wrv then settings.width, changed = WIDTHS[wsel + 1].key, true end

  r.ImGui_AlignTextToFramePadding(ctx); r.ImGui_Text(ctx, "Send"); r.ImGui_SameLine(ctx, 90)
  r.ImGui_SetNextItemWidth(ctx, 220)
  local si = index_of(SEND_MODES, function(m) return m.value == settings.send_mode end)
  local srv, ssel = r.ImGui_Combo(ctx, "##sendmode", si - 1, combo_items(SEND_MODES))
  if srv then settings.send_mode, changed = SEND_MODES[ssel + 1].value, true end

  r.ImGui_AlignTextToFramePadding(ctx); r.ImGui_Text(ctx, "Existing"); r.ImGui_SameLine(ctx, 90)
  if r.ImGui_RadioButton(ctx, "Replace hardware outputs", settings.replace) then
    settings.replace, changed = true, true
  end
  r.ImGui_SameLine(ctx)
  if r.ImGui_RadioButton(ctx, "Keep and add", not settings.replace) then
    settings.replace, changed = false, true
  end

  local crv, v = r.ImGui_Checkbox(ctx, "Disable master send on these tracks", settings.disable_main_send)
  if crv then settings.disable_main_send, changed = v, true end
  crv, v = r.ImGui_Checkbox(ctx, "Remove master track hardware outputs", settings.clear_master)
  if crv then settings.clear_master, changed = v, true end
  if changed then save_settings() end
end

local function draw_plan(rows, footer_h)
  local flags = r.ImGui_TableFlags_RowBg() | r.ImGui_TableFlags_ScrollY()
              | r.ImGui_TableFlags_BordersOuter() | r.ImGui_TableFlags_SizingStretchProp()
  local _, avail_h = r.ImGui_GetContentRegionAvail(ctx)
  if not r.ImGui_BeginTable(ctx, "plan", 4, flags, 0, math.max(80, avail_h - footer_h)) then return end
  r.ImGui_TableSetupScrollFreeze(ctx, 0, 1)
  r.ImGui_TableSetupColumn(ctx, "#", r.ImGui_TableColumnFlags_WidthFixed(), 32)
  r.ImGui_TableSetupColumn(ctx, "Track", r.ImGui_TableColumnFlags_WidthStretch(), 3)
  r.ImGui_TableSetupColumn(ctx, "Record input", r.ImGui_TableColumnFlags_WidthStretch(), 2)
  r.ImGui_TableSetupColumn(ctx, "Output", r.ImGui_TableColumnFlags_WidthStretch(), 3)
  r.ImGui_TableHeadersRow(ctx)
  for _, row in ipairs(rows) do
    r.ImGui_TableNextRow(ctx)
    r.ImGui_TableNextColumn(ctx); r.ImGui_Text(ctx, tostring(row.number))
    r.ImGui_TableNextColumn(ctx); r.ImGui_Text(ctx, row.name)
    r.ImGui_TableNextColumn(ctx); r.ImGui_Text(ctx, row.input)
    r.ImGui_TableNextColumn(ctx)
    if row.skip then
      r.ImGui_TextDisabled(ctx, "Skipped: " .. row.skip)
    else
      local note = {}
      if row.offline then note[#note + 1] = "not on current device" end
      if row.shared then note[#note + 1] = "shared" end
      local text = row.output .. (#note > 0 and ("  (" .. table.concat(note, ", ") .. ")") or "")
      if row.shared then r.ImGui_TextColored(ctx, WARN, text)
      elseif row.offline then r.ImGui_TextDisabled(ctx, text)
      else r.ImGui_Text(ctx, text) end
    end
  end
  r.ImGui_EndTable(ctx)
end

local function apply(rows)
  local result = M.apply(r, rows, settings)
  if #result.errors > 0 then
    status, status_is_error = table.concat(result.errors, "\n"), true
  else
    local parts = { string.format("Set %d hardware output%s.", result.assigned, result.assigned == 1 and "" or "s") }
    if result.kept > 0 then parts[#parts + 1] = string.format("%d already present.", result.kept) end
    status, status_is_error = table.concat(parts, " "), false
  end
end

-- A previous Apply result stays visible until the selection or settings change.
local status_key
local function clear_stale_status(tracks)
  local key = { settings.mode, settings.start, settings.width, settings.send_mode,
                settings.replace and 1 or 0, settings.disable_main_send and 1 or 0,
                settings.clear_master and 1 or 0 }
  for _, t in ipairs(tracks) do key[#key + 1] = tostring(t.track) end
  key = table.concat(key, "|")
  if status_key and key ~= status_key then status = "" end
  status_key = key
end

local function loop()
  r.ImGui_SetNextWindowSize(ctx, 600, 520, r.ImGui_Cond_FirstUseEver())
  local visible, open = r.ImGui_Begin(ctx, TITLE, true, r.ImGui_WindowFlags_NoCollapse())
  if visible then
    local device_outputs = r.GetNumAudioOutputs()
    local tracks = selected_tracks()
    clear_stale_status(tracks)
    local rows, summary = M.build_plan(tracks, settings, device_outputs)

    r.ImGui_Text(ctx, string.format("Selected tracks: %d", #tracks))
    r.ImGui_SameLine(ctx, 0, 24)
    r.ImGui_TextDisabled(ctx, string.format("Current device: %d output%s",
      device_outputs, device_outputs == 1 and "" or "s"))
    r.ImGui_Separator(ctx)
    draw_options()
    r.ImGui_Spacing(ctx)

    local line_h = r.ImGui_GetTextLineHeightWithSpacing(ctx)
    local footer_h = r.ImGui_GetFrameHeightWithSpacing(ctx) + line_h * 2 + 8
    draw_plan(rows, footer_h)

    local message, color
    if status ~= "" then
      message, color = status, status_is_error and 0xFF6060FF or nil
    elseif #tracks == 0 then
      message = "Select tracks in REAPER."
    elseif summary.assigned == 0 then
      message, color = "No track can be assigned with these settings.", WARN
    else
      local parts = { string.format("%d track%s to assign", summary.assigned, summary.assigned == 1 and "" or "s") }
      if summary.skipped > 0 then parts[#parts + 1] = string.format("%d skipped", summary.skipped) end
      if summary.offline > 0 then
        parts[#parts + 1] = string.format("%d not on current device (kept in project)", summary.offline)
      end
      if summary.shared > 0 then parts[#parts + 1] = string.format("%d share an output", summary.shared) end
      message = table.concat(parts, " · ")
      if summary.shared > 0 then color = WARN end
    end
    if color then r.ImGui_TextColored(ctx, color, message) else r.ImGui_TextWrapped(ctx, message) end

    if summary.assigned == 0 then r.ImGui_BeginDisabled(ctx, true) end
    if r.ImGui_Button(ctx, "Apply", 100, 0) then apply(rows) end
    if summary.assigned == 0 then r.ImGui_EndDisabled(ctx) end
    r.ImGui_SameLine(ctx)
    if r.ImGui_Button(ctx, "Close", 100, 0) then open = false end

    if r.ImGui_IsWindowFocused(ctx, r.ImGui_FocusedFlags_RootAndChildWindows())
      and r.ImGui_IsKeyPressed(ctx, r.ImGui_Key_Escape()) then open = false end
    r.ImGui_End(ctx)
  end
  if open then r.defer(loop) end
end

r.defer(loop)
