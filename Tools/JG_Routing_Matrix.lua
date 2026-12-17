-- @description Routing Matrix: hardware input and output patchbay
-- @author Julius Gass
-- @version 1.8.0
-- @about
--   A patchbay for record inputs and hardware outputs of all tracks, independent
--   of the connected audio interface. Prepare a Virtual Soundcheck or live
--   recording project with 64 channels on a laptop with 2.
--
--   Views
--     List: one row per track with its input, hardware outputs, send mode, master
--     send, record arm (right-click: record mode) and monitoring. Click the Track, Input or Hardware outputs
--     header to sort (a third click restores the folder tree).
--     Click a Send/Master/Arm/Monitor cell to change it (all selected tracks when
--     the row is selected) or press and drag across rows to change them too.
--     Matrix: a crossbar of tracks against input or output channels. Click a
--     crosspoint to patch mono, Alt-click or drag across two channels for stereo,
--     across three or more for multichannel (even widths, up to 128). Multichannel
--     inputs set the track channel count to their width (REAPER derives the input
--     width from it), unless outputs, sends or receives use higher track channels;
--     outputs only raise it. Drag down across tracks to patch channels in sequence
--     (Alt: stereo pairs).
--     A drag that starts on a patch resizes it when it moves sideways in the row
--     (the end nearest the grabbed cell follows), and removes along the same 1:1
--     diagonal when it goes down.
--     Right-drag selects patches with a lasso; Delete or Backspace removes them. Right-click
--     an output to edit it. The cell pickers offer Mono, Stereo and Multi too.
--     Output colours and the Send column show the send mode.
--
--   Locks: the lock beside a track's input or outputs (list) or its name (matrix,
--   for the side shown) makes that patch read-only in the tool. Drags, bulk
--   assigns, shifts, Delete and Outputs follow skip it; edits are refused until it
--   is unlocked. Use it for folder and utility tracks or patches that must stay.
--   If the patch changes in REAPER itself, the lock turns orange and a notice stays
--   until the change is restored or accepted. Locks are stored with the track.
--
--   Every change is written to REAPER immediately as one undo step.
--   Click an Input, output or + cell to change it. On a selected row the click
--   changes all selected tracks that pass the filter, in project order: Assign
--   (sequential, same channel or same as input; hover a channel to preview in
--   the table, click to apply; "Outputs follow" sets the main outputs to the same
--   channels). Right-drag selects Input/output cells in the list or patches in the
--   matrix: Alt+Left/Right (or dragging a selected patch) moves them, Delete
--   clears them. Without a selection Alt+Left/Right shifts the selected tracks'
--   channels (list: inputs, Alt+Shift outputs; matrix: the visible side), and
--   Delete in the matrix removes their patches after confirmation. New outputs
--   take the send mode of the track's existing outputs. Drags skip folder tracks. Selection is shared with REAPER. Folders collapse in the tool
--   only; clicking a folder selects its contents too.
--
--   Channels beyond the current device are kept in the project and become
--   active once an interface with enough channels is connected.
--
--   Shortcuts (window focused): Cmd+1/Cmd+2 list/matrix, Alt+Left/Right shift, Cmd+Z / Cmd+Shift+Z
--   REAPER undo/redo, Cmd+A select all visible tracks, Cmd+F search, Esc clear
--   search, Space play/stop, arrows move the selection (Shift extends).
--
--   Requires ReaImGui 0.10 or newer.

local VERSION = "1.8.0"
local M = { VERSION = VERSION }
local MAX_CH = 512
local MAX_WIDTH = 128 -- REAPER tracks have at most 128 channels
local EXT = "JG_Routing_Matrix"
local MASTER = "MASTER"
M.MAX_CH = MAX_CH
M.MAX_WIDTH = MAX_WIDTH
-- ═══════════════════════════════════════════════════════════════════════════
--  Core: pure routing model (no REAPER UI)
-- ═══════════════════════════════════════════════════════════════════════════

local function int(v)
  v = tonumber(v) or 0
  return v >= 0 and math.floor(v + 0.5) or -math.floor(-v + 0.5)
end
M.int = int

local function copy(v)
  if type(v) ~= "table" then return v end
  local t = {}
  for k, x in pairs(v) do t[k] = copy(x) end
  return t
end
M.copy = copy

-- Record input --------------------------------------------------------------
function M.parse_input(raw, nchan)
  local v = int(raw)
  if v < 0 then return { kind = "none" } end
  if v & 4096 ~= 0 then
    return { kind = "midi", device = (v >> 5) & 63, channel = v & 31 }
  end
  local ch = v & 1023
  if ch >= 512 then return { kind = "loopback", ch = ch - 512 } end
  if v & 2048 ~= 0 then return { kind = "multi", ch = ch, width = math.max(2, nchan or 2) } end
  local stereo = v & 1024 ~= 0
  return { kind = "audio", ch = ch, width = stereo and 2 or 1, stereo = stereo }
end

-- Wider than stereo is a multichannel input: REAPER takes its width from the track's
-- channel count, see M.fit_nchan.
function M.encode_input(ch, width)
  if width > 2 then return ch | 2048 end
  return ch | (width == 2 and 1024 or 0)
end

-- Multichannel patches come in even widths (track channels and hardware output
-- channel counts are even in REAPER): 3 -> 4, 5 -> 6, at most MAX_WIDTH.
function M.even_width(n)
  if n <= 2 then return n end
  return math.min(MAX_WIDTH, n + n % 2)
end

function M.ch_label(ch, width)
  if width == 1 then return tostring(ch + 1) end
  if width == 2 then return string.format("%d/%d", ch + 1, ch + 2) end
  return string.format("%d-%d", ch + 1, ch + width)
end

function M.input_label(raw, nchan, midi_name)
  local p = M.parse_input(raw, nchan)
  if p.kind == "none" then return "None", p end
  if p.kind == "audio" then return "In " .. M.ch_label(p.ch, p.width), p end
  if p.kind == "multi" then return "In " .. M.ch_label(p.ch, p.width) .. " (multi)", p end
  if p.kind == "loopback" then return "Loopback " .. (p.ch + 1), p end
  local dev = p.device == 63 and "All MIDI" or p.device == 62 and "VKB"
    or (midi_name and midi_name(p.device)) or ("MIDI " .. (p.device + 1))
  return dev .. (p.channel == 0 and "" or (" ch " .. p.channel)), p
end

-- Hardware outputs ------------------------------------------------------------
-- An output: { ch, width, src_ch, src_none, mode, vol, mute, rearoute, idx }
-- idx is the REAPER send index it was read from (nil for new outputs).
function M.decode_out(dst, src, mode, vol, mute, idx)
  dst, src = int(dst), int(src)
  local o = { idx = idx, mode = int(mode), vol = tonumber(vol) or 1,
              mute = (tonumber(mute) or 0) ~= 0, rearoute = dst & 512 ~= 0, ch = dst & 511 }
  if src < 0 then
    o.src_none, o.src_ch, o.width = true, 0, (dst & 1024 ~= 0) and 1 or 2
  else
    local code = src >> 10
    o.src_ch = src & 1023
    o.width = code == 0 and 2 or code == 1 and 1 or code * 2
    -- a stereo source mixed to a mono output, or mono to a pair: kept as read while
    -- the width stays the same
    o.dst_mono, o.read_width = dst & 1024 ~= 0, o.width
  end
  return o
end

function M.encode_out(o)
  local mono = o.width == 1
  if o.read_width == o.width then mono = o.dst_mono end
  local dst = o.ch | (o.rearoute and 512 or 0) | (mono and 1024 or 0)
  local src = -1
  if not o.src_none then
    local code = o.width == 1 and 1 or o.width == 2 and 0 or o.width // 2
    src = o.src_ch | (code << 10)
  end
  return dst, src
end

function M.new_out(ch, width, mode)
  return { ch = ch, width = width, src_ch = 0, mode = mode or 0, vol = 1, mute = false }
end

local MODE_SHORT = { [1] = "pre-FX", [3] = "post-FX" }
function M.out_label(o)
  if o.rearoute then return "ReaRoute " .. M.ch_label(o.ch, o.width) end
  local s = "Out " .. M.ch_label(o.ch, o.width)
  if o.src_none then s = "(no audio) " .. s
  elseif o.src_ch ~= 0 then s = M.ch_label(o.src_ch, o.width) .. " > " .. s end
  if MODE_SHORT[o.mode] then s = s .. " · " .. MODE_SHORT[o.mode] end
  return s
end

