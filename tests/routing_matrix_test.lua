-- Routing Matrix core: model, analysis, filters, bulk operations and commit.
local M = assert(loadfile('Tools/JG_Routing_Matrix.lua'))('__test')
local tests = 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if not ok then error(name .. ': ' .. tostring(err), 0) end
  tests = tests + 1
end
local function eq(a, b, msg) assert(a == b, (msg or '') .. ' expected ' .. tostring(b) .. ', got ' .. tostring(a)) end

-- Mock REAPER host ---------------------------------------------------------------
local function new_host(spec)
  local api, project = {}, { tracks = {}, ext = {}, undo = {} }
  local master = { guid = 'MASTER-GUID', sends = spec.master_outs or {}, info = { I_NCHAN = 2 }, selected = false }
  for i, t in ipairs(spec.tracks) do
    project.tracks[i] = {
      guid = '{' .. t.name .. '}', name = t.name, items = t.items or 0, selected = t.selected or false,
      item_nch = t.item_nch, chanmode = t.chanmode,
      color = t.color or 0, sends = t.outs or {}, tsends = t.tsends, receives = t.receives,
      info = { I_RECINPUT = t.input or -1, I_RECARM = t.arm or 0, I_RECMON = t.mon or 1, B_MAINSEND = t.mainsend or 1,
               I_NCHAN = t.nchan or 2, I_FOLDERDEPTH = t.fd or 0 },
    }
  end
  local valid = {}
  for _, t in ipairs(project.tracks) do valid[t] = true end
  api.CountTracks = function() return #project.tracks end
  api.GetTrack = function(_, i) return project.tracks[i + 1] end
  api.GetTrackName = function(t) return true, t.name end
  api.GetTrackGUID = function(t) return t.guid end
  api.GetTrackColor = function(t) return t.color end
  api.ColorFromNative = function(c) return (c >> 16) & 255, (c >> 8) & 255, c & 255 end
  api.CountTrackMediaItems = function(t) return t.items end
  api.GetTrackMediaItem = function(t, i) return { track = t, i = i } end
  api.GetActiveTake = function(item) return item end
  api.TakeIsMIDI = function() return false end
  api.GetMediaItemTake_Source = function(take) return take end
  api.GetMediaSourceNumChannels = function(src) return src.track.item_nch or 2 end
  api.GetMediaItemTakeInfo_Value = function(take, key) assert(key == 'I_CHANMODE'); return (take.track.chanmode or 0) + 0.0 end
  api.IsTrackSelected = function(t) return t.selected end
  api.GetMediaTrackInfo_Value = function(t, k) return (t.info[k] or 0) + 0.0 end
  api.GetSetMediaTrackInfo_String = function(t, k, v, set)
    t.ext = t.ext or {}
    if set then t.ext[k] = v ~= "" and v or nil; return true, v end
    return t.ext[k] ~= nil, t.ext[k] or ""
  end
  api.SetMediaTrackInfo_Value = function(t, k, v)
    if spec.clamp_input and k == 'I_RECINPUT' then v = 0 end
    t.info[k] = v
  end
  api.GetMasterTrack = function() return master end
  -- category 1: hardware outputs, 0: sends, -1: receives
  local function routes(t, cat)
    if cat == 1 then return t.sends end
    return (cat == 0 and t.tsends or t.receives) or {}
  end
  api.GetTrackNumSends = function(t, cat) return #routes(t, cat) end
  api.GetTrackSendInfo_Value = function(t, cat, i, k) return (routes(t, cat)[i + 1][k] or 0) + 0.0 end
  api.SetTrackSendInfo_Value = function(t, cat, i, k, v)
    assert(cat == 1)
    if spec.clamp_out and k == 'I_DSTCHAN' then v = 0 end
    t.sends[i + 1][k] = v
  end
  api.RemoveTrackSend = function(t, cat, i) assert(cat == 1); table.remove(t.sends, i + 1) end
  api.CreateTrackSend = function(t, dest)
    assert(dest == nil)
    t.sends[#t.sends + 1] = { I_DSTCHAN = 0, I_SRCCHAN = 0, I_SENDMODE = 0, D_VOL = 1, B_MUTE = 0, created = true }
    return #t.sends - 1
  end
  api.ValidatePtr2 = function(_, t) return valid[t] == true end
  api.Undo_BeginBlock2 = function() project.undo[#project.undo + 1] = 'begin' end
  api.Undo_EndBlock2 = function(_, name) project.undo[#project.undo + 1] = name end
  api.PreventUIRefresh = function() end
  api.TrackList_AdjustWindows = function() end
  api.UpdateArrange = function() end
  api.GetProjExtState = function(_, sec, key) local v = project.ext[sec .. key]; return v and 1 or 0, v or '' end
  api.SetProjExtState = function(_, sec, key, v) project.ext[sec .. key] = v end
  return api, project, master
end

local function out(dst, src, extra)
  local o = { I_DSTCHAN = dst, I_SRCCHAN = src or 1024, I_SENDMODE = 0, D_VOL = 1, B_MUTE = 0 }
  for k, v in pairs(extra or {}) do o[k] = v end
  return o
end

-- Encoding ---------------------------------------------------------------------------
test('input parsing', function()
  eq(M.parse_input(-1).kind, 'none')
  local p = M.parse_input(1024 + 6); eq(p.kind, 'audio'); eq(p.ch, 6); eq(p.width, 2)
  eq(M.parse_input(40).width, 1)
  eq(M.parse_input(4096 + 63 * 32).kind, 'midi')
  eq(M.parse_input(512 + 3).kind, 'loopback')
  eq(M.parse_input(2048 + 4, 6).width, 6)
  eq(M.encode_input(6, 2), 1030); eq(M.encode_input(40, 1), 40)
  eq((M.input_label(1024 + 6)), 'In 7/8'); eq((M.input_label(4096 + 63 * 32)), 'All MIDI')
end)

test('output encoding round trip', function()
  for _, case in ipairs({ { 1024 + 40, 1024 }, { 62, 0 }, { 8, 2048 }, { 1024 + 4, 1024 + 1 }, { 512 + 2, 0 } }) do
    local o = M.decode_out(case[1], case[2], 3, 0.5, 1, 0)
    local dst, src = M.encode_out(o)
    eq(dst, case[1], 'dst'); eq(src, case[2], 'src')
  end
  local o = M.decode_out(8, 2048, 0, 1, 0)
  eq(o.width, 4); eq(M.out_label(o), 'Out 9-12')
  eq(M.out_label(M.decode_out(1024 + 4, 1024 + 1, 1, 1, 0)), '2 > Out 5 · pre-FX')
  eq(M.out_label(M.decode_out(62, 0, 0, 1, 0)), 'Out 63/64')
end)

test('typed channels', function()
  local ch, w = M.parse_channel_text('5'); eq(ch, 4); eq(w, 1)
  ch, w = M.parse_channel_text(' 5/6 '); eq(ch, 4); eq(w, 2)
  ch, w = M.parse_channel_text('5S'); eq(ch, 4); eq(w, 2)
  assert(not M.parse_channel_text('5/7')); assert(not M.parse_channel_text('0'))
  assert(not M.parse_channel_text('512s')); eq((M.parse_channel_text('512')), 511)
end)

-- Reading ---------------------------------------------------------------------------
local function demo_host(extra)
  local spec = {
    tracks = {
      { name = 'Drums', fd = 1, selected = true },
      { name = 'Kick', input = 0, outs = { out(1024 + 0) }, items = 1, selected = true },
      { name = 'Snare', input = 1, outs = { out(1024 + 0) }, selected = true, fd = -1 },
      { name = 'Keys L/R', input = 1024 + 2, arm = 1 },
      { name = 'Synth', input = 4096 + 63 * 32 },
      { name = 'Click', input = -1, outs = { out(1024 + 49), out(46, 0) } },
    },
    master_outs = { out(0, 0) },
  }
  for k, v in pairs(extra or {}) do spec[k] = v end
  return new_host(spec)
end

test('read project structure', function()
  local api = demo_host()
  local snap = M.read_project(api, 'proj')
  eq(#snap.tracks, 6)
  eq(snap.tracks[1].folder, true); eq(snap.tracks[2].depth, 1); eq(snap.tracks[2].parent, '{Drums}')
  eq(snap.tracks[4].depth, 0); eq(snap.tracks[4].parent, nil)
  eq(snap.tracks[2].has_items, true); eq(#snap.tracks[6].outs, 2); eq(snap.tracks[6].outs[2].idx, 1)
  eq(snap.master.outs[1].width, 2)
end)


-- Analysis and filters ------------------------------------------------------------
test('collisions include the master and stereo overlap', function()
  local api = demo_host()
  local snap = M.read_project(api, 'proj')
  local eff, master = snap.tracks, snap.master
  local a = M.analyze(eff, master)
  assert(a.track['{Kick}'].collision and a.track['{Snare}'].collision)
  assert(a.track['MASTER'].collision, 'master 1/2 collides with Kick/Snare on Out 1')
  assert(a.track['{Click}'].collision == false)
  eq(a.max_out, 50); eq(a.max_in, 4)
  assert(not a.track['{Kick}'].in_dup)
  eq(M.auto_target(a.max_out, 2), 56); eq(M.auto_target(3, 2), 8)
end)

local function rows_for(snap, f, collapsed)
  local eff, master = snap.tracks, snap.master
  local a = M.analyze(eff, master)
  local env = { analysis = a, target_in = 32, target_out = 32, device_in = 2, device_out = 2,
                folder_set = f.folder and M.descendants(snap.tracks, f.folder) or nil }
  local rows, pass = M.build_rows(eff, f, env, collapsed or {})
  return rows, pass, eff, master
end
local function row_names(rows)
  local n = {}
  for _, r in ipairs(rows) do n[#n + 1] = r.t.name .. (r.context and '*' or '') end
  return table.concat(n, ',')
end

test('filters, context rows and collapse', function()
  local api = demo_host()
  local snap = M.read_project(api, 'proj')
  eq(row_names(rows_for(snap, { search = '' })), 'Drums,Kick,Snare,Keys L/R,Synth,Click')
  eq(row_names(rows_for(snap, { search = 'kick click' })), 'Drums*,Kick,Click')
  eq(row_names(rows_for(snap, { search = '', items = 'with' })), 'Drums*,Kick')
  eq(row_names(rows_for(snap, { search = '', no_input = true })), 'Drums,Click')
  eq(row_names(rows_for(snap, { search = '', no_out = true })), 'Drums,Keys L/R,Synth')
  eq(row_names(rows_for(snap, { search = '', armed = true })), 'Keys L/R')
  eq(row_names(rows_for(snap, { search = '', collision = true })), 'Drums*,Kick,Snare')
  eq(row_names(rows_for(snap, { search = '', beyond_device = true })), 'Keys L/R,Click')
  eq(row_names(rows_for(snap, { search = '', beyond_target = true })), 'Click')
  eq(row_names(rows_for(snap, { search = '', hide_folders = true })), 'Kick,Snare,Keys L/R,Synth,Click')
  eq(row_names(rows_for(snap, { search = '', folder = '{Drums}' })), 'Drums,Kick,Snare')
  eq(row_names(rows_for(snap, { search = '' }, { ['{Drums}'] = true })), 'Drums,Keys L/R,Synth,Click')
end)

test('sorting by name, input and output keeps empty values last', function()
  local snap = M.read_project(demo_host(), 'proj')
  local _, pass = rows_for(snap, { search = '' })
  local function names(rows) local n = {} for _, r in ipairs(rows) do n[#n + 1] = r.t.name end return table.concat(n, ',') end
  eq(names(M.sorted_rows(snap.tracks, pass, 'name')), 'Click,Drums,Keys L/R,Kick,Snare,Synth')
  eq(names(M.sorted_rows(snap.tracks, pass, 'input')), 'Kick,Snare,Keys L/R,Drums,Synth,Click')
  eq(names(M.sorted_rows(snap.tracks, pass, 'input', true)), 'Keys L/R,Snare,Kick,Drums,Synth,Click')
  eq(names(M.sorted_rows(snap.tracks, pass, 'output')), 'Kick,Snare,Click,Drums,Keys L/R,Synth')
  local _, kick_only = rows_for(snap, { search = 'kick' })
  eq(names(M.sorted_rows(snap.tracks, kick_only, 'name')), 'Kick', 'sorting keeps the filter')
  eq(M.sorted_rows(snap.tracks, pass, 'name')[1].depth, 0, 'sorted rows are flat')
end)

test('scope counts hidden and collapsed tracks', function()
  local api = demo_host()
  local snap = M.read_project(api, 'proj')
  local _, pass, eff, master = rows_for(snap, { search = 'kick' })
  local s = M.scope(eff, master, pass, { ['{Drums}'] = true })
  eq(#s.tracks, 1); eq(s.selected, 3); eq(s.filtered_out, 2); eq(s.in_collapsed, 1)
  snap.master.selected = true
  s = M.scope(eff, master, pass, {})
  eq(s.tracks[1].master, true)
end)

-- Bulk operations ----------------------------------------------------------------------
local function eff_tracks(snap, names)
  local eff, master = snap.tracks, snap.master
  local list = {}
  for _, n in ipairs(names) do
    if n == 'MASTER' then list[#list + 1] = master end
    for _, t in ipairs(eff) do if t.name == n then list[#list + 1] = t end end
  end
  return list
end
local function by_guid(changes)
  local t = {}
  for _, c in ipairs(changes) do t[c.guid .. ':' .. c.prop] = c.value end
  return t
end


test('assign inputs in sequence, MIDI skipped unless overwritten', function()
  local snap = M.read_project(demo_host(), 'proj')
  local tracks = eff_tracks(snap, { 'Kick', 'Snare', 'Keys L/R', 'Synth', 'Click', 'MASTER' })
  local changes, err, info = M.op_assign(tracks, { side = 'in', pattern = 'sequential', start = 0, width = 'mono' })
  assert(not err)
  local ch = by_guid(changes)
  eq(ch['{Kick}:input'], 0); eq(ch['{Snare}:input'], 1); eq(ch['{Keys L/R}:input'], 2); eq(ch['{Click}:input'], 3)
  eq(ch['{Synth}:input'], nil, 'MIDI input kept'); eq(ch['MASTER:input'], nil)
  eq(info.special, 1); eq(info.count, 4); eq(M.range_text(info.lo, info.hi), '1-4')
  eq(info.first, 'Kick → In 1'); eq(info.last, 'Click → In 4')
  ch = by_guid(assert(M.op_assign(tracks, { side = 'in', pattern = 'sequential', start = 0, width = 'mono', overwrite_special = true })))
  eq(ch['{Synth}:input'], 3, 'MIDI replaced on request'); eq(ch['{Click}:input'], 4)
  ch = by_guid(assert(M.op_assign(tracks, { side = 'in', pattern = 'sequential', start = 0, width = 'auto' })))
  eq(ch['{Keys L/R}:input'], 1024 + 2, 'keep current width: stereo stays stereo'); eq(ch['{Click}:input'], 4)
  ch = by_guid(assert(M.op_assign(tracks, { side = 'in', pattern = 'same', start = 39, width = 'stereo' })))
  eq(ch['{Kick}:input'], 1024 + 39); eq(ch['{Click}:input'], 1024 + 39)
  local _, over = M.op_assign(tracks, { side = 'in', pattern = 'sequential', start = 509, width = 'stereo' })
  assert(over and over:find('512'), 'overflow is refused')
end)

test('assign outputs: replace main, add another, same as input', function()
  local snap = M.read_project(demo_host(), 'proj')
  local tracks = eff_tracks(snap, { 'Kick', 'Keys L/R', 'Synth', 'Click', 'MASTER' })
  local ch = by_guid(assert(M.op_assign(tracks, { side = 'out', pattern = 'sequential', start = 40, width = 'mono' })))
  eq(#ch['{Kick}:outs'], 1); eq(ch['{Kick}:outs'][1].ch, 40)
  eq(ch['{Keys L/R}:outs'][1].ch, 41); eq(ch['{Synth}:outs'][1].ch, 42)
  local click = ch['{Click}:outs']
  eq(#click, 2, 'other outputs stay'); eq(click[1].ch, 43); eq(click[2].ch, 46)
  eq(ch['MASTER:outs'][1].ch, 44, 'master takes part when in scope')
  ch = by_guid(assert(M.op_assign(tracks, { side = 'out', pattern = 'same', start = 48, width = 'stereo', add = true, mode = 1 })))
  eq(#ch['{Kick}:outs'], 2); eq(ch['{Kick}:outs'][2].ch, 48); eq(ch['{Kick}:outs'][2].mode, 1)
  local changes, _, info = M.op_assign(tracks, { side = 'out', pattern = 'input', width = 'auto' })
  ch = by_guid(changes)
  eq(ch['{Kick}:outs'][1].ch, 0); eq(ch['{Keys L/R}:outs'][1].ch, 2); eq(ch['{Keys L/R}:outs'][1].width, 2)
  eq(info.skipped, 3, 'MIDI, no input and master skipped')
  ch = by_guid(assert(M.op_assign(tracks, { side = 'out', pattern = 'sequential', start = 0, width = 'mono', mode = 1 })))
  eq(ch['{Kick}:outs'][1].mode, 1, 'send mode set on the replaced main output')
  eq(ch['{Click}:outs'][2].mode, 0, 'other outputs keep their mode')
  ch = by_guid(assert(M.op_assign(tracks, { side = 'out', pattern = 'sequential', start = 0, width = 'mono' })))
  eq(ch['{Kick}:outs'][1].mode, 0, 'without a mode the main output keeps its mode')
  local _, _, again = M.op_assign(eff_tracks(snap, { 'Kick' }), { side = 'out', pattern = 'same', start = 0, width = 'mono', add = true })
  eq(again.skipped, 1, 'an identical output is not added twice')
end)

test('shift is range-aware and all-or-nothing', function()
  local snap = M.read_project(demo_host(), 'proj')
  local tracks = eff_tracks(snap, { 'Kick', 'Click', 'MASTER' })
  local ch = by_guid(assert(M.op_shift(tracks, { inputs = true, outputs = true, delta = 3 })))
  eq(ch['{Kick}:input'], 3); eq(ch['{Kick}:outs'][1].ch, 3); eq(ch['{Click}:outs'][1].ch, 52)
  eq(ch['MASTER:outs'][1].ch, 3)
  ch = by_guid(assert(M.op_shift(tracks, { inputs = true, outputs = true, delta = 3, range = { 0, 31 } })))
  eq(ch['{Click}:outs'], nil, 'outputs outside the range stay')
  local _, err = M.op_shift(tracks, { outputs = true, delta = -1 })
  assert(err and err:find('Kick') and err:find('MASTER'), 'shift below 1 is refused')
  eq(#assert(M.op_shift(tracks, { outputs = true, delta = 0 })), 0)
end)

test('auto width: output, then input, then items (take channel mode), then mono', function()
  local api = new_host({ tracks = {
    { name = 'Stems', items = 2, item_nch = 2 },
    { name = 'Downmix', items = 1, item_nch = 2, chanmode = 2 },
    { name = 'MonoIn', input = 3, items = 1, item_nch = 2 },
    { name = 'HasOut', input = 1024, outs = { out(1024 + 7) } },
    { name = 'Empty' },
  } })
  local snap = M.read_project(api, 'proj')
  eq(snap.tracks[1].items_width, 2); eq(snap.tracks[2].items_width, 1); eq(snap.tracks[5].items_width, nil)
  eq(M.auto_width(snap.tracks[1], 'out'), 2, 'stereo stems')
  eq(M.auto_width(snap.tracks[2], 'out'), 1, 'take channel mode downmix plays mono')
  eq(M.auto_width(snap.tracks[3], 'out'), 1, 'record input wins over items')
  eq(M.auto_width(snap.tracks[4], 'out'), 1, 'existing main output wins over the stereo input')
  eq(M.auto_width(snap.tracks[4], 'in'), 2, 'inputs ignore outputs')
  eq(M.auto_width(snap.tracks[5], 'out'), 1)
  local ch = {}
  for _, c in ipairs(assert(M.op_assign(snap.tracks, { side = 'out', pattern = 'sequential', start = 0, width = 'auto' }))) do
    ch[c.guid] = c.value[1]
  end
  eq(ch['{Stems}'].width, 2); eq(ch['{Downmix}'].ch, 2); eq(ch['{MonoIn}'].ch, 3); eq(ch['{Empty}'].ch, 5)
end)

test('send mode filter and changes limited to matching outputs', function()
  local snap = M.read_project(new_host({ tracks = {
    { name = 'Mixed', outs = { out(1024 + 0, 1024, { I_SENDMODE = 0 }), out(1024 + 1, 1024, { I_SENDMODE = 1 }) } },
    { name = 'Pre', outs = { out(1024 + 2, 1024, { I_SENDMODE = 1 }) } },
    { name = 'None' },
  } }), 'proj')
  local _, pass = rows_for(snap, { search = '', send = 0 })
  assert(pass['{Mixed}'] and not pass['{Pre}'] and not pass['{None}'], 'only tracks with a post-fader output')
  eq(M.send_mode_of(snap.tracks[1]), 'mixed'); eq(M.send_mode_of(snap.tracks[1], 0), 0)
  local changes = M.op_send_mode(snap.tracks, 3, 0)
  eq(#changes, 1, 'only the track with a post-fader output changes')
  eq(changes[1].value[1].mode, 3); eq(changes[1].value[2].mode, 1, 'the pre-FX output stays')
  eq(#M.op_send_mode(snap.tracks, 1), 1, 'outputs already in the mode are not rewritten')
end)

test('move selected patches, outputs follow and inherited send mode', function()
  local snap = M.read_project(new_host({ tracks = {
    { name = 'A', input = 0, outs = { out(1024 + 0, 1024, { I_SENDMODE = 1 }), out(1024 + 10, 1024, { I_SENDMODE = 1 }) } },
    { name = 'B', input = 1024 + 2, outs = { out(4, 0) } },
    { name = 'C' },
  } }), 'proj')
  local by = snap.by_guid
  -- move only A's second output and B's stereo output by +2
  local changes, err, moved = M.op_move(by, { { guid = '{A}', ch = 10 }, { guid = '{B}', ch = 5 } }, 'out', 2)
  assert(not err)
  local ch = by_guid(changes)
  eq(ch['{A}:outs'][1].ch, 0, 'unselected output stays'); eq(ch['{A}:outs'][2].ch, 12); eq(ch['{B}:outs'][1].ch, 6)
  eq(moved[1].ch, 12); eq(moved[2].ch, 7)
  ch = by_guid(assert(M.op_move(by, { { guid = '{B}', ch = 3 } }, 'in', -1)))
  eq(ch['{B}:input'], 1024 + 1, 'stereo input moved as a whole')
  local _, err2 = M.op_move(by, { { guid = '{A}', ch = 0 } }, 'out', -1)
  assert(err2 and err2:find('A'), 'moving below channel 1 is refused')
  -- outputs follow inputs
  local follow = by_guid(M.op_follow_outputs(by, { { guid = '{A}', prop = 'input', value = 7 },
    { guid = '{C}', prop = 'input', value = 1024 + 8 }, { guid = '{B}', prop = 'input', value = -1 } }))
  eq(follow['{A}:outs'][1].ch, 7); eq(#follow['{A}:outs'], 2, 'other outputs stay')
  eq(follow['{C}:outs'][1].ch, 8); eq(follow['{C}:outs'][1].width, 2); eq(follow['{B}:outs'], nil, 'no input, no follow')
  -- added outputs inherit the track's send mode
  eq(M.inherit_mode(snap.tracks[1]), 1); eq(M.inherit_mode(snap.tracks[3]), 0)
  local add = by_guid(assert(M.op_assign({ snap.tracks[1], snap.tracks[3] }, { side = 'out', pattern = 'same', start = 20,
    width = 'mono', add = true })))
  eq(add['{A}:outs'][3].mode, 1, 'inherits pre-FX'); eq(add['{C}:outs'][1].mode, 0, 'no outputs: post-fader')
end)

test('common send mode of a track', function()
  eq(M.send_mode_of({ outs = {} }), nil)
  eq(M.send_mode_of({ outs = { M.new_out(0, 1, 1), M.new_out(1, 1, 1) } }), 1)
  eq(M.send_mode_of({ outs = { M.new_out(0, 1, 0), M.new_out(1, 1, 3) } }), 'mixed')
  local rr = M.new_out(0, 2, 3); rr.rearoute = true
  eq(M.send_mode_of({ outs = { M.new_out(4, 1, 0), rr } }), 0, 'ReaRoute outputs do not count')
end)

test('remove outputs, send mode and track settings', function()
  local snap = M.read_project(demo_host(), 'proj')
  local tracks = eff_tracks(snap, { 'Kick', 'Snare', 'Keys L/R' })
  eq(#M.op_remove_outs(tracks), 2)
  local modes = by_guid(M.op_send_mode(tracks, 3)); eq(modes['{Kick}:outs'][1].mode, 3)
  eq(#M.op_set(eff_tracks(snap, { 'Kick', 'MASTER' }), 'arm', 1), 1, 'master has no arm')
end)

-- Commit ---------------------------------------------------------------------------------
test('commit writes immediately as one undo step and keeps untouched outputs', function()
  local api, project, master = demo_host()
  project.tracks[6].sends[2].D_VOL = 0.25
  local snap = M.read_project(api, 'proj')
  local click = M.copy(snap.tracks[6].outs)
  table.remove(click, 1)
  click[1].ch = 60
  click[#click + 1] = M.new_out(5, 1, 1)
  local result = M.commit(api, snap, {
    { guid = '{Click}', prop = 'outs', value = click },
    { guid = '{Kick}', prop = 'input', value = 1024 + 40 },
    { guid = '{Kick}', prop = 'mainsend', value = 0 },
    { guid = '{Snare}', prop = 'input', value = 1 },          -- unchanged: skipped
    { guid = 'MASTER', prop = 'outs', value = {} },
  }, 'test change')
  eq(#result.errors, 0); eq(result.changes, 4); eq(result.tracks, 3)
  local sends = project.tracks[6].sends
  eq(#sends, 2); eq(sends[1].I_DSTCHAN, 60); eq(sends[1].D_VOL, 0.25, 'kept output keeps its volume')
  eq(sends[2].I_DSTCHAN, 1024 + 5); eq(sends[2].I_SENDMODE, 1); assert(sends[2].created)
  eq(project.tracks[2].info.I_RECINPUT, 1024 + 40); eq(project.tracks[2].info.B_MAINSEND, 0)
  eq(#master.sends, 0)
  eq(#project.undo, 2); eq(project.undo[1], 'begin'); eq(project.undo[2], 'Routing Matrix: test change')
end)

test('record mode is read and written', function()
  local api, project = demo_host()
  project.tracks[2].info.I_RECMODE = 1
  local snap = M.read_project(api, 'proj')
  eq(snap.tracks[2].recmode, 1); eq(snap.tracks[3].recmode, 0)
  local result = M.commit(api, snap, M.op_set({ snap.tracks[2], snap.tracks[3], snap.master }, 'recmode', 2), 'monitor only')
  eq(result.changes, 2, 'master has no record mode')
  eq(project.tracks[2].info.I_RECMODE, 2); eq(project.tracks[3].info.I_RECMODE, 2)
end)

test('commit without real changes creates no undo step', function()
  local api, project = demo_host()
  local snap = M.read_project(api, 'proj')
  local result = M.commit(api, snap, { { guid = '{Kick}', prop = 'input', value = 0 } }, 'nothing')
  eq(result.changes, 0); eq(#project.undo, 0)
end)

test('commit reports values REAPER did not accept', function()
  local api = demo_host({ clamp_out = true, clamp_input = true })
  local snap = M.read_project(api, 'proj')
  local result = M.commit(api, snap, { { guid = '{Kick}', prop = 'outs', value = { M.new_out(40, 1) } },
                                       { guid = '{Keys L/R}', prop = 'input', value = 70 } }, 'clamped')
  eq(#result.errors, 2)
end)

test('multichannel: encoding, typed ranges and track channels', function()
  eq(M.encode_input(4, 1), 4); eq(M.encode_input(4, 2), 1024 + 4); eq(M.encode_input(4, 8), 2048 + 4)
  local p = M.parse_input(2048 + 4, 8); eq(p.kind, 'multi'); eq(p.width, 8)
  eq(M.even_width(1), 1); eq(M.even_width(2), 2); eq(M.even_width(3), 4); eq(M.even_width(6), 6)
  local ch, w = M.parse_channel_text('1-8'); eq(ch, 0); eq(w, 8)
  ch, w = M.parse_channel_text('9-11'); eq(ch, 8); eq(w, 4)
  eq(M.parse_channel_text('8-1'), nil)
  eq(M.parse_channel_text('1-200'), nil, 'wider than a track'); eq(select(2, M.parse_channel_text('1-128')), 128)
  eq(M.even_width(200), M.MAX_WIDTH)
  local o = M.new_out(16, 6, 0)
  local dst, src = M.encode_out(o); eq(dst, 16); eq(src, 3 << 10)
  eq(M.decode_out(dst, src, 0, 1, 0).width, 6)
end)

test('multichannel assign raises track channels, outputs follow, moves keep the width', function()
  local api, project = demo_host()
  local snap = M.read_project(api, 'proj')
  local kick, snare = snap.tracks[2], snap.tracks[3]
  local changes = assert(M.op_assign({ kick, snare }, { side = 'in', pattern = 'sequential', start = 0, width = 4,
    follow = true }))
  local by = {}
  for _, c in ipairs(changes) do by[c.guid .. c.prop] = c.value end
  eq(by['{Kick}input'], 2048 + 0); eq(by['{Snare}input'], 2048 + 4)
  eq(by['{Kick}nchan'], 4); eq(by['{Snare}nchan'], 4)
  eq(by['{Snare}outs'][1].ch, 4); eq(by['{Snare}outs'][1].width, 4)
  -- odd widths round up; outputs get the same channel count
  local outs = assert(M.op_assign({ kick }, { side = 'out', pattern = 'same', start = 8, width = 3, add = true }))
  for _, c in ipairs(outs) do if c.prop == 'outs' then eq(c.value[2].width, 4) end end
  -- the track channel count is written before the input
  local order = {}
  local set = api.SetMediaTrackInfo_Value
  api.SetMediaTrackInfo_Value = function(t, k, v) order[#order + 1] = t.name .. ' ' .. k; return set(t, k, v) end
  local result = M.commit(api, snap, changes, 'multi')
  eq(#result.errors, 0)
  eq(order[1], 'Kick I_NCHAN'); eq(order[2], 'Kick I_RECINPUT')
  eq(project.tracks[3].info.I_NCHAN, 4); eq(project.tracks[3].info.I_RECINPUT, 2048 + 4)
  eq(project.tracks[3].sends[1].I_SRCCHAN, 2 << 10)
  snap = M.read_project(api, 'proj')
  local moved = assert(M.op_move(snap.by_guid, { { guid = '{Snare}', ch = 5 } }, 'in', 2))
  eq(moved[1].value, 2048 + 6)
end)

local function fit(t, changes)
  return M.fit_nchan({ [t.guid] = t }, changes)
end
local function nchan_of(changes)
  for _, c in ipairs(changes) do if c.prop == 'nchan' then return c.value end end
end

test('input track channels follow the multichannel width', function()
  local t = { guid = 'a', name = 'A', nchan = 8, input = 2048, outs = {} }
  local function input(w) return { { guid = 'a', prop = 'input', value = M.encode_input(0, w), width = w } } end
  local changes, notes = fit(t, input(4))
  eq(nchan_of(changes), 4, 'inputs lower the channel count'); eq(changes[1].prop, 'nchan', 'nchan first')
  eq(notes.a, ' (track channels 4)')
  eq(nchan_of(fit(t, input(8))), nil)
  eq(nchan_of(fit(t, input(2))), nil, 'stereo leaves it alone')
  local wide = { M.new_out(20, 4, 0) }
  eq(nchan_of(fit(t, { { guid = 'a', prop = 'outs', value = wide } })), nil, 'outputs never lower it')
  -- outputs and sends on higher channels are not cut off
  t.outs = { M.new_out(0, 8, 0) }
  local none, _, err = fit(t, input(4))
  eq(none, nil); assert(err and err:find('A'), 'shrinking below an output is refused')
  t.outs[1].src_ch, t.outs[1].width = 4, 1
  assert(select(3, fit(t, input(4))), 'a mono output from channel 5 needs 5 channels')
  t.outs = {}
  t.chan_need = 6
  assert(select(3, fit(t, input(4))), 'sends or receives up to channel 6')
end)

test('the main output follows a narrower multichannel input (feedback tunnel)', function()
  local t = { guid = 'a', name = 'A', nchan = 8, input = 2048, outs = { M.new_out(0, 8, 0) } }
  local changes, err, info = M.op_assign({ t }, { side = 'in', pattern = 'same', start = 0, width = 4, follow = true,
    overwrite_special = true })
  assert(changes, err)
  eq(nchan_of(changes), 4); eq(info.notes.a, ' (track channels 4)')
  for _, c in ipairs(changes) do
    if c.prop == 'outs' then eq(c.value[1].width, 4) end
    if c.prop == 'input' then eq(c.value, 2048) end
  end
  -- without follow the wide output keeps the input from shrinking
  local _, err2 = M.op_assign({ t }, { side = 'in', pattern = 'same', start = 0, width = 4, overwrite_special = true })
  assert(err2, 'refused')
  -- sequential assign never overlaps: a track that cannot be narrowed stops the whole assign
  local b = { guid = 'b', name = 'B', nchan = 2, input = -1, outs = {} }
  t.outs[1].src_ch, t.outs[1].width = 6, 2
  local none, err3 = M.op_assign({ t, b }, { side = 'in', pattern = 'sequential', start = 0, width = 4,
    overwrite_special = true })
  eq(none, nil); assert(err3:find('A'))
end)

test('outputs raise the track channels and widen a multichannel input', function()
  local t = { guid = 'd', name = 'D', nchan = 4, input = 2048, outs = {} }
  local changes, err, info = M.op_assign({ t }, { side = 'out', pattern = 'same', start = 0, width = 8, add = true })
  assert(changes, err)
  eq(nchan_of(changes), 8); eq(info.notes.d, ' (track channels 8, input now In 1-8)')
  local master = { guid = 'MASTER', name = 'MASTER', master = true, nchan = 2, input = -1, outs = {} }
  eq(nchan_of(assert(M.op_assign({ master }, { side = 'out', pattern = 'same', start = 0, width = 6 }))), 6)
end)

test('shift moves multichannel inputs too', function()
  local t = { guid = 'a', name = 'A', nchan = 8, input = 2048 + 2, outs = {} }
  local changes = assert(M.op_shift({ t }, { inputs = true, delta = 1 }))
  eq(#changes, 1); eq(changes[1].value, 2048 + 3)
end)

test('mixed mono/stereo hardware outputs survive a rewrite', function()
  for _, case in ipairs({ { 1024 + 3, 0 }, { 3, 1024 }, { 1024 + 3, 2048 } }) do
    local o = M.decode_out(case[1], case[2], 0, 1, 0)
    local dst, src = M.encode_out(o)
    eq(dst, case[1], 'dst'); eq(src, case[2], 'src')
    o.ch = o.ch + 1
    eq((M.encode_out(o)), case[1] + 1, 'moved keeps the mix')
  end
  local o = M.decode_out(1024 + 3, 0, 0, 1, 0)
  o.width = 4
  eq((M.encode_out(o)), 3, 'a new width encodes plainly')
end)

test('sends and receives count as used track channels', function()
  local api = new_host({ tracks = {
    { name = 'A', tsends = { { I_SRCCHAN = 4 } } },                         -- stereo send from 5/6
    { name = 'B', receives = { { I_SRCCHAN = 0, I_DSTCHAN = 1024 + 9 } } }, -- into mono 10
    { name = 'C', tsends = { { I_SRCCHAN = -1 } } },
  } })
  local snap = M.read_project(api, 'proj')
  eq(snap.tracks[1].chan_need, 6); eq(snap.tracks[2].chan_need, 10); eq(snap.tracks[3].chan_need, 0)
end)

test('locked patches: skipped, guarded, restored', function()
  local api, project = new_host({ tracks = {
    { name = 'A', input = 2048, nchan = 8, outs = { out(0, 3 << 10) } },  -- In 1-8, Out 1-8
    { name = 'B', input = 4 },
    { name = 'C', input = 5 },
  } })
  local snap = M.read_project(api, 'proj')
  local a, b, c = snap.tracks[1], snap.tracks[2], snap.tracks[3]
  eq(M.patch_sig(a, 'in'), 'in:2048:8'); eq(M.patch_sig(a, 'out'), 'out:0,3072')
  -- lock A's input and B's outputs (written with the track, read back)
  M.commit(api, snap, { { guid = a.guid, prop = 'lock_in', value = M.patch_sig(a, 'in') },
                        { guid = b.guid, prop = 'lock_out', value = M.patch_sig(b, 'out') } }, 'lock')
  eq(project.tracks[1].ext['P_EXT:JG_Routing_Matrix_lock_in'], 'in:2048:8')
  snap = M.read_project(api, 'proj')
  a, b, c = snap.tracks[1], snap.tracks[2], snap.tracks[3]
  assert(M.locked(a, 'in') and not M.locked(a, 'out') and M.locked(b, 'out'))
  assert(not M.lock_changed(a, 'in'))
  -- sequential assign skips locked tracks without using up a channel
  local changes, err, info = M.op_assign({ a, b, c }, { side = 'in', pattern = 'sequential', start = 0, width = 'mono',
    overwrite_special = true })
  assert(changes, err); eq(info.locked, 1)
  local by = {}
  for _, x in ipairs(changes) do by[x.guid .. x.prop] = x.value end
  eq(by['{A}input'], nil); eq(by['{B}input'], 0); eq(by['{C}input'], 1)
  -- shift, remove, follow and a wider output respect the locks
  eq(#assert(M.op_shift({ a }, { inputs = true, delta = 1 })), 0)
  eq(#M.op_remove_outs({ b }), 0)
  eq(#M.op_set({ a, b }, 'input', -1), 1)
  local _, err2 = M.op_assign({ a }, { side = 'out', pattern = 'same', start = 0, width = 16, add = true })
  assert(err2 and err2:find('locked'), 'more track channels would widen the locked input')
  -- the guard drops what slips through; send mode changes are not part of the patch
  local kept, blocked = M.guard_locks(snap.by_guid, { { guid = a.guid, prop = 'input', value = 3 },
    { guid = b.guid, prop = 'outs', value = { M.new_out(4, 1, 0) } }, { guid = c.guid, prop = 'input', value = 7 } })
  eq(#kept, 1); eq(kept[1].guid, c.guid); eq(#blocked, 2)
  local mode_only = M.op_send_mode({ a }, 1)
  eq(#select(1, M.guard_locks(snap.by_guid, mode_only)), 1)
  -- changed in REAPER: flagged until restored or accepted
  project.tracks[1].info.I_RECINPUT = 1024 + 2
  project.tracks[1].info.I_NCHAN = 2
  snap = M.read_project(api, 'proj')
  a = snap.tracks[1]
  assert(M.lock_changed(a, 'in'), 'flagged')
  local restore = M.lock_restore(a, 'in')
  eq(restore[1].prop, 'nchan'); eq(restore[1].value, 8); eq(restore[2].value, 2048)
  M.commit(api, snap, restore, 'restore')
  snap = M.read_project(api, 'proj')
  assert(not M.lock_changed(snap.tracks[1], 'in'), 'restored')
  -- outputs: restore keeps send mode and volume of the outputs still there
  project.tracks[2].sends = { out(6, 1024, { I_SENDMODE = 3, D_VOL = 0.5 }), out(9) }
  snap = M.read_project(api, 'proj')
  b = snap.tracks[2]
  assert(M.lock_changed(b, 'out'))
  local list = M.lock_restore(b, 'out')[1].value
  eq(#list, 0, 'B had no outputs when locked')
  local t = { guid = 'x', name = 'X', nchan = 2, input = -1, outs = { M.decode_out(2, 0, 3, 0.5, 0, 0) } }
  t.lock_out = M.patch_sig(t, 'out')
  t.outs[1].ch = 6                                       -- moved to Out 7/8 in REAPER
  assert(M.lock_changed(t, 'out'))
  local back = M.lock_restore(t, 'out')[1].value[1]
  eq(back.ch, 2); eq(back.mode, 3); eq(back.vol, 0.5); eq(back.idx, 0)
end)

test('channels offered for patching', function()
  eq(M.view_channels(8, 0), 8, 'the target when nothing is patched')
  eq(M.view_channels(8, 8), 16, 'one free block beyond the target when it is full')
  eq(M.view_channels(8, 64), 72, 'one free block beyond the highest used channel')
  eq(M.view_channels(128, 10), 128)
  eq(M.view_channels(8, 0, 72), 72, 'a running drag reaches further')
  eq(M.view_channels(8, 510), M.MAX_CH)
end)

test('project target size round trip', function()
  local api = demo_host()
  local s = M.load_settings(api, 'proj')
  eq(s.target_in, nil); eq(s.target_out, nil)
  s.target_in, s.target_out = 64, 48
  M.save_settings(api, 'proj', s)
  local back = M.load_settings(api, 'proj')
  eq(back.target_in, 64); eq(back.target_out, 48)
end)

print(string.format('Routing Matrix core tests passed (%d)', tests))
