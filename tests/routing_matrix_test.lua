-- Routing Matrix core: model, staging, analysis, filters, bulk operations and apply.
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
      color = t.color or 0, sends = t.outs or {},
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
  api.IsTrackSelected = function(t) return t.selected end
  api.GetMediaTrackInfo_Value = function(t, k) return (t.info[k] or 0) + 0.0 end
  api.SetMediaTrackInfo_Value = function(t, k, v)
    if spec.clamp_input and k == 'I_RECINPUT' then v = 0 end
    t.info[k] = v
  end
  api.GetMasterTrack = function() return master end
  api.GetTrackNumSends = function(t, cat) assert(cat == 1); return #t.sends end
  api.GetTrackSendInfo_Value = function(t, cat, i, k) assert(cat == 1); return (t.sends[i + 1][k] or 0) + 0.0 end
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

-- Staging -------------------------------------------------------------------------------
test('staging, no-op drop, undo and redo', function()
  local api = demo_host()
  local snap = M.read_project(api, 'proj')
  local st = M.new_state()
  M.stage(st, snap, { { guid = '{Kick}', prop = 'input', value = 5 } })
  eq(M.stats(st, snap).changes, 1)
  M.stage(st, snap, { { guid = '{Kick}', prop = 'input', value = 0 } })
  eq(M.stats(st, snap).changes, 0, 'restaging the REAPER value drops the change')
  assert(M.undo(st)); eq(st.pending['{Kick}'].input.value, 5)
  assert(M.redo(st)); eq(st.pending['{Kick}'], nil)
  M.stage(st, snap, { { guid = '{Kick}', prop = 'arm', value = 1 } })
  M.discard(st); eq(next(st.pending), nil); assert(M.undo(st)); eq(st.pending['{Kick}'].arm.value, 1)
end)

test('conflicts and resolution', function()
  local api, project = demo_host()
  local snap = M.read_project(api, 'proj')
  local st = M.new_state()
  M.stage(st, snap, { { guid = '{Kick}', prop = 'input', value = 5 },
                      { guid = '{Click}', prop = 'outs', value = { M.new_out(10, 1) } } })
  project.tracks[2].info.I_RECINPUT = 7
  table.remove(project.tracks[6].sends, 1)
  snap = M.read_project(api, 'proj'); M.reconcile(st, snap)
  eq(M.stats(st, snap).conflicts, 2)
  local eff = M.effective(st, snap)
  eq(eff[2].conflicted.input, true)
  local result, err = M.apply(api, snap, st)
  assert(not result and err:find('conflicts'), 'apply refuses with conflicts')
  M.resolve(st, snap, '{Kick}', 'input', false)
  eq(st.pending['{Kick}'], nil)
  M.resolve(st, snap, '{Click}', 'outs', true)
  eq(M.stats(st, snap).conflicts, 0)
  -- REAPER now matches a staged value: dropped automatically
  M.stage(st, snap, { { guid = '{Snare}', prop = 'arm', value = 1 } })
  project.tracks[3].info.I_RECARM = 1
  snap = M.read_project(api, 'proj'); M.reconcile(st, snap)
  eq(st.pending['{Snare}'], nil)
  -- deleted tracks drop their staged changes
  M.stage(st, snap, { { guid = '{Synth}', prop = 'arm', value = 1 } })
  table.remove(project.tracks, 5)
  snap = M.read_project(api, 'proj')
  eq(M.reconcile(st, snap), 1)
end)

-- Analysis and filters ------------------------------------------------------------
test('collisions include the master and stereo overlap', function()
  local api = demo_host()
  local snap = M.read_project(api, 'proj')
  local eff, master = M.effective(M.new_state(), snap)
  local a = M.analyze(eff, master)
  assert(a.track['{Kick}'].collision and a.track['{Snare}'].collision)
  assert(a.track['MASTER'].collision, 'master 1/2 collides with Kick/Snare on Out 1')
  assert(a.track['{Click}'].collision == false)
  eq(a.max_out, 50); eq(a.max_in, 4)
  assert(not a.track['{Kick}'].in_dup)
  eq(M.auto_target(a.max_out, 2), 56); eq(M.auto_target(3, 2), 8)
end)

local function rows_for(snap, f, collapsed, st)
  local eff, master = M.effective(st or M.new_state(), snap)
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
  eq(row_names(rows_for(snap, { search = '', channel = { side = 'out', ch = 49 } })), 'Click')
  eq(row_names(rows_for(snap, { search = '' }, { ['{Drums}'] = true })), 'Drums,Keys L/R,Synth,Click')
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
  local eff, master = M.effective(M.new_state(), snap)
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

