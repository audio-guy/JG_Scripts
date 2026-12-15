-- Exercise output planning and applying with a mock REAPER host.
local M = assert(loadfile('Tools/JG_Set_HWOutputs_To_Selected_Tracks.lua'))('__test')

local function tracks(inputs)
  local list = {}
  for i, input in ipairs(inputs) do
    list[i] = { track = { name = 'T' .. i, sends = {} }, number = i, name = 'T' .. i, rec_input = input }
  end
  return list
end

-- Sequential, auto width: stereo record inputs get a pair, everything else mono.
local rows, sum = M.build_plan(tracks({ 0, 1, 1024 + 2, -1, 4096 }), { mode = 'sequential', start = 31, width = 'auto' }, 32)
assert(rows[1].output == 'Out 31' and not rows[1].offline)
assert(rows[2].output == 'Out 32' and not rows[2].offline)
assert(rows[3].output == 'Out 33/34' and rows[3].stereo and rows[3].offline)
assert(rows[4].output == 'Out 35' and rows[5].output == 'Out 36')
assert(sum.assigned == 5 and sum.offline == 3 and sum.skipped == 0 and sum.shared == 0)

-- Forced widths.
rows = M.build_plan(tracks({ 1024, 0 }), { mode = 'sequential', start = 1, width = 'mono' }, 2)
assert(rows[1].output == 'Out 1' and rows[2].output == 'Out 2')
rows = M.build_plan(tracks({ 0, 0 }), { mode = 'sequential', start = 1, width = 'stereo' }, 2)
assert(rows[1].output == 'Out 1/2' and rows[2].output == 'Out 3/4' and rows[2].offline)

-- Match record input: same output number, non-audio inputs skipped, shared outputs flagged.
rows, sum = M.build_plan(tracks({ 40, 1024 + 6, 4096 + 32, -1, 40, 512 + 3 }), { mode = 'match', width = 'auto' }, 2)
assert(rows[1].output == 'Out 41' and rows[1].offline)
assert(rows[2].output == 'Out 7/8')
assert(rows[3].skip and rows[4].skip and rows[6].skip)
assert(rows[5].shared and not rows[1].shared)
assert(sum.assigned == 3 and sum.skipped == 3 and sum.shared == 1)
assert(M.parse_input(1024 + 6).label == 'In 7/8' and M.parse_input(4096).label == 'MIDI')

-- Output 512 is the last valid hardware output.
rows = M.build_plan(tracks({ 0, 0, 0 }), { mode = 'sequential', start = 511, width = 'mono' }, 2)
assert(rows[2].output == 'Out 512' and rows[3].skip)
rows = M.build_plan(tracks({ 0 }), { mode = 'sequential', start = 512, width = 'stereo' }, 2)
assert(rows[1].skip)

-- Apply through a mock host that stores sends like REAPER (no channel clamping).
local function host()
  local master = { sends = { { I_DSTCHAN = 0, I_SRCCHAN = 0 } } }
  local api, log = {}, { undo = 0 }
  local noop = function() end
  api.Undo_BeginBlock = function() log.undo = log.undo + 1 end
  api.Undo_EndBlock = function(name) log.undo_name = name end
  api.PreventUIRefresh, api.TrackList_AdjustWindows, api.UpdateArrange = noop, noop, noop
  api.GetMasterTrack = function() return master end
  api.GetTrackNumSends = function(tr, cat) assert(cat == 1); return #tr.sends end
  api.RemoveTrackSend = function(tr, cat, i) assert(cat == 1); table.remove(tr.sends, i + 1) end
  api.CreateTrackSend = function(tr, dest)
    assert(dest == nil); tr.sends[#tr.sends + 1] = { I_DSTCHAN = 0, I_SRCCHAN = 0, I_SENDMODE = 0 }
    return #tr.sends - 1
  end
  api.SetTrackSendInfo_Value = function(tr, cat, i, key, v) assert(cat == 1); tr.sends[i + 1][key] = v end
  api.GetTrackSendInfo_Value = function(tr, cat, i, key) assert(cat == 1); return tr.sends[i + 1][key] + 0.0 end
  api.SetMediaTrackInfo_Value = function(tr, key, v) tr[key] = v end
  return api, master, log
end

local api, master, log = host()
local list = tracks({ 0, 1024 + 2 })
list[1].track.sends = { { I_DSTCHAN = 0, I_SRCCHAN = 0 } }
rows = M.build_plan(list, { mode = 'sequential', start = 41, width = 'auto' }, 2)
local result = M.apply(api, rows, { replace = true, send_mode = 3, disable_main_send = true, clear_master = true })
assert(result.assigned == 2 and #result.errors == 0 and log.undo == 1)
local s1, s2 = list[1].track.sends, list[2].track.sends
assert(#s1 == 1 and s1[1].I_DSTCHAN == 1024 + 40 and s1[1].I_SRCCHAN == 1024 and s1[1].I_SENDMODE == 3)
assert(#s2 == 1 and s2[1].I_DSTCHAN == 41 and s2[1].I_SRCCHAN == 0)
assert(list[1].track.B_MAINSEND == 0 and #master.sends == 0)

-- Keep and add: existing outputs stay, identical outputs are not duplicated.
api, master = host()
list = tracks({ 0 })
list[1].track.sends = { { I_DSTCHAN = 1024 + 4, I_SRCCHAN = 1024 }, { I_DSTCHAN = 0, I_SRCCHAN = 0 } }
rows = M.build_plan(list, { mode = 'sequential', start = 5, width = 'mono' }, 2)
result = M.apply(api, rows, { replace = false, send_mode = 0 })
assert(result.assigned == 0 and result.kept == 1 and #list[1].track.sends == 2)
assert(list[1].track.B_MAINSEND == nil and #master.sends == 1)

-- A host that clamps destinations is reported instead of silently accepted.
api = host()
local set = api.SetTrackSendInfo_Value
api.SetTrackSendInfo_Value = function(tr, cat, i, key, v)
  if key == 'I_DSTCHAN' then v = 1024 end
  set(tr, cat, i, key, v)
end
list = tracks({ 0 })
rows = M.build_plan(list, { mode = 'sequential', start = 41, width = 'mono' }, 2)
result = M.apply(api, rows, { replace = true, send_mode = 0 })
assert(result.assigned == 0 and #result.errors == 1 and result.errors[1]:find('Out 41', 1, true))

print('Hardware output planning and apply tests passed')
