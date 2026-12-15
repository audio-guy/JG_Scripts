-- @description Routing Matrix: hardware input and output patchbay
-- @author Julius Gass
-- @version 1.0.1
-- @about
--   A patchbay for record inputs and hardware outputs of all tracks, independent
--   of the connected audio interface. Prepare a Virtual Soundcheck or live
--   recording project with 64 channels on a laptop with 2.
--
--   Overview
--     Input and output channel strips show used channels, output collisions,
--     channels beyond the current device and beyond the project's target size.
--     Click a channel to filter the tracks using it.
--
--   Editing
--     Changes are staged first and written with Apply as one undo step. Staged
--     cells are highlighted. If REAPER changes a staged value meanwhile, the cell
--     shows a conflict that must be resolved before applying.
--     Bulk actions work on selected tracks that pass the current filter:
--     numbering, output = input, shifting channels (optionally only within a
--     range or block), adding/removing outputs, send mode, master send, record
--     arm and input monitoring.
--
--   Selection is shared with REAPER. Folders collapse inside the tool only;
--   clicking a folder selects its contents too.
--
--   Shortcuts (window focused): Cmd+Z / Cmd+Shift+Z undo/redo staged changes
--   (REAPER undo/redo when nothing is staged), Cmd+Enter apply, Cmd+A select all
--   visible tracks, Cmd+F search, Esc clear search, Space play/stop, arrows move
--   the selection (Shift extends).
--
--   Requires ReaImGui 0.10 or newer.

local VERSION = "1.0.1"
local M = { VERSION = VERSION }
local MAX_CH = 512
local EXT = "JG_Routing_Matrix"
local MASTER = "MASTER"
M.MAX_CH = MAX_CH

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

function M.encode_input(ch, width)
  return ch | (width == 2 and 1024 or 0)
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
  end
  return o
end