test('number channels', function()
  local snap = M.read_project(demo_host(), 'proj')
  local tracks = eff_tracks(snap, { 'Kick', 'Keys L/R', 'Synth', 'Click' })
  local ch = by_guid(assert(M.op_number(tracks, { inputs = true, in_start = 32, outputs = true, out_start = 40, width = 'auto' })))
  eq(ch['{Kick}:input'], 32); eq(ch['{Keys L/R}:input'], 1024 + 33); eq(ch['{Synth}:input'], nil, 'MIDI input kept')
  eq(ch['{Click}:input'], 35)
  eq(ch['{Kick}:outs'][1].ch, 40); eq(ch['{Keys L/R}:outs'][1].width, 2); eq(ch['{Synth}:outs'][1].ch, 43)
  local click = ch['{Click}:outs']
  eq(#click, 2, 'other outputs stay'); eq(click[1].ch, 44); eq(click[1].width, 1); eq(click[2].ch, 46)
  local _, err = M.op_number(tracks, { inputs = true, in_start = 510, width = 'stereo' })
  assert(err and err:find('512'), 'overflow is refused')
end)

test('output equals input', function()
  local snap = M.read_project(demo_host(), 'proj')
  local changes, _, skipped = M.op_out_equals_in(eff_tracks(snap, { 'Kick', 'Keys L/R', 'Synth' }))
  local ch = by_guid(changes)
  eq(ch['{Kick}:outs'][1].ch, 0); eq(ch['{Keys L/R}:outs'][1].ch, 2); eq(ch['{Keys L/R}:outs'][1].width, 2)
  eq(skipped, 1)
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

test('add, remove, send mode and track settings', function()
  local snap = M.read_project(demo_host(), 'proj')
  local tracks = eff_tracks(snap, { 'Kick', 'Snare', 'Keys L/R' })
  local ch = by_guid(assert(M.op_add_out(tracks, { how = 'fixed', ch = 48, width = 2, mode = 1 })))
  eq(#ch['{Kick}:outs'], 2); eq(ch['{Kick}:outs'][2].ch, 48); eq(ch['{Kick}:outs'][2].mode, 1)
  ch = by_guid(assert(M.op_add_out(tracks, { how = 'sequential', ch = 10, width = 1, mode = 0 })))
  eq(ch['{Snare}:outs'][2].ch, 11); eq(ch['{Keys L/R}:outs'][1].ch, 12)
  local changes, _, skipped = M.op_add_out(tracks, { how = 'input', mode = 0 })
  eq(by_guid(changes)['{Keys L/R}:outs'][1].width, 2); eq(skipped, 1, 'Kick already has Out 1')
  eq(#M.op_remove_outs(tracks), 2)
  local modes = by_guid(M.op_send_mode(tracks, 3)); eq(modes['{Kick}:outs'][1].mode, 3)
  eq(#M.op_set(eff_tracks(snap, { 'Kick', 'MASTER' }), 'arm', 1), 1, 'master has no arm')
end)

-- Apply ----------------------------------------------------------------------------------
test('apply writes changes, preserves untouched outputs and verifies', function()
  local api, project, master = demo_host()
  project.tracks[6].sends[2].D_VOL = 0.25
  local snap = M.read_project(api, 'proj')
  local st = M.new_state()
  -- remove Click's first output, keep its second (now index 0), add a new one
  local click = M.copy(snap.tracks[6].outs)
  table.remove(click, 1)
  click[1].ch = 60
  click[#click + 1] = M.new_out(5, 1, 1)
  M.stage(st, snap, {
    { guid = '{Click}', prop = 'outs', value = click },
    { guid = '{Kick}', prop = 'input', value = 1024 + 40 },
    { guid = '{Kick}', prop = 'mainsend', value = 0 },
    { guid = 'MASTER', prop = 'outs', value = {} },
  })
  local result = assert(M.apply(api, snap, st))
  eq(#result.errors, 0); eq(result.changes, 4); eq(result.tracks, 3)
  local sends = project.tracks[6].sends
  eq(#sends, 2); eq(sends[1].I_DSTCHAN, 60); eq(sends[1].D_VOL, 0.25, 'kept output keeps its volume')
  eq(sends[2].I_DSTCHAN, 1024 + 5); eq(sends[2].I_SENDMODE, 1); assert(sends[2].created)
  eq(project.tracks[2].info.I_RECINPUT, 1024 + 40); eq(project.tracks[2].info.B_MAINSEND, 0)
  eq(#master.sends, 0)
  eq(project.undo[1], 'begin'); assert(project.undo[2]:find('4 changes on 3 tracks'))
  eq(next(st.pending), nil)
end)

test('apply reports values REAPER did not accept', function()
  local api = demo_host({ clamp_out = true, clamp_input = true })
  local snap = M.read_project(api, 'proj')
  local st = M.new_state()
  M.stage(st, snap, { { guid = '{Kick}', prop = 'outs', value = { M.new_out(40, 1) } },
                      { guid = '{Keys L/R}', prop = 'input', value = 70 } })
  local result = assert(M.apply(api, snap, st))
  eq(#result.errors, 2)
end)

test('project settings round trip', function()
  local api = demo_host()
  local s = M.load_settings(api, 'proj')
  eq(s.target_in, nil); eq(#s.blocks_in, 0)
  s.target_in, s.target_out = 64, 48
  s.blocks_out = { { first = 32, last = 47, name = 'Dante\tB' }, { first = 0, last = 31, name = 'Stagebox' } }
  M.save_settings(api, 'proj', s)
  local back = M.load_settings(api, 'proj')
  eq(back.target_in, 64); eq(back.target_out, 48)
  eq(back.blocks_out[1].name, 'Stagebox'); eq(back.blocks_out[2].name, 'Dante B')
  eq(M.block_at(back.blocks_out, 40).name, 'Dante B'); eq(M.block_at(back.blocks_out, 60), nil)
end)

print(string.format('Routing Matrix core tests passed (%d)', tests))