function M.ser(prop, v)
  if prop == "lock_in" or prop == "lock_out" then return v or "" end
  if prop ~= "outs" then return tostring(int(v)) end
  local parts = {}
  for _, o in ipairs(v) do
    local dst, src = M.encode_out(o)
    parts[#parts + 1] = string.format("%d,%d,%d,%.6f,%d", dst, src, o.mode, o.vol, o.mute and 1 or 0)
  end
  return table.concat(parts, ";")
end

-- Channel text: "5" mono, "5/6" or "5s" stereo, "1-8" multichannel (1-based, as
-- typed by the user; multichannel widths are rounded up to even)
function M.parse_channel_text(text)
  text = (text or ""):gsub("%s", ""):lower()
  local a, b = text:match("^(%d+)/(%d+)$")
  local ch, width
  local ma, mb = text:match("^(%d+)%-(%d+)$")
  if ma then
    ch, width = tonumber(ma) - 1, tonumber(mb) - tonumber(ma) + 1
    if width < 1 or width > MAX_WIDTH then return nil end
    width = M.even_width(width)
  elseif a then
    ch, width = tonumber(a) - 1, 2
    if tonumber(b) ~= tonumber(a) + 1 then return nil end
  else
    a = text:match("^(%d+)s$")
    if a then ch, width = tonumber(a) - 1, 2
    else
      a = text:match("^(%d+)$")
      if not a then return nil end
      ch, width = tonumber(a) - 1, 1
    end
  end
  if ch < 0 or ch + width > MAX_CH then return nil end
  return ch, width
end

-- nchan first: a multichannel input or output needs the track channels in place
local PROPS = { "nchan", "input", "arm", "mon", "mainsend", "recmode", "outs", "lock_in", "lock_out" }
M.PROPS = PROPS

-- Locks ---------------------------------------------------------------------------
-- A locked side (input, or hardware outputs) of a track is read-only in the tool:
-- gestures and bulk actions skip it and direct edits are refused. The lock holds the
-- patch it protects (M.patch_sig), so a change made in REAPER itself stays flagged
-- until it is restored or accepted. Stored with the track (P_EXT): it follows the
-- track and REAPER's undo. Send mode, volume and mute are not part of the patch.
local LOCK_PROP = { ["in"] = "lock_in", out = "lock_out" }
M.LOCK_PROP = LOCK_PROP
M.LOCK_KEY = { lock_in = "P_EXT:JG_Routing_Matrix_lock_in", lock_out = "P_EXT:JG_Routing_Matrix_lock_out" }

function M.patch_sig(t, side)
  if side == "in" then
    local v = int(t.input)
    local p = M.parse_input(v, t.nchan)
    return "in:" .. v .. (p.kind == "multi" and (":" .. p.width) or "")
  end
  local parts = {}
  for _, o in ipairs(t.outs or {}) do
    local dst, src = M.encode_out(o)
    parts[#parts + 1] = dst .. "," .. src
  end
  return "out:" .. table.concat(parts, ";")
end

-- The patch a side is locked to, or nil when it is not locked.
function M.lock_of(t, side)
  local v = t[LOCK_PROP[side]]
  if v and v ~= "" then return v end
end
function M.locked(t, side) return M.lock_of(t, side) ~= nil end
-- The patch in REAPER differs from the locked one (changed outside the tool).
function M.lock_changed(t, side)
  local v = M.lock_of(t, side)
  return v ~= nil and v ~= M.patch_sig(t, side)
end

-- The locked patch as a track view { input, nchan } or { outs } for labels.
function M.lock_view(t, side)
  local v = M.lock_of(t, side)
  if not v then return nil end
  if side == "in" then
    local raw, w = v:match("^in:(%-?%d+):?(%d*)$")
    return { input = tonumber(raw) or -1, nchan = tonumber(w) or t.nchan }
  end
  local outs, i = {}, 0
  for dst, src in v:sub(5):gmatch("(%-?%d+),(%-?%d+)") do
    i = i + 1
    local cur = t.outs[i]
    outs[i] = M.decode_out(dst, src, cur and cur.mode or M.inherit_mode(t), cur and cur.vol or 1,
      cur and cur.mute and 1 or 0, cur and cur.idx)
  end
  return { outs = outs }
end

-- Changes that put the locked patch back (send mode, volume and mute of outputs that
-- still exist are kept).
function M.lock_restore(t, side)
  local view = M.lock_view(t, side)
  if not view then return {} end
  if side == "in" then
    local changes = {}
    if M.parse_input(view.input, view.nchan).kind == "multi" and view.nchan ~= t.nchan then
      changes[1] = { guid = t.guid, prop = "nchan", value = view.nchan }
    end
    changes[#changes + 1] = { guid = t.guid, prop = "input", value = view.input }
    return changes
  end
  return { { guid = t.guid, prop = "outs", value = view.outs } }
end

-- Drop changes that would alter a locked patch. Returns kept changes and the names
-- of the tracks that were protected.
function M.guard_locks(by_guid, changes)
  local kept, blocked, seen = {}, {}, {}
  for _, c in ipairs(changes) do
    local t = by_guid[c.guid]
    local ok = true
    if t and c.prop == "input" and M.locked(t, "in") then
      ok = int(c.value) == int(t.input)
    elseif t and c.prop == "nchan" and M.locked(t, "in") then
      ok = M.parse_input(t.input, t.nchan).kind ~= "multi" or int(c.value) == int(t.nchan)
    elseif t and c.prop == "outs" and M.locked(t, "out") then
      ok = M.patch_sig({ outs = c.value }, "out") == M.patch_sig(t, "out")
    end
    if ok then kept[#kept + 1] = c
    elseif not seen[t.guid] then seen[t.guid] = true; blocked[#blocked + 1] = t.name end
  end
  return kept, blocked
end

-- Overlay prospective changes (bulk action preview) on an effective view.
function M.overlay(eff, master, changes)
  if not changes or #changes == 0 then return eff, master end
  local by = {}
  for _, c in ipairs(changes) do
    by[c.guid] = by[c.guid] or {}
    by[c.guid][c.prop] = c.value
  end
  local function view(t)
    local p = by[t.guid]
    if not p then return t end
    local e = setmetatable({}, { __index = t })
    for k, v in pairs(p) do e[k] = v end
    return e
  end
  local out = {}
  for i, t in ipairs(eff) do out[i] = view(t) end
  return out, master and view(master) or nil
end

-- Channel usage and per-track flags ------------------------------------------
local function out_channels(o)
  if o.rearoute then return nil end
  return o.ch, o.ch + o.width - 1
end

function M.analyze(eff, master)
  local a = { ins = {}, outs = {}, max_in = 0, max_out = 0, track = {} }
  local function use(map, ch, t)
    local u = map[ch]
    if not u then u = {}; map[ch] = u end
    u[#u + 1] = t
  end
  local function add(t)
    if not t.master then
      local p = M.parse_input(t.input, t.nchan)
      if p.kind == "audio" or p.kind == "multi" then
        for ch = p.ch, p.ch + p.width - 1 do use(a.ins, ch, t) end
        a.max_in = math.max(a.max_in, p.ch + p.width)
      end
    end
    for _, o in ipairs(t.outs) do
      local first, last = out_channels(o)
      if first then
        for ch = first, last do use(a.outs, ch, t) end
        a.max_out = math.max(a.max_out, last + 1)
      end
    end
  end
  if master then add(master) end
  for _, t in ipairs(eff) do add(t) end
  local function flags(t)
    local f = { collision = false, in_dup = false, max_in = 0, max_out = 0 }
    if not t.master then
      local p = M.parse_input(t.input, t.nchan)
      if p.kind == "audio" or p.kind == "multi" then
        f.max_in = p.ch + p.width
        for ch = p.ch, p.ch + p.width - 1 do
          if #a.ins[ch] > 1 then f.in_dup = true end
        end
      end
    end
    f.out_collision = {}
    for i, o in ipairs(t.outs) do
      local first, last = out_channels(o)
      if first then
        f.max_out = math.max(f.max_out, last + 1)
        for ch = first, last do
          if #a.outs[ch] > 1 then f.collision = true; f.out_collision[i] = true end
        end
      end
    end
    a.track[t.guid] = f
  end
  if master then flags(master) end
  for _, t in ipairs(eff) do flags(t) end
  return a
end

function M.auto_target(max_used, device)
  local n = math.max(8, device or 0, max_used or 0)
  return math.min(MAX_CH, math.ceil(n / 8) * 8)
end

-- Channels offered for patching: the target size and always one free block of 8
-- beyond the highest used channel; reach (a running matrix drag) extends it further.
function M.view_channels(target, used, reach)
  local n = math.max(target or 0, math.ceil((used or 0) / 8) * 8 + 8, reach or 0)
  return math.min(MAX_CH, n)
end

-- Filtering and display rows --------------------------------------------------
function M.descendants(tracks, guid)
  local set, inside, base = {}, false, nil
  for _, t in ipairs(tracks) do
    if inside then
      if t.depth <= base then break end
      set[t.guid] = true
    elseif t.guid == guid then
      inside, base = true, t.depth
      set[t.guid] = true
    end
  end
  return set
end

function M.filter_active(f)
  return (f.search or "") ~= "" or f.folder ~= nil or f.items ~= nil or f.armed or f.no_input
    or f.no_out or f.collision or f.beyond_target or f.beyond_device or f.hide_folders or f.send ~= nil
end

-- f: { search, folder (guid), items ("with"|"without"), armed, no_input, no_out,
--      collision, beyond_target, beyond_device, hide_folders, send (send mode of an output) }
-- env: { analysis, target_in, target_out, device_in, device_out, folder_set }
function M.passes(t, f, env)
  if t.master then return true end
  local search = (f.search or ""):lower()
  if search ~= "" then
    local name, hit = t.name:lower(), false
    for term in search:gmatch("%S+") do
      if name:find(term, 1, true) then hit = true; break end
    end
    if not hit then return false end
  end
  if env.folder_set and not env.folder_set[t.guid] then return false end
  if f.items == "with" and not t.has_items then return false end
  if f.items == "without" and t.has_items then return false end
  if f.armed and int(t.arm) == 0 then return false end
  local p = M.parse_input(t.input, t.nchan)
  if f.no_input and p.kind ~= "none" then return false end
  if f.no_out and #t.outs > 0 then return false end
  if f.send ~= nil then
    local hit = false
    for _, o in ipairs(t.outs) do if not o.rearoute and o.mode == f.send then hit = true end end
    if not hit then return false end
  end
  if f.hide_folders and t.folder then return false end
  local fl = env.analysis.track[t.guid]
  if f.collision and not fl.collision then return false end
  if f.beyond_target and not (fl.max_in > env.target_in or fl.max_out > env.target_out) then return false end
  if f.beyond_device and not (fl.max_in > env.device_in or fl.max_out > env.device_out) then return false end
  return true
end

-- Returns display rows { t, context } plus pass set. Ancestors of matching tracks
-- are shown as dimmed context rows while filtering (unless folders are hidden).
function M.build_rows(eff, f, env, collapsed)
  local pass, has_match = {}, {}
  local by, active = {}, M.filter_active(f)
  for _, t in ipairs(eff) do by[t.guid] = t end
  for _, t in ipairs(eff) do
    if M.passes(t, f, env) then
      pass[t.guid] = true
      local parent = t.parent
      while parent do
        has_match[parent] = true
        parent = by[parent] and by[parent].parent
      end
    end
  end
  local rows, flat = {}, f.hide_folders
  for _, t in ipairs(eff) do
    local hidden = false
    if not flat then
      local parent = t.parent
      while parent do
        if collapsed[parent] then hidden = true; break end
        parent = by[parent] and by[parent].parent
      end
    end
    local show = pass[t.guid] or (active and not flat and t.folder and has_match[t.guid])
    if show and not hidden then
      rows[#rows + 1] = { t = t, context = not pass[t.guid], depth = flat and 0 or t.depth }
    end
  end
  return rows, pass
end

-- Flat rows of the tracks that pass the filter, sorted by "name", "input" or "output"
-- (lowest hardware output). Tracks without that value stay at the end either way.
function M.sorted_rows(tracks, pass, key, descending)
  local list, vals = {}, {}
  for _, t in ipairs(tracks) do
    if pass[t.guid] then
      list[#list + 1] = t
      local v
      if key == "name" then
        v = t.name:lower()
      elseif key == "input" then
        local p = M.parse_input(t.input, t.nchan)
        if p.kind == "audio" or p.kind == "multi" then v = p.ch end
      else
        for _, o in ipairs(t.outs) do if not o.rearoute then v = math.min(v or o.ch, o.ch) end end
      end
      vals[t.guid] = v
    end
  end
  table.sort(list, function(a, b)
    local va, vb = vals[a.guid], vals[b.guid]
    if va == nil or vb == nil then
      if va == vb then return a.index < b.index end
      return vb == nil
    end
    if va ~= vb then
      if descending then return va > vb end
      return va < vb
    end
    return a.index < b.index
  end)
  local rows = {}
  for i, t in ipairs(list) do rows[i] = { t = t, depth = 0 } end
  return rows
end

-- Tracks affected by bulk actions: selected and passing the filter, plus the
-- master if it is selected.
function M.scope(eff, master, pass, collapsed)
  local by = {}
  for _, t in ipairs(eff) do by[t.guid] = t end
  local s = { tracks = {}, selected = 0, filtered_out = 0, in_collapsed = 0 }
  if master and master.selected then s.tracks[#s.tracks + 1] = master end
  for _, t in ipairs(eff) do
    if t.selected then
      s.selected = s.selected + 1
      if pass[t.guid] then
        s.tracks[#s.tracks + 1] = t
        local parent = t.parent
        while parent do
          if collapsed[parent] then s.in_collapsed = s.in_collapsed + 1; break end
          parent = by[parent] and by[parent].parent
        end
      else
        s.filtered_out = s.filtered_out + 1
      end
    end
  end
  return s
end

-- Bulk operations -------------------------------------------------------------
-- Each returns changes = { {guid, prop, value}, ... } or nil, error message.
local function first_hw(outs)
  for i, o in ipairs(outs) do if not o.rearoute then return i end end
end

local function with_primary(outs, ch, width)
  local list = copy(outs)
  local i = first_hw(list)
  if i then
    local o = list[i]
    o.ch, o.width, o.src_ch, o.src_none = ch, width, 0, false
  else
    list[#list + 1] = M.new_out(ch, width)
  end
  return list
end

local function names(list, limit)
  limit = limit or 4
  local out = {}
  for i = 1, math.min(#list, limit) do out[i] = list[i] end
  local s = table.concat(out, ", ")
  if #list > limit then s = s .. string.format(" and %d more", #list - limit) end
  return s
end

local SPECIAL = { midi = true, multi = true, loopback = true }

-- Width for "Auto": the existing main output (outputs only), else the audio record
-- input, else the media items' effective channel count, else mono.
function M.auto_width(t, side)
  if side == "out" then
    local i = first_hw(t.outs)
    if i then return math.min(t.outs[i].width, 2) end
  end
  local ip = M.parse_input(t.input, t.nchan)
  if ip.kind == "audio" then return ip.width end
  return t.items_width or 1
end

-- Assign channels to tracks in the given order.
-- p: { side = "in"|"out", pattern = "sequential"|"same"|"input", start (0-based),
--      width = "mono"|"stereo"|"auto" (see M.auto_width), add (outputs: add another output instead of
--      replacing the main one), mode (send mode to set; nil keeps the main output's
--      mode and gives added outputs the track's existing mode, see M.inherit_mode),
--      overwrite_special (inputs: also replace MIDI/multichannel/loopback inputs),
--      follow (inputs: main outputs follow, see M.op_follow_outputs) }
-- Returns changes, error, info = { count, special, skipped, lo, hi, first, last, notes }
-- (notes: track channel changes per guid, see M.fit_nchan).
function M.op_assign(tracks, p)
  local changes, over, by = {}, {}, {}
  local info = { count = 0, special = 0, skipped = 0 }
  local next_ch = p.start or 0
  for _, t in ipairs(tracks) do
    by[t.guid] = t
    local ip = M.parse_input(t.input, t.nchan)
    local skip = false
    if M.locked(t, p.side) then
      info.locked, skip = (info.locked or 0) + 1, true
    elseif p.side == "in" then
      if t.master then skip = true
      elseif SPECIAL[ip.kind] and not p.overwrite_special then
        info.special, skip = info.special + 1, true
      end
    elseif p.pattern == "input" and (t.master or (ip.kind ~= "audio" and ip.kind ~= "multi")) then
      info.skipped, skip = info.skipped + 1, true
    end
    if not skip then
      local w
      if type(p.width) == "number" then w = M.even_width(p.width)
      elseif p.width == "mono" then w = 1
      elseif p.width == "stereo" then w = 2
      elseif p.pattern == "input" and p.side == "out" then w = ip.width
      else w = M.auto_width(t, p.side) end
      local ch
      if p.pattern == "input" then ch = ip.ch
      elseif p.pattern == "same" then ch = p.start or 0
      else ch, next_ch = next_ch, next_ch + w end
      if ch + w > MAX_CH then
        over[#over + 1] = t.name
      else
        local label
        if p.side == "in" then
          changes[#changes + 1] = { guid = t.guid, prop = "input", value = M.encode_input(ch, w), width = w }
          label = "In " .. M.ch_label(ch, w)
        elseif p.add then
          local exists = false
          for _, o in ipairs(t.outs) do
            if not o.rearoute and o.ch == ch and o.width == w and o.src_ch == 0 and not o.src_none then exists = true end
          end
          if exists then
            info.skipped = info.skipped + 1
          else
            local list = copy(t.outs)
            list[#list + 1] = M.new_out(ch, w, p.mode or M.inherit_mode(t))
            changes[#changes + 1] = { guid = t.guid, prop = "outs", value = list }
            label = "Out " .. M.ch_label(ch, w)
          end
        else
          local list = with_primary(t.outs, ch, w)
          if p.mode then list[first_hw(list)].mode = p.mode end
          changes[#changes + 1] = { guid = t.guid, prop = "outs", value = list }
          label = "Out " .. M.ch_label(ch, w)
        end
        if label then
          info.count = info.count + 1
          info.lo = math.min(info.lo or ch, ch)
          info.hi = math.max(info.hi or 0, ch + w - 1)
          local line = t.name .. " → " .. label
          info.first = info.first or line
          info.last = line
        end
      end
    end
  end
  if #over > 0 then return nil, "Beyond channel " .. MAX_CH .. ": " .. names(over), info end
  if p.follow and p.side == "in" then
    for _, c in ipairs(M.op_follow_outputs(by, changes)) do changes[#changes + 1] = c end
  end
  local fitted, notes, err = M.fit_nchan(by, changes)
  info.notes = notes
  if err then return nil, err, info end
  return fitted, nil, info
end

-- "1-8" style text for a 0-based inclusive channel range.
function M.range_text(lo, hi)
  if not lo then return "" end
  return lo == hi and tostring(lo + 1) or string.format("%d-%d", lo + 1, hi + 1)
end

-- p: { inputs, outputs, delta, range = {first, last} (0-based, inclusive) or nil }
function M.op_shift(tracks, p)
  local changes, bad = {}, {}
  local d = int(p.delta)
  if d == 0 then return changes end
  local function in_range(ch) return not p.range or (ch >= p.range[1] and ch <= p.range[2]) end
  local function ok(ch, width) return ch >= 0 and ch + width <= MAX_CH end
  for _, t in ipairs(tracks) do
    local failed = false
    if p.inputs and not t.master and not M.locked(t, "in") then
      local ip = M.parse_input(t.input, t.nchan)
      if (ip.kind == "audio" or ip.kind == "multi") and in_range(ip.ch) then
        if ok(ip.ch + d, ip.width) then
          changes[#changes + 1] = { guid = t.guid, prop = "input", value = M.encode_input(ip.ch + d, ip.width) }
        else failed = true end
      end
    end
    if p.outputs and not M.locked(t, "out") then
      local list, moved = copy(t.outs), false
      for _, o in ipairs(list) do
        if not o.rearoute and in_range(o.ch) then
          if ok(o.ch + d, o.width) then o.ch, moved = o.ch + d, true else failed = true end
        end
      end
      if moved then changes[#changes + 1] = { guid = t.guid, prop = "outs", value = list } end
    end
    if failed then bad[#bad + 1] = t.name end
  end
  if #bad > 0 then
    return nil, string.format("Channels would leave 1-%d: %s", MAX_CH, names(bad))
  end
  return changes
end

function M.op_remove_outs(tracks)
  local changes = {}
  for _, t in ipairs(tracks) do
    if #t.outs > 0 and not M.locked(t, "out") then changes[#changes + 1] = { guid = t.guid, prop = "outs", value = {} } end
  end
  return changes
end

-- Common send mode of a track's hardware outputs: nil without outputs, "mixed" if they
-- differ. With only set, just the outputs in that mode count.
function M.send_mode_of(t, only)
  local mode
  for _, o in ipairs(t.outs) do
    if not o.rearoute and (only == nil or o.mode == only) then
      if mode == nil then mode = o.mode elseif mode ~= o.mode then return "mixed" end
    end
  end
  return mode
end

-- Send mode for a new output: the track's existing outputs' mode if they share one,
-- else post-fader (REAPER's default).
function M.inherit_mode(t)
  local mode = M.send_mode_of(t)
  return type(mode) == "number" and mode or 0
end

-- Outputs follow inputs: for every input change, set the track's main output to the
-- same channel and width. Run before M.fit_nchan, which then counts the new outputs.
function M.op_follow_outputs(by_guid, changes)
  local extra = {}
  for _, c in ipairs(changes) do
    local t = by_guid[c.guid]
    if c.prop == "input" and t and not t.master and not M.locked(t, "out") then
      local ip = M.parse_input(c.value, c.width or t.nchan)
      if ip.kind == "audio" or ip.kind == "multi" then
        extra[#extra + 1] = { guid = c.guid, prop = "outs", value = with_primary(t.outs, ip.ch, ip.width) }
      end
    end
  end
  return extra
end

-- Track channels other routing needs: hardware/ReaRoute outputs' sources (outs: the
-- outputs after the change), sends and receives (t.chan_need, see M.read_project).
function M.channel_need(t, outs)
  local need = t.chan_need or 0
  for _, o in ipairs(outs or t.outs or {}) do
    if not o.src_none then need = math.max(need, o.src_ch + o.width) end
  end
  return need
end

-- Track channel counts for a set of changes, after outputs follow. REAPER takes a
-- multichannel input's width from the track channel count, so an input change that
-- carries a width (> 2) sets it to exactly that width, lowered too, unless outputs or
-- sends use higher channels (error: they would be cut off). New outputs only raise it,
-- so plugin pins and sends on higher channels stay intact; raising it also widens a
-- multichannel input, which the note says.
-- Returns changes (nchan first), notes { [guid] = " (track channels N...)" }, error.
function M.fit_nchan(by_guid, changes)
  local final, order = {}, {}
  for _, c in ipairs(changes) do
    local f = final[c.guid]
    if not f then f = {}; final[c.guid] = f; order[#order + 1] = c.guid end
    if c.prop == "input" then f.input, f.width = c.value, c.width
    elseif c.prop == "outs" then f.outs = c.value end
  end
  local fitted, notes, narrow, held = {}, {}, {}, {}
  for _, guid in ipairs(order) do
    local t, f = by_guid[guid], final[guid]
    if t then
      local cur = t.nchan or 2
      local need = M.channel_need(t, f.outs)
      local want = cur
      if f.input and f.width and f.width > 2 then
        if need > f.width then narrow[#narrow + 1] = t.name else want = f.width end
      elseif f.outs then
        want = math.max(cur, math.min(MAX_WIDTH, M.even_width(need)))
      end
      if want ~= cur and not f.input and M.locked(t, "in") and M.parse_input(t.input, cur).kind == "multi" then
        held[#held + 1] = t.name
      elseif want ~= cur then
        fitted[#fitted + 1] = { guid = guid, prop = "nchan", value = want }
        local ip = M.parse_input(f.input or t.input, cur)
        if not f.input and ip.kind == "multi" and want > cur then
          notes[guid] = string.format(" (track channels %d, input now In %s)", want, M.ch_label(ip.ch, want))
        else
          notes[guid] = string.format(" (track channels %d)", want)
        end
      end
    end
  end
  if #narrow > 0 then
    return nil, notes, "Outputs or sends use more track channels than the new input width: " .. names(narrow)
  end
  if #held > 0 then
    return nil, notes, "More track channels would widen a locked multichannel input: " .. names(held)
  end
  for _, c in ipairs(changes) do if c.prop ~= "nchan" then fitted[#fitted + 1] = c end end
  return fitted, notes
end

-- Move selected patches { {guid, ch, index}, ... } by d channels: the inputs or the
-- individual outputs they belong to (index: that output only, when outputs overlap).
-- All or nothing.
-- Returns changes, error, moved entries (the selection at its new place).
function M.op_move(by_guid, entries, side, d)
  local per, order = {}, {}
  for _, e in ipairs(entries) do
    local t = by_guid[e.guid]
    if t and not M.locked(t, side) then
      local entry = per[e.guid]
      if not entry then entry = { t = t, outs = {} }; per[e.guid] = entry; order[#order + 1] = entry end
      if side == "in" then
        local ip = M.parse_input(t.input, t.nchan)
        if (ip.kind == "audio" or ip.kind == "multi") and e.ch >= ip.ch and e.ch < ip.ch + ip.width then entry.input = ip end
      else
        for i, o in ipairs(t.outs) do
          if not o.rearoute and (e.index == nil and e.ch >= o.ch and e.ch < o.ch + o.width or e.index == i) then
            entry.outs[i] = true
          end
        end
      end
    end
  end
  local changes, bad = {}, {}
  for _, e in ipairs(order) do
    if e.input then
      local ch = e.input.ch + d
      if ch < 0 or ch + e.input.width > MAX_CH then bad[#bad + 1] = e.t.name
      else changes[#changes + 1] = { guid = e.t.guid, prop = "input", value = M.encode_input(ch, e.input.width) } end
    elseif next(e.outs) then
      local list, ok = copy(e.t.outs), true
      for i in pairs(e.outs) do
        local o = list[i]
        if o.ch + d < 0 or o.ch + d + o.width > MAX_CH then ok = false else o.ch = o.ch + d end
      end
      if ok then changes[#changes + 1] = { guid = e.t.guid, prop = "outs", value = list } else bad[#bad + 1] = e.t.name end
    end
  end
  if #bad > 0 then return nil, string.format("Channels would leave 1-%d: %s", MAX_CH, names(bad)) end
  local moved = {}
  for _, e in ipairs(entries) do moved[#moved + 1] = { guid = e.guid, ch = e.ch + d } end
  return changes, nil, moved
end

-- Set the send mode of all hardware outputs, or only of those currently in mode only.
function M.op_send_mode(tracks, mode, only)
  local changes = {}
  for _, t in ipairs(tracks) do
    local list, changed = copy(t.outs), false
    for _, o in ipairs(list) do
      if not o.rearoute and (only == nil or o.mode == only) and o.mode ~= mode then o.mode, changed = mode, true end
    end
    if changed then changes[#changes + 1] = { guid = t.guid, prop = "outs", value = list } end
  end
  return changes
end

function M.op_set(tracks, prop, value)
  local changes = {}
  for _, t in ipairs(tracks) do
    if not t.master and not (prop == "input" and M.locked(t, "in")) then
      changes[#changes + 1] = { guid = t.guid, prop = prop, value = value }
    end
  end
  return changes
end

-- ═══════════════════════════════════════════════════════════════════════════
--  Host: reading and writing REAPER
-- ═══════════════════════════════════════════════════════════════════════════
local function read_outs(api, tr)
  local outs = {}
  for i = 0, api.GetTrackNumSends(tr, 1) - 1 do
    outs[#outs + 1] = M.decode_out(
      api.GetTrackSendInfo_Value(tr, 1, i, "I_DSTCHAN"),
      api.GetTrackSendInfo_Value(tr, 1, i, "I_SRCCHAN"),
      api.GetTrackSendInfo_Value(tr, 1, i, "I_SENDMODE"),
      api.GetTrackSendInfo_Value(tr, 1, i, "D_VOL"),
      api.GetTrackSendInfo_Value(tr, 1, i, "B_MUTE"), i)
  end
  return outs
end

local function read_locks(api, tr, t)
  for prop, key in pairs(M.LOCK_KEY) do
    local ok, v = api.GetSetMediaTrackInfo_String(tr, key, "", false)
    if ok and v ~= "" then t[prop] = v end
  end
end

-- Track channels used by sends (their source) and receives (their destination).
local function src_width(code) return code == 0 and 2 or code == 1 and 1 or code * 2 end
local function sends_need(api, tr)
  local need = 0
  for i = 0, api.GetTrackNumSends(tr, 0) - 1 do
    local src = int(api.GetTrackSendInfo_Value(tr, 0, i, "I_SRCCHAN"))
    if src >= 0 then need = math.max(need, (src & 1023) + src_width(src >> 10)) end
  end
  for i = 0, api.GetTrackNumSends(tr, -1) - 1 do
    local src = int(api.GetTrackSendInfo_Value(tr, -1, i, "I_SRCCHAN"))
    local dst = int(api.GetTrackSendInfo_Value(tr, -1, i, "I_DSTCHAN"))
    if src >= 0 then
      need = math.max(need, (dst & 1023) + (dst & 1024 ~= 0 and 1 or src_width(src >> 10)))
    end
  end
  return need
end

local function track_color(api, tr)
  local c = int(api.GetTrackColor(tr))
  if c & 0x1000000 == 0 then return nil end
  local r, g, b = api.ColorFromNative(c & 0xFFFFFF)
  return (r << 24) | (g << 16) | (b << 8) | 0xFF
end

-- Largest effective channel count (1 or 2) of the first items' active takes, respecting
-- the take channel mode (downmix/left/right play mono). nil without audio items.
local function items_width(api, tr, count)
  local w
  for i = 0, math.min(count, 16) - 1 do
    local item = api.GetTrackMediaItem(tr, i)
    local take = item and api.GetActiveTake(item)
    if take and not api.TakeIsMIDI(take) then
      local source = api.GetMediaItemTake_Source(take)
      local nch = source and api.GetMediaSourceNumChannels(source) or 0
      local mode = int(api.GetMediaItemTakeInfo_Value(take, "I_CHANMODE"))
      local eff = (mode >= 2 and mode <= 4) and 1 or math.min(nch, 2)
      if eff > 0 then w = math.max(w or 0, eff) end
    end
  end
  return w
end

function M.read_project(api, proj)
  local snap = { proj = proj, tracks = {}, by_guid = {} }
  local parents = {}
  for i = 0, api.CountTracks(proj) - 1 do
    local tr = api.GetTrack(proj, i)
    local _, name = api.GetTrackName(tr)
    local item_count = api.CountTrackMediaItems(tr)
    local t = {
      ptr = tr, index = i, number = i + 1, guid = api.GetTrackGUID(tr), name = name,
      depth = #parents, parent = parents[#parents], color = track_color(api, tr),
      has_items = item_count > 0, items_width = item_count > 0 and items_width(api, tr, item_count) or nil,
      selected = api.IsTrackSelected(tr),
      input = int(api.GetMediaTrackInfo_Value(tr, "I_RECINPUT")),
      arm = int(api.GetMediaTrackInfo_Value(tr, "I_RECARM")),
      mon = int(api.GetMediaTrackInfo_Value(tr, "I_RECMON")),
      mainsend = int(api.GetMediaTrackInfo_Value(tr, "B_MAINSEND")),
      nchan = int(api.GetMediaTrackInfo_Value(tr, "I_NCHAN")),
      recmode = int(api.GetMediaTrackInfo_Value(tr, "I_RECMODE")),
      outs = read_outs(api, tr), chan_need = sends_need(api, tr),
    }
    read_locks(api, tr, t)
    local fd = int(api.GetMediaTrackInfo_Value(tr, "I_FOLDERDEPTH"))
    t.folder = fd == 1
    if t.folder then parents[#parents + 1] = t.guid end
    for _ = 1, fd < 0 and -fd or 0 do parents[#parents] = nil end
    snap.tracks[#snap.tracks + 1] = t
    snap.by_guid[t.guid] = t
  end
  local mtr = api.GetMasterTrack(proj)
  snap.master = { ptr = mtr, guid = MASTER, name = "MASTER", master = true, depth = 0,
                  selected = api.IsTrackSelected(mtr), outs = read_outs(api, mtr),
                  nchan = int(api.GetMediaTrackInfo_Value(mtr, "I_NCHAN")),
                  input = -1, arm = 0, mon = 0, mainsend = 0, recmode = 0, has_items = false }
  read_locks(api, mtr, snap.master)
  snap.by_guid[MASTER] = snap.master
  return snap
end

local function write_outs(api, tr, list, errors, name)
  local keep, n = {}, api.GetTrackNumSends(tr, 1)
  for _, o in ipairs(list) do if o.idx and o.idx < n then keep[o.idx] = true end end
  for i = n - 1, 0, -1 do
    if not keep[i] then api.RemoveTrackSend(tr, 1, i) end
  end
  local kept = {}
  for idx in pairs(keep) do kept[#kept + 1] = idx end
  table.sort(kept)
  local pos = {}
  for rank, idx in ipairs(kept) do pos[idx] = rank - 1 end
  for _, o in ipairs(list) do
    local i = o.idx and pos[o.idx]
    if not i then i = api.CreateTrackSend(tr, nil) end
    if not i or i < 0 then
      errors[#errors + 1] = name .. ": could not create a hardware output"
    else
      local dst, src = M.encode_out(o)
      api.SetTrackSendInfo_Value(tr, 1, i, "I_SRCCHAN", src)
      api.SetTrackSendInfo_Value(tr, 1, i, "I_DSTCHAN", dst)
      api.SetTrackSendInfo_Value(tr, 1, i, "I_SENDMODE", o.mode)
      api.SetTrackSendInfo_Value(tr, 1, i, "D_VOL", o.vol)
      api.SetTrackSendInfo_Value(tr, 1, i, "B_MUTE", o.mute and 1 or 0)
      if int(api.GetTrackSendInfo_Value(tr, 1, i, "I_DSTCHAN")) ~= dst then
        errors[#errors + 1] = string.format("%s: REAPER did not accept %s", name, M.out_label(o))
      end
    end
  end
end

local INFO_KEY = { nchan = "I_NCHAN", input = "I_RECINPUT", arm = "I_RECARM", mon = "I_RECMON", mainsend = "B_MAINSEND", recmode = "I_RECMODE" }

-- Writes changes to REAPER immediately as one undo step. Values that already match
-- REAPER are skipped. Returns { changes, tracks, errors }.
function M.commit(api, snap, changes, label)
  local by, order = {}, {}
  for _, c in ipairs(changes or {}) do
    local t = snap.by_guid[c.guid]
    if t then
      if not by[c.guid] then by[c.guid] = {}; order[#order + 1] = t end
      by[c.guid][c.prop] = c.value
    end
  end
  local todo, count = {}, 0
  for _, t in ipairs(order) do
    local props = {}
    for _, prop in ipairs(PROPS) do
      local v = by[t.guid][prop]
      if v ~= nil and M.ser(prop, v) ~= M.ser(prop, t[prop]) then
        props[prop] = v
        count = count + 1
      end
    end
    if next(props) then todo[#todo + 1] = { t = t, props = props } end
  end
  local result = { changes = count, tracks = #todo, errors = {} }
  if count == 0 then return result end
  local proj, errors = snap.proj, result.errors
  api.Undo_BeginBlock2(proj)
  api.PreventUIRefresh(1)
  for _, item in ipairs(todo) do
    local t, tr = item.t, item.t.ptr
    if t.master then tr = api.GetMasterTrack(proj) end
    if not t.master and not api.ValidatePtr2(proj, tr, "MediaTrack*") then
      errors[#errors + 1] = t.name .. ": track no longer exists"
    else
      for _, prop in ipairs(PROPS) do
        local v = item.props[prop]
        if v ~= nil and prop == "outs" then
          write_outs(api, tr, v, errors, t.name)
        elseif v ~= nil and M.LOCK_KEY[prop] then
          api.GetSetMediaTrackInfo_String(tr, M.LOCK_KEY[prop], v or "", true)
        elseif v ~= nil then
          api.SetMediaTrackInfo_Value(tr, INFO_KEY[prop], v)
          if int(api.GetMediaTrackInfo_Value(tr, INFO_KEY[prop])) ~= int(v) then
            errors[#errors + 1] = string.format("%s: REAPER did not accept %s", t.name, prop)
          end
        end
      end
    end
  end
  api.PreventUIRefresh(-1)
  api.Undo_EndBlock2(proj, "Routing Matrix: " .. (label or "change routing"), -1)
  api.TrackList_AdjustWindows(false)
  api.UpdateArrange()
  return result
end

function M.load_settings(api, proj)
  local function get(key)
    local ok, v = api.GetProjExtState(proj, EXT, key)
    return ok == 1 and v ~= "" and v or nil
  end
  return { target_in = tonumber(get("target_in") or ""), target_out = tonumber(get("target_out") or "") }
end

function M.save_settings(api, proj, s)
  api.SetProjExtState(proj, EXT, "target_in", s.target_in and tostring(s.target_in) or "")
  api.SetProjExtState(proj, EXT, "target_out", s.target_out and tostring(s.target_out) or "")
end

if ({ ... })[1] == "__test" then return M end
-- ═══════════════════════════════════════════════════════════════════════════
--  UI
-- ═══════════════════════════════════════════════════════════════════════════
local r = reaper
local TITLE = "JG Routing Matrix"

if not r.ImGui_GetBuiltinPath then
  r.ShowMessageBox("This script requires ReaImGui 0.10 or newer.\nInstall it via ReaPack: ReaTeam Extensions.", TITLE, 0)
  return
end

-- Prefer ReaImGui's official compatibility shim; fall back to the raw API when the
-- shim file is missing (e.g. ReaImGui installed without ReaPack).
local function raw_imgui()
  local CONSTANT = { "Col", "StyleVar", "Key", "Mod", "WindowFlags", "TableFlags", "TableColumnFlags",
    "TableRowFlags", "SelectableFlags", "FontFlags", "TableBgTarget", "InputTextFlags", "HoveredFlags",
    "FocusedFlags", "Cond", "PopupFlags", "ChildFlags", "DrawFlags", "MouseButton", "ConfigVar" }
  local is_constant = {}
  for _, prefix in ipairs(CONSTANT) do is_constant[prefix] = true end
  return setmetatable({}, { __index = function(t, k)
    local fn = r["ImGui_" .. k]
    if not fn then error("ReaImGui function missing: " .. k, 2) end
    local value = is_constant[k:match("^([A-Za-z]+)_")] and fn() or fn
    rawset(t, k, value)
    return value
  end })
end

local _, _, reaimgui_version = r.ImGui_GetVersion()
local major, minor = tostring(reaimgui_version):match("^(%d+)%.(%d+)")
if not major or tonumber(major) == 0 and tonumber(minor) < 10 then
  r.ShowMessageBox("This script requires ReaImGui 0.10 or newer (installed: " .. tostring(reaimgui_version)
    .. ").\nUpdate it via ReaPack: ReaTeam Extensions.", TITLE, 0)
  return
end
package.path = r.ImGui_GetBuiltinPath() .. "/?.lua;" .. package.path
local has_shim, shim = pcall(require, "imgui")
local ImGui = has_shim and shim("0.10") or raw_imgui()

if r.set_action_options then r.set_action_options(1 | 4) end

local ctx = ImGui.CreateContext(TITLE)
-- Matrix cells are drawn, not items: without this a click-drag on them moves the window.
ImGui.SetConfigVar(ctx, ImGui.ConfigVar_WindowsMoveFromTitleBarOnly, 1)
local font = ImGui.CreateFont("sans-serif")
local font_bold = ImGui.CreateFont("sans-serif", ImGui.FontFlags_Bold)
ImGui.Attach(ctx, font)
ImGui.Attach(ctx, font_bold)

-- Palette (RGBA) --------------------------------------------------------------
local C = {
  bg = 0x17191DFF, panel = 0x1F2227FF, panel2 = 0x272B31FF, raised = 0x30353CFF,
  border = 0x353A42FF, line = 0x2A2E34FF,
  text = 0xE4E6EAFF, dim = 0x9198A3FF, faint = 0x5B616BFF,
  accent = 0x5AA9F5FF, accent_soft = 0x5AA9F530, accent_mid = 0x5AA9F560,
  used = 0x3F7FCFFF, used_soft = 0x3F7FCF55,
  hint = 0xF2B544FF,
  error = 0xF2655DFF, error_soft = 0xF2655D33,
  collision = 0xF08C3EFF, collision_soft = 0xF08C3E38,
  arm = 0xE5484DFF, ok = 0x46C89AFF,
  select = 0x5AA9F52E, select_hover = 0x5AA9F540, cross = 0xFFFFFF0D,
  pre = 0x3FBFA8FF, postfx = 0xA07FE6FF,
}
local MODE_COL = { [0] = C.used, [1] = C.pre, [3] = C.postfx }
local ROW_H, CHIP_H, BOX_W, BOX_H = 26, 20, 26, 18
local CELL_W, MROW_H, NAME_W = 20, 22, 210
local MODES = { { 1, "Pre-FX" }, { 3, "Post-FX (pre-fader)" }, { 0, "Post-fader" } }
local MODE_NAME = { [0] = "post-fader", [3] = "post-FX", [1] = "pre-FX" }
local MON = { [0] = "Off", [1] = "On", [2] = "Auto" }
local FILTERS = {
  { key = "items", value = "with", label = "Has items", group = "Content" },
  { key = "items", value = "without", label = "No items", group = "Content" },
  { key = "no_input", label = "No input", group = "Routing" },
  { key = "no_out", label = "No output", group = "Routing" },
  { key = "collision", label = "Output collisions", group = "Routing" },
  { key = "beyond_target", label = "Beyond target size", group = "Hardware" },
  { key = "beyond_device", label = "Not on this device", group = "Hardware" },
  { key = "armed", label = "Armed", group = "State" },
  { key = "send", value = 1, label = "Pre-FX outputs", group = "Send mode" },
  { key = "send", value = 3, label = "Post-FX outputs", group = "Send mode" },
  { key = "send", value = 0, label = "Post-fader outputs", group = "Send mode" },
  { key = "hide_folders", label = "Hide folder tracks", group = "View" },
}

local function alpha(col, a) return (col & 0xFFFFFF00) | a end
local function lighten(col, amount)
  local rr, gg, bb, aa = (col >> 24) & 255, (col >> 16) & 255, (col >> 8) & 255, col & 255
  rr, gg, bb = math.min(255, rr + amount), math.min(255, gg + amount), math.min(255, bb + amount)
  return (rr << 24) | (gg << 16) | (bb << 8) | aa
end
local function plural(n, word)
  if n == 1 then return "1 " .. word end
  local es = word:match("[sxz]$") or word:match("[cs]h$")
  return string.format("%d %s%s", n, word, es and "es" or "s")
end

-- State -----------------------------------------------------------------------
local proj, snap, settings
local last_change, last_read = -1, 0
local filter = { search = "" }
local collapsed = {}
local function load_global(key, default)
  local v = r.GetExtState(EXT, key)
  return v ~= "" and v or default
end
local ui = {
  anchor = nil, focus = nil, message = nil, message_error = false,
  picker = nil, open_picker = false, preview = nil, preview_next = nil, popup_pos = {},
  focus_search = false, scroll_to = nil, scroll_index = nil, closing = false,
  view = load_global("view", "list"), side = load_global("side", "in"),
  assign = {
    ["in"] = { pattern = "sequential", start = 1, width = "mono", overwrite = true, follow = false,
               delta = 3, ranged = false, first = 1, last = 32, also = false },
    out = { pattern = "sequential", start = 1, width = "auto", add = false, mode = "keep", add_mode = "auto",
            delta = 3, ranged = false, first = 1, last = 32, also = false },
  },
  drag = nil, hover = nil, hover_prev = nil, paint = nil,
}
local device_in, device_out = 0, 0
local clipper
local move_selection -- defined with the matrix helpers

local function set_message(text, is_error)
  ui.message, ui.message_error = text, is_error or false
end

local function current_project() return r.EnumProjects(-1) end

local function refresh(force)
  local now = r.time_precise()
  local cc = r.GetProjectStateChangeCount(proj)
  if force or not snap or cc ~= last_change or now - last_read > 0.5 then
    snap = M.read_project(r, proj)
    last_change, last_read = cc, now
  else
    for _, t in ipairs(snap.tracks) do t.selected = r.IsTrackSelected(t.ptr) end
    snap.master.selected = r.IsTrackSelected(snap.master.ptr)
  end
end

-- Selections, gestures and pending menus refer to tracks (and output indices) of the
-- state they were made in.
local function clear_transient()
  ui.drag, ui.picker, ui.paint, ui.move, ui.confirm = nil, nil, nil, nil, nil
  ui.msel, ui.lsel, ui.rpress, ui.lpress, ui.lasso_rect, ui.lasso_list = nil, nil, nil, nil, nil, nil
  ui.send_menu, ui.rec_menu, ui.lock_fix = nil, nil, nil
end

local proj_file
local function bind_project(p, file)
  proj, proj_file = p, file
  settings = M.load_settings(r, proj)
  filter.folder = nil
  collapsed = {}
  snap = nil
  clear_transient()
  refresh(true)
end

local function undo_redo(redo)
  ui.msel, ui.lsel = nil, nil
  r.Main_OnCommand(redo and 40030 or 40029, 0)
end

-- Writes changes now as one undo step and reports the result.
-- Locked patches are left alone unless force (lock, unlock, restore, accept).
local function commit(changes, label, keep_selection, force)
  if not changes or #changes == 0 then return end
  local blocked = {}
  if not force then changes, blocked = M.guard_locks(snap.by_guid, changes) end
  local locked_note = #blocked > 0 and ("Locked, left unchanged: " .. names(blocked)) or nil
  if #changes == 0 then set_message(locked_note, true); return end
  if not keep_selection then ui.msel, ui.lsel = nil, nil end
  local result = M.commit(r, snap, changes, label)
  refresh(true)
  if #result.errors > 0 then
    set_message(table.concat(result.errors, "\n"), true)
  elseif result.changes == 0 then
    set_message(locked_note or "Nothing to change.", locked_note ~= nil)
  else
    set_message(label:sub(1, 1):upper() .. label:sub(2) .. "." .. (locked_note and (" " .. locked_note .. ".") or ""))
  end
end


-- Selection (shared with REAPER) ------------------------------------------------
local function group_of(t, pass)
  if t.master then return { t } end
  local list = { t }
  if t.folder then
    local set = M.descendants(snap.tracks, t.guid)
    for _, x in ipairs(snap.tracks) do
      if x ~= t and set[x.guid] and pass[x.guid] then list[#list + 1] = x end
    end
  end
  return list
end

local function write_selection(targets, exclusive, value)
  r.PreventUIRefresh(1)
  if exclusive then
    for _, t in ipairs(snap.tracks) do
      if t.selected then r.SetTrackSelected(t.ptr, false); t.selected = false end
    end
    if snap.master.selected then r.SetTrackSelected(snap.master.ptr, false); snap.master.selected = false end
  end
  for _, t in ipairs(targets) do
    local raw = snap.by_guid[t.guid]
    r.SetTrackSelected(raw.ptr, value)
    raw.selected = value
  end
  r.PreventUIRefresh(-1)
end

local function click_row(rows, index, pass, mods, row)
  row = row or rows[index]
  if row.t.master then
    local master = snap.master
    if mods & ImGui.Mod_Ctrl ~= 0 then write_selection({ master }, false, not master.selected)
    else write_selection({ master }, true, true) end
    ui.anchor, ui.focus = nil, nil
    return
  end
  local shift = mods & ImGui.Mod_Shift ~= 0
  local toggle = mods & ImGui.Mod_Ctrl ~= 0
  if shift and ui.anchor then
    local a_index
    for i, x in ipairs(rows) do if x.t.guid == ui.anchor then a_index = i end end
    a_index = a_index or index
    local targets = {}
    for i = math.min(a_index, index), math.max(a_index, index) do
      for _, t in ipairs(group_of(rows[i].t, pass)) do targets[#targets + 1] = t end
    end
    write_selection(targets, not toggle, true)
  elseif toggle then
    write_selection(group_of(row.t, pass), false, not snap.by_guid[row.t.guid].selected)
    ui.anchor = row.t.guid
  else
    write_selection(group_of(row.t, pass), true, true)
    ui.anchor = row.t.guid
  end
  ui.focus = row.t.guid
end

-- Drawing helpers ---------------------------------------------------------------
local function dashed_rect(dl, x1, y1, x2, y2, col)
  local dash = 3
  local x = x1
  while x < x2 do
    local xe = math.min(x + dash, x2)
    ImGui.DrawList_AddLine(dl, x, y1, xe, y1, col)
    ImGui.DrawList_AddLine(dl, x, y2 - 1, xe, y2 - 1, col)
    x = x + dash * 2
  end
  local y = y1
  while y < y2 do
    local ye = math.min(y + dash, y2)
    ImGui.DrawList_AddLine(dl, x1, y, x1, ye, col)
    ImGui.DrawList_AddLine(dl, x2 - 1, y, x2 - 1, ye, col)
    y = y + dash * 2
  end
end

-- A clickable rounded label. st: fill, border, text, dashed, thick, w, h, dot
local function chip(id, label, st)
  st = st or {}
  local tw, th = ImGui.CalcTextSize(ctx, label)
  local w, h = st.w or (tw + 16), st.h or CHIP_H
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local clicked = ImGui.InvisibleButton(ctx, id, w, h)
  local hovered = ImGui.IsItemHovered(ctx)
  local dl = ImGui.GetWindowDrawList(ctx)
  local fill = st.fill or C.panel2
  if hovered then fill = lighten(fill, 18) end
  ImGui.DrawList_AddRectFilled(dl, x, y, x + w, y + h, fill, 5)
  if st.dashed then dashed_rect(dl, x, y, x + w, y + h, st.border or C.faint)
  elseif st.border then ImGui.DrawList_AddRect(dl, x, y, x + w, y + h, st.border, 5, 0, st.thick or 1) end
  ImGui.DrawList_AddText(dl, x + (w - tw) / 2, y + (h - th) / 2, st.text or C.text, label)
  if st.dot then ImGui.DrawList_AddCircleFilled(dl, x + w - 5, y + 5, 2.5, st.dot) end
  if st.accent then ImGui.DrawList_AddRectFilled(dl, x + 3, y + 4, x + 6, y + h - 4, st.accent, 1.5) end
  return clicked, hovered
end

local function toggle_chip(id, label, on, w)
  return chip(id, label, { w = w, fill = on and C.accent_mid or C.panel2,
                           border = on and C.accent or C.border, text = on and C.text or C.dim })
end

-- Segmented control: returns the clicked option key or nil.
local function segmented(id, options, current, tips)
  local picked
  for i, o in ipairs(options) do
    if i > 1 then ImGui.SameLine(ctx, 0, 2) end
    if toggle_chip(id .. o[1], o[2], current == o[1], math.max(64, ImGui.CalcTextSize(ctx, o[2]) + 20)) then
      picked = o[1]
    end
    if tips and tips[o[1]] and ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_DelayShort) then
      ImGui.SetTooltip(ctx, tips[o[1]])
    end
  end
  return picked
end

local function button(label, primary, w)
  if primary then
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, C.accent)
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, lighten(C.accent, 20))
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, lighten(C.accent, 35))
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, 0x0E1116FF)
  end
  local pressed = ImGui.Button(ctx, label, w or 0, 0)
  if primary then ImGui.PopStyleColor(ctx, 4) end
  return pressed
end

local function text_w(label) return (ImGui.CalcTextSize(ctx, label)) end

-- Keep the next item on the current line if it fits, otherwise wrap.
local function flow(width, spacing)
  spacing = spacing or 4
  local last_x = ImGui.GetItemRectMax(ctx)
  local right = ImGui.GetWindowPos(ctx) + ImGui.GetWindowWidth(ctx) - 12
  if last_x + spacing + width <= right then ImGui.SameLine(ctx, 0, spacing) end
end

-- Remember where a popup should appear: below (or above) the item just drawn.
local function anchor_to_item(id, above, right_align)
  local x1, y1 = ImGui.GetItemRectMin(ctx)
  local x2, y2 = ImGui.GetItemRectMax(ctx)
  ui.popup_pos[id] = { right_align and x2 or x1, above and y1 - 4 or y2 + 4, right_align and 1 or 0, above and 1 or 0 }
end

local function place_popup(id)
  local p = ui.popup_pos[id]
  -- right-aligned popups follow their changing width; others are placed once
  if p then ImGui.SetNextWindowPos(ctx, p[1], p[2], p[3] == 1 and ImGui.Cond_Always or ImGui.Cond_Appearing, p[3], p[4]) end
end

local function small_text(text, col)
  ImGui.PushFont(ctx, nil, 11)
  ImGui.TextColored(ctx, col or C.dim, text)
  ImGui.PopFont(ctx)
end

local function close_on_escape()
  if ImGui.IsKeyPressed(ctx, ImGui.Key_Escape, false) then ImGui.CloseCurrentPopup(ctx) end
end

local function popup_title(title, subtitle)
  ImGui.PushFont(ctx, font_bold, 14)
  ImGui.Text(ctx, title)
  ImGui.PopFont(ctx)
  if subtitle then small_text(subtitle) end
  ImGui.Spacing(ctx)
end

local function target_sizes(analysis)
  local tin = settings.target_in or M.auto_target(analysis.max_in, device_in)
  local tout = settings.target_out or M.auto_target(analysis.max_out, device_out)
  return tin, tout
end

local function midi_name(d)
  local ok, n = r.GetMIDIInputName(d, "")
  return ok and n or nil
end

-- Tooltip for a channel: who uses it, collisions, device and target limits.
local function channel_tooltip(side, ch, users, target, device)
  if not ImGui.BeginTooltip(ctx) then return end
  ImGui.PushFont(ctx, nil, 13)
  ImGui.Text(ctx, (side == "in" and "In " or "Out ") .. (ch + 1))
  if users and #users > 0 then
    local list = {}
    for _, u in ipairs(users) do list[#list + 1] = u.name end
    ImGui.TextColored(ctx, (#users > 1 and side == "out") and C.collision or C.dim, table.concat(list, ", "))
    if #users > 1 then
      ImGui.TextColored(ctx, side == "out" and C.collision or C.hint,
        side == "out" and "Collision: signals are summed" or "Shared input")
    end
  else
    ImGui.TextColored(ctx, C.faint, "Free")
  end
  if ch >= target then ImGui.TextColored(ctx, C.error, "Beyond target size (" .. target .. ")") end
  if ch >= device then ImGui.TextColored(ctx, C.faint, "Not on current device (" .. device .. ")") end
  ImGui.PopFont(ctx)
  ImGui.EndTooltip(ctx)
end

-- Channel picker popup (list view) -----------------------------------------------
-- Mono / Stereo / Multi chips; Multi shows a channel count (even, 4 and up).
-- Takes and returns a width: 1, 2 or the multichannel count.
local function width_chips(width)
  if toggle_chip("##mono", "Mono", width == 1, 64) then width = 1 end
  ImGui.SameLine(ctx, 0, 4)
  if toggle_chip("##stereo", "Stereo", width == 2, 64) then width = 2 end
  ImGui.SameLine(ctx, 0, 4)
  if toggle_chip("##multi", "Multi", width > 2, 64) and width <= 2 then width = ui.multi_width or 4 end
  if ImGui.IsItemHovered(ctx) then
    ImGui.SetTooltip(ctx, "Multichannel: 4 or more channels.\nInputs set the track channel count to this width,\noutputs raise it when needed.")
  end
  if width > 2 then
    ImGui.SameLine(ctx, 0, 4)
    ImGui.SetNextItemWidth(ctx, 84)
    local rv, n = ImGui.InputInt(ctx, "##nch", width, 2)
    if rv then width = math.max(4, M.even_width(n)) end
    ui.multi_width = width
  end
  return width
end

local function picker_grid(side, current_ch, current_w, width, analysis, target, device, on_pick, on_hover)
  local map = side == "in" and analysis.ins or analysis.outs
  local count = M.view_channels(target, side == "in" and analysis.max_in or analysis.max_out)
  local rows = math.ceil(count / 8)
  local row_h = math.max(BOX_H + 2, ImGui.GetFrameHeight(ctx)) + 6
  local h = math.min(rows * row_h + 10, 12 * row_h)
  if ImGui.BeginChild(ctx, "##grid", 8 * (BOX_W + 6) + 20, h) then
    ImGui.PushFont(ctx, nil, 11)
    for row = 0, rows - 1 do
      local first = row * 8
      for ch = first, math.min(first + 7, count - 1) do
        if ch > first then ImGui.SameLine(ctx, 0, 4) end
        local users = map[ch]
        local selected = current_ch and ch >= current_ch and ch < current_ch + current_w
        local st = { w = BOX_W + 2, h = BOX_H + 2, fill = C.panel2, text = C.dim }
        if users then st.fill, st.text = C.used_soft, C.text end
        if selected then st.fill, st.border, st.text = C.accent, C.text, 0x0E1116FF end
        if ch >= target and users then st.text = C.error end
        if ch >= device and not selected then st.dashed, st.border = true, C.faint end
        if ch + width > MAX_CH then
          ImGui.BeginDisabled(ctx, true)
          chip("##p" .. ch, tostring(ch + 1), st)
          ImGui.EndDisabled(ctx)
        elseif chip("##p" .. ch, tostring(ch + 1), st) then
          on_pick(ch)
        end
        if on_hover and ImGui.IsItemHovered(ctx) then on_hover(ch) end
        if users and ImGui.IsItemHovered(ctx) then
          local list = {}
          for _, u in ipairs(users) do list[#list + 1] = u.name end
          ImGui.SetTooltip(ctx, table.concat(list, ", "))
        end
      end
    end
    ImGui.PopFont(ctx)
    ImGui.EndChild(ctx)
  end
end

local draw_multi -- defined with the Assign helpers below

local function draw_picker(by_guid, analysis, tin, tout)
  local p = ui.picker
  local t = p and by_guid[p.guid]
  local out = t and p.index and t.outs[p.index]
  if not t or (p.index and not out) then ImGui.CloseCurrentPopup(ctx); return end
  local side = p.kind == "input" and "in" or "out"
  local target, device = side == "in" and tin or tout, side == "in" and device_in or device_out
  if p.tracks then
    draw_multi(p, by_guid, analysis, target, device)
    close_on_escape()
    return
  end
  popup_title(t.name, p.kind == "input" and "Record input" or (out and "Hardware output" or "New hardware output"))

  local current_ch, current_w
  if p.kind == "input" then
    local label, ip = M.input_label(t.input, t.nchan, midi_name)
    if ip.kind == "audio" or ip.kind == "multi" then current_ch, current_w = ip.ch, ip.width
    elseif ip.kind ~= "none" then small_text("Current: " .. label .. ". Choose a channel to patch an audio input.", C.hint) end
  elseif out then
    current_ch, current_w = out.ch, out.width
  end
  p.width = p.width or current_w or 1

  if p.kind == "input" then
    local ip = M.parse_input(t.input, t.nchan)
    if toggle_chip("##none", "None", ip.kind == "none", 64) then
      commit({ { guid = t.guid, prop = "input", value = -1 } }, t.name .. ": no input")
      ImGui.CloseCurrentPopup(ctx)
    end
    ImGui.SameLine(ctx, 0, 4)
  end
  p.width = width_chips(p.width)
  ImGui.SameLine(ctx, 0, 12)
  ImGui.SetNextItemWidth(ctx, 110)
  if ui.picker_focus then ImGui.SetKeyboardFocusHere(ctx); ui.picker_focus = false end
  local rv
  rv, p.text = ImGui.InputTextWithHint(ctx, "##type", "5, 5/6 or 1-8", p.text or "", ImGui.InputTextFlags_EnterReturnsTrue)
  local typed_ch, typed_w
  if rv then
    typed_ch, typed_w = M.parse_channel_text(p.text)
    if not typed_ch then p.error = "Enter 5, 5/6 or 1-8 (channels 1-" .. MAX_CH .. ", up to " .. MAX_WIDTH .. " wide)" end
  end

  local function pick(ch, width)
    width = width or p.width
    local changes, label = {}, nil
    if p.kind == "input" then
      local follow = ui.assign["in"].follow
      changes[1] = { guid = t.guid, prop = "input", value = M.encode_input(ch, width), width = width }
      if follow then
        for _, c in ipairs(M.op_follow_outputs({ [t.guid] = t }, changes)) do changes[#changes + 1] = c end
      end
      label = string.format("%s: input In %s%s", t.name, M.ch_label(ch, width), follow and " (output follows)" or "")
    else
      local list = copy(t.outs)
      if out then
        local o = list[p.index]
        if o.width ~= width then o.src_ch = 0 end
        o.ch, o.width = ch, width
      else
        list[#list + 1] = M.new_out(ch, width, M.inherit_mode(t))
      end
      changes[1] = { guid = t.guid, prop = "outs", value = list }
      label = string.format("%s: %s Out %s", t.name, out and "move output to" or "add", M.ch_label(ch, width))
    end
    local fitted, notes, err = M.fit_nchan({ [t.guid] = t }, changes)
    if err then p.error = err; return end
    commit(fitted, label .. (notes[t.guid] or ""))
    ImGui.CloseCurrentPopup(ctx)
  end
  if typed_ch then pick(typed_ch, typed_w) end
  if p.error then ImGui.TextColored(ctx, C.error, p.error) end

  ImGui.Dummy(ctx, 0, 2)
  picker_grid(side, current_ch, current_w or p.width, p.width, analysis, target, device, function(ch) pick(ch) end)

  if p.kind == "input" then
    local _
    _, ui.assign["in"].follow = ImGui.Checkbox(ctx, "Outputs follow (main output on the same channel)", ui.assign["in"].follow)
  elseif out then
    ImGui.Separator(ctx)
    local label = M.out_label(out)
    local function set_out(fn, what)
      local list = copy(t.outs)
      fn(list[p.index])
      commit({ { guid = t.guid, prop = "outs", value = list } }, string.format("%s: %s %s", t.name, label, what))
    end
    local nchan = math.max(2, t.nchan or 2)
    local items, values, sel = {}, {}, 0
    for s = 0, nchan - out.width, out.width == 1 and 1 or out.width do
      items[#items + 1] = "Track " .. M.ch_label(s, out.width)
      values[#values + 1] = s
      if s == out.src_ch then sel = #values - 1 end
    end
    ImGui.SetNextItemWidth(ctx, 150)
    local crv, csel = ImGui.Combo(ctx, "Source", sel, table.concat(items, "\0") .. "\0")
    if crv then set_out(function(o) o.src_ch, o.src_none = values[csel + 1], false end, "source " .. items[csel + 1]) end
    local msel = 0
    for i, m in ipairs(MODES) do if m[1] == out.mode then msel = i - 1 end end
    local mitems = {}
    for _, m in ipairs(MODES) do mitems[#mitems + 1] = m[2] end
    ImGui.SetNextItemWidth(ctx, 150)
    local mrv, mnew = ImGui.Combo(ctx, "Send mode", msel, table.concat(mitems, "\0") .. "\0")
    if mrv then set_out(function(o) o.mode = MODES[mnew + 1][1] end, MODE_NAME[MODES[mnew + 1][1]]) end
    local db = out.vol > 0 and 20 * math.log(out.vol, 10) or -150
    if not p.db_editing then p.db = db end
    ImGui.SetNextItemWidth(ctx, 150)
    local _, ndb = ImGui.SliderDouble(ctx, "Volume", math.max(-60, p.db), -60, 12, "%.1f dB")
    p.db = ndb
    p.db_editing = ImGui.IsItemActive(ctx)
    if ImGui.IsItemDeactivatedAfterEdit(ctx) then
      set_out(function(o) o.vol = p.db <= -60 and 0 or 10 ^ (p.db / 20) end, string.format("volume %.1f dB", p.db))
    end
    local murv, mute = ImGui.Checkbox(ctx, "Mute", out.mute)
    if murv then set_out(function(o) o.mute = mute end, mute and "mute" or "unmute") end
    ImGui.SameLine(ctx, 0, 24)
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, C.error_soft)
    if ImGui.Button(ctx, "Remove output") then
      local list = copy(t.outs)
      table.remove(list, p.index)
      commit({ { guid = t.guid, prop = "outs", value = list } }, string.format("%s: remove %s", t.name, label))
      ImGui.CloseCurrentPopup(ctx)
    end
    ImGui.PopStyleColor(ctx)
  end
  if ImGui.IsKeyPressed(ctx, ImGui.Key_Escape) then ImGui.CloseCurrentPopup(ctx) end
end

local function open_picker(kind, guid, index, at_mouse, tracks)
  if at_mouse then
    ui.popup_pos["##picker"] = nil
  elseif tracks then
    -- several tracks: open at the right edge so the table preview stays visible
    local _, y2 = ImGui.GetItemRectMax(ctx)
    ui.popup_pos["##picker"] = { ImGui.GetWindowPos(ctx) + ImGui.GetWindowWidth(ctx) - 12, y2 + 4, 1, 0 }
  else
    anchor_to_item("##picker")
  end
  ui.picker = { kind = kind, guid = guid, index = index, tracks = tracks }
  ui.open_picker, ui.picker_focus = true, true
end

-- Target size popup ------------------------------------------------------------------
local function draw_target(analysis)
  popup_title("Target interface", "Channels beyond the target size are errors. Stored in the project.")
  local changed = false
  for _, s in ipairs({ { "target_in", "Inputs", analysis.max_in, device_in },
                       { "target_out", "Outputs", analysis.max_out, device_out } }) do
    local key, label, used, dev = s[1], s[2], s[3], s[4]
    ImGui.PushID(ctx, key)
    local rv, auto = ImGui.Checkbox(ctx, "Auto", settings[key] == nil)
    if rv then settings[key] = (not auto) and M.auto_target(used, dev) or nil; changed = true end
    ImGui.SameLine(ctx)
    ImGui.BeginDisabled(ctx, settings[key] == nil)
    ImGui.SetNextItemWidth(ctx, 110)
    local irv, n = ImGui.InputInt(ctx, label, settings[key] or M.auto_target(used, dev), 8, 32)
    if irv and settings[key] then settings[key] = math.max(1, math.min(MAX_CH, n)); changed = true end
    ImGui.EndDisabled(ctx)
    ImGui.PopID(ctx)
  end
  if changed then M.save_settings(r, proj, settings) end
end

-- Bulk actions -----------------------------------------------------------------------
local function preview_result(changes, err, lines)
  if err then
    ImGui.TextColored(ctx, C.error, err)
    return false
  end
  ui.preview_next = changes
  for _, l in ipairs(lines or {}) do ImGui.TextColored(ctx, l[2] or C.dim, l[1]) end
  if changes and #changes == 0 then ImGui.TextColored(ctx, C.faint, "Nothing to change.") end
  return changes ~= nil and #changes > 0
end

local LABEL_X = 84

local function row_label(label)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextColored(ctx, C.dim, label)
  ImGui.SameLine(ctx, LABEL_X)
end

-- A labelled row of segmented chips; returns the chosen key.
local function chip_row(label, id, options, current, tips)
  row_label(label)
  local picked = segmented(id, options, current, tips)
  if picked ~= nil then return picked end
  return current
end

local function info_lines(info, a)
  local lines = {}
  if info.first then
    lines[#lines + 1] = { info.count > 1 and (info.first .. "  …  " .. info.last) or info.first, C.ok }
  end
  if info.special > 0 and not a.overwrite then
    lines[#lines + 1] = { plural(info.special, "MIDI/multichannel track") .. " skipped", C.hint }
  end
  if info.skipped > 0 then
    lines[#lines + 1] = { info.skipped .. " skipped (no audio input or output already present)", C.faint }
  end
  if (info.locked or 0) > 0 then
    lines[#lines + 1] = { plural(info.locked, "locked track") .. " skipped", C.faint }
  end
  return lines
end

local function by_name(list, guid)
  for _, t in ipairs(list) do if t.guid == guid then return t.name end end
  return "?"
end

-- Assign tab of the multi-track cell popup: choose how, then hover a channel in the
-- grid to preview and click it to apply (as start channel or as the shared channel).
local function multi_assign(side, adding, a, list, analysis, target, device)
  local patterns = { { "sequential", "Sequential" }, { "same", "Same channel" } }
  if side == "out" then patterns[3] = { "input", "Same as input" } else patterns[3] = { "none", "None" } end
  if (a.pattern == "input" and side == "in") or (a.pattern == "none" and side == "out") then a.pattern = "sequential" end
  a.pattern = chip_row("Pattern", "##pat", patterns, a.pattern)
  if a.pattern == "none" then
    local changes = {}
    for _, t in ipairs(list) do
      if M.parse_input(t.input, t.nchan).kind ~= "none" then changes[#changes + 1] = { guid = t.guid, prop = "input", value = -1 } end
    end
    local lines = {}
    if #changes > 0 then
      local first, last = by_name(list, changes[1].guid), by_name(list, changes[#changes].guid)
      lines[1] = { (#changes > 1 and (first .. " → None  …  " .. last .. " → None") or (first .. " → None")), C.ok }
    end
    return changes, nil, lines, "clear inputs (" .. plural(#changes, "track") .. ")"
  end
  if a.width == "keep" then a.width = "auto" end
  a.width = chip_row("Width", "##width", { { "mono", "Mono" }, { "stereo", "Stereo" }, { "multi", "Multi" }, { "auto", "Auto" } },
    a.width,
    { auto = side == "out"
        and "Existing main output, else the record input,\nelse the items' channels (take channel mode respected), else mono."
        or "Current audio input, else the items' channels\n(take channel mode respected), else mono.",
      multi = "4 or more channels per track.\nInputs set the track channel count to this width,\noutputs raise it when needed." })
  if a.width == "multi" then
    ImGui.SameLine(ctx, 0, 4)
    ImGui.SetNextItemWidth(ctx, 84)
    local rv, n = ImGui.InputInt(ctx, "##nch", ui.multi_width or 4, 2)
    if rv then ui.multi_width = math.max(4, M.even_width(n)) end
  end
  local width = a.width == "multi" and (ui.multi_width or 4) or a.width
  local mode
  if side == "out" then
    if adding then
      a.add_mode = chip_row("Send mode", "##addmode",
        { { "auto", "Auto" }, { 1, "Pre-FX" }, { 3, "Post-FX" }, { 0, "Post-fader" } }, a.add_mode,
        { auto = "The track's existing outputs' mode if they share one, else post-fader." })
      if a.add_mode ~= "auto" then mode = a.add_mode end
    else
      a.mode = chip_row("Send mode", "##mode",
        { { "keep", "Keep" }, { 1, "Pre-FX" }, { 3, "Post-FX" }, { 0, "Post-fader" } }, a.mode)
      if a.mode ~= "keep" then mode = a.mode end
    end
  end
  if side == "in" then
    local special_total = 0
    for _, t in ipairs(list) do
      local kind = M.parse_input(t.input, t.nchan).kind
      if kind == "midi" or kind == "multi" or kind == "loopback" then special_total = special_total + 1 end
    end
    if special_total > 0 then
      ImGui.SetCursorPosX(ctx, LABEL_X)
      local rv, v = ImGui.Checkbox(ctx, string.format("Replace MIDI/multichannel inputs (%d)", special_total), a.overwrite)
      if rv then a.overwrite = v end
    end
    ImGui.SetCursorPosX(ctx, LABEL_X)
    local _
    _, a.follow = ImGui.Checkbox(ctx, "Outputs follow (main output on the same channels)", a.follow)
  end
  local function run(start)
    local changes, err, info = M.op_assign(list, { side = side, pattern = a.pattern, start = start, width = width,
      add = adding, mode = mode, overwrite_special = a.overwrite, follow = side == "in" and a.follow })
    local label = string.format("%s %s %s (%s)%s", adding and "add" or "assign", side == "in" and "inputs" or "outputs",
      M.range_text(info.lo, info.hi), plural(info.count, "track"), (side == "in" and a.follow) and ", outputs follow" or "")
    return changes, err, info_lines(info, a), label
  end
  if a.pattern == "input" then return run(0) end
  row_label(a.pattern == "same" and "Channel" or "Start at")
  local hovered, picked
  picker_grid(side, nil, nil, type(width) == "number" and width or (a.width == "stereo" and 2 or 1), analysis, target, device,
    function(ch) picked = ch end, function(ch) hovered = ch end)
  local start = picked or hovered
  if not start then return nil, nil, { { "Hover a channel to preview, click it to apply.", C.faint } } end
  local changes, err, lines, label = run(start)
  if picked and changes and #changes > 0 and not err then
    commit(changes, label)
    ImGui.CloseCurrentPopup(ctx)
    return nil, nil, {}
  end
  return changes, err, lines, label
end

draw_multi = function(p, by_guid, analysis, target, device)
  local side = p.kind == "input" and "in" or "out"
  local adding = p.kind == "add"
  local list = {}
  for _, x in ipairs(p.tracks) do
    local cur = by_guid[x.guid]
    if cur and (side == "out" or not cur.master) then list[#list + 1] = cur end
  end
  local a = ui.assign[side]
  popup_title(side == "in" and "Inputs" or (adding and "Add outputs" or "Outputs"),
    plural(#list, "selected track") .. ", in project order · move with a lasso selection and Alt+Left/Right")
  local changes, err, lines, label = multi_assign(side, adding, a, list, analysis, target, device)
  ImGui.Spacing(ctx)
  ImGui.SeparatorText(ctx, "Preview")
  local ok = preview_result(changes, err, lines)
  ImGui.Spacing(ctx)
  local primary = (a.pattern == "input" and side == "out" and (adding and "Add" or "Assign"))
    or (a.pattern == "none" and side == "in" and "Apply")
  if primary then
    ImGui.BeginDisabled(ctx, not ok)
    if button(primary, true, 120) then commit(changes, label); ImGui.CloseCurrentPopup(ctx) end
    ImGui.EndDisabled(ctx)
  end
  if not adding and side == "out" then
    local clear_label = "Remove outputs"
    local clear = M.op_remove_outs(list)
    local w = text_w(clear_label) + 16
    if primary then ImGui.SameLine(ctx, math.max(ImGui.GetCursorPosX(ctx) + 24, ImGui.GetWindowWidth(ctx) - w - 12)) end
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, C.error_soft)
    ImGui.BeginDisabled(ctx, #clear == 0)
    if ImGui.Button(ctx, clear_label) then
      commit(clear, "remove hardware outputs (" .. plural(#list, "track") .. ")")
      ImGui.CloseCurrentPopup(ctx)
    end
    ImGui.EndDisabled(ctx)
    ImGui.PopStyleColor(ctx)
  end
end

-- Scope hint next to the filters: what a click on a cell will change.
local function draw_scope_hint(scope)
  local n = #scope.tracks
  local text = n > 1 and (n .. " selected · click a cell to change all") or (n == 1 and "1 selected" or "No tracks selected")
  flow(text_w(text), 16)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextColored(ctx, n > 1 and C.accent or C.faint, text)
  if ImGui.IsItemHovered(ctx) then
    local tip = "Selected tracks that pass the filter. Clicking an Input, output or + cell of a selected row\n"
      .. "changes all of them; Alt+Left/Right shifts their channels."
    if scope.filtered_out > 0 then tip = tip .. "\n" .. scope.filtered_out .. " selected but hidden by the filter: not changed." end
    if scope.in_collapsed > 0 then tip = tip .. "\n" .. scope.in_collapsed .. " inside collapsed folders: included." end
    ImGui.SetTooltip(ctx, tip)
  end
  if scope.filtered_out > 0 then
    ImGui.SameLine(ctx, 0, 6)
    small_text("(" .. scope.filtered_out .. " hidden)", C.hint)
  end
end

-- Filter row ---------------------------------------------------------------------------
local function filter_on(f) return f.value ~= nil and filter[f.key] == f.value or (f.value == nil and filter[f.key] == true) end
local function set_filter(f, on)
  if f.value ~= nil then filter[f.key] = on and f.value or nil else filter[f.key] = on or nil end
end

local function draw_filter_row(shown, total)
  ImGui.SetNextItemWidth(ctx, 190)
  if ui.focus_search then ImGui.SetKeyboardFocusHere(ctx); ui.focus_search = false end
  local _
  _, filter.search = ImGui.InputTextWithHint(ctx, "##search", "Search tracks", filter.search)
  ui.search_active = ImGui.IsItemActive(ctx)
  ImGui.SameLine(ctx)
  local folder_track = filter.folder and snap.by_guid[filter.folder]
  if filter.folder and not folder_track then filter.folder = nil end
  ImGui.SetNextItemWidth(ctx, 150)
  if ImGui.BeginCombo(ctx, "##folder", folder_track and folder_track.name or "All folders") then
    if ImGui.Selectable(ctx, "All folders", filter.folder == nil) then filter.folder = nil end
    for _, t in ipairs(snap.tracks) do
      if t.folder and ImGui.Selectable(ctx, string.rep("   ", t.depth) .. t.name .. "##" .. t.guid, filter.folder == t.guid) then
        filter.folder = t.guid
      end
    end
    ImGui.EndCombo(ctx)
  end
  local active_count = 0
  for _, f in ipairs(FILTERS) do if filter_on(f) then active_count = active_count + 1 end end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, active_count > 0 and ("Filter (" .. active_count .. ")") or "Filter") then
    ImGui.OpenPopup(ctx, "filters"); anchor_to_item("filters")
  end
  place_popup("filters")
  if ImGui.BeginPopup(ctx, "filters") then
    local group
    for _, f in ipairs(FILTERS) do
      if f.group ~= group then
        group = f.group
        ImGui.SeparatorText(ctx, group)
      end
      local rv, v = ImGui.Checkbox(ctx, f.label, filter_on(f))
      if rv then set_filter(f, v) end
    end
    close_on_escape()
    ImGui.EndPopup(ctx)
  end
  -- active filters as removable pills
  for i, f in ipairs(FILTERS) do
    if filter_on(f) then
      flow(text_w(f.label .. "  ×") + 16, 4)
      if chip("##pill" .. i, f.label .. "  ×", { fill = C.accent_soft, border = C.accent_mid }) then set_filter(f, false) end
    end
  end
  local active = M.filter_active(filter)
  local count = string.format("%d of %d", shown, total)
  flow(text_w(count) + (active and text_w("Clear") + 26 or 0), 12)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextColored(ctx, active and C.accent or C.faint, count)
  if active then
    ImGui.SameLine(ctx, 0, 8)
    if ImGui.SmallButton(ctx, "Clear") then filter = { search = "" } end
  end
end

-- List view -----------------------------------------------------------------------------
-- inset: draw the track colour strip inside the cell (the matrix has almost no cell
-- padding, so a strip in the padding would be clipped).
-- Locks (see M.patch_sig) ----------------------------------------------------------
local function lock_word(side) return side == "in" and "input" or "outputs" end

local function lock_message(t, side)
  set_message(string.format("%s: %s locked. Click the lock to unlock.", t.name, side == "in" and "input is" or "outputs are"), true)
end

-- The patch of a track view as text ("In 1-8", "Out 1/2, Out 5").
local function patch_text(t, side)
  if side == "in" then return (M.input_label(t.input, t.nchan, midi_name)) end
  local parts = {}
  for _, o in ipairs(t.outs) do parts[#parts + 1] = M.out_label(o) end
  return #parts > 0 and table.concat(parts, ", ") or "None"
end

local function draw_lock_icon(dl, x, y, locked, col)
  -- the body covers the lower part of the shackle; an open lock lifts it
  local lift = locked and 0 or 3
  ImGui.DrawList_AddRect(dl, x + 2, y + 1 - lift, x + 8, y + 9 - lift, col, 3, 0, 1.5)
  ImGui.DrawList_AddRectFilled(dl, x, y + 6, x + 10, y + 13, col, 2)
end

local function toggle_lock(t, side, list)
  local lock = not M.locked(t, side)
  local changes = {}
  for _, x in ipairs(list or { t }) do
    if (side == "out" or not x.master) and M.locked(x, side) ~= lock and not M.lock_changed(x, side) then
      changes[#changes + 1] = { guid = x.guid, prop = M.LOCK_PROP[side], value = lock and M.patch_sig(x, side) or false }
    end
  end
  if #changes == 0 then return end
  local verb = lock and "lock" or "unlock"
  commit(changes, #changes == 1 and string.format("%s: %s %s", snap.by_guid[changes[1].guid].name, verb, lock_word(side))
    or string.format("%s %s (%s)", verb, lock_word(side), plural(#changes, "track")), true, true)
end

-- Lock toggle for a track's input or outputs: drawn when locked, or faint while show
-- (the row is hovered). Changed in REAPER: opens Restore / Accept.
local function lock_button(t, side, h, show, multi)
  local locked, changed = M.locked(t, side), M.lock_changed(t, side)
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local clicked = ImGui.InvisibleButton(ctx, "##lock" .. side, 14, h)
  local hovered = ImGui.IsItemHovered(ctx)
  if locked or show or hovered then
    local col = changed and C.hint or locked and (hovered and C.text or C.dim) or (hovered and C.dim or C.faint)
    draw_lock_icon(ImGui.GetWindowDrawList(ctx), x + 2, y + (h - 13) / 2, locked, col)
  end
  if hovered then
    local what = lock_word(side)
    local tip
    if changed then tip = "Locked " .. what .. " changed in REAPER · click to restore or accept"
    elseif locked then tip = "Locked " .. what .. ": drags and bulk actions skip it, edits are refused · click to unlock"
    else tip = "Lock " .. what .. ": drags and bulk actions skip it, edits are refused" end
    if multi and not changed then tip = tip .. "\n(all " .. #multi .. " selected tracks)" end
    ImGui.SetTooltip(ctx, tip)
  end
  if clicked then
    -- decide on REAPER's current state, not a snapshot that may be a moment old
    refresh(true)
    t = snap.by_guid[t.guid]
    if not t then return end
    if M.lock_changed(t, side) then ui.lock_fix, ui.open_lock_fix = { guid = t.guid, side = side }, true
    else toggle_lock(t, side, multi) end
  end
end

-- Locked patches that differ from REAPER: { {t, side}, ... }
local function changed_locks(tracks, master)
  local list = {}
  for _, t in ipairs(tracks) do
    for _, side in ipairs({ "in", "out" }) do
      if M.lock_changed(t, side) then list[#list + 1] = { t = t, side = side } end
    end
  end
  if M.lock_changed(master, "out") then list[#list + 1] = { t = master, side = "out" } end
  return list
end

local function resolve_locks(list, restore)
  local changes = {}
  for _, c in ipairs(list) do
    if restore then
      for _, x in ipairs(M.lock_restore(c.t, c.side)) do changes[#changes + 1] = x end
    else
      changes[#changes + 1] = { guid = c.t.guid, prop = M.LOCK_PROP[c.side], value = M.patch_sig(c.t, c.side) }
    end
  end
  local what = #list == 1 and (list[1].t.name .. ": " .. (restore and "restore locked " or "accept ") .. lock_word(list[1].side))
    or string.format("%s locked patches (%d)", restore and "restore" or "accept", #list)
  commit(changes, what, true, true)
end

-- Popup of a changed lock: what it was locked to, what REAPER has now.
local function draw_lock_fix()
  local f = ui.lock_fix
  local t = f and snap.by_guid[f.guid]
  if not t or not M.lock_changed(t, f.side) then ui.lock_fix = nil; ImGui.CloseCurrentPopup(ctx); return end
  popup_title(t.name, "Locked " .. lock_word(f.side) .. " changed in REAPER")
  ImGui.TextColored(ctx, C.dim, "Locked:")
  ImGui.SameLine(ctx, 90)
  ImGui.Text(ctx, patch_text(M.lock_view(t, f.side) and setmetatable(M.lock_view(t, f.side), { __index = t }), f.side))
  ImGui.TextColored(ctx, C.dim, "In REAPER:")
  ImGui.SameLine(ctx, 90)
  ImGui.Text(ctx, patch_text(t, f.side))
  ImGui.Spacing(ctx)
  if ImGui.Button(ctx, "Restore", 90, 0) then resolve_locks({ { t = t, side = f.side } }, true); ImGui.CloseCurrentPopup(ctx) end
  if ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, "Put the locked patch back") end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Accept", 90, 0) then resolve_locks({ { t = t, side = f.side } }, false); ImGui.CloseCurrentPopup(ctx) end
  if ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, "Keep REAPER's patch and lock it") end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Unlock", 90, 0) then
    commit({ { guid = t.guid, prop = M.LOCK_PROP[f.side], value = false } }, t.name .. ": unlock " .. lock_word(f.side), true, true)
    ImGui.CloseCurrentPopup(ctx)
  end
  close_on_escape()
end

-- Stays until every changed lock is restored or accepted.
local function draw_lock_notice(list)
  ImGui.AlignTextToFramePadding(ctx)
  local parts, details = {}, {}
  for i, c in ipairs(list) do
    if i <= 3 then parts[#parts + 1] = c.t.name .. " " .. lock_word(c.side) end
    local was = setmetatable(M.lock_view(c.t, c.side), { __index = c.t })
    details[#details + 1] = string.format("%s %s: locked %s, now %s", c.t.name, lock_word(c.side),
      patch_text(was, c.side), patch_text(c.t, c.side))
  end
  ImGui.TextColored(ctx, C.hint, "Locked patch changed in REAPER: " .. table.concat(parts, ", ")
    .. (#list > 3 and (" +" .. (#list - 3)) or ""))
  if ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, table.concat(details, "\n")) end
  ImGui.SameLine(ctx, 0, 12)
  if ImGui.SmallButton(ctx, "Restore all") then resolve_locks(list, true) end
  ImGui.SameLine(ctx, 0, 6)
  if ImGui.SmallButton(ctx, "Accept all") then resolve_locks(list, false) end
end

local function draw_name_cell(row, rows, index, pass, row_h, span, suffix, inset)
  local t = row.t
  local dl = ImGui.GetWindowDrawList(ctx)
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local selected = snap.by_guid[t.guid].selected
  local flags = span and (ImGui.SelectableFlags_SpanAllColumns | ImGui.SelectableFlags_AllowOverlap)
    or ImGui.SelectableFlags_AllowOverlap
  ImGui.SetNextItemAllowOverlap(ctx)
  if ImGui.Selectable(ctx, "##row", selected, flags, 0, row_h - 4) then
    click_row(rows, index, pass, ImGui.GetKeyMods(ctx), row)
  end
  if ui.scroll_to == t.guid then ImGui.SetScrollHereY(ctx, 0.5); ui.scroll_to = nil end
  local strip = t.color or (t.master and C.accent or C.line)
  if inset then
    ImGui.DrawList_AddRectFilled(dl, x, y - 1, x + 4, y + row_h - 3, strip)
    x = x + 4
  else
    ImGui.DrawList_AddRectFilled(dl, x - 4, y - 2, x, y + row_h - 4, strip)
  end
  local indent = row.depth * 14
  ImGui.SameLine(ctx, 0, 0)
  ImGui.SetCursorScreenPos(ctx, x + 6 + indent, y)
  if t.folder and not filter.hide_folders and not ui.sort then
    local open = not collapsed[t.guid]
    if ImGui.InvisibleButton(ctx, "##fold", 14, row_h - 4) then collapsed[t.guid] = open or nil end
    local cx, cy = x + 6 + indent + 6, y + (row_h - 4) / 2
    local col = ImGui.IsItemHovered(ctx) and C.text or C.dim
    if open then ImGui.DrawList_AddTriangleFilled(dl, cx - 4, cy - 2, cx + 4, cy - 2, cx, cy + 3, col)
    else ImGui.DrawList_AddTriangleFilled(dl, cx - 2, cy - 4, cx - 2, cy + 4, cx + 3, cy, col) end
  else
    ImGui.Dummy(ctx, 14, row_h - 4)
  end
  ImGui.SameLine(ctx, 0, 2)
  local ty = y + (row_h - 4 - ImGui.GetTextLineHeight(ctx)) / 2
  local nx = ImGui.GetCursorScreenPos(ctx)
  ImGui.PushFont(ctx, nil, 11)
  ImGui.DrawList_AddText(dl, nx, ty + 1, C.faint, t.master and "" or tostring(t.number))
  ImGui.PopFont(ctx)
  local name_x = nx + 26
  local col = row.context and C.faint or C.text
  local name_w
  if t.folder or t.master then
    ImGui.PushFont(ctx, font_bold, 13)
    ImGui.DrawList_AddText(dl, name_x, ty, col, t.name)
    name_w = text_w(t.name)
    ImGui.PopFont(ctx)
  else
    ImGui.DrawList_AddText(dl, name_x, ty, col, t.name)
    name_w = text_w(t.name)
  end
  if suffix then
    ImGui.PushFont(ctx, nil, 11)
    ImGui.DrawList_AddText(dl, name_x + name_w + 8, ty + 1, C.faint, suffix)
    ImGui.PopFont(ctx)
  end
  if t.folder and collapsed[t.guid] then
    local count = 0
    for g in pairs(M.descendants(snap.tracks, t.guid)) do if g ~= t.guid and pass[g] then count = count + 1 end end
    ImGui.PushFont(ctx, nil, 11)
    ImGui.DrawList_AddText(dl, name_x + name_w + 8, ty + 1, C.faint, "+" .. count)
    ImGui.PopFont(ctx)
  end
end

-- List cell selection: mark chips that are selected (or inside the running lasso) and
-- remember where they are for the lasso hit test.
local function lsel_style(key, st)
  if (ui.lsel and ui.lsel.set[key]) or (ui.lasso_prev and ui.lasso_prev[key]) then
    st.border, st.thick, st.dashed = C.error, 2, false
  end
end
local function lsel_record(key, guid, kind, index)
  local x1, y1 = ImGui.GetItemRectMin(ctx)
  local x2, y2 = ImGui.GetItemRectMax(ctx)
  ui.lchips[#ui.lchips + 1] = { key = key, guid = guid, kind = kind, index = index, x1 = x1, y1 = y1, x2 = x2, y2 = y2 }
end

-- Selected tracks in scope a click on this row's cell should change (nil = just this track).
local function multi_for(t, scope_set, scope_tracks, side)
  if not (snap.by_guid[t.guid].selected and scope_set[t.guid]) then return nil end
  local list = {}
  for _, x in ipairs(scope_tracks) do
    if side == "out" or not x.master then list[#list + 1] = x end
  end
  return #list > 1 and list or nil
end

local function draw_input_cell(t, fl, tin, scope_set, scope_tracks, row_hover)
  if t.master then return end
  local label, ip = M.input_label(t.input, t.nchan, midi_name)
  local st = { fill = C.panel2, text = C.text }
  if ip.kind == "none" then st.fill, st.text = C.panel, C.faint
  elseif ip.kind ~= "audio" then st.text = C.dim end
  if fl.max_in > tin then st.fill, st.text = C.error_soft, C.error
  elseif fl.max_in > device_in and (ip.kind == "audio" or ip.kind == "multi") then st.dashed, st.border = true, C.faint end
  if fl.in_dup then st.dot = C.hint end
  local mark = ui.preview_marks and ui.preview_marks[t.guid]
  if mark and mark.input then st.fill, st.border, st.thick, st.dashed = alpha(C.ok, 0x30), C.ok, 2, false end
  ImGui.SetCursorPosY(ctx, ImGui.GetCursorPosY(ctx) + (ROW_H - CHIP_H) / 2 - 2)
  st.w = math.max(64, text_w(label) + 16)
  local multi = multi_for(t, scope_set, scope_tracks, "in")
  local locked = M.locked(t, "in")
  lock_button(t, "in", CHIP_H, row_hover, multi)
  ImGui.SameLine(ctx, 0, 2)
  if locked then st.text = C.dim end
  lsel_style(t.guid .. ":in", st)
  if chip("##in", label, st) then
    if locked and not multi then lock_message(t, "in") else open_picker("input", t.guid, nil, false, multi) end
  end
  if ip.kind ~= "none" and not locked then lsel_record(t.guid .. ":in", t.guid, "input") end
  if ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_DelayShort) then
    local tip = label .. (multi and ("\nClick to change all " .. #multi .. " selected tracks") or "")
    if fl.in_dup then tip = tip .. "\nShared with another track" end
    if fl.max_in > device_in and ip.kind == "audio" then tip = tip .. "\nNot on current device" end
    ImGui.SetTooltip(ctx, tip)
  end
end

local function draw_outputs_cell(t, fl, tout, scope_set, scope_tracks, row_hover)
  local multi = multi_for(t, scope_set, scope_tracks, "out")
  local locked = M.locked(t, "out")
  ImGui.SetCursorPosY(ctx, ImGui.GetCursorPosY(ctx) + (ROW_H - CHIP_H) / 2 - 2)
  lock_button(t, "out", CHIP_H, row_hover, multi)
  ImGui.SameLine(ctx, 0, 2)
  for i, o in ipairs(t.outs) do
    if i > 1 then ImGui.SameLine(ctx, 0, 4) end
    local label = M.out_label(o)
    local st = { fill = C.panel2, text = o.mute and C.faint or C.text, accent = not o.rearoute and MODE_COL[o.mode] or nil }
    local last = o.ch + o.width
    if o.rearoute then st.text = C.dim
    elseif last > tout then st.fill, st.text = C.error_soft, C.error
    elseif fl.out_collision[i] then st.fill, st.text = C.collision_soft, C.collision
    elseif last > device_out then st.dashed, st.border = true, C.faint end
    local mark = ui.preview_marks and ui.preview_marks[t.guid]
    if mark and mark.outs then st.fill, st.border, st.thick, st.dashed = alpha(C.ok, 0x30), C.ok, 2, false end
    if filter.send ~= nil and o.mode ~= filter.send then
      st.text, st.fill, st.accent = C.faint, C.panel, st.accent and alpha(st.accent, 0x50)
    end
    if o.mute then label = label .. " · muted" end
    st.w = text_w(label) + 22
    if locked then st.text = C.dim end
    lsel_style(t.guid .. ":o" .. i, st)
    if chip("##o" .. i, label, st) then
      if locked and not multi then lock_message(t, "out") else open_picker("out", t.guid, i, false, multi) end
    end
    if not o.rearoute and not locked then lsel_record(t.guid .. ":o" .. i, t.guid, "out", i) end
    if ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_DelayShort) then
      local tip = label .. "\nSend mode: " .. (MODE_NAME[o.mode] or "?")
      if multi then tip = tip .. "\nClick to change the outputs of all " .. #multi .. " selected tracks" end
      if fl.out_collision[i] then tip = tip .. "\nCollision: another track uses this output" end
      if not o.rearoute and last > device_out and last <= tout then tip = tip .. "\nNot on current device, kept in the project" end
      if last > tout then tip = tip .. "\nBeyond target size" end
      ImGui.SetTooltip(ctx, tip)
    end
  end
  if #t.outs > 0 then ImGui.SameLine(ctx, 0, 4) end
  if chip("##add", "+", { w = 24, fill = C.panel, border = C.border, text = C.dim }) then
    if locked and not multi then lock_message(t, "out") else open_picker(multi and "add" or "out", t.guid, nil, false, multi) end
  end
  if ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_DelayShort) then
    ImGui.SetTooltip(ctx, multi and ("Add a hardware output to all " .. #multi .. " selected tracks") or "Add hardware output")
  end
end

local PROP_WORD = { mainsend = "master send", arm = "record arm", mon = "monitoring", send = "send mode" }
local REC_MODES = {
  { 0, "Record input" },
  { 1, "Record output (stereo)" },
  { 5, "Record output (mono)" },
  { 10, "Record output (multichannel)" },
  { 2, "Record disabled (input monitoring only)" },
}
local REC_SHORT = { [1] = "Out", [5] = "Out M", [10] = "Out MC", [2] = "Mon" }
local function rec_mode_name(v)
  for _, m in ipairs(REC_MODES) do if m[1] == v then return m[2] end end
  return "Other record mode (" .. tostring(v) .. ")"
end
local SEND_CYCLE = { [1] = 3, [3] = 0, [0] = 1 }
local SEND_LABEL = { [0] = "Post", [1] = "Pre-FX", [3] = "Post-FX" }

local function cell_value(t, prop)
  if prop == "send" then return M.send_mode_of(t, filter.send) end
  return int(t[prop])
end

local function next_value(prop, v)
  if prop == "mon" then return (v + 1) % 3 end
  if prop == "send" then return SEND_CYCLE[v] or 1 end
  return v ~= 0 and 0 or 1
end

local function value_word(prop, v)
  if prop == "mon" then return MON[v]:lower() end
  if prop == "send" then return MODE_NAME[v] end
  return v ~= 0 and "on" or "off"
end

-- Send/Master/Arm/Monitor cells. A click changes the value (for all selected tracks
-- in scope when the row is selected); pressing and dragging paints the new value
-- onto every row passed. Written as one undo step on release.
local function draw_toggle_cell(t, prop, scope_set, scope_tracks, row_h, index, context)
  if t.master and prop ~= "send" then return end
  if not row_h then ImGui.SetCursorPosY(ctx, ImGui.GetCursorPosY(ctx) + (ROW_H - CHIP_H) / 2 - 2) end
  local h = row_h and (row_h - 4) or CHIP_H
  local v = cell_value(t, prop)
  if prop == "send" and v == nil and filter.send ~= nil and M.send_mode_of(t) ~= nil then
    -- outputs exist, just none in the filtered send mode (the master is always shown)
    chip("##" .. prop, "-", { w = 62, h = h, fill = C.panel, text = C.faint, border = C.line })
    if ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_DelayShort) then
      ImGui.SetTooltip(ctx, "No " .. MODE_NAME[filter.send] .. " outputs")
    end
    return
  end
  if prop == "send" and v == nil then
    -- no hardware output yet: the click adds one, like the + in the outputs column
    if chip("##" .. prop, "-", { w = 62, h = h, fill = C.panel, text = C.faint, border = C.line }) then
      local multi = multi_for(t, scope_set, scope_tracks, "out")
      if M.locked(t, "out") and not multi then lock_message(t, "out")
      else open_picker(multi and "add" or "out", t.guid, nil, false, multi) end
    end
    if ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_DelayShort) then
      ImGui.SetTooltip(ctx, "No hardware output · click to add one")
    end
    return
  end
  local paint = ui.paint
  if paint and paint.prop == prop and paint.set[t.guid] then v = paint.value end
  local st, label
  if prop == "send" then
    local col = MODE_COL[v]
    st = { w = 62, h = h, fill = col and alpha(col, 0x45) or C.panel2, border = col or C.border, text = C.text }
    label = v == "mixed" and "Mixed" or SEND_LABEL[v]
  else
    local col_on = prop == "mainsend" and C.ok or prop == "arm" and C.arm or C.accent
    st = { w = 46, fill = v ~= 0 and alpha(col_on, 0x50) or C.panel, text = v ~= 0 and C.text or C.faint,
           border = v ~= 0 and col_on or C.line }
    label = prop == "mon" and MON[v] or prop == "arm" and (v ~= 0 and "Arm" or "-") or (v ~= 0 and "On" or "Off")
    if prop == "arm" then
      st.w = 58
      local rm = int(t.recmode)
      if rm ~= 0 then label = REC_SHORT[rm] or "Mode" end
    end
  end
  chip("##" .. prop, label, st)
  local function selection_targets()
    local list, seen = {}, {}
    if snap.by_guid[t.guid].selected and scope_set[t.guid] then
      for _, x in ipairs(scope_tracks) do
        if (prop == "send" or not x.master) and not seen[x.guid] then seen[x.guid] = true; list[#list + 1] = x end
      end
    end
    if not seen[t.guid] then list[#list + 1] = t end
    return list
  end
  if not paint and prop == "send" and ImGui.IsItemClicked(ctx, ImGui.MouseButton_Right) then
    ui.send_menu, ui.open_send_menu = { targets = selection_targets() }, true
  elseif not paint and prop == "arm" and ImGui.IsItemClicked(ctx, ImGui.MouseButton_Right) then
    ui.rec_menu, ui.open_rec_menu = { targets = selection_targets(), current = int(t.recmode) }, true
  elseif not paint and ImGui.IsItemClicked(ctx, ImGui.MouseButton_Left) then
    local mx, my = ImGui.GetMousePos(ctx)
    local p = { prop = prop, value = next_value(prop, v), set = {}, order = {}, anchor = index, mx = mx, my = my }
    local function add(x)
      if not p.set[x.guid] then p.set[x.guid] = true; p.order[#p.order + 1] = x end
    end
    if snap.by_guid[t.guid].selected and scope_set[t.guid] then
      for _, x in ipairs(scope_tracks) do
        if prop == "send" or not x.master then add(x) end
      end
    end
    add(t)
    ui.paint = p
  elseif paint and paint.prop == prop and not paint.set[t.guid] and not context
    and ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_AllowWhenBlockedByActiveItem) then
    paint.set[t.guid] = true
    paint.order[#paint.order + 1] = t
  elseif not paint and ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_DelayShort) then
    if prop == "send" then
      local lines = {}
      for _, o in ipairs(t.outs) do
        if not o.rearoute then
          local dim = filter.send ~= nil and o.mode ~= filter.send
          lines[#lines + 1] = string.format("Out %s · %s%s", M.ch_label(o.ch, o.width), MODE_NAME[o.mode] or "?",
            dim and "  (not affected)" or "")
        end
      end
      local which = filter.send ~= nil and (MODE_NAME[filter.send] .. " outputs") or "all outputs"
      ImGui.SetTooltip(ctx, table.concat(lines, "\n") .. "\n\nClick: set " .. which .. " to " .. MODE_NAME[next_value(prop, v)]
        .. "\nRight-click: choose the send mode\nSelected rows change together; drag across rows to include them.")
    elseif prop == "arm" then
      ImGui.SetTooltip(ctx, (v ~= 0 and "Armed" or "Not armed") .. " · " .. rec_mode_name(int(t.recmode))
        .. "\n\nClick to arm/disarm, drag across rows to change them too.\nRight-click: record mode\nSelected rows change together.")
    else
      ImGui.SetTooltip(ctx, "Click to change, drag across rows to change them too.\nSelected rows change together.")
    end
  end
end

-- Right-click menu of an Arm cell: the record mode, like REAPER's arm button.
local function draw_rec_menu()
  local m = ui.rec_menu
  if not m then ImGui.CloseCurrentPopup(ctx); return end
  popup_title("Record mode", plural(#m.targets, "track"))
  for _, mode in ipairs(REC_MODES) do
    if ImGui.MenuItem(ctx, mode[2], nil, #m.targets == 1 and m.current == mode[1]) then
      local list = {}
      for _, x in ipairs(m.targets) do list[#list + 1] = snap.by_guid[x.guid] or x end
      local word = mode[2]:lower()
      commit(M.op_set(list, "recmode", mode[1]), #list == 1 and (list[1].name .. ": " .. word)
        or (word .. " (" .. plural(#list, "track") .. ")"))
      ui.rec_menu = nil
    end
  end
  close_on_escape()
end

-- Right-click menu of a Send cell: set the send mode of all (or the filtered) outputs.
local function draw_send_menu()
  local m = ui.send_menu
  if not m then ImGui.CloseCurrentPopup(ctx); return end
  local which = filter.send ~= nil and (MODE_NAME[filter.send] .. " outputs") or "all outputs"
  popup_title("Send mode", "Sets " .. which .. " of " .. plural(#m.targets, "track"))
  for _, mode in ipairs({ 1, 3, 0 }) do
    if ImGui.MenuItem(ctx, SEND_LABEL[mode] == "Post" and "Post-fader" or SEND_LABEL[mode]) then
      local list = {}
      for _, x in ipairs(m.targets) do list[#list + 1] = snap.by_guid[x.guid] or x end
      local word = "send mode " .. MODE_NAME[mode] .. (filter.send ~= nil and (" (" .. MODE_NAME[filter.send] .. " outputs)") or "")
      commit(M.op_send_mode(list, mode, filter.send), #list == 1 and (list[1].name .. ": " .. word)
        or (word .. " (" .. plural(#list, "track") .. ")"))
      ui.send_menu = nil
    end
  end
  close_on_escape()
end

-- Scroll the current table while a drag reaches its top or bottom edge.
-- left_edge: screen x where the scrolling columns start (matrix only: also scroll
-- sideways when the mouse nears the left or right edge).
local function autoscroll(step, left_edge)
  local mx, my = ImGui.GetMousePos(ctx)
  local wx, wy = ImGui.GetWindowPos(ctx)
  local ww, wh = ImGui.GetWindowSize(ctx)
  if my > wy + wh - 14 then
    ImGui.SetScrollY(ctx, ImGui.GetScrollY(ctx) + step / 2)
  elseif my < wy + 2 * step + 6 and ImGui.GetScrollY(ctx) > 0 then
    ImGui.SetScrollY(ctx, math.max(0, ImGui.GetScrollY(ctx) - step / 2))
  end
  if left_edge then
    if mx > wx + ww - 14 then
      ImGui.SetScrollX(ctx, ImGui.GetScrollX(ctx) + CELL_W / 2)
    elseif mx < left_edge + 6 and ImGui.GetScrollX(ctx) > 0 then
      ImGui.SetScrollX(ctx, math.max(0, ImGui.GetScrollX(ctx) - CELL_W / 2))
    end
  end
end

-- While wiping over Send/Master/Arm/Monitor cells: include every row between the start
-- row and the mouse, also when the mouse leaves the rows (then up to the last/first row).
-- drawn: rows drawn this frame { index, y1, y2 } in display order (without the master).
local function extend_paint(drawn, rows)
  local p = ui.paint
  if not p or not p.anchor or p.anchor == 0 or #drawn == 0 then return end
  local _, my = ImGui.GetMousePos(ctx)
  if math.abs(my - p.my) < 3 then return end
  local cur
  if my >= drawn[#drawn].y2 then cur = drawn[#drawn].index
  elseif my < drawn[1].y1 then cur = drawn[1].index
  else
    for _, d in ipairs(drawn) do if my >= d.y1 and my < d.y2 then cur = d.index end end
  end
  if not cur then return end
  for i = math.min(p.anchor, cur), math.max(p.anchor, cur) do
    local row = rows[i]
    local t = row and not row.context and row.t
    if t and (p.prop == "send" or not t.master) and not p.set[t.guid] then
      p.set[t.guid] = true
      p.order[#p.order + 1] = t
    end
  end
end

-- Write a finished click or drag on Send/Master/Arm/Monitor cells.
local function finish_paint()
  local p = ui.paint
  if not p or ImGui.IsMouseDown(ctx, ImGui.MouseButton_Left) then return end
  ui.paint = nil
  local list = {}
  for _, t in ipairs(p.order) do list[#list + 1] = snap.by_guid[t.guid] or t end
  local changes = p.prop == "send" and M.op_send_mode(list, p.value, filter.send) or M.op_set(list, p.prop, p.value)
  local what = PROP_WORD[p.prop] .. " " .. value_word(p.prop, p.value)
    .. ((p.prop == "send" and filter.send ~= nil) and (" (" .. MODE_NAME[filter.send] .. " outputs)") or "")
  commit(changes, #list == 1 and (list[1].name .. ": " .. what) or (what .. " (" .. plural(#list, "track") .. ")"))
end

local function draw_list(rows, pass, analysis, tin, tout, height, master, scope)
  ui.lchips = {}
  local scope_set = {}
  for _, x in ipairs(scope.tracks) do scope_set[x.guid] = true end
  local flags = ImGui.TableFlags_RowBg | ImGui.TableFlags_ScrollY | ImGui.TableFlags_BordersInnerH
    | ImGui.TableFlags_SizingStretchProp | ImGui.TableFlags_PadOuterX
    | ImGui.TableFlags_Sortable | ImGui.TableFlags_SortTristate
  if not ImGui.BeginTable(ctx, "tracks", 7, flags, 0, height) then return end
  ImGui.TableSetupScrollFreeze(ctx, 0, 2)
  local sortable, fixed = ImGui.TableColumnFlags_PreferSortAscending, ImGui.TableColumnFlags_NoSort
  ImGui.TableSetupColumn(ctx, "Track", ImGui.TableColumnFlags_WidthStretch | sortable, 2.2, 1)
  ImGui.TableSetupColumn(ctx, "Input", ImGui.TableColumnFlags_WidthFixed | sortable, 110, 2)
  ImGui.TableSetupColumn(ctx, "Hardware outputs", ImGui.TableColumnFlags_WidthStretch | sortable, 3, 3)
  ImGui.TableSetupColumn(ctx, "Send", ImGui.TableColumnFlags_WidthFixed | fixed, 68)
  ImGui.TableSetupColumn(ctx, "Master", ImGui.TableColumnFlags_WidthFixed | fixed, 52)
  ImGui.TableSetupColumn(ctx, "Arm", ImGui.TableColumnFlags_WidthFixed | fixed, 64)
  ImGui.TableSetupColumn(ctx, "Monitor", ImGui.TableColumnFlags_WidthFixed | fixed, 56)
  local need, has_specs = ImGui.TableNeedSort(ctx)
  if need then
    local ok, _, user_id, dir = false, nil, nil, nil
    if has_specs then ok, _, user_id, dir = ImGui.TableGetColumnSortSpecs(ctx, 0) end
    local key = ok and ({ "name", "input", "output" })[user_id]
    ui.sort = key and { key = key, desc = dir == ImGui.SortDirection_Descending } or nil
  end
  ImGui.PushFont(ctx, font_bold, 12)
  ImGui.TableHeadersRow(ctx)
  ImGui.PopFont(ctx)
  local drawn = {}
  local function draw_row(row, index)
    local t = row.t
    local fl = analysis.track[t.guid]
    ImGui.TableNextRow(ctx, 0, ROW_H)
    ImGui.PushID(ctx, t.guid)
    if t.master then ImGui.TableSetBgColor(ctx, ImGui.TableBgTarget_RowBg0, C.panel2) end
    ImGui.TableSetColumnIndex(ctx, 0)
    local _, y = ImGui.GetCursorScreenPos(ctx)
    if index > 0 then drawn[#drawn + 1] = { index = index, y1 = y, y2 = y + ROW_H } end
    local _, my = ImGui.GetMousePos(ctx)
    local row_hover = my >= y and my < y + ROW_H and ImGui.IsWindowHovered(ctx, ImGui.HoveredFlags_ChildWindows)
    draw_name_cell(row, rows, index, pass, ROW_H, true)
    ImGui.TableSetColumnIndex(ctx, 1); draw_input_cell(t, fl, tin, scope_set, scope.tracks, row_hover)
    ImGui.TableSetColumnIndex(ctx, 2); draw_outputs_cell(t, fl, tout, scope_set, scope.tracks, row_hover)
    ImGui.TableSetColumnIndex(ctx, 3); draw_toggle_cell(t, "send", scope_set, scope.tracks, nil, index, row.context)
    ImGui.TableSetColumnIndex(ctx, 4); draw_toggle_cell(t, "mainsend", scope_set, scope.tracks, nil, index, row.context)
    ImGui.TableSetColumnIndex(ctx, 5); draw_toggle_cell(t, "arm", scope_set, scope.tracks, nil, index, row.context)
    ImGui.TableSetColumnIndex(ctx, 6); draw_toggle_cell(t, "mon", scope_set, scope.tracks, nil, index, row.context)
    ImGui.PopID(ctx)
  end
  draw_row({ t = master, depth = 0 }, 0)
  if not clipper or not ImGui.ValidatePtr(clipper, "ImGui_ListClipper*") then clipper = ImGui.CreateListClipper(ctx) end
  ImGui.ListClipper_Begin(clipper, #rows, ROW_H)
  if ui.scroll_index then ImGui.ListClipper_IncludeItemByIndex(clipper, ui.scroll_index - 1); ui.scroll_index = nil end
  while ImGui.ListClipper_Step(clipper) do
    local a, b = ImGui.ListClipper_GetDisplayRange(clipper)
    for i = a + 1, b do draw_row(rows[i], i) end
  end
  ImGui.ListClipper_End(clipper)
  extend_paint(drawn, rows)
  if ui.paint then autoscroll(ROW_H) end
  -- right-drag: lasso over Input and Hardware output cells
  local mx, my = ImGui.GetMousePos(ctx)
  if not ui.lpress and not ui.open_send_menu and not ui.open_rec_menu and ImGui.IsWindowHovered(ctx)
    and not ImGui.IsPopupOpen(ctx, "", ImGui.PopupFlags_AnyPopupId) and ImGui.IsMouseClicked(ctx, ImGui.MouseButton_Right) then
    ImGui.SetWindowFocus(ctx)
    ui.lpress = { x = mx, y = my }
  end
  if ui.lpress then
    local lp = ui.lpress
    if ImGui.IsMouseDown(ctx, ImGui.MouseButton_Right) then
      if ui.lasso_list or math.abs(mx - lp.x) + math.abs(my - lp.y) > 5 then
        local rx1, ry1, rx2, ry2 = math.min(lp.x, mx), math.min(lp.y, my), math.max(lp.x, mx), math.max(lp.y, my)
        ui.lasso_list = { rx1, ry1, rx2, ry2 }
        local hits = {}
        for _, c in ipairs(ui.lchips) do
          if c.x2 > rx1 and c.x1 < rx2 and c.y2 > ry1 and c.y1 < ry2 then hits[c.key] = c end
        end
        ui.lasso_prev = hits
        local tdl = ImGui.GetWindowDrawList(ctx)
        ImGui.DrawList_AddRectFilled(tdl, rx1, ry1, rx2, ry2, C.error_soft)
        ImGui.DrawList_AddRect(tdl, rx1, ry1, rx2, ry2, C.error, 0, 0, 1)
      end
    else
      if ui.lasso_list then
        local list, set = {}, {}
        for _, c in ipairs(ui.lchips) do
          if ui.lasso_prev and ui.lasso_prev[c.key] and not set[c.key] then
            set[c.key] = true
            list[#list + 1] = { guid = c.guid, kind = c.kind, index = c.index }
          end
        end
        ui.lsel = #list > 0 and { list = list, set = set } or nil
      end
      ui.lpress, ui.lasso_list, ui.lasso_prev = nil, nil, nil
    end
  end
  if #rows == 0 then
    ImGui.TableNextRow(ctx, 0, ROW_H * 2)
    ImGui.TableSetColumnIndex(ctx, 0)
    ImGui.TextColored(ctx, C.faint, #snap.tracks == 0 and "No tracks in this project." or "No tracks match the filter.")
  end
  ImGui.EndTable(ctx)
end

local function draw_legend()
  local dl = ImGui.GetWindowDrawList(ctx)
  ImGui.PushFont(ctx, nil, 11)
  local items = { { MODE_COL[1], "Pre-FX" }, { MODE_COL[3], "Post-FX" }, { MODE_COL[0], "Post-fader" }, { nil, "Collision" } }
  for i, item in ipairs(items) do
    if i > 1 then ImGui.SameLine(ctx, 0, 14) end
    local x, y = ImGui.GetCursorScreenPos(ctx)
    local cy = y + ImGui.GetFrameHeight(ctx) / 2
    if item[1] then ImGui.DrawList_AddRectFilled(dl, x, cy - 5, x + 12, cy + 5, item[1], 2)
    else ImGui.DrawList_AddRect(dl, x, cy - 5, x + 12, cy + 5, C.collision, 2, 0, 2) end
    ImGui.Dummy(ctx, 14, ImGui.GetFrameHeight(ctx))
    ImGui.SameLine(ctx, 0, 4)
    ImGui.AlignTextToFramePadding(ctx)
    ImGui.TextColored(ctx, C.dim, item[2])
  end
  ImGui.PopFont(ctx)
end

-- Matrix view ---------------------------------------------------------------------------
-- What a track patches on a channel: "mono", "left", "right", "wide" (multichannel)
-- plus the output index for outputs.
local function crosspoint(t, side, ch)
  if side == "in" then
    if t.master then return nil end
    local ip = M.parse_input(t.input, t.nchan)
    if (ip.kind == "audio" or ip.kind == "multi") and ch >= ip.ch and ch < ip.ch + ip.width then
      if ip.width == 1 then return "mono" end
      return ch == ip.ch and "left" or (ch == ip.ch + ip.width - 1 and "right" or "wide")
    end
    return nil
  end
  for i, o in ipairs(t.outs) do
    if not o.rearoute and ch >= o.ch and ch < o.ch + o.width then
      if o.width == 1 then return "mono", i, o end
      return ch == o.ch and "left" or (ch == o.ch + o.width - 1 and "right" or "wide"), i, o
    end
  end
end

-- First channel and width of the patch on a channel (see crosspoint).
local function patch_span(t, side, ch)
  if side == "in" then
    local ip = M.parse_input(t.input, t.nchan)
    return ip.ch, ip.width
  end
  local _, _, o = crosspoint(t, side, ch)
  return o.ch, o.width
end

-- Changes for a finished click or drag gesture in the matrix.
-- Remove the patches at the given crosspoints { {guid, ch}, ... }.
local function removal_changes(path, side)
  local per_track, order, removed = {}, {}, 0
  for _, v in ipairs(path) do
    local t = snap.by_guid[v.guid]
    if t then
      local entry = per_track[v.guid]
      if not entry then entry = { t = t, outs = {} }; per_track[v.guid] = entry; order[#order + 1] = entry end
      if side == "in" then
        local ip = M.parse_input(t.input, t.nchan)
        if not entry.input and (ip.kind == "audio" or ip.kind == "multi") and v.ch >= ip.ch and v.ch < ip.ch + ip.width then
          entry.input, removed = true, removed + 1
        end
      else
        local kind, index = crosspoint(t, side, v.ch)
        if v.index then kind, index = t.outs[v.index] ~= nil, v.index end
        if kind and not entry.outs[index] then entry.outs[index], removed = true, removed + 1 end
      end
    end
  end
  local changes, names_list, last_label = {}, {}, nil
  for _, e in ipairs(order) do
    if e.input then
      changes[#changes + 1] = { guid = e.t.guid, prop = "input", value = -1 }
      names_list[#names_list + 1] = e.t.name
      last_label = e.t.name .. ": no input"
    elseif next(e.outs) then
      local list = {}
      for i, o in ipairs(e.t.outs) do
        if e.outs[i] then last_label = e.t.name .. ": remove " .. M.out_label(o) else list[#list + 1] = copy(o) end
      end
      changes[#changes + 1] = { guid = e.t.guid, prop = "outs", value = list }
      names_list[#names_list + 1] = e.t.name
    end
  end
  if removed == 0 then return {}, nil end
  if removed == 1 then return changes, last_label end
  return changes, string.format("remove %d %s (%s)", removed, side == "in" and "inputs" or "outputs",
    plural(#names_list, "track"))
end

-- Crosspoints of a click or drag in the 1:1 grid: one row (mono, or stereo for Alt or
-- two adjacent cells) or a diagonal down/up the rows (channel + 1 per row, + 2 with Alt).
-- Width and first channel of a drag within one row: one cell mono (Alt: stereo),
-- two cells stereo, three or more multichannel (rounded up to even).
-- A drag that starts on a patch and moves sideways within its row resizes the patch
-- (a click or a drag down removes).
local function is_resize(g)
  return g.remove and (g.cur_row or g.row) == g.row and (g.cur_ch or g.ch) ~= g.ch
end

-- Rounding up to even and clamping keep the anchor (the start cell; for a resize the
-- end of the patch away from the grabbed cell) and extend towards the drag.
local function row_span(g)
  local s, c = is_resize(g) and g.anchor or g.ch, g.cur_ch or g.ch
  local width = math.abs(c - s) + 1
  if width == 1 and g.alt then width = 2 end
  width = M.even_width(width)
  local first = c < s and math.max(0, s + 1 - width) or s
  if first + width > MAX_CH then first = MAX_CH - width end
  return first, width
end

-- Rows a gesture reaches: the row it starts on, and further rows unless they are
-- dimmed context rows or folders (no signal of their own).
local function gesture_row(row, first, side)
  return row and (first or (not row.context and not row.t.folder)) and not M.locked(row.t, side)
end

local function gesture_path(g, rows)
  local a, b = g.row, g.cur_row or g.row
  local s = g.ch
  local path = {}
  if a == b then
    local first, width = row_span(g)
    local t = a == 0 and snap.master or (rows[a] and rows[a].t)
    if t then for ch = first, first + width - 1 do path[#path + 1] = { guid = t.guid, ch = ch } end end
    return path
  end
  local w, k = g.alt and 2 or 1, 0
  for i = a, b, a <= b and 1 or -1 do
    local row = i == 0 and { t = snap.master } or rows[i]
    if gesture_row(row, i == a, ui.side) and not (ui.side == "in" and row.t.master) then
      for ch = s + k * w, s + k * w + w - 1 do path[#path + 1] = { guid = row.t.guid, ch = ch } end
      k = k + 1
    end
  end
  return path
end

local function gesture_changes(g, rows, side)
  if (g.cur_row or g.row) == g.row then
    local t0 = g.row == 0 and snap.master or (rows[g.row] and rows[g.row].t)
    if t0 and M.locked(t0, side) then
      return {}, nil, string.format("%s: %s locked. Click the lock to unlock.", t0.name, side == "in" and "input is" or "outputs are")
    end
  end
  if g.remove and not is_resize(g) then return removal_changes(gesture_path(g, rows), side) end
  local a, b = g.row, g.cur_row or g.row
  local s = g.ch
  local list = {}
  local step = a <= b and 1 or -1
  for i = a, b, step do
    local row = i == 0 and { t = snap.master } or rows[i]
    if gesture_row(row, i == a, side) then list[#list + 1] = row.t end
  end
  if #list == 0 then return {}, nil end
  if #list > 1 then
    local changes, err, info = M.op_assign(list, { side = side, pattern = "sequential", start = s,
      width = g.alt and "stereo" or "mono", overwrite_special = true })
    if err then return {}, nil, err end
    return changes, string.format("assign %s %s (%s)", side == "in" and "inputs" or "outputs",
      M.range_text(info.lo, info.hi), plural(info.count, "track"))
  end
  local t = list[1]
  local first, width = row_span(g)
  if first < 0 then return {}, nil end
  local change, label
  if side == "in" then
    if t.master then return {}, nil end
    local ip = M.parse_input(t.input, t.nchan)
    local covers = (ip.kind == "audio" or ip.kind == "multi") and s >= ip.ch and s < ip.ch + ip.width
    if covers and width == ip.width and first == ip.ch then
      if is_resize(g) then return {}, nil end
      return { { guid = t.guid, prop = "input", value = -1 } }, t.name .. ": no input"
    end
    change = { guid = t.guid, prop = "input", value = M.encode_input(first, width), width = width }
    label = string.format("%s: input In %s", t.name, M.ch_label(first, width))
  else
    local kind, index, o = crosspoint(t, side, s)
    local list_outs = copy(t.outs)
    if kind and is_resize(g) then
      local new = list_outs[index]
      if new.width ~= width then new.src_ch = 0 end
      new.ch, new.width = first, width
      label = string.format("%s: %s → Out %s", t.name, M.out_label(o), M.ch_label(first, width))
    elseif kind and (width == 1 or (o.width == width and o.ch == first)) then
      table.remove(list_outs, index)
      return { { guid = t.guid, prop = "outs", value = list_outs } }, string.format("%s: remove %s", t.name, M.out_label(o))
    else
      list_outs[#list_outs + 1] = M.new_out(first, width, M.inherit_mode(t))
      label = string.format("%s: add Out %s", t.name, M.ch_label(first, width))
    end
    change = { guid = t.guid, prop = "outs", value = list_outs }
  end
  local changes, notes, err = M.fit_nchan({ [t.guid] = t }, { change })
  if err then return {}, nil, err end
  return changes, label .. (notes[t.guid] or "")
end

local function gesture_cells(g, rows)
  local cells = {}
  if g then
    for _, v in ipairs(gesture_path(g, rows)) do cells[v.guid .. ":" .. v.ch] = true end
  end
  return cells
end

-- Patches of the list cell selection as {guid, ch} entries per side, plus the tracks
-- whose selected input is not a channel patch (MIDI, loopback): those can be cleared
-- but not moved.
local function lsel_entries()
  local ins, outs, others = {}, {}, {}
  for _, e in ipairs(ui.lsel and ui.lsel.list or {}) do
    local t = snap.by_guid[e.guid]
    if t and e.kind == "input" then
      local ip = M.parse_input(t.input, t.nchan)
      if ip.kind == "audio" or ip.kind == "multi" then ins[#ins + 1] = { guid = e.guid, ch = ip.ch }
      elseif ip.kind ~= "none" then others[#others + 1] = t end
    elseif t and e.kind == "out" and t.outs[e.index] and not t.outs[e.index].rearoute then
      outs[#outs + 1] = { guid = e.guid, ch = t.outs[e.index].ch, index = e.index }
    end
  end
  return ins, outs, others
end

-- Move the current selection (matrix patches or list cells) by d channels.
move_selection = function(d)
  local by = snap.by_guid
  if ui.view == "matrix" and ui.msel then
    local changes, err, moved = M.op_move(by, ui.msel.list, ui.msel.side, d)
    if err then set_message(err, true); return end
    commit(changes, string.format("move %s by %+d", plural(#ui.msel.list, "patch"), d), true)
    local set = {}
    for _, e in ipairs(moved) do set[e.guid .. ":" .. e.ch] = true end
    ui.msel = { side = ui.msel.side, list = moved, set = set }
  elseif ui.view == "list" and ui.lsel then
    local ins, outs, others = lsel_entries()
    if #ins + #outs == 0 and #others > 0 then
      set_message("MIDI and loopback inputs can't be moved. Delete clears them.", true)
      return
    end
    local changes, err = M.op_move(by, ins, "in", d)
    local changes2, err2 = M.op_move(by, outs, "out", d)
    if err or err2 then set_message(err or err2, true); return end
    for _, c in ipairs(changes2) do changes[#changes + 1] = c end
    commit(changes, string.format("move %s by %+d", plural(#ui.lsel.list, "cell"), d), true)
  end
end

-- Remove what the list cell selection holds: inputs to None, outputs removed.
local function remove_lsel()
  local ins, outs, others = lsel_entries()
  local changes, label = removal_changes(ins, "in")
  local changes2, label2 = removal_changes(outs, "out")
  for _, c in ipairs(changes2) do changes[#changes + 1] = c end
  for _, t in ipairs(others) do
    changes[#changes + 1] = { guid = t.guid, prop = "input", value = -1 }
    label = t.name .. ": no input"
  end
  local n = #ins + #outs + #others
  if #changes > 0 then
    commit(changes, n == 1 and (label or label2) or string.format("clear %s", plural(n, "cell")))
  end
end

local SEND_W = 62
local MAX_COLUMNS = 511 -- Dear ImGui tables: fewer than 512 columns
local function draw_matrix(rows, pass, analysis, target, device, height, master, scope)
  local side = ui.side
  local map = side == "in" and analysis.ins or analysis.outs
  local used = side == "in" and analysis.max_in or analysis.max_out
  local base = side == "out" and 2 or 1 -- frozen columns: name (+ send mode for outputs)
  -- a drag towards the last column adds channels, so wide patches never hit an edge
  local count = math.min(MAX_COLUMNS - base, M.view_channels(target, used, ui.drag and ui.drag.reach))
  local vis -- first visible channel column { ch, x } and the column pitch, to map the mouse beyond the last column
  local scope_set = {}
  for _, x in ipairs(scope.tracks) do scope_set[x.guid] = true end
  local dl
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_CellPadding, 1, 1)
  local flags = ImGui.TableFlags_ScrollX | ImGui.TableFlags_ScrollY | ImGui.TableFlags_RowBg
    | ImGui.TableFlags_SizingFixedFit | ImGui.TableFlags_BordersInnerH
  if not ImGui.BeginTable(ctx, "matrix", count + base, flags, 0, height) then ImGui.PopStyleVar(ctx); return end
  ImGui.TableSetupScrollFreeze(ctx, base, 2)
  ImGui.TableSetupColumn(ctx, "Track", ImGui.TableColumnFlags_WidthFixed | ImGui.TableColumnFlags_NoResize, NAME_W)
  if base == 2 then
    ImGui.TableSetupColumn(ctx, "Send", ImGui.TableColumnFlags_WidthFixed | ImGui.TableColumnFlags_NoResize, SEND_W)
  end
  for ch = 0, count - 1 do
    ImGui.TableSetupColumn(ctx, "##c" .. ch, ImGui.TableColumnFlags_WidthFixed | ImGui.TableColumnFlags_NoResize, CELL_W)
  end
  dl = ImGui.GetWindowDrawList(ctx)
  local mx, my = ImGui.GetMousePos(ctx)
  local can_hover = ImGui.IsWindowHovered(ctx) and not ImGui.IsPopupOpen(ctx, "", ImGui.PopupFlags_AnyPopupId)
  local hover, frozen_x, frozen_y = nil, nil, nil
  local cells = gesture_cells(ui.drag, rows)
  if ui.msel and ui.msel.side ~= side then ui.msel = nil end
  local lasso = ui.lasso_rect
  local lasso_hits, lasso_seen = {}, {}
  local drawn = {}
  local move_cells = {}
  if ui.move and ui.msel then
    for _, e in ipairs(ui.msel.list) do move_cells[e.guid .. ":" .. (e.ch + ui.move.d)] = true end
  end
  local prev = ui.hover_prev

  -- header row with channel numbers
  ImGui.TableNextRow(ctx, ImGui.TableRowFlags_Headers, MROW_H)
  ImGui.TableSetBgColor(ctx, ImGui.TableBgTarget_RowBg0, C.panel)
  ImGui.TableSetColumnIndex(ctx, 0)
  local hx, hy = ImGui.GetCursorScreenPos(ctx)
  frozen_x = hx + NAME_W
  ImGui.PushFont(ctx, font_bold, 12)
  ImGui.DrawList_AddText(dl, hx + 6, hy + 4, C.dim, side == "in" and "Track  ·  record inputs" or "Track  ·  hardware outputs")
  if base == 2 then
    ImGui.TableSetColumnIndex(ctx, 1)
    local sx, sy = ImGui.GetCursorScreenPos(ctx)
    frozen_x = sx + SEND_W
    ImGui.DrawList_AddText(dl, sx + 6, sy + 4, C.dim, "Send")
  end
  ImGui.PopFont(ctx)
  ImGui.PushFont(ctx, nil, 10)
  for ch = 0, count - 1 do
    if ImGui.TableSetColumnIndex(ctx, ch + base) then
      local x, y = ImGui.GetCursorScreenPos(ctx)
      if not vis then vis = { ch = ch, x = x, pitch = CELL_W + 2 }
      elseif ch == vis.ch + 1 and not vis.measured then vis.pitch, vis.measured = x - vis.x, true end
      local users = map[ch]
      local col = users and C.text or C.dim
      if ch >= device then col = C.faint end
      if ch >= target and users then col = C.error end
      if side == "out" and users and #users > 1 then
        ImGui.DrawList_AddRectFilled(dl, x, y, x + CELL_W, y + MROW_H - 2, C.collision_soft, 3)
      end
      if prev and prev.ch == ch then ImGui.DrawList_AddRectFilled(dl, x, y, x + CELL_W, y + MROW_H - 2, C.cross, 3) end
      local label = tostring(ch + 1)
      local tw = text_w(label)
      ImGui.DrawList_AddText(dl, x + (CELL_W - tw) / 2, y + 5, col, label)
      if ch % 8 == 0 then ImGui.DrawList_AddLine(dl, x - 1, y, x - 1, y + MROW_H, C.border) end
      if can_hover and mx >= frozen_x and mx >= x and mx < x + CELL_W and my >= y and my < y + MROW_H then
        hover = { header = true, ch = ch }
      end
    end
  end
  ImGui.PopFont(ctx)

  local function draw_row(row, index)
    local t = row.t
    ImGui.TableNextRow(ctx, 0, MROW_H)
    ImGui.PushID(ctx, t.guid)
    local raw = snap.by_guid[t.guid]
    if raw.selected then ImGui.TableSetBgColor(ctx, ImGui.TableBgTarget_RowBg0, C.select)
    elseif t.master then ImGui.TableSetBgColor(ctx, ImGui.TableBgTarget_RowBg0, C.panel2) end
    ImGui.TableSetColumnIndex(ctx, 0)
    local rx, ry = ImGui.GetCursorScreenPos(ctx)
    if t.master then frozen_y = ry + MROW_H
    else drawn[#drawn + 1] = { index = index, y1 = ry, y2 = ry + MROW_H } end
    local ip = not t.master and M.parse_input(t.input, t.nchan)
    local special = side == "in" and ip and (ip.kind == "midi" or ip.kind == "loopback")
    draw_name_cell(row, rows, index, pass, MROW_H, false,
      special and (M.input_label(t.input, t.nchan, midi_name)) or nil, true)
    if not (side == "in" and t.master) then
      ImGui.SameLine(ctx, 0, 0)
      ImGui.SetCursorScreenPos(ctx, rx + NAME_W - 18, ry)
      lock_button(t, side, MROW_H - 4, can_hover and my >= ry and my < ry + MROW_H,
        multi_for(t, scope_set, scope.tracks, side))
    end
    if base == 2 then
      ImGui.TableSetColumnIndex(ctx, 1)
      draw_toggle_cell(t, "send", scope_set, scope.tracks, MROW_H, index, row.context)
    end
    local fl = analysis.track[t.guid]
    for ch = 0, count - 1 do
      if ImGui.TableSetColumnIndex(ctx, ch + base) then
        local x, y = ImGui.GetCursorScreenPos(ctx)
        local x2, y2 = x + CELL_W, y + MROW_H - 2
        if prev and (prev.ch == ch or prev.guid == t.guid) then ImGui.DrawList_AddRectFilled(dl, x, y, x2, y2, C.cross) end
        if ch % 8 == 0 then ImGui.DrawList_AddLine(dl, x - 1, y - 1, x - 1, y2 + 1, C.line) end
        local kind, index_out, o = crosspoint(t, side, ch)
        if kind then
          local fill = (side == "out" and o and MODE_COL[o.mode]) or C.used
          local collide = side == "out" and fl.out_collision[index_out]
          if ch >= target then fill = C.error end
          if o and o.mute then fill = alpha(fill, 0x70) end
          if o and filter.send ~= nil and o.mode ~= filter.send then fill = alpha(fill, 0x45) end
          -- stereo/multichannel patches are drawn as one bar across their cells
          local l = (kind == "right" or kind == "wide") and x - 1 or x + 3
          local rr = (kind == "left" or kind == "wide") and x2 + 1 or x2 - 3
          local corners = kind == "mono" and ImGui.DrawFlags_RoundCornersAll
            or kind == "left" and ImGui.DrawFlags_RoundCornersLeft
            or kind == "right" and ImGui.DrawFlags_RoundCornersRight or ImGui.DrawFlags_RoundCornersNone
          ImGui.DrawList_AddRectFilled(dl, l, y + 3, rr, y2 - 3, fill, 3, corners)
          if collide then
            -- outline only the outer edges so stereo pairs get one frame
            local x1o, y1o, x2o, y2o = l - 1, y + 2, rr + 1, y2 - 2
            if kind == "mono" then
              ImGui.DrawList_AddRect(dl, x1o, y1o, x2o, y2o, C.collision, 3, 0, 2)
            else
              ImGui.DrawList_AddLine(dl, x1o, y1o, x2o, y1o, C.collision, 2)
              ImGui.DrawList_AddLine(dl, x1o, y2o, x2o, y2o, C.collision, 2)
              if kind == "left" then ImGui.DrawList_AddLine(dl, x1o, y1o, x1o, y2o, C.collision, 2) end
              if kind == "right" then ImGui.DrawList_AddLine(dl, x2o, y1o, x2o, y2o, C.collision, 2) end
            end
          end
        elseif not (side == "in" and t.master) then
          local dot = ch >= device and C.line or C.raised
          ImGui.DrawList_AddRectFilled(dl, x + CELL_W / 2 - 2, y + (MROW_H - 2) / 2 - 2, x + CELL_W / 2 + 2,
            y + (MROW_H - 2) / 2 + 2, dot, 1)
        end
        local key = t.guid .. ":" .. ch
        if kind and lasso and x2 > lasso[1] and x < lasso[3] and y2 > lasso[2] and y < lasso[4]
          and not (side == "in" and t.master) and not M.locked(t, side) and not lasso_seen[key] then
          lasso_seen[key] = true
          lasso_hits[#lasso_hits + 1] = { guid = t.guid, ch = ch }
        end
        if move_cells[key] then
          ImGui.DrawList_AddRect(dl, x + 1, y + 1, x2 - 1, y2 - 1, C.accent, 3, 0, 2)
        elseif cells[key] then
          local removing = ui.drag and ui.drag.remove and not is_resize(ui.drag)
          ImGui.DrawList_AddRect(dl, x + 1, y + 1, x2 - 1, y2 - 1, removing and C.error or C.accent, 3, 0, 2)
        elseif (lasso_seen[key] or (ui.msel and ui.msel.set[key])) and not ui.move then
          ImGui.DrawList_AddRect(dl, x + 1, y + 1, x2 - 1, y2 - 1, C.error, 3, 0, 2)
        end
        local inside = can_hover and mx >= x and mx < x2 and my >= y and my < y2
          and mx >= frozen_x and (t.master or not frozen_y or my >= frozen_y)
        if inside then hover = { guid = t.guid, ch = ch, row = index, t = t, kind = kind, index = index_out, o = o } end
      end
    end
    ImGui.PopID(ctx)
  end

  draw_row({ t = master, depth = 0 }, 0)
  if not clipper or not ImGui.ValidatePtr(clipper, "ImGui_ListClipper*") then clipper = ImGui.CreateListClipper(ctx) end
  ImGui.ListClipper_Begin(clipper, #rows, MROW_H)
  if ui.scroll_index then ImGui.ListClipper_IncludeItemByIndex(clipper, ui.scroll_index - 1); ui.scroll_index = nil end
  if ui.drag and ui.drag.row > 0 then ImGui.ListClipper_IncludeItemByIndex(clipper, ui.drag.row - 1) end
  while ImGui.ListClipper_Step(clipper) do
    local a, b = ImGui.ListClipper_GetDisplayRange(clipper)
    for i = a + 1, b do draw_row(rows[i], i) end
  end
  ImGui.ListClipper_End(clipper)
  extend_paint(drawn, rows)
  if ui.drag or ui.paint then autoscroll(MROW_H, ui.drag and frozen_x or nil) end
  ImGui.EndTable(ctx)
  ImGui.PopStyleVar(ctx)

  -- interaction
  ui.hover_prev = hover and not hover.header and hover or (hover and { ch = hover.ch }) or nil
  local mods = ImGui.GetKeyMods(ctx)
  if hover and hover.header then
    channel_tooltip(side, hover.ch, map[hover.ch], target, device)
  elseif hover and not ui.drag and not ui.rpress then
    if ImGui.IsMouseClicked(ctx, ImGui.MouseButton_Left) then
      if ui.msel and ui.msel.set[hover.guid .. ":" .. hover.ch] then
        ui.move = { start = hover.ch, d = 0 }
      else
        ui.msel = nil
        ui.drag = { row = hover.row, ch = hover.ch, alt = mods & ImGui.Mod_Alt ~= 0, remove = hover.kind ~= nil }
        if hover.kind then
          -- resizing moves the patch end nearest the grabbed cell
          local p0, w = patch_span(hover.t, side, hover.ch)
          local p1 = p0 + w - 1
          ui.drag.anchor = (hover.ch - p0 >= p1 - hover.ch) and p0 or p1
        end
      end
    elseif ImGui.IsMouseClicked(ctx, ImGui.MouseButton_Right) then
      -- a right-click doesn't focus the window: the lasso does, so Delete/Backspace reach it
      ImGui.SetWindowFocus(ctx)
      ui.rpress = { x = mx, y = my, hover = hover }
    elseif not (side == "in" and hover.t.master) then
      local what = (side == "in" and "In " or "Out ") .. (hover.ch + 1)
      local tip = hover.t.name .. " → " .. what
      if M.locked(hover.t, side) then
        tip = tip .. "\n" .. (side == "in" and "Input" or "Outputs") .. " locked: drags skip this track · click the lock to unlock"
      elseif ui.msel and ui.msel.set[hover.guid .. ":" .. hover.ch] then
        tip = tip .. "\nDrag sideways to move the selection · Alt+Left/Right moves by one"
      elseif hover.kind then
        tip = tip .. "\nClick to remove · drag sideways to resize · drag down to remove along the diagonal"
        if side == "out" then tip = tip .. "\nRight-click to edit" end
      else
        tip = tip .. "\nClick: mono · Alt-click or drag across 2: stereo · drag across 3+: multichannel"
          .. "\nDrag down: in sequence (Alt: stereo pairs)"
      end
      tip = tip .. "\nRight-drag: select patches, then Delete"
      ImGui.SetTooltip(ctx, tip)
    end
  end
  -- right button: a short click edits the output, a drag draws a selection lasso
  if ui.rpress then
    local rp = ui.rpress
    if ImGui.IsMouseDown(ctx, ImGui.MouseButton_Right) then
      if ui.lasso_rect or math.abs(mx - rp.x) + math.abs(my - rp.y) > 5 then
        ui.lasso_rect = { math.min(rp.x, mx), math.min(rp.y, my), math.max(rp.x, mx), math.max(rp.y, my) }
        local wdl = ImGui.GetWindowDrawList(ctx)
        ImGui.DrawList_AddRectFilled(wdl, ui.lasso_rect[1], ui.lasso_rect[2], ui.lasso_rect[3], ui.lasso_rect[4], C.error_soft)
        ImGui.DrawList_AddRect(wdl, ui.lasso_rect[1], ui.lasso_rect[2], ui.lasso_rect[3], ui.lasso_rect[4], C.error, 0, 0, 1)
      end
    else
      if ui.lasso_rect then
        local set = {}
        for _, v in ipairs(lasso_hits) do set[v.guid .. ":" .. v.ch] = true end
        ui.msel = #lasso_hits > 0 and { side = side, list = lasso_hits, set = set } or nil
      elseif side == "out" and rp.hover.index then
        if M.locked(rp.hover.t, "out") then lock_message(rp.hover.t, "out")
        else open_picker("out", rp.hover.guid, rp.hover.index, true) end
      end
      ui.rpress, ui.lasso_rect = nil, nil
    end
  end
  if ui.move then
    if hover and not hover.header then ui.move.d = hover.ch - ui.move.start end
    if not ImGui.IsMouseDown(ctx, ImGui.MouseButton_Left) then
      local d = ui.move.d
      ui.move = nil
      if d ~= 0 and ui.msel then move_selection(d) end
    end
  end
  if ui.drag then
    if hover and not hover.header then
      ui.drag.cur_row, ui.drag.cur_ch = hover.row, hover.ch
    else
      if #drawn > 0 and ui.drag.row > 0 then
        -- outside the rows: snap to the last (or first) visible row so the drag reaches it
        if my >= drawn[#drawn].y2 then ui.drag.cur_row = drawn[#drawn].index
        elseif my < drawn[1].y1 then ui.drag.cur_row = drawn[1].index end
      end
      -- right of the last column: follow the mouse into channels not shown yet
      if vis and vis.pitch > 0 then
        local ch = math.floor((mx - (vis.x - vis.ch * vis.pitch)) / vis.pitch)
        if ch >= count then ui.drag.cur_ch = math.min(ch, MAX_CH - 1) end
      end
    end
    ui.drag.reach = math.ceil(((ui.drag.cur_ch or ui.drag.ch) + 1) / 8) * 8 + 8
    if ImGui.IsMouseReleased(ctx, ImGui.MouseButton_Left) then
      local changes, label, err = gesture_changes(ui.drag, rows, side)
      ui.drag = nil
      if err then set_message(err, true)
      elseif label then commit(changes, label) end
    elseif not ImGui.IsMouseDown(ctx, ImGui.MouseButton_Left) then
      ui.drag = nil
    end
  end
end

-- Status bar ------------------------------------------------------------------------------
local function draw_status_bar()
  ImGui.Separator(ctx)
  ImGui.AlignTextToFramePadding(ctx)
  local msg = ui.message
  if ui.msel and ui.view == "matrix" then
    ImGui.TextColored(ctx, C.error, plural(#ui.msel.list, "patch") .. " selected · drag or Alt+Left/Right to move · Delete to remove · Esc to clear")
  elseif ui.lsel and ui.view == "list" then
    ImGui.TextColored(ctx, C.error, plural(#ui.lsel.list, "cell") .. " selected · Alt+Left/Right to move · Delete to clear · Esc to cancel")
  elseif msg then
    local first_line = msg:match("^[^\n]*")
    if msg:find("\n") then first_line = first_line .. " ..." end
    ImGui.TextColored(ctx, ui.message_error and C.error or C.dim, first_line)
    if msg:find("\n") and ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, msg) end
  elseif ui.view == "matrix" then
    -- how to patch: gestures bright, their effect dim
    local hints = { { "Click", "mono" }, { "Alt-click", "stereo" }, { "Drag sideways", "2 stereo, 3+ multichannel" },
      { "Drag down", "in sequence (Alt: stereo pairs)" }, { "Right-drag", "select" } }
    -- keep clear of Undo/Redo: drop trailing hints that don't fit
    local room = ImGui.GetWindowWidth(ctx) - 170 - ImGui.GetCursorPosX(ctx)
    local sep_w = ImGui.CalcTextSize(ctx, "  ·  ")
    local used = 0
    for i, h in ipairs(hints) do
      local w = ImGui.CalcTextSize(ctx, h[1] .. ": " .. h[2]) + (i > 1 and sep_w or 0)
      if used + w > room then break end
      used = used + w
      if i > 1 then ImGui.SameLine(ctx, 0, 0); ImGui.TextColored(ctx, C.faint, "  ·  "); ImGui.SameLine(ctx, 0, 0) end
      ImGui.TextColored(ctx, C.text, h[1])
      ImGui.SameLine(ctx, 0, 0)
      ImGui.TextColored(ctx, C.dim, ": " .. h[2])
    end
  else
    ImGui.TextColored(ctx, C.faint, "Changes apply immediately. Undo with Cmd+Z.")
  end
  local undo, redo = r.Undo_CanUndo2(proj), r.Undo_CanRedo2(proj)
  ImGui.SameLine(ctx, math.max(ImGui.GetCursorPosX(ctx) + 10, ImGui.GetWindowWidth(ctx) - 150))
  ImGui.BeginDisabled(ctx, not undo)
  if ImGui.Button(ctx, "Undo") then undo_redo(false) end
  ImGui.EndDisabled(ctx)
  if undo and ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_AllowWhenDisabled) then ImGui.SetTooltip(ctx, "Undo " .. undo) end
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, not redo)
  if ImGui.Button(ctx, "Redo") then undo_redo(true) end
  ImGui.EndDisabled(ctx)
  if redo and ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_AllowWhenDisabled) then ImGui.SetTooltip(ctx, "Redo " .. redo) end
end

-- Keyboard ---------------------------------------------------------------------------------
local function set_view(view, side)
  if (view and view ~= ui.view) or (side and side ~= ui.side) then ui.msel, ui.lsel = nil, nil end
  if view and view ~= ui.view then ui.view = view; r.SetExtState(EXT, "view", view, true) end
  if side and side ~= ui.side then ui.side = side; r.SetExtState(EXT, "side", side, true) end
end

local function handle_keys(rows, pass, scope)
  local selection = (ui.view == "matrix" and ui.msel) or (ui.view == "list" and ui.lsel)
  local hovered = ImGui.IsWindowHovered(ctx, ImGui.HoveredFlags_RootAndChildWindows)
  -- with a selection under the mouse, take Delete/Backspace/Esc/Alt+arrows from REAPER's
  -- shortcuts even when another REAPER window has the keyboard
  if selection and hovered then ImGui.SetNextFrameWantCaptureKeyboard(ctx, true) end
  if not ImGui.IsWindowFocused(ctx, ImGui.FocusedFlags_RootAndChildWindows) and not (selection and hovered) then return end
  if ImGui.IsPopupOpen(ctx, "", ImGui.PopupFlags_AnyPopupId) then return end
  local mods = ImGui.GetKeyMods(ctx)
  local cmd, shift = mods & ImGui.Mod_Ctrl ~= 0, mods & ImGui.Mod_Shift ~= 0
  local typing = ImGui.IsAnyItemActive(ctx)
  if cmd and ImGui.IsKeyPressed(ctx, ImGui.Key_F, false) then ui.focus_search = true return end
  if typing then
    if ui.search_active and ImGui.IsKeyPressed(ctx, ImGui.Key_Escape, false) then filter.search = "" end
    return
  end
  if filter.search ~= "" and ImGui.IsKeyPressed(ctx, ImGui.Key_Escape, false) then filter.search = "" end
  local delete = ImGui.IsKeyPressed(ctx, ImGui.Key_Delete, false) or ImGui.IsKeyPressed(ctx, ImGui.Key_Backspace, false)
  if selection and ImGui.IsKeyPressed(ctx, ImGui.Key_Escape, false) then
    ui.msel, ui.lsel = nil, nil
    return
  end
  if delete then
    if ui.view == "matrix" and ui.msel then
      local changes, label = removal_changes(ui.msel.list, ui.msel.side)
      if label then commit(changes, label) end
      ui.msel = nil
    elseif ui.view == "list" and ui.lsel then
      remove_lsel()
      ui.lsel = nil
    elseif ui.view == "matrix" and #scope.tracks > 0 then
      -- no lasso selection: all patches of the selected tracks on this side, after confirmation
      local side = ui.side
      local changes = side == "in" and M.op_set(scope.tracks, "input", -1) or M.op_remove_outs(scope.tracks)
      local real = {}
      local count = 0
      for _, c in ipairs(changes) do
        local t = snap.by_guid[c.guid]
        if side == "in" and M.parse_input(t.input, t.nchan).kind ~= "none" then real[#real + 1] = c; count = count + 1
        elseif side == "out" and #t.outs > 0 then real[#real + 1] = c; count = count + #t.outs end
      end
      if #real > 0 then
        ui.confirm = { changes = real, label = string.format("remove %s (%s)", plural(count, side == "in" and "input" or "output"),
          plural(#real, "track")), text = string.format("Remove %s from %s?", plural(count, side == "in" and "input" or "output"),
          plural(#real, "selected track")) }
      end
    end
    return
  end
  local alt = mods & ImGui.Mod_Alt ~= 0
  local left = alt and ImGui.IsKeyPressed(ctx, ImGui.Key_LeftArrow)
  local right = alt and not left and ImGui.IsKeyPressed(ctx, ImGui.Key_RightArrow)
  if (left or right) and selection then
    move_selection(left and -1 or 1)
    return
  end
  if left or right then
    -- Alt+Left/Right: shift the selected tracks' channels by one (matrix: visible side;
    -- list: inputs, with Shift outputs)
    local side = ui.view == "matrix" and ui.side or (shift and "out" or "in")
    local d = left and -1 or 1
    local changes, err = M.op_shift(scope.tracks, { inputs = side == "in", outputs = side == "out", delta = d })
    if err then set_message(err, true)
    elseif #changes == 0 then set_message("Nothing to shift: select tracks with " .. (side == "in" and "inputs." or "outputs."))
    else
      commit(changes, string.format("shift %s by %+d (%s)", side == "in" and "inputs" or "outputs", d,
        plural(#scope.tracks, "track")))
    end
    return
  end
  if cmd and ImGui.IsKeyPressed(ctx, ImGui.Key_Z, false) then
    undo_redo(shift)
  elseif cmd and ImGui.IsKeyPressed(ctx, ImGui.Key_1, false) then set_view("list")
  elseif cmd and ImGui.IsKeyPressed(ctx, ImGui.Key_2, false) then set_view("matrix")
  elseif cmd and ImGui.IsKeyPressed(ctx, ImGui.Key_A, false) then
    local targets = {}
    for _, t in ipairs(snap.tracks) do if pass[t.guid] then targets[#targets + 1] = t end end
    write_selection(targets, true, true)
  elseif not cmd and ImGui.IsKeyPressed(ctx, ImGui.Key_Space, false) then
    r.Main_OnCommand(40044, 0)
  elseif ImGui.IsKeyPressed(ctx, ImGui.Key_UpArrow) or ImGui.IsKeyPressed(ctx, ImGui.Key_DownArrow) then
    if #rows == 0 then return end
    local dir = ImGui.IsKeyPressed(ctx, ImGui.Key_UpArrow) and -1 or 1
    local index = 0
    for i, row in ipairs(rows) do if row.t.guid == ui.focus then index = i end end
    local new = math.max(1, math.min(#rows, index == 0 and 1 or index + dir))
    local anchor = ui.anchor
    click_row(rows, new, pass, shift and ImGui.Mod_Shift or 0)
    if shift then ui.anchor = anchor end
    ui.focus = rows[new].t.guid
    ui.scroll_to, ui.scroll_index = rows[new].t.guid, new
  end
end

-- Main loop ------------------------------------------------------------------------------
local function push_style()
  local vars = {
    { ImGui.StyleVar_WindowPadding, 12, 10 }, { ImGui.StyleVar_FramePadding, 8, 4 },
    { ImGui.StyleVar_ItemSpacing, 8, 6 }, { ImGui.StyleVar_CellPadding, 6, 2 },
    { ImGui.StyleVar_FrameRounding, 5 }, { ImGui.StyleVar_PopupRounding, 8 },
    { ImGui.StyleVar_WindowRounding, 8 }, { ImGui.StyleVar_ChildRounding, 6 },
    { ImGui.StyleVar_GrabRounding, 4 }, { ImGui.StyleVar_ScrollbarRounding, 6 },
    { ImGui.StyleVar_PopupBorderSize, 1 }, { ImGui.StyleVar_WindowBorderSize, 0 },
  }
  for _, v in ipairs(vars) do ImGui.PushStyleVar(ctx, v[1], v[2], v[3]) end
  local cols = {
    { ImGui.Col_WindowBg, C.bg }, { ImGui.Col_ChildBg, C.bg }, { ImGui.Col_PopupBg, C.panel },
    { ImGui.Col_Border, C.border }, { ImGui.Col_Text, C.text }, { ImGui.Col_TextDisabled, C.faint },
    { ImGui.Col_FrameBg, C.panel2 }, { ImGui.Col_FrameBgHovered, C.raised }, { ImGui.Col_FrameBgActive, C.raised },
    { ImGui.Col_Button, C.panel2 }, { ImGui.Col_ButtonHovered, C.raised }, { ImGui.Col_ButtonActive, lighten(C.raised, 15) },
    { ImGui.Col_Header, C.select }, { ImGui.Col_HeaderHovered, C.select_hover }, { ImGui.Col_HeaderActive, C.select_hover },
    { ImGui.Col_TitleBg, C.panel }, { ImGui.Col_TitleBgActive, C.panel2 },
    { ImGui.Col_TableHeaderBg, C.panel }, { ImGui.Col_TableRowBg, 0x00000000 }, { ImGui.Col_TableRowBgAlt, 0xFFFFFF06 },
    { ImGui.Col_TableBorderLight, C.line }, { ImGui.Col_TableBorderStrong, C.border },
    { ImGui.Col_Separator, C.line }, { ImGui.Col_CheckMark, C.accent }, { ImGui.Col_SliderGrab, C.accent },
    { ImGui.Col_ScrollbarBg, C.bg }, { ImGui.Col_ScrollbarGrab, C.raised }, { ImGui.Col_ModalWindowDimBg, 0x00000088 },
  }
  for _, c in ipairs(cols) do ImGui.PushStyleColor(ctx, c[1], c[2]) end
  return #vars, #cols
end

local function draw_header(tin, tout, analysis)
  ImGui.PushFont(ctx, font_bold, 16)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.Text(ctx, "Routing Matrix")
  ImGui.PopFont(ctx)
  ImGui.SameLine(ctx, 0, 8)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextColored(ctx, C.faint, "v" .. VERSION)
  ImGui.SameLine(ctx, 0, 20)
  local v = segmented("##view", { { "list", "List" }, { "matrix", "Matrix" } }, ui.view)
  if v then set_view(v) end
  if ui.view == "matrix" then
    ImGui.SameLine(ctx, 0, 10)
    local s = segmented("##side", { { "in", "Inputs" }, { "out", "Outputs" } }, ui.side)
    if s then set_view(nil, s) end
  end
  if ui.preview then
    ImGui.SameLine(ctx, 0, 12)
    ImGui.AlignTextToFramePadding(ctx)
    ImGui.TextColored(ctx, C.ok, "Preview")
  end
  local target = string.format("Target %d in · %d out%s", tin, tout,
    (settings.target_in or settings.target_out) and "" or " (auto)")
  local device = string.format("Device %d in · %d out", device_in, device_out)
  local w = text_w(target) + 16 + 14 + text_w(device)
  ImGui.SameLine(ctx, math.max(ImGui.GetCursorPosX(ctx) + 12, ImGui.GetWindowWidth(ctx) - w - 12))
  if chip("##target", target, { fill = C.panel2, text = C.dim, h = ImGui.GetFrameHeight(ctx) }) then
    ImGui.OpenPopup(ctx, "target"); anchor_to_item("target", false, true)
  end
  if ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_DelayShort) then ImGui.SetTooltip(ctx, "Set the target interface size") end
  ImGui.SameLine(ctx, 0, 14)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextColored(ctx, C.faint, device)
  place_popup("target")
  if ImGui.BeginPopup(ctx, "target") then draw_target(analysis); close_on_escape(); ImGui.EndPopup(ctx) end
end

local function frame()
  -- a project opened into the same tab may keep the pointer: compare the file too
  local p, file = current_project()
  if p ~= proj or file ~= proj_file then bind_project(p, file) end
  refresh(false)
  device_in, device_out = r.GetNumAudioInputs(), r.GetNumAudioOutputs()

  local tracks, master = snap.tracks, snap.master
  local analysis = M.analyze(tracks, master)
  local tin, tout = target_sizes(analysis)
  local env = { analysis = analysis, target_in = tin, target_out = tout,
                device_in = device_in, device_out = device_out,
                folder_set = filter.folder and M.descendants(tracks, filter.folder) or nil }
  local rows, pass = M.build_rows(tracks, filter, env, collapsed)
  if ui.sort then rows = M.sorted_rows(tracks, pass, ui.sort.key, ui.sort.desc) end
  local scope = M.scope(tracks, master, pass, collapsed)
  local view_tracks, view_master = M.overlay(tracks, master, ui.preview)
  local view_analysis = ui.preview and M.analyze(view_tracks, view_master) or analysis
  ui.preview_next = nil

  draw_header(tin, tout, analysis)
  ImGui.Spacing(ctx)
  local passing = 0
  for _ in pairs(pass) do passing = passing + 1 end
  draw_filter_row(passing, #tracks)
  draw_scope_hint(scope)
  if ui.view == "matrix" and ui.side == "out" then
    ImGui.SameLine(ctx, 0, 24)
    draw_legend()
  end

  local _, avail_h = ImGui.GetContentRegionAvail(ctx)
  local bar_h = ImGui.GetFrameHeightWithSpacing(ctx) + 10
  local lock_changes = changed_locks(tracks, master)
  if #lock_changes > 0 then bar_h = bar_h + ImGui.GetFrameHeightWithSpacing(ctx) end
  local height = math.max(120, avail_h - bar_h)
  -- while an Assign popup is open, the table shows its result and marks changed cells
  local view_rows = rows
  ui.preview_marks = nil
  if ui.preview then
    local by = {}
    for _, t in ipairs(view_tracks) do by[t.guid] = t end
    view_rows = {}
    for i, row in ipairs(rows) do view_rows[i] = { t = by[row.t.guid] or row.t, context = row.context, depth = row.depth } end
    ui.preview_marks = {}
    for _, c in ipairs(ui.preview) do
      ui.preview_marks[c.guid] = ui.preview_marks[c.guid] or {}
      ui.preview_marks[c.guid][c.prop] = true
    end
  end
  if ui.view == "matrix" then
    local target = ui.side == "in" and tin or tout
    local device = ui.side == "in" and device_in or device_out
    draw_matrix(view_rows, pass, view_analysis, target, device, height, view_master, scope)
  else
    draw_list(view_rows, pass, view_analysis, tin, tout, height, view_master, scope)
  end
  finish_paint()

  if ui.open_picker then ImGui.OpenPopup(ctx, "##picker"); ui.open_picker = false end
  local by_guid = { [MASTER] = master }
  for _, t in ipairs(tracks) do by_guid[t.guid] = t end
  place_popup("##picker")
  if ImGui.BeginPopup(ctx, "##picker") then draw_picker(by_guid, analysis, tin, tout); ImGui.EndPopup(ctx) end
  if ui.open_send_menu then ImGui.OpenPopup(ctx, "##sendmenu"); ui.open_send_menu = false end
  if ui.open_rec_menu then ImGui.OpenPopup(ctx, "##recmenu"); ui.open_rec_menu = false end
  if ImGui.BeginPopup(ctx, "##recmenu") then draw_rec_menu(); ImGui.EndPopup(ctx) end
  if ImGui.BeginPopup(ctx, "##sendmenu") then draw_send_menu(); ImGui.EndPopup(ctx) end
  if ui.open_lock_fix then ImGui.OpenPopup(ctx, "##lockfix"); ui.open_lock_fix = false end
  if ImGui.BeginPopup(ctx, "##lockfix") then draw_lock_fix(); ImGui.EndPopup(ctx) end
  if ui.confirm and not ui.confirm.open then ImGui.OpenPopup(ctx, "Remove patches"); ui.confirm.open = true end
  local wx, wy = ImGui.GetWindowPos(ctx)
  local ww, wh = ImGui.GetWindowSize(ctx)
  ImGui.SetNextWindowPos(ctx, wx + ww / 2, wy + wh / 2, ImGui.Cond_Appearing, 0.5, 0.5)
  if ImGui.BeginPopupModal(ctx, "Remove patches", nil, ImGui.WindowFlags_AlwaysAutoResize) then
    local c = ui.confirm
    if not c then ImGui.CloseCurrentPopup(ctx)
    else
      ImGui.Text(ctx, c.text)
      small_text("Undo with Cmd+Z.", C.faint)
      ImGui.Spacing(ctx)
      ImGui.PushStyleColor(ctx, ImGui.Col_Button, C.error_soft)
      if ImGui.Button(ctx, "Remove", 100, 0) then commit(c.changes, c.label); ui.confirm = nil; ImGui.CloseCurrentPopup(ctx) end
      ImGui.PopStyleColor(ctx)
      ImGui.SameLine(ctx)
      if ImGui.Button(ctx, "Cancel", 100, 0) or ImGui.IsKeyPressed(ctx, ImGui.Key_Escape, false) then
        ui.confirm = nil; ImGui.CloseCurrentPopup(ctx)
      end
    end
    ImGui.EndPopup(ctx)
  end

  if #lock_changes > 0 then draw_lock_notice(lock_changes) end
  draw_status_bar()
  handle_keys(rows, pass, scope)
  -- popups drawn this frame set the preview the table shows next frame
  ui.preview = ui.preview_next
end

local function loop()
  local nvars, ncols = push_style()
  ImGui.PushFont(ctx, font, 13)
  ImGui.SetNextWindowSize(ctx, 1100, 720, ImGui.Cond_FirstUseEver)
  ImGui.SetNextWindowSizeConstraints(ctx, 760, 360, 10000, 10000)
  local visible, open = ImGui.Begin(ctx, TITLE .. " " .. VERSION .. "###JGRoutingMatrix", true,
    ImGui.WindowFlags_NoCollapse | ImGui.WindowFlags_NoScrollbar | ImGui.WindowFlags_NoScrollWithMouse)
  if visible then
    local ok, err = xpcall(frame, debug.traceback)
    if not ok then
      ImGui.End(ctx)
      ImGui.PopFont(ctx)
      ImGui.PopStyleColor(ctx, ncols)
      ImGui.PopStyleVar(ctx, nvars)
      error(err, 0)
    end
    ImGui.End(ctx)
  end
  ImGui.PopFont(ctx)
  ImGui.PopStyleColor(ctx, ncols)
  ImGui.PopStyleVar(ctx, nvars)
  if not open then ui.closing = true end
  if not ui.closing then r.defer(loop) end
end

r.atexit(function()
  if r.set_action_options then r.set_action_options(8) end
end)

bind_project(current_project())
r.defer(loop)