function M.encode_out(o)
  local dst = o.ch | (o.rearoute and 512 or 0) | (o.width == 1 and 1024 or 0)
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
  if prop ~= "outs" then return tostring(int(v)) end
  local parts = {}
  for _, o in ipairs(v) do
    local dst, src = M.encode_out(o)
    parts[#parts + 1] = string.format("%d,%d,%d,%.6f,%d", dst, src, o.mode, o.vol, o.mute and 1 or 0)
  end
  return table.concat(parts, ";")
end

-- Channel text: "5" mono, "5/6" or "5s" stereo (1-based, as typed by the user)
function M.parse_channel_text(text)
  text = (text or ""):gsub("%s", ""):lower()
  local a, b = text:match("^(%d+)/(%d+)$")
  local ch, width
  if a then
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

-- Staged changes --------------------------------------------------------------
-- state.pending[guid][prop] = { base = serialized REAPER value when staged, value }
function M.new_state() return { pending = {}, undo = {}, redo = {} } end

local function push_undo(state)
  state.undo[#state.undo + 1] = copy(state.pending)
  if #state.undo > 200 then table.remove(state.undo, 1) end
  state.redo = {}
end

function M.stage(state, snap, changes)
  if not changes or #changes == 0 then return 0 end
  push_undo(state)
  local n = 0
  for _, c in ipairs(changes) do
    local t = snap.by_guid[c.guid]
    if t then
      local p = state.pending[c.guid] or {}
      local cur = M.ser(c.prop, t[c.prop])
      if M.ser(c.prop, c.value) == cur then
        p[c.prop] = nil
      elseif p[c.prop] then
        p[c.prop].value = copy(c.value)
      else
        p[c.prop] = { base = cur, value = copy(c.value) }
      end
      state.pending[c.guid] = next(p) and p or nil
      n = n + 1
    end
  end
  return n
end

function M.undo(state)
  if #state.undo == 0 then return false end
  state.redo[#state.redo + 1] = copy(state.pending)
  state.pending = table.remove(state.undo)
  return true
end

function M.redo(state)
  if #state.redo == 0 then return false end
  state.undo[#state.undo + 1] = copy(state.pending)
  state.pending = table.remove(state.redo)
  return true
end

function M.discard(state)
  if not next(state.pending) then return end
  push_undo(state)
  state.pending = {}
end

local function strip_idx(outs)
  for _, o in ipairs(outs) do o.idx = nil end
end

-- Resolve a conflict. keep=true keeps the staged value on top of REAPER's new one.
function M.resolve(state, snap, guid, prop, keep)
  local p = state.pending[guid]
  local e = p and p[prop]
  local t = snap.by_guid[guid]
  if not e or not t then return end
  push_undo(state)
  if keep then
    e.base = M.ser(prop, t[prop])
    if prop == "outs" then strip_idx(e.value) end -- REAPER's send indices changed
  else
    p[prop] = nil
    if not next(p) then state.pending[guid] = nil end
  end
end

-- After a refresh: drop entries of deleted tracks and entries REAPER now matches.
function M.reconcile(state, snap)
  local dropped = 0
  for guid, p in pairs(state.pending) do
    local t = snap.by_guid[guid]
    if not t then
      state.pending[guid] = nil
      dropped = dropped + 1
    else
      for prop, e in pairs(p) do
        if M.ser(prop, e.value) == M.ser(prop, t[prop]) then p[prop] = nil end
      end
      if not next(p) then state.pending[guid] = nil end
    end
  end
  return dropped
end

function M.conflict(snap, guid, prop, e)
  local t = snap.by_guid[guid]
  return t ~= nil and e.base ~= M.ser(prop, t[prop])
end

function M.stats(state, snap)
  local s = { changes = 0, tracks = 0, conflicts = 0 }
  for guid, p in pairs(state.pending) do
    s.tracks = s.tracks + 1
    for prop, e in pairs(p) do
      s.changes = s.changes + 1
      if M.conflict(snap, guid, prop, e) then s.conflicts = s.conflicts + 1 end
    end
  end
  return s
end

local PROPS = { "input", "arm", "mon", "mainsend", "outs" }
M.PROPS = PROPS

-- Effective view: REAPER values overlaid with staged values.
function M.effective(state, snap)
  local list = {}
  local function view(t)
    local e = setmetatable({ changed = {}, conflicted = {} }, { __index = t })
    local p = state.pending[t.guid]
    if p then
      for prop, entry in pairs(p) do
        e[prop] = entry.value
        e.changed[prop] = true
        if entry.base ~= M.ser(prop, t[prop]) then e.conflicted[prop] = true end
      end
    end
    return e
  end
  for _, t in ipairs(snap.tracks) do list[#list + 1] = view(t) end
  return list, snap.master and view(snap.master) or nil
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
    or f.no_out or f.collision or f.beyond_target or f.beyond_device or f.hide_folders
    or f.channel ~= nil
end

-- f: { search, folder (guid), items ("with"|"without"), armed, no_input, no_out,
--      collision, beyond_target, beyond_device, hide_folders, channel = {side, ch} }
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
  if f.hide_folders and t.folder then return false end
  local fl = env.analysis.track[t.guid]
  if f.collision and not fl.collision then return false end
  if f.beyond_target and not (fl.max_in > env.target_in or fl.max_out > env.target_out) then return false end
  if f.beyond_device and not (fl.max_in > env.device_in or fl.max_out > env.device_out) then return false end
  if f.channel then
    local users = f.channel.side == "in" and env.analysis.ins[f.channel.ch]
      or env.analysis.outs[f.channel.ch]
    local found = false
    for _, u in ipairs(users or {}) do if u.guid == t.guid then found = true end end
    if not found then return false end
  end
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

local function auto_width(t, width)
  if width == "stereo" then return 2 end
  if width == "mono" then return 1 end
  local p = M.parse_input(t.input, t.nchan)
  return (p.kind == "audio" and p.stereo) and 2 or 1
end

-- p: { inputs, in_start (0-based), outputs, out_start (0-based), width }
function M.op_number(tracks, p)
  local changes, over = {}, {}
  local nin, nout = p.in_start or 0, p.out_start or 0
  for _, t in ipairs(tracks) do
    if not t.master then
      local w = auto_width(t, p.width)
      local kind = M.parse_input(t.input, t.nchan).kind
      if p.inputs and (kind == "audio" or kind == "none") then
        if nin + w > MAX_CH then over[#over + 1] = t.name
        else changes[#changes + 1] = { guid = t.guid, prop = "input", value = M.encode_input(nin, w) } end
        nin = nin + w
      end
      if p.outputs then
        if nout + w > MAX_CH then over[#over + 1] = t.name
        else changes[#changes + 1] = { guid = t.guid, prop = "outs", value = with_primary(t.outs, nout, w) } end
        nout = nout + w
      end
    end
  end
  if #over > 0 then return nil, "Beyond channel " .. MAX_CH .. ": " .. names(over) end
  return changes
end

function M.op_out_equals_in(tracks)
  local changes, skipped = {}, 0
  for _, t in ipairs(tracks) do
    if not t.master then
      local p = M.parse_input(t.input, t.nchan)
      if p.kind == "audio" then
        changes[#changes + 1] = { guid = t.guid, prop = "outs", value = with_primary(t.outs, p.ch, p.width) }
      else
        skipped = skipped + 1
      end
    end
  end
  return changes, nil, skipped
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
    if p.inputs and not t.master then
      local ip = M.parse_input(t.input, t.nchan)
      if ip.kind == "audio" and in_range(ip.ch) then
        if ok(ip.ch + d, ip.width) then
          changes[#changes + 1] = { guid = t.guid, prop = "input", value = M.encode_input(ip.ch + d, ip.width) }
        else failed = true end
      end
    end
    if p.outputs then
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

-- p: { how = "fixed"|"sequential"|"input", ch (0-based), width, mode }
function M.op_add_out(tracks, p)
  local changes, over, skipped = {}, {}, 0
  local next_ch = p.ch or 0
  for _, t in ipairs(tracks) do
    local ch, width = p.ch, p.width
    if p.how == "sequential" then
      ch = next_ch
      next_ch = next_ch + width
    elseif p.how == "input" then
      local ip = not t.master and M.parse_input(t.input, t.nchan)
      if ip and ip.kind == "audio" then ch, width = ip.ch, ip.width else ch = nil end
    end
    if not ch then
      skipped = skipped + 1
    elseif ch + width > MAX_CH then
      over[#over + 1] = t.name
    else
      local exists = false
      for _, o in ipairs(t.outs) do
        if not o.rearoute and o.ch == ch and o.width == width and o.src_ch == 0 and not o.src_none then exists = true end
      end
      if exists then skipped = skipped + 1
      else
        local list = copy(t.outs)
        list[#list + 1] = M.new_out(ch, width, p.mode)
        changes[#changes + 1] = { guid = t.guid, prop = "outs", value = list }
      end
    end
  end
  if #over > 0 then return nil, "Beyond channel " .. MAX_CH .. ": " .. names(over) end
  return changes, nil, skipped
end

function M.op_remove_outs(tracks)
  local changes = {}
  for _, t in ipairs(tracks) do
    if #t.outs > 0 then changes[#changes + 1] = { guid = t.guid, prop = "outs", value = {} } end
  end
  return changes
end

function M.op_send_mode(tracks, mode)
  local changes = {}
  for _, t in ipairs(tracks) do
    if #t.outs > 0 then
      local list = copy(t.outs)
      for _, o in ipairs(list) do o.mode = mode end
      changes[#changes + 1] = { guid = t.guid, prop = "outs", value = list }
    end
  end
  return changes
end

function M.op_set(tracks, prop, value)
  local changes = {}
  for _, t in ipairs(tracks) do
    if not t.master then changes[#changes + 1] = { guid = t.guid, prop = prop, value = value } end
  end
  return changes
end

-- Blocks (named channel ranges) ----------------------------------------------
function M.parse_blocks(text)
  local list = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local a, b, name = line:match("^(%d+)\t(%d+)\t(.*)$")
    if a then list[#list + 1] = { first = tonumber(a), last = tonumber(b), name = name } end
  end
  table.sort(list, function(x, y) return x.first < y.first end)
  return list
end

function M.serialize_blocks(list)
  local lines = {}
  for _, b in ipairs(list) do
    lines[#lines + 1] = string.format("%d\t%d\t%s", b.first, b.last, (b.name:gsub("[\t\n]", " ")))
  end
  return table.concat(lines, "\n")
end

function M.block_at(blocks, ch)
  for i, b in ipairs(blocks) do
    if ch >= b.first and ch <= b.last then return b, i end
  end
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

local function track_color(api, tr)
  local c = int(api.GetTrackColor(tr))
  if c & 0x1000000 == 0 then return nil end
  local r, g, b = api.ColorFromNative(c & 0xFFFFFF)
  return (r << 24) | (g << 16) | (b << 8) | 0xFF
end

function M.read_project(api, proj)
  local snap = { proj = proj, tracks = {}, by_guid = {} }
  local parents = {}
  for i = 0, api.CountTracks(proj) - 1 do
    local tr = api.GetTrack(proj, i)
    local _, name = api.GetTrackName(tr)
    local t = {
      ptr = tr, index = i, number = i + 1, guid = api.GetTrackGUID(tr), name = name,
      depth = #parents, parent = parents[#parents], color = track_color(api, tr),
      has_items = api.CountTrackMediaItems(tr) > 0, selected = api.IsTrackSelected(tr),
      input = int(api.GetMediaTrackInfo_Value(tr, "I_RECINPUT")),
      arm = int(api.GetMediaTrackInfo_Value(tr, "I_RECARM")),
      mon = int(api.GetMediaTrackInfo_Value(tr, "I_RECMON")),
      mainsend = int(api.GetMediaTrackInfo_Value(tr, "B_MAINSEND")),
      nchan = int(api.GetMediaTrackInfo_Value(tr, "I_NCHAN")),
      outs = read_outs(api, tr),
    }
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
                  input = -1, arm = 0, mon = 0, mainsend = 0, has_items = false }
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

local INFO_KEY = { input = "I_RECINPUT", arm = "I_RECARM", mon = "I_RECMON", mainsend = "B_MAINSEND" }

-- Writes all staged changes as one undo step. Refuses while conflicts exist.
function M.apply(api, snap, state)
  local stats = M.stats(state, snap)
  if stats.conflicts > 0 then return nil, "Resolve conflicts before applying." end
  if stats.changes == 0 then return { changes = 0, errors = {} } end
  local proj, errors = snap.proj, {}
  api.Undo_BeginBlock2(proj)
  api.PreventUIRefresh(1)
  local order = { snap.master }
  for _, t in ipairs(snap.tracks) do order[#order + 1] = t end
  for _, t in ipairs(order) do
    local p = state.pending[t.guid]
    if p then
      local tr = t.ptr
      if t.master and api.GetMasterTrack(proj) ~= tr then tr = api.GetMasterTrack(proj) end
      if not t.master and not api.ValidatePtr2(proj, tr, "MediaTrack*") then
        errors[#errors + 1] = t.name .. ": track no longer exists"
      else
        for _, prop in ipairs(PROPS) do
          local e = p[prop]
          if e and prop == "outs" then
            write_outs(api, tr, e.value, errors, t.name)
          elseif e then
            api.SetMediaTrackInfo_Value(tr, INFO_KEY[prop], e.value)
            if int(api.GetMediaTrackInfo_Value(tr, INFO_KEY[prop])) ~= int(e.value) then
              errors[#errors + 1] = string.format("%s: REAPER did not accept %s", t.name, prop)
            end
          end
        end
      end
    end
  end
  api.PreventUIRefresh(-1)
  api.Undo_EndBlock2(proj, string.format("Routing Matrix: apply %d change%s on %d track%s",
    stats.changes, stats.changes == 1 and "" or "s", stats.tracks, stats.tracks == 1 and "" or "s"), -1)
  api.TrackList_AdjustWindows(false)
  api.UpdateArrange()
  state.pending, state.undo, state.redo = {}, {}, {}
  return { changes = stats.changes, tracks = stats.tracks, errors = errors }
end

function M.load_settings(api, proj)
  local function get(key)
    local ok, v = api.GetProjExtState(proj, EXT, key)
    return ok == 1 and v ~= "" and v or nil
  end
  return {
    target_in = tonumber(get("target_in") or ""), target_out = tonumber(get("target_out") or ""),
    blocks_in = M.parse_blocks(get("blocks_in")), blocks_out = M.parse_blocks(get("blocks_out")),
  }
end

function M.save_settings(api, proj, s)
  api.SetProjExtState(proj, EXT, "target_in", s.target_in and tostring(s.target_in) or "")
  api.SetProjExtState(proj, EXT, "target_out", s.target_out and tostring(s.target_out) or "")
  api.SetProjExtState(proj, EXT, "blocks_in", M.serialize_blocks(s.blocks_in))
  api.SetProjExtState(proj, EXT, "blocks_out", M.serialize_blocks(s.blocks_out))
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
    "SelectableFlags", "FontFlags", "TableBgTarget", "InputTextFlags", "HoveredFlags", "FocusedFlags",
    "Cond", "PopupFlags", "ChildFlags", "DrawFlags" }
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
  pending = 0xF2B544FF, pending_soft = 0xF2B54426,
  conflict = 0xF2655DFF, conflict_soft = 0xF2655D33,
  collision = 0xF08C3EFF, collision_soft = 0xF08C3E38,
  arm = 0xE5484DFF, ok = 0x46C89AFF,
  select = 0x5AA9F52E, select_hover = 0x5AA9F540,
}
local BLOCK_COLORS = { 0x7E9CF2FF, 0x5CC7B2FF, 0xC492EAFF, 0xE6B86AFF, 0x72C077FF, 0xE27B9DFF, 0x9DB2C7FF }
local ROW_H, CHIP_H, BOX_W, BOX_H = 26, 20, 26, 18
local MODES = { { 0, "Post-fader" }, { 3, "Post-FX (pre-fader)" }, { 1, "Pre-FX" } }
local MON = { [0] = "Off", [1] = "On", [2] = "Auto" }

local function alpha(col, a) return (col & 0xFFFFFF00) | a end
local function lighten(col, amount)
  local rr, gg, bb, aa = (col >> 24) & 255, (col >> 16) & 255, (col >> 8) & 255, col & 255
  rr, gg, bb = math.min(255, rr + amount), math.min(255, gg + amount), math.min(255, bb + amount)
  return (rr << 24) | (gg << 16) | (bb << 8) | aa
end

-- State -----------------------------------------------------------------------
local state = M.new_state()
local proj, snap, settings
local last_change, last_read = -1, 0
local filter = { search = "" }
local collapsed = {}
local ui = {
  anchor = nil, focus = nil, message = nil, message_error = false,
  picker = nil, open_picker = false, preview = nil, preview_next = nil, popup_pos = {},
  focus_search = false, scroll_to = nil, close_requested = false, closing = false,
  shift = { inputs = true, outputs = true, delta = 3, range = 0, first = 1, last = 32 },
  number = { inputs = true, outputs = true, in_start = 1, out_start = 1, width = 1 },
  add = { how = 1, ch = 1, width = 1, mode = 1 },
}
local device_in, device_out = 0, 0
local clipper

local function set_message(text, is_error)
  ui.message, ui.message_error = text, is_error or false
end

local function current_project() return (r.EnumProjects(-1)) end
local function project_name(p)
  local name = r.GetProjectName(p)
  return (name and name ~= "") and name or "Unsaved project"
end

local function refresh(force)
  local now = r.time_precise()
  local cc = r.GetProjectStateChangeCount(proj)
  if force or not snap or cc ~= last_change or now - last_read > 0.5 then
    snap = M.read_project(r, proj)
    last_change, last_read = cc, now
    local dropped = M.reconcile(state, snap)
    if dropped > 0 then
      set_message(string.format("Dropped staged changes of %d deleted track%s.", dropped, dropped == 1 and "" or "s"))
    end
  else
    for _, t in ipairs(snap.tracks) do t.selected = r.IsTrackSelected(t.ptr) end
    snap.master.selected = r.IsTrackSelected(snap.master.ptr)
  end
end

local function bind_project(p)
  proj = p
  settings = M.load_settings(r, proj)
  state = M.new_state()
  filter.channel, filter.folder = nil, nil
  collapsed = {}
  snap = nil
  refresh(true)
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

-- A clickable rounded label. st: fill, border, text, dashed, thick, w, dot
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
  return clicked, hovered
end

local function toggle_chip(id, label, on, w)
  return chip(id, label, { w = w, fill = on and C.accent_mid or C.panel2,
                           border = on and C.accent or C.border, text = on and C.text or C.dim })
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

-- Keep the next item on the current line if it fits, otherwise wrap.
local function flow(width, spacing)
  spacing = spacing or 4
  local last_x = ImGui.GetItemRectMax(ctx)
  local right = ImGui.GetWindowPos(ctx) + ImGui.GetWindowWidth(ctx) - 12
  if last_x + spacing + width <= right then ImGui.SameLine(ctx, 0, spacing) end
end

local function text_w(label) return (ImGui.CalcTextSize(ctx, label)) end

-- Remember where a popup should appear: below (or above) the item just drawn.
local function anchor_to_item(id, above, right_align)
  local x1, y1 = ImGui.GetItemRectMin(ctx)
  local x2, y2 = ImGui.GetItemRectMax(ctx)
  ui.popup_pos[id] = { right_align and x2 or x1, above and y1 - 4 or y2 + 4, right_align and 1 or 0, above and 1 or 0 }
end

local function place_popup(id)
  local p = ui.popup_pos[id]
  if p then ImGui.SetNextWindowPos(ctx, p[1], p[2], ImGui.Cond_Appearing, p[3], p[4]) end
end

local function small_text(text, col)
  ImGui.PushFont(ctx, nil, 11)
  ImGui.TextColored(ctx, col or C.dim, text)
  ImGui.PopFont(ctx)
end

local function target_sizes(analysis)
  local tin = settings.target_in or M.auto_target(analysis.max_in, device_in)
  local tout = settings.target_out or M.auto_target(analysis.max_out, device_out)
  return tin, tout
end

local function colored_blocks(list)
  local out = {}
  for i, b in ipairs(list) do
    out[i] = { first = b.first, last = b.last, name = b.name, color = BLOCK_COLORS[(i - 1) % #BLOCK_COLORS + 1] }
  end
  return out
end

-- Channel strip -----------------------------------------------------------------
local function strip_box_style(ch, users, side, target, device, block)
  local n = users and #users or 0
  local st = { fill = C.panel2, border = nil, text = C.faint }
  if n > 0 then st.fill, st.text = C.used, C.text end
  if side == "out" and n > 1 then st.fill = C.collision end
  if side == "in" and n > 1 then st.dot = C.pending end
  if ch >= target then st.fill, st.text = n > 0 and C.conflict or C.panel2, C.text end
  if ch >= device then st.dashed, st.border = true, n > 0 and lighten(st.fill, 50) or C.faint end
  if block and n == 0 then st.fill = alpha(block.color, 0x30) end
  return st
end

local function draw_strip(side, label, analysis, target, device, blocks)
  local map = side == "in" and analysis.ins or analysis.outs
  local max_used = side == "in" and analysis.max_in or analysis.max_out
  local count = math.max(target, max_used)
  local dl = ImGui.GetWindowDrawList(ctx)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.PushFont(ctx, font_bold, 12)
  ImGui.TextColored(ctx, C.dim, label)
  ImGui.PopFont(ctx)
  local label_w = 64
  ImGui.SameLine(ctx, label_w)
  local start_x = ImGui.GetCursorPosX(ctx)
  local avail = ImGui.GetContentRegionAvail(ctx)
  local group_w = 8 * (BOX_W + 2) + 8
  local groups_per_row = math.max(1, math.floor((avail + 8) / group_w))
  ImGui.PushFont(ctx, nil, 10)
  for ch = 0, count - 1 do
    local g = ch // 8
    if ch > 0 and ch % 8 == 0 then
      if g % groups_per_row == 0 then
        ImGui.SetCursorPosX(ctx, start_x)
      else
        ImGui.SameLine(ctx, 0, 8)
      end
    elseif ch > 0 then
      ImGui.SameLine(ctx, 0, 2)
    end
    local users = map[ch]
    local block = M.block_at(blocks, ch)
    local st = strip_box_style(ch, users, side, target, device, block)
    st.w, st.h = BOX_W, BOX_H
    local active = filter.channel and filter.channel.side == side and filter.channel.ch == ch
    if active then st.border, st.thick, st.dashed = C.text, 2, false end
    local x, y = ImGui.GetCursorScreenPos(ctx)
    if chip("##" .. side .. ch, tostring(ch + 1), st) then
      filter.channel = (not active) and { side = side, ch = ch } or nil
    end
    if block then
      ImGui.DrawList_AddRectFilled(dl, x, y + BOX_H + 1, x + BOX_W + 2, y + BOX_H + 3, block.color)
    end
    if ImGui.IsItemHovered(ctx) and ImGui.BeginTooltip(ctx) then
      ImGui.PushFont(ctx, nil, 13)
      local head = (side == "in" and "In " or "Out ") .. (ch + 1)
      if block then head = head .. "  ·  " .. block.name end
      ImGui.Text(ctx, head)
      if users then
        local list = {}
        for _, u in ipairs(users) do list[#list + 1] = u.name end
        ImGui.TextColored(ctx, (#users > 1 and side == "out") and C.collision or C.dim, table.concat(list, ", "))
        if #users > 1 then
          ImGui.TextColored(ctx, side == "out" and C.collision or C.pending,
            side == "out" and "Collision: signals are summed" or "Shared input")
        end
      else
        ImGui.TextColored(ctx, C.faint, "Free")
      end
      if ch >= target then ImGui.TextColored(ctx, C.conflict, "Beyond target size (" .. target .. ")") end
      if ch >= device then ImGui.TextColored(ctx, C.faint, "Not on current device (" .. device .. ")") end
      ImGui.TextColored(ctx, C.faint, active and "Click to clear filter" or "Click to filter tracks")
      ImGui.PopFont(ctx)
      ImGui.EndTooltip(ctx)
    end
  end
  ImGui.PopFont(ctx)
  ImGui.Dummy(ctx, 0, 2)
end

-- Channel picker popup -----------------------------------------------------------
local function picker_grid(side, current_ch, current_w, width, analysis, target, device, blocks, on_pick)
  local map = side == "in" and analysis.ins or analysis.outs
  local count = math.max(target, (side == "in" and analysis.max_in or analysis.max_out))
  local rows = math.ceil(count / 8)
  local row_h = math.max(BOX_H + 2, ImGui.GetFrameHeight(ctx)) + 6
  local h = math.min(rows * row_h + 10, 12 * row_h)
  if ImGui.BeginChild(ctx, "##grid", 8 * (BOX_W + 6) + 84, h) then
    ImGui.PushFont(ctx, nil, 11)
    local last_block
    for row = 0, rows - 1 do
      local first = row * 8
      local block = M.block_at(blocks, first)
      ImGui.AlignTextToFramePadding(ctx)
      local label = (block and block ~= last_block) and block.name or ""
      if #label > 10 then label = label:sub(1, 9) .. "." end
      ImGui.TextColored(ctx, block and block.color or C.faint, label)
      last_block = block
      ImGui.SameLine(ctx, 60)
      for ch = first, math.min(first + 7, count - 1) do
        if ch > first then ImGui.SameLine(ctx, 0, 4) end
        local users = map[ch]
        local selected = current_ch and ch >= current_ch and ch < current_ch + current_w
        local st = { w = BOX_W + 2, h = BOX_H + 2, fill = C.panel2, text = C.dim }
        if users then st.fill, st.text = C.used_soft, C.text end
        if selected then st.fill, st.border, st.text = C.accent, C.text, 0x0E1116FF end
        if ch >= target then st.text = C.conflict end
        if ch >= device and not selected then st.dashed, st.border = true, C.faint end
        if ch + width > MAX_CH then
          ImGui.BeginDisabled(ctx, true)
          chip("##p" .. ch, tostring(ch + 1), st)
          ImGui.EndDisabled(ctx)
        elseif chip("##p" .. ch, tostring(ch + 1), st) then
          on_pick(ch)
        end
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

local function stage(changes, label)
  if changes and #changes > 0 then
    M.stage(state, snap, changes)
    if label then set_message(label) end
  end
end

local function draw_picker(eff_by, analysis, tin, tout)
  local p = ui.picker
  local t = p and eff_by[p.guid]
  if not t then ImGui.CloseCurrentPopup(ctx); return end
  local side = p.kind == "input" and "in" or "out"
  local target, device = side == "in" and tin or tout, side == "in" and device_in or device_out
  local blocks = colored_blocks(side == "in" and settings.blocks_in or settings.blocks_out)
  ImGui.PushFont(ctx, font_bold, 14)
  ImGui.Text(ctx, t.name)
  ImGui.PopFont(ctx)
  ImGui.SameLine(ctx)
  small_text(p.kind == "input" and "Record input" or (p.index and "Hardware output" or "New hardware output"))

  local current_ch, current_w, out
  if p.kind == "input" then
    local label, ip = M.input_label(t.input, t.nchan, function(d) local ok, n = r.GetMIDIInputName(d, "") return ok and n or nil end)
    if ip.kind == "audio" then current_ch, current_w = ip.ch, ip.width
    elseif ip.kind ~= "none" then small_text("Current: " .. label .. " (choose a channel to patch an audio input)", C.pending) end
  elseif p.index then
    out = t.outs[p.index]
    if not out then ImGui.CloseCurrentPopup(ctx); return end
    current_ch, current_w = out.ch, out.width
  end
  p.width = p.width or current_w or 1
  if p.width > 2 then p.width = current_w end

  -- width + typed entry
  if (current_w or 1) <= 2 then
    if toggle_chip("##mono", "Mono", p.width == 1, 64) then p.width = 1 end
    ImGui.SameLine(ctx, 0, 4)
    if toggle_chip("##stereo", "Stereo", p.width == 2, 64) then p.width = 2 end
    ImGui.SameLine(ctx, 0, 12)
  end
  ImGui.SetNextItemWidth(ctx, 110)
  if ui.picker_focus then ImGui.SetKeyboardFocusHere(ctx); ui.picker_focus = false end
  local rv
  rv, p.text = ImGui.InputTextWithHint(ctx, "##type", "5, 5/6 or 5s", p.text or "", ImGui.InputTextFlags_EnterReturnsTrue)
  local typed_ch, typed_w
  if rv then
    typed_ch, typed_w = M.parse_channel_text(p.text)
    if not typed_ch then p.error = "Enter 5, 5/6 or 5s (1-" .. MAX_CH .. ")" end
  end

  local function pick(ch, width)
    width = width or p.width
    if p.kind == "input" then
      stage({ { guid = t.guid, prop = "input", value = M.encode_input(ch, width) } })
    else
      local list = copy(t.outs)
      if out then
        local o = list[p.index]
        if o.width ~= width then o.src_ch = 0 end
        o.ch, o.width = ch, width
      else
        list[#list + 1] = M.new_out(ch, width)
      end
      stage({ { guid = t.guid, prop = "outs", value = list } })
    end
    ImGui.CloseCurrentPopup(ctx)
  end
  if typed_ch then pick(typed_ch, typed_w) end
  if p.error then ImGui.TextColored(ctx, C.conflict, p.error) end

  ImGui.Dummy(ctx, 0, 2)
  picker_grid(side, current_ch, current_w or p.width, p.width, analysis, target, device, blocks, function(ch) pick(ch) end)

  if p.kind == "input" then
    if button("No input") then
      stage({ { guid = t.guid, prop = "input", value = -1 } })
      ImGui.CloseCurrentPopup(ctx)
    end
  elseif out then
    ImGui.Separator(ctx)
    -- source channels
    local nchan = math.max(2, t.nchan or 2)
    local items, values, sel = {}, {}, 0
    for s = 0, nchan - out.width, out.width == 1 and 1 or out.width do
      items[#items + 1] = "Track " .. M.ch_label(s, out.width)
      values[#values + 1] = s
      if s == out.src_ch then sel = #values - 1 end
    end
    local function set_out(fn)
      local list = copy(t.outs)
      fn(list[p.index])
      stage({ { guid = t.guid, prop = "outs", value = list } })
    end
    ImGui.SetNextItemWidth(ctx, 150)
    local crv, csel = ImGui.Combo(ctx, "Source", sel, table.concat(items, "\0") .. "\0")
    if crv then set_out(function(o) o.src_ch, o.src_none = values[csel + 1], false end) end
    local msel = 0
    for i, m in ipairs(MODES) do if m[1] == out.mode then msel = i - 1 end end
    local mitems = {}
    for _, m in ipairs(MODES) do mitems[#mitems + 1] = m[2] end
    ImGui.SetNextItemWidth(ctx, 150)
    local mrv, mnew = ImGui.Combo(ctx, "Send mode", msel, table.concat(mitems, "\0") .. "\0")
    if mrv then set_out(function(o) o.mode = MODES[mnew + 1][1] end) end
    local db = out.vol > 0 and 20 * math.log(out.vol, 10) or -150
    p.db = p.db_editing and p.db or db
    ImGui.SetNextItemWidth(ctx, 150)
    local _, ndb = ImGui.SliderDouble(ctx, "Volume", math.max(-60, p.db), -60, 12, "%.1f dB")
    p.db = ndb
    p.db_editing = ImGui.IsItemActive(ctx)
    if ImGui.IsItemDeactivatedAfterEdit(ctx) then
      set_out(function(o) o.vol = p.db <= -60 and 0 or 10 ^ (p.db / 20) end)
    end
    local murv, mute = ImGui.Checkbox(ctx, "Mute", out.mute)
    if murv then set_out(function(o) o.mute = mute end) end
    ImGui.SameLine(ctx, 0, 24)
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, C.conflict_soft)
    if ImGui.Button(ctx, "Remove output") then
      local list = copy(t.outs)
      table.remove(list, p.index)
      stage({ { guid = t.guid, prop = "outs", value = list } })
      ImGui.CloseCurrentPopup(ctx)
    end
    ImGui.PopStyleColor(ctx)
  end
  if ImGui.IsKeyPressed(ctx, ImGui.Key_Escape) then ImGui.CloseCurrentPopup(ctx) end
end

local function open_picker(kind, guid, index)
  anchor_to_item("##picker")
  ui.picker = { kind = kind, guid = guid, index = index }
  ui.open_picker, ui.picker_focus = true, true
end

-- Conflicts popup -----------------------------------------------------------------
local PROP_LABEL = { input = "Input", arm = "Arm", mon = "Monitoring", mainsend = "Master send", outs = "Hardware outputs" }
local function value_text(t, prop, v)
  if prop == "input" then return (M.input_label(v, t.nchan)) end
  if prop == "outs" then
    local l = {}
    for _, o in ipairs(v) do l[#l + 1] = M.out_label(o) end
    return #l > 0 and table.concat(l, ", ") or "none"
  end
  if prop == "mon" then return MON[int(v)] or tostring(v) end
  return int(v) ~= 0 and "On" or "Off"
end

local function draw_conflicts()
  local list = {}
  for _, t in ipairs({ snap.master, table.unpack(snap.tracks) }) do
    local p = state.pending[t.guid]
    if p then
      for _, prop in ipairs(PROPS) do
        local e = p[prop]
        if e and M.conflict(snap, t.guid, prop, e) then list[#list + 1] = { t = t, prop = prop, e = e } end
      end
    end
  end
  if #list == 0 then ImGui.CloseCurrentPopup(ctx); return end
  ImGui.PushFont(ctx, font_bold, 14)
  ImGui.Text(ctx, "Changed in REAPER meanwhile")
  ImGui.PopFont(ctx)
  small_text("Keep your staged value or take REAPER's current value.")
  ImGui.Separator(ctx)
  for i, c in ipairs(list) do
    ImGui.PushID(ctx, "c" .. i)
    ImGui.Text(ctx, c.t.name .. "  ·  " .. PROP_LABEL[c.prop])
    small_text("Staged: " .. value_text(c.t, c.prop, c.e.value), C.pending)
    small_text("REAPER: " .. value_text(c.t, c.prop, c.t[c.prop]), C.conflict)
    if ImGui.SmallButton(ctx, "Keep mine") then M.resolve(state, snap, c.t.guid, c.prop, true) end
    ImGui.SameLine(ctx)
    if ImGui.SmallButton(ctx, "Take REAPER") then M.resolve(state, snap, c.t.guid, c.prop, false) end
    ImGui.Spacing(ctx)
    ImGui.PopID(ctx)
  end
  ImGui.Separator(ctx)
  if button("Keep all mine") then for _, c in ipairs(list) do M.resolve(state, snap, c.t.guid, c.prop, true) end end
  ImGui.SameLine(ctx)
  if button("Take all from REAPER") then for _, c in ipairs(list) do M.resolve(state, snap, c.t.guid, c.prop, false) end end
end

-- Settings popup (target size and blocks) ------------------------------------------
local function draw_block_editor(key, side_label)
  local blocks = settings[key]
  ImGui.SeparatorText(ctx, side_label .. " blocks")
  local changed, remove = false, nil
  for i, b in ipairs(blocks) do
    ImGui.PushID(ctx, key .. i)
    local col = BLOCK_COLORS[(i - 1) % #BLOCK_COLORS + 1]
    local x, y = ImGui.GetCursorScreenPos(ctx)
    ImGui.DrawList_AddRectFilled(ImGui.GetWindowDrawList(ctx), x, y + 4, x + 6, y + 18, col, 2)
    ImGui.Dummy(ctx, 8, 20)
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 140)
    local rv, name = ImGui.InputText(ctx, "##name", b.name)
    if rv then b.name, changed = name, true end
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 90)
    local rv1, first = ImGui.InputInt(ctx, "##first", b.first + 1, 1, 8)
    ImGui.SameLine(ctx)
    ImGui.Text(ctx, "to")
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 90)
    local rv2, last = ImGui.InputInt(ctx, "##last", b.last + 1, 1, 8)
    if rv1 or rv2 then
      first = math.max(1, math.min(MAX_CH, first))
      last = math.max(first, math.min(MAX_CH, last))
      b.first, b.last, changed = first - 1, last - 1, true
    end
    ImGui.SameLine(ctx)
    if ImGui.SmallButton(ctx, "Remove") then remove = i end
    ImGui.PopID(ctx)
  end
  if remove then table.remove(blocks, remove); changed = true end
  if ImGui.SmallButton(ctx, "Add " .. side_label:lower() .. " block##" .. key) then
    local start = #blocks > 0 and blocks[#blocks].last + 1 or 0
    start = math.min(start, MAX_CH - 1)
    blocks[#blocks + 1] = { first = start, last = math.min(MAX_CH - 1, start + 7), name = "Block " .. (#blocks + 1) }
    changed = true
  end
  return changed
end

local function draw_settings(analysis)
  ImGui.PushFont(ctx, font_bold, 14)
  ImGui.Text(ctx, "Target interface")
  ImGui.PopFont(ctx)
  small_text("Channels beyond the target size are errors. Stored in the project.")
  local changed = false
  for _, s in ipairs({ { "target_in", "Inputs", analysis.max_in, device_in },
                       { "target_out", "Outputs", analysis.max_out, device_out } }) do
    local key, label, used, dev = s[1], s[2], s[3], s[4]
    ImGui.PushID(ctx, key)
    local auto = settings[key] == nil
    local rv, v = ImGui.Checkbox(ctx, "Auto", auto)
    if rv then settings[key] = v and nil or M.auto_target(used, dev); changed = true end
    ImGui.SameLine(ctx)
    ImGui.BeginDisabled(ctx, settings[key] == nil)
    ImGui.SetNextItemWidth(ctx, 110)
    local irv, n = ImGui.InputInt(ctx, label, settings[key] or M.auto_target(used, dev), 8, 32)
    if irv and settings[key] then settings[key] = math.max(1, math.min(MAX_CH, n)); changed = true end
    ImGui.EndDisabled(ctx)
    ImGui.PopID(ctx)
  end
  if draw_block_editor("blocks_in", "Input") then changed = true end
  if draw_block_editor("blocks_out", "Output") then changed = true end
  if changed then M.save_settings(r, proj, settings) end
end

-- Bulk action popups -----------------------------------------------------------------
local function op_result(changes, err)
  if err then
    ImGui.TextColored(ctx, C.conflict, err)
    return false
  end
  ui.preview_next = changes
  local n = #changes
  small_text(n == 0 and "Nothing to change." or string.format("%d change%s · preview in channel strips", n, n == 1 and "" or "s"),
    n == 0 and C.faint or C.ok)
  return n > 0
end

local function range_combo(blocks)
  local s = ui.shift
  local items = { "All channels", "Custom range" }
  for _, b in ipairs(blocks) do items[#items + 1] = string.format("%s (%d-%d)", b.name, b.first + 1, b.last + 1) end
  ImGui.SetNextItemWidth(ctx, 220)
  local rv, sel = ImGui.Combo(ctx, "Range", math.min(s.range, #items - 1), table.concat(items, "\0") .. "\0")
  if rv then s.range = sel end
  if s.range == 1 then
    ImGui.SetNextItemWidth(ctx, 100)
    local _, a = ImGui.InputInt(ctx, "##first", s.first, 1, 8)
    ImGui.SameLine(ctx); ImGui.Text(ctx, "to"); ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 100)
    local _, b = ImGui.InputInt(ctx, "##last", s.last, 1, 8)
    s.first = math.max(1, math.min(MAX_CH, a))
    s.last = math.max(s.first, math.min(MAX_CH, b))
    return { s.first - 1, s.last - 1 }
  elseif s.range >= 2 then
    local b = blocks[s.range - 1]
    if b then return { b.first, b.last } end
  end
  return nil
end

local function draw_action_popups(scope)
  local tracks = scope.tracks
  local n = #tracks
  local function header(title)
    ImGui.PushFont(ctx, font_bold, 14)
    ImGui.Text(ctx, title)
    ImGui.PopFont(ctx)
    small_text(string.format("%d track%s in scope", n, n == 1 and "" or "s"))
    ImGui.Spacing(ctx)
  end

  place_popup("number")
  if ImGui.BeginPopup(ctx, "number") then
    header("Number channels")
    local s = ui.number
    local _
    _, s.inputs = ImGui.Checkbox(ctx, "Inputs from", s.inputs)
    ImGui.SameLine(ctx, 130); ImGui.SetNextItemWidth(ctx, 100)
    _, s.in_start = ImGui.InputInt(ctx, "##in", s.in_start, 1, 8)
    _, s.outputs = ImGui.Checkbox(ctx, "Outputs from", s.outputs)
    ImGui.SameLine(ctx, 130); ImGui.SetNextItemWidth(ctx, 100)
    _, s.out_start = ImGui.InputInt(ctx, "##out", s.out_start, 1, 8)
    s.in_start = math.max(1, math.min(MAX_CH, s.in_start))
    s.out_start = math.max(1, math.min(MAX_CH, s.out_start))
    ImGui.SetNextItemWidth(ctx, 220)
    _, s.width = ImGui.Combo(ctx, "Width", s.width, "Mono\0Auto (stereo inputs stay stereo)\0Stereo\0")
    small_text("Outputs set each track's first hardware output; others stay.")
    local changes, err = M.op_number(tracks, { inputs = s.inputs, in_start = s.in_start - 1, outputs = s.outputs,
      out_start = s.out_start - 1, width = ({ "mono", "auto", "stereo" })[s.width + 1] })
    ImGui.BeginDisabled(ctx, not op_result(changes, err))
    if button("Stage", true, 120) then stage(changes, "Numbered " .. n .. " tracks."); ImGui.CloseCurrentPopup(ctx) end
    ImGui.EndDisabled(ctx)
    ImGui.EndPopup(ctx)
  end

  place_popup("shift")
  if ImGui.BeginPopup(ctx, "shift") then
    header("Shift channels")
    local s = ui.shift
    local _
    _, s.inputs = ImGui.Checkbox(ctx, "Inputs", s.inputs)
    ImGui.SameLine(ctx)
    _, s.outputs = ImGui.Checkbox(ctx, "Outputs", s.outputs)
    ImGui.SetNextItemWidth(ctx, 120)
    _, s.delta = ImGui.InputInt(ctx, "Channels (+/-)", s.delta, 1, 8)
    local blocks = colored_blocks(s.inputs and not s.outputs and settings.blocks_in or settings.blocks_out)
    local range = range_combo(blocks)
    small_text("All or nothing: refuses if any channel would leave 1-" .. MAX_CH .. ".")
    local changes, err = M.op_shift(tracks, { inputs = s.inputs, outputs = s.outputs, delta = s.delta, range = range })
    ImGui.BeginDisabled(ctx, not op_result(changes, err))
    if button("Stage", true, 120) then
      stage(changes, string.format("Shifted channels by %+d.", s.delta))
      ImGui.CloseCurrentPopup(ctx)
    end
    ImGui.EndDisabled(ctx)
    ImGui.EndPopup(ctx)
  end

  place_popup("add")
  if ImGui.BeginPopup(ctx, "add") then
    header("Add hardware output")
    local s = ui.add
    local _
    ImGui.SetNextItemWidth(ctx, 240)
    _, s.how = ImGui.Combo(ctx, "Channel", s.how, "Same output for all\0Sequential from\0Same as record input\0")
    if s.how ~= 2 then
      ImGui.SetNextItemWidth(ctx, 100)
      _, s.ch = ImGui.InputInt(ctx, "First output", s.ch, 1, 8)
      s.ch = math.max(1, math.min(MAX_CH, s.ch))
      ImGui.SetNextItemWidth(ctx, 140)
      _, s.width = ImGui.Combo(ctx, "Width", s.width - 1, "Mono\0Stereo\0")
      s.width = s.width + 1
    end
    ImGui.SetNextItemWidth(ctx, 200)
    _, s.mode = ImGui.Combo(ctx, "Send mode", s.mode - 1, "Post-fader\0Post-FX (pre-fader)\0Pre-FX\0")
    s.mode = s.mode + 1
    local changes, err, skipped = M.op_add_out(tracks, { how = ({ "fixed", "sequential", "input" })[s.how + 1],
      ch = s.ch - 1, width = s.width, mode = MODES[s.mode][1] })
    if skipped and skipped > 0 then small_text(skipped .. " skipped (already present or no audio input)", C.faint) end
    ImGui.BeginDisabled(ctx, not op_result(changes, err))
    if button("Stage", true, 120) then stage(changes, "Added hardware outputs."); ImGui.CloseCurrentPopup(ctx) end
    ImGui.EndDisabled(ctx)
    ImGui.EndPopup(ctx)
  end

  place_popup("mode")
  if ImGui.BeginPopup(ctx, "mode") then
    header("Send mode of all hardware outputs")
    for _, m in ipairs(MODES) do
      if ImGui.Selectable(ctx, m[2]) then stage(M.op_send_mode(tracks, m[1]), "Send mode: " .. m[2] .. ".") end
    end
    ImGui.EndPopup(ctx)
  end
  place_popup("mainsend")
  if ImGui.BeginPopup(ctx, "mainsend") then
    header("Master send")
    if ImGui.Selectable(ctx, "On") then stage(M.op_set(tracks, "mainsend", 1), "Master send on.") end
    if ImGui.Selectable(ctx, "Off") then stage(M.op_set(tracks, "mainsend", 0), "Master send off.") end
    ImGui.EndPopup(ctx)
  end
  place_popup("arm")
  if ImGui.BeginPopup(ctx, "arm") then
    header("Record arm")
    if ImGui.Selectable(ctx, "Arm") then stage(M.op_set(tracks, "arm", 1), "Armed.") end
    if ImGui.Selectable(ctx, "Disarm") then stage(M.op_set(tracks, "arm", 0), "Disarmed.") end
    ImGui.EndPopup(ctx)
  end
  place_popup("mon")
  if ImGui.BeginPopup(ctx, "mon") then
    header("Input monitoring")
    for v = 0, 2 do
      if ImGui.Selectable(ctx, MON[v]) then stage(M.op_set(tracks, "mon", v), "Monitoring: " .. MON[v] .. ".") end
    end
    ImGui.EndPopup(ctx)
  end
end

local function draw_action_bar(scope)
  local n = #scope.tracks
  local info = string.format("%d in scope", n)
  if scope.filtered_out > 0 then info = info .. string.format(" · %d hidden by filter, not changed", scope.filtered_out) end
  if scope.in_collapsed > 0 then info = info .. string.format(" · incl. %d in collapsed folders", scope.in_collapsed) end
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextColored(ctx, n > 0 and C.text or C.faint, info)
  ImGui.BeginDisabled(ctx, n == 0)
  local function open(label, id)
    flow(text_w(label) + 16, 8)
    if ImGui.Button(ctx, label) then ImGui.OpenPopup(ctx, id); anchor_to_item(id) end
  end
  open("Number...", "number")
  flow(text_w("Output = Input") + 16, 8)
  if ImGui.Button(ctx, "Output = Input") then
    local changes, _, skipped = M.op_out_equals_in(scope.tracks)
    stage(changes, string.format("Output = input on %d tracks%s.", #changes,
      skipped > 0 and string.format(" (%d without audio input skipped)", skipped) or ""))
  end
  open("Shift...", "shift")
  open("Add output...", "add")
  flow(text_w("Remove outputs") + 16, 8)
  if ImGui.Button(ctx, "Remove outputs") then stage(M.op_remove_outs(scope.tracks), "Removed hardware outputs.") end
  open("Send mode", "mode")
  open("Master send", "mainsend")
  open("Arm", "arm")
  open("Monitor", "mon")
  ImGui.EndDisabled(ctx)
  draw_action_popups(scope)
end

-- Filter bar --------------------------------------------------------------------------
local function draw_filter_bar(shown, total)
  ImGui.SetNextItemWidth(ctx, 170)
  if ui.focus_search then ImGui.SetKeyboardFocusHere(ctx); ui.focus_search = false end
  local _
  _, filter.search = ImGui.InputTextWithHint(ctx, "##search", "Search tracks", filter.search)
  ui.search_active = ImGui.IsItemActive(ctx)
  ImGui.SameLine(ctx)
  local folder_name = "All folders"
  local folder_track = filter.folder and snap.by_guid[filter.folder]
  if filter.folder and not folder_track then filter.folder = nil end
  if folder_track then folder_name = folder_track.name end
  ImGui.SetNextItemWidth(ctx, 150)
  if ImGui.BeginCombo(ctx, "##folder", folder_name) then
    if ImGui.Selectable(ctx, "All folders", filter.folder == nil) then filter.folder = nil end
    for _, t in ipairs(snap.tracks) do
      if t.folder then
        if ImGui.Selectable(ctx, string.rep("   ", t.depth) .. t.name .. "##" .. t.guid, filter.folder == t.guid) then
          filter.folder = t.guid
        end
      end
    end
    ImGui.EndCombo(ctx)
  end
  local function tchip(id, label, key, value)
    flow(text_w(label) + 16)
    local on
    if value ~= nil then on = filter[key] == value else on = filter[key] == true end
    if toggle_chip(id, label, on) then
      if value ~= nil then filter[key] = (not on) and value or nil else filter[key] = (not on) or nil end
    end
  end
  tchip("##fi1", "Has items", "items", "with")
  tchip("##fi2", "No items", "items", "without")
  tchip("##fa", "Armed", "armed")
  tchip("##fni", "No input", "no_input")
  tchip("##fno", "No output", "no_out")
  tchip("##fc", "Collisions", "collision")
  tchip("##ft", "Beyond target", "beyond_target")
  tchip("##fd", "Not on this device", "beyond_device")
  tchip("##fh", "Hide folders", "hide_folders")
  if filter.channel then
    local label = (filter.channel.side == "in" and "In " or "Out ") .. (filter.channel.ch + 1) .. "  x"
    flow(text_w(label) + 16)
    if chip("##fch", label, { fill = C.accent_mid, border = C.accent }) then filter.channel = nil end
  end
  local active = M.filter_active(filter)
  local count = string.format("%d of %d tracks", shown, total)
  flow(text_w("Reset") + 26 + text_w(count), 10)
  ImGui.BeginDisabled(ctx, not active)
  if ImGui.Button(ctx, "Reset") then filter = { search = "" } end
  ImGui.EndDisabled(ctx)
  ImGui.SameLine(ctx, 0, 10)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextColored(ctx, active and C.accent or C.faint, count)
end

-- Track table -------------------------------------------------------------------------
local function cell_state(t, prop)
  if t.conflicted and t.conflicted[prop] then return C.conflict, 2 end
  if t.changed and t.changed[prop] then return C.pending, 1.5 end
end

local function draw_input_cell(t, fl, tin)
  if t.master then return end
  local label, ip = M.input_label(t.input, t.nchan, function(d) local ok, n = r.GetMIDIInputName(d, "") return ok and n or nil end)
  local st = { fill = C.panel2, text = C.text }
  if ip.kind == "none" then st.fill, st.text = C.panel, C.faint
  elseif ip.kind ~= "audio" then st.text = C.dim end
  if fl.max_in > tin then st.fill, st.text = C.conflict_soft, C.conflict
  elseif fl.max_in > device_in and (ip.kind == "audio" or ip.kind == "multi") then st.dashed, st.border = true, C.faint end
  if fl.in_dup then st.dot = C.pending end
  local border, thick = cell_state(t, "input")
  if border then st.border, st.thick, st.dashed = border, thick, false end
  if t.changed.input and not t.conflicted.input then st.fill = C.pending_soft end
  ImGui.SetCursorPosY(ctx, ImGui.GetCursorPosY(ctx) + (ROW_H - CHIP_H) / 2 - 2)
  st.w = math.max(64, ImGui.CalcTextSize(ctx, label) + 16)
  if chip("##in", label, st) then
    if t.conflicted.input then ImGui.OpenPopup(ctx, "##conflicts"); anchor_to_item("##conflicts") else open_picker("input", t.guid) end
  end
  if ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_DelayShort) then
    local tip = label
    if fl.in_dup then tip = tip .. "\nShared with another track" end
    if fl.max_in > device_in and ip.kind == "audio" then tip = tip .. "\nNot on current device" end
    if t.conflicted.input then tip = tip .. "\nChanged in REAPER - click to resolve" end
    ImGui.SetTooltip(ctx, tip)
  end
end

local function draw_outputs_cell(t, fl, tout)
  ImGui.SetCursorPosY(ctx, ImGui.GetCursorPosY(ctx) + (ROW_H - CHIP_H) / 2 - 2)
  local border, thick = cell_state(t, "outs")
  for i, o in ipairs(t.outs) do
    if i > 1 then ImGui.SameLine(ctx, 0, 4) end
    local label = M.out_label(o)
    local st = { fill = C.panel2, text = o.mute and C.faint or C.text }
    local last = o.ch + o.width
    if o.rearoute then st.text = C.dim
    elseif last > tout then st.fill, st.text = C.conflict_soft, C.conflict
    elseif fl.out_collision[i] then st.fill, st.text = C.collision_soft, C.collision
    elseif last > device_out then st.dashed, st.border = true, C.faint end
    if border then
      st.border, st.thick, st.dashed = border, thick, false
      if not t.conflicted.outs then st.fill = C.pending_soft end
    end
    if o.mute then label = label .. " · muted" end
    if chip("##o" .. i, label, st) then
      if t.conflicted.outs then ImGui.OpenPopup(ctx, "##conflicts"); anchor_to_item("##conflicts") else open_picker("out", t.guid, i) end
    end
    if ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_DelayShort) then
      local tip = label
      if fl.out_collision[i] then tip = tip .. "\nCollision: another track uses this output" end
      if not o.rearoute and last > device_out and last <= tout then tip = tip .. "\nNot on current device - kept in the project" end
      if last > tout then tip = tip .. "\nBeyond target size" end
      ImGui.SetTooltip(ctx, tip)
    end
  end
  if #t.outs > 0 then ImGui.SameLine(ctx, 0, 4) end
  if chip("##add", "+", { w = 24, fill = C.panel, border = C.border, text = C.dim }) then open_picker("out", t.guid, nil) end
  if ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_DelayShort) then ImGui.SetTooltip(ctx, "Add hardware output") end
end

local function draw_toggle_cell(t, prop, label_on, label_off, col_on)
  if t.master then return end
  ImGui.SetCursorPosY(ctx, ImGui.GetCursorPosY(ctx) + (ROW_H - CHIP_H) / 2 - 2)
  local v = int(t[prop])
  local st = { w = 46, fill = v ~= 0 and alpha(col_on, 0x50) or C.panel, text = v ~= 0 and C.text or C.faint,
               border = v ~= 0 and col_on or C.line }
  local border, thick = cell_state(t, prop)
  if border then st.border, st.thick = border, thick end
  local label = prop == "mon" and MON[v] or (v ~= 0 and label_on or label_off)
  if chip("##" .. prop, label, st) then
    if t.conflicted[prop] then ImGui.OpenPopup(ctx, "##conflicts"); anchor_to_item("##conflicts")
    else
      local nv = prop == "mon" and (v + 1) % 3 or (v ~= 0 and 0 or 1)
      stage({ { guid = t.guid, prop = prop, value = nv } })
    end
  end
end

local function draw_name_cell(row, rows, index, pass)
  local t = row.t
  local dl = ImGui.GetWindowDrawList(ctx)
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local selected = snap.by_guid[t.guid].selected
  ImGui.SetNextItemAllowOverlap(ctx)
  if ImGui.Selectable(ctx, "##row", selected, ImGui.SelectableFlags_SpanAllColumns | ImGui.SelectableFlags_AllowOverlap, 0, ROW_H - 4) then
    click_row(rows, index, pass, ImGui.GetKeyMods(ctx), row)
  end
  if ui.scroll_to == t.guid then ImGui.SetScrollHereY(ctx, 0.5); ui.scroll_to = nil end
  -- colour stripe
  ImGui.DrawList_AddRectFilled(dl, x - 4, y - 2, x, y + ROW_H - 4, t.color or (t.master and C.accent or C.line))
  local indent = row.depth * 14
  ImGui.SameLine(ctx, 0, 0)
  ImGui.SetCursorScreenPos(ctx, x + 6 + indent, y)
  if t.folder and not filter.hide_folders then
    local open = not collapsed[t.guid]
    if ImGui.InvisibleButton(ctx, "##fold", 14, ROW_H - 4) then collapsed[t.guid] = open or nil end
    local cx, cy = x + 6 + indent + 6, y + (ROW_H - 4) / 2
    local col = ImGui.IsItemHovered(ctx) and C.text or C.dim
    if open then ImGui.DrawList_AddTriangleFilled(dl, cx - 4, cy - 2, cx + 4, cy - 2, cx, cy + 3, col)
    else ImGui.DrawList_AddTriangleFilled(dl, cx - 2, cy - 4, cx - 2, cy + 4, cx + 3, cy, col) end
    ImGui.SameLine(ctx, 0, 2)
  else
    ImGui.Dummy(ctx, 14, ROW_H - 4)
    ImGui.SameLine(ctx, 0, 2)
  end
  local ty = y + (ROW_H - 4 - ImGui.GetTextLineHeight(ctx)) / 2
  local nx = ImGui.GetCursorScreenPos(ctx)
  local num = t.master and "" or tostring(t.number)
  ImGui.PushFont(ctx, nil, 11)
  ImGui.DrawList_AddText(dl, nx, ty + 1, C.faint, num)
  ImGui.PopFont(ctx)
  local name_x = nx + 26
  local col = row.context and C.faint or C.text
  if t.folder or t.master then
    ImGui.PushFont(ctx, font_bold, 13)
    ImGui.DrawList_AddText(dl, name_x, ty, col, t.name)
    ImGui.PopFont(ctx)
  else
    ImGui.DrawList_AddText(dl, name_x, ty, col, t.name)
  end
  if t.folder and collapsed[t.guid] then
    local count = 0
    for g in pairs(M.descendants(snap.tracks, t.guid)) do if g ~= t.guid and pass[g] then count = count + 1 end end
    local w = ImGui.CalcTextSize(ctx, t.name)
    ImGui.PushFont(ctx, nil, 11)
    ImGui.DrawList_AddText(dl, name_x + w + 8, ty + 1, C.faint, "+" .. count)
    ImGui.PopFont(ctx)
  end
end

local function draw_table(rows, pass, analysis, tin, tout, height, master)
  local flags = ImGui.TableFlags_RowBg | ImGui.TableFlags_ScrollY | ImGui.TableFlags_BordersInnerH
    | ImGui.TableFlags_SizingStretchProp | ImGui.TableFlags_PadOuterX
  if not ImGui.BeginTable(ctx, "tracks", 6, flags, 0, height) then return end
  ImGui.TableSetupScrollFreeze(ctx, 0, 2)
  ImGui.TableSetupColumn(ctx, "Track", ImGui.TableColumnFlags_WidthStretch, 2.2)
  ImGui.TableSetupColumn(ctx, "Input", ImGui.TableColumnFlags_WidthFixed, 110)
  ImGui.TableSetupColumn(ctx, "Hardware outputs", ImGui.TableColumnFlags_WidthStretch, 3)
  ImGui.TableSetupColumn(ctx, "Master", ImGui.TableColumnFlags_WidthFixed, 52)
  ImGui.TableSetupColumn(ctx, "Arm", ImGui.TableColumnFlags_WidthFixed, 52)
  ImGui.TableSetupColumn(ctx, "Monitor", ImGui.TableColumnFlags_WidthFixed, 56)
  ImGui.PushFont(ctx, font_bold, 12)
  ImGui.TableHeadersRow(ctx)
  ImGui.PopFont(ctx)

  local function draw_row(row, index)
    local t = row.t
    local fl = analysis.track[t.guid]
    ImGui.TableNextRow(ctx, 0, ROW_H)
    ImGui.PushID(ctx, t.guid)
    if t.master then ImGui.TableSetBgColor(ctx, ImGui.TableBgTarget_RowBg0, C.panel2) end
    ImGui.TableSetColumnIndex(ctx, 0)
    draw_name_cell(row, rows, index, pass)
    ImGui.TableSetColumnIndex(ctx, 1); draw_input_cell(t, fl, tin)
    ImGui.TableSetColumnIndex(ctx, 2); draw_outputs_cell(t, fl, tout)
    ImGui.TableSetColumnIndex(ctx, 3); draw_toggle_cell(t, "mainsend", "On", "Off", C.ok)
    ImGui.TableSetColumnIndex(ctx, 4); draw_toggle_cell(t, "arm", "Arm", "-", C.arm)
    ImGui.TableSetColumnIndex(ctx, 5); draw_toggle_cell(t, "mon", "On", "Off", C.accent)
    ImGui.PopID(ctx)
  end

  -- frozen master row
  local master_rows = { { t = master, depth = 0 } }
  draw_row(master_rows[1], 0)

  if not clipper or not ImGui.ValidatePtr(clipper, "ImGui_ListClipper*") then clipper = ImGui.CreateListClipper(ctx) end
  ImGui.ListClipper_Begin(clipper, #rows, ROW_H)
  if ui.scroll_index then ImGui.ListClipper_IncludeItemByIndex(clipper, ui.scroll_index - 1); ui.scroll_index = nil end
  while ImGui.ListClipper_Step(clipper) do
    local a, b = ImGui.ListClipper_GetDisplayRange(clipper)
    for i = a + 1, b do draw_row(rows[i], i) end
  end
  ImGui.ListClipper_End(clipper)
  if #rows == 0 then
    ImGui.TableNextRow(ctx, 0, ROW_H * 2)
    ImGui.TableSetColumnIndex(ctx, 0)
    ImGui.TextColored(ctx, C.faint, #snap.tracks == 0 and "No tracks in this project." or "No tracks match the filter.")
  end
  ImGui.EndTable(ctx)
end

-- Pending bar and modals -------------------------------------------------------------
local function do_apply()
  local result, err = M.apply(r, snap, state)
  if not result then set_message(err, true); return false end
  refresh(true)
  if #result.errors > 0 then set_message(table.concat(result.errors, "\n"), true)
  elseif result.changes > 0 then
    set_message(string.format("Applied %d change%s on %d track%s.", result.changes, result.changes == 1 and "" or "s",
      result.tracks, result.tracks == 1 and "" or "s"))
  end
  return true
end

local function draw_pending_bar(stats)
  ImGui.Separator(ctx)
  local msg = ui.message
  if msg then
    ImGui.AlignTextToFramePadding(ctx)
    local first_line = msg:match("^[^\n]*")
    if msg:find("\n") then first_line = first_line .. " ..." end
    ImGui.TextColored(ctx, ui.message_error and C.conflict or C.dim, first_line)
    if ui.message_error and msg:find("\n") and ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, msg) end
  else
    ImGui.AlignTextToFramePadding(ctx)
    ImGui.TextColored(ctx, C.faint, "Changes are staged until you apply them.")
  end
  local right_w = 470
  ImGui.SameLine(ctx, math.max(ImGui.GetCursorPosX(ctx) + 10, ImGui.GetWindowWidth(ctx) - right_w))
  if stats.changes > 0 then
    ImGui.TextColored(ctx, C.pending, string.format("%d change%s on %d track%s", stats.changes,
      stats.changes == 1 and "" or "s", stats.tracks, stats.tracks == 1 and "" or "s"))
  else
    ImGui.TextColored(ctx, C.faint, "No staged changes")
  end
  if stats.conflicts > 0 then
    ImGui.SameLine(ctx)
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, C.conflict_soft)
    if ImGui.Button(ctx, stats.conflicts .. " conflict" .. (stats.conflicts == 1 and "" or "s")) then
      ImGui.OpenPopup(ctx, "##conflicts")
      anchor_to_item("##conflicts", true, true)
    end
    ImGui.PopStyleColor(ctx)
  end
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, #state.undo == 0)
  if ImGui.Button(ctx, "Undo") then M.undo(state) end
  ImGui.EndDisabled(ctx)
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, #state.redo == 0)
  if ImGui.Button(ctx, "Redo") then M.redo(state) end
  ImGui.EndDisabled(ctx)
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, stats.changes == 0)
  if ImGui.Button(ctx, "Discard") then M.discard(state); set_message("Discarded staged changes.") end
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, stats.conflicts > 0)
  if button("Apply", true, 90) then do_apply() end
  ImGui.EndDisabled(ctx)
  ImGui.EndDisabled(ctx)
end

local function draw_modals(stats)
  if ui.close_requested then
    ImGui.OpenPopup(ctx, "Unapplied changes")
    ui.close_requested = false
  end
  local center_x, center_y = ImGui.GetWindowPos(ctx)
  local w, h = ImGui.GetWindowSize(ctx)
  ImGui.SetNextWindowPos(ctx, center_x + w / 2, center_y + h / 2, ImGui.Cond_Appearing, 0.5, 0.5)
  if ImGui.BeginPopupModal(ctx, "Unapplied changes", nil, ImGui.WindowFlags_AlwaysAutoResize) then
    ImGui.Text(ctx, string.format("%d staged change%s on %d track%s are not applied yet.", stats.changes,
      stats.changes == 1 and "" or "s", stats.tracks, stats.tracks == 1 and "" or "s"))
    if stats.conflicts > 0 then ImGui.TextColored(ctx, C.conflict, "Resolve conflicts before applying.") end
    ImGui.Spacing(ctx)
    ImGui.BeginDisabled(ctx, stats.conflicts > 0)
    if button("Apply and close", true) then do_apply(); ui.closing = true; ImGui.CloseCurrentPopup(ctx) end
    ImGui.EndDisabled(ctx)
    ImGui.SameLine(ctx)
    if ImGui.Button(ctx, "Discard and close") then state = M.new_state(); ui.closing = true; ImGui.CloseCurrentPopup(ctx) end
    ImGui.SameLine(ctx)
    if ImGui.Button(ctx, "Cancel") then ImGui.CloseCurrentPopup(ctx) end
    ImGui.EndPopup(ctx)
  end

  if ui.project_switch and not ui.project_switch_open then
    ImGui.OpenPopup(ctx, "Project changed")
    ui.project_switch_open = true
  end
  ImGui.SetNextWindowPos(ctx, center_x + w / 2, center_y + h / 2, ImGui.Cond_Appearing, 0.5, 0.5)
  if ImGui.BeginPopupModal(ctx, "Project changed", nil, ImGui.WindowFlags_AlwaysAutoResize) then
    ImGui.Text(ctx, string.format("%d staged change%s belong to \"%s\".", stats.changes,
      stats.changes == 1 and "" or "s", ui.bound_name or "the previous project"))
    ImGui.Spacing(ctx)
    ImGui.BeginDisabled(ctx, stats.conflicts > 0)
    if button("Apply to that project", true) then
      do_apply(); bind_project(ui.project_switch); ui.project_switch, ui.project_switch_open = nil, false; ImGui.CloseCurrentPopup(ctx)
    end
    ImGui.EndDisabled(ctx)
    ImGui.SameLine(ctx)
    if ImGui.Button(ctx, "Discard") then
      bind_project(ui.project_switch); ui.project_switch, ui.project_switch_open = nil, false; ImGui.CloseCurrentPopup(ctx)
    end
    ImGui.SameLine(ctx)
    if ImGui.Button(ctx, "Go back") then
      r.SelectProjectInstance(proj); ui.project_switch, ui.project_switch_open = nil, false; ImGui.CloseCurrentPopup(ctx)
    end
    ImGui.EndPopup(ctx)
  end
end

-- Keyboard ---------------------------------------------------------------------------------
local function handle_keys(rows, pass, stats)
  if not ImGui.IsWindowFocused(ctx, ImGui.FocusedFlags_RootAndChildWindows) then return end
  if ImGui.IsPopupOpen(ctx, "", ImGui.PopupFlags_AnyPopupId) then return end
  local mods = ImGui.GetKeyMods(ctx)
  local cmd, shift = mods & ImGui.Mod_Ctrl ~= 0, mods & ImGui.Mod_Shift ~= 0
  local typing = ImGui.IsAnyItemActive(ctx)
  if cmd and ImGui.IsKeyPressed(ctx, ImGui.Key_F, false) then ui.focus_search = true return end
  if typing then
    if ui.search_active and ImGui.IsKeyPressed(ctx, ImGui.Key_Escape, false) then filter.search = "" end
    return
  end
  if ImGui.IsKeyPressed(ctx, ImGui.Key_Escape, false) and filter.search ~= "" then filter.search = "" end
  if cmd and ImGui.IsKeyPressed(ctx, ImGui.Key_Z, false) then
    if shift then
      if not M.redo(state) then r.Main_OnCommand(40030, 0) end
    else
      if not M.undo(state) then r.Main_OnCommand(40029, 0) end
    end
  elseif cmd and (ImGui.IsKeyPressed(ctx, ImGui.Key_Enter, false) or ImGui.IsKeyPressed(ctx, ImGui.Key_KeypadEnter, false)) then
    if stats.changes > 0 and stats.conflicts == 0 then do_apply() end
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
  ImGui.Text(ctx, "Routing Matrix")
  ImGui.PopFont(ctx)
  ImGui.SameLine(ctx, 0, 12)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextColored(ctx, C.dim, project_name(proj))
  if ui.preview then
    ImGui.SameLine(ctx, 0, 12)
    ImGui.TextColored(ctx, C.ok, "Previewing action in channel strips")
  end
  local right = string.format("Target %d in / %d out%s   ·   Device %d in / %d out",
    tin, tout, (settings.target_in or settings.target_out) and "" or " (auto)", device_in, device_out)
  local rw = ImGui.CalcTextSize(ctx, right) + 90
  ImGui.SameLine(ctx, math.max(ImGui.GetCursorPosX(ctx) + 12, ImGui.GetWindowWidth(ctx) - rw))
  ImGui.TextColored(ctx, C.dim, right)
  ImGui.SameLine(ctx)
  if ImGui.SmallButton(ctx, "Setup") then ImGui.OpenPopup(ctx, "settings"); anchor_to_item("settings", false, true) end
  place_popup("settings")
  if ImGui.BeginPopup(ctx, "settings") then draw_settings(analysis); ImGui.EndPopup(ctx) end
end

local function frame()
  local p = current_project()
  if p ~= proj then
    if not r.ValidatePtr(proj, "ReaProject*") then
      local had = next(state.pending) ~= nil
      bind_project(p)
      if had then set_message("The previous project was closed; its staged changes were dropped.", true) end
    elseif next(state.pending) then
      if not ui.project_switch then ui.project_switch, ui.bound_name = p, project_name(proj) end
    else
      bind_project(p)
    end
  end
  refresh(false)
  device_in, device_out = r.GetNumAudioInputs(), r.GetNumAudioOutputs()

  local eff, master = M.effective(state, snap)
  local base_analysis = M.analyze(eff, master)
  local tin, tout = target_sizes(base_analysis)
  local env = { analysis = base_analysis, target_in = tin, target_out = tout,
                device_in = device_in, device_out = device_out,
                folder_set = filter.folder and M.descendants(snap.tracks, filter.folder) or nil }
  local rows, pass = M.build_rows(eff, filter, env, collapsed)
  local scope = M.scope(eff, master, pass, collapsed)
  local stats = M.stats(state, snap)
  local strip_eff, strip_master = M.overlay(eff, master, ui.preview)
  local strip_analysis = ui.preview and M.analyze(strip_eff, strip_master) or base_analysis
  ui.preview_next = nil

  draw_header(tin, tout, base_analysis)
  ImGui.Spacing(ctx)
  draw_strip("in", "INPUTS", strip_analysis, tin, device_in, colored_blocks(settings.blocks_in))
  draw_strip("out", "OUTPUTS", strip_analysis, tout, device_out, colored_blocks(settings.blocks_out))
  ImGui.Separator(ctx)
  local passing = 0
  for _ in pairs(pass) do passing = passing + 1 end
  draw_filter_bar(passing, #snap.tracks)
  draw_action_bar(scope)
  ui.preview = ui.preview_next

  local _, avail_h = ImGui.GetContentRegionAvail(ctx)
  local bar_h = ImGui.GetFrameHeightWithSpacing(ctx) + 10
  draw_table(rows, pass, base_analysis, tin, tout, math.max(120, avail_h - bar_h), master)

  if ui.open_picker then ImGui.OpenPopup(ctx, "##picker"); ui.open_picker = false end
  local eff_by = { [MASTER] = master }
  for _, t in ipairs(eff) do eff_by[t.guid] = t end
  place_popup("##picker")
  if ImGui.BeginPopup(ctx, "##picker") then draw_picker(eff_by, base_analysis, tin, tout); ImGui.EndPopup(ctx) end
  place_popup("##conflicts")
  if ImGui.BeginPopup(ctx, "##conflicts") then draw_conflicts(); ImGui.EndPopup(ctx) end

  draw_pending_bar(stats)
  draw_modals(stats)
  handle_keys(rows, pass, stats)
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
  if not open then
    if next(state.pending) then ui.close_requested = true else ui.closing = true end
  end
  if not ui.closing then r.defer(loop) end
end

r.atexit(function()
  if snap and next(state.pending) then
    local stats = M.stats(state, snap)
    if stats.conflicts == 0 and r.ShowMessageBox(string.format(
      "Apply %d staged routing change%s before closing?", stats.changes, stats.changes == 1 and "" or "s"),
      TITLE, 4) == 6 then
      M.apply(r, snap, state)
    end
  end
  if r.set_action_options then r.set_action_options(8) end
end)

bind_project(current_project())
r.defer(loop)
