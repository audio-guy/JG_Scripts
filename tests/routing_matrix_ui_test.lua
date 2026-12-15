-- Run the full Routing Matrix UI loop against a fake ImGui and a mock REAPER host.
-- Every popup, tooltip and modal is rendered; push/pop and begin/end pairs are checked.
local frame, presses = 0, {}
local function press(at, kind, id) presses[#presses + 1] = { at = at, kind = kind, id = id } end
local function pressed(kind, id)
  for _, p in ipairs(presses) do
    if p.at == frame and p.kind == kind and p.id == id and not p.used then p.used = true; return true end
  end
  return false
end

-- Fake ImGui -------------------------------------------------------------------------
local stacks = {}
local function push(name) stacks[name] = (stacks[name] or 0) + 1 end
local function pop(name, n)
  stacks[name] = (stacks[name] or 0) - (n or 1)
  assert(stacks[name] >= 0, 'unbalanced ' .. name .. ' at frame ' .. frame)
end
local open_popups, popup_requests = {}, {}
local constants, next_const = {}, 1
local ImGui = setmetatable({}, { __index = function(t, k)
  if k:match('^[A-Z][A-Za-z0-9]*_[A-Za-z0-9_]+$') then
    constants[k] = constants[k] or (1 << (next_const % 30)); next_const = next_const + 1
    rawset(t, k, constants[k]); return constants[k]
  end
  error('fake ImGui has no function ' .. k)
end })
local noop = function() end
for _, n in ipairs({ 'Attach', 'SetNextWindowSize', 'SetNextWindowSizeConstraints', 'SetNextWindowPos', 'Text', 'TextColored',
  'TextDisabled', 'TextWrapped', 'SameLine', 'Spacing', 'Separator', 'SeparatorText', 'AlignTextToFramePadding', 'Dummy',
  'SetCursorPosX', 'SetCursorPosY', 'SetCursorScreenPos', 'SetNextItemWidth', 'SetKeyboardFocusHere', 'SetNextItemAllowOverlap',
  'SetTooltip', 'SetScrollHereY', 'TableSetupScrollFreeze', 'TableSetupColumn', 'TableHeadersRow', 'TableNextRow',
  'TableSetColumnIndex', 'TableSetBgColor', 'ListClipper_IncludeItemByIndex',
  'DrawList_AddRectFilled', 'DrawList_AddRect', 'DrawList_AddLine', 'DrawList_AddText', 'DrawList_AddCircleFilled',
  'DrawList_AddTriangleFilled' }) do ImGui[n] = noop end
ImGui.CreateContext = function() return {} end
ImGui.CreateFont = function() return {} end
ImGui.CreateListClipper = function() return { step = 0 } end
ImGui.ValidatePtr = function(p) return p ~= nil end
ImGui.GetWindowDrawList = function() return {} end
ImGui.PushStyleVar = function() push('stylevar') end
ImGui.PopStyleVar = function(_, n) pop('stylevar', n) end
ImGui.PushStyleColor = function() push('color') end
ImGui.PopStyleColor = function(_, n) pop('color', n) end
ImGui.PushFont = function(_, font, size) assert(type(size) == 'number', 'PushFont needs a size'); push('font') end
ImGui.PopFont = function() pop('font') end
ImGui.PushID = function(_, id) assert(type(id) == 'string', 'PushID needs a string'); push('id') end
ImGui.PopID = function() pop('id') end
ImGui.BeginDisabled = function() push('disabled') end
ImGui.EndDisabled = function() pop('disabled') end
ImGui.Begin = function() push('window'); return true, not pressed('Close', 'window') end
ImGui.End = function() pop('window') end
ImGui.BeginChild = function() push('child'); return true end
ImGui.EndChild = function() pop('child') end
ImGui.BeginTable = function() push('table'); return true end
ImGui.EndTable = function() pop('table') end
ImGui.BeginTooltip = function() push('tooltip'); return true end
ImGui.EndTooltip = function() pop('tooltip') end
ImGui.BeginCombo = function() push('combo'); return true end
ImGui.EndCombo = function() pop('combo') end
ImGui.OpenPopup = function(_, id) popup_requests[id] = true end
local popup_stack = {}
local function begin_popup(id)
  if popup_requests[id] then open_popups[id], popup_requests[id] = true, nil end
  if not open_popups[id] then return false end
  push('popup'); popup_stack[#popup_stack + 1] = id
  return true
end
ImGui.BeginPopup = function(_, id) return begin_popup(id) end
ImGui.BeginPopupModal = function(_, id) return begin_popup(id), true end
ImGui.EndPopup = function() pop('popup'); popup_stack[#popup_stack] = nil end
ImGui.CloseCurrentPopup = function() open_popups[popup_stack[#popup_stack]] = nil end
ImGui.IsPopupOpen = function() return next(open_popups) ~= nil end
ImGui.ListClipper_Begin = function(c, n) c.n, c.step = n, 0 end
ImGui.ListClipper_Step = function(c) c.step = c.step + 1; return c.step == 1 end
ImGui.ListClipper_GetDisplayRange = function(c) return 0, c.n end
ImGui.ListClipper_End = noop
ImGui.CalcTextSize = function(_, s) return #s * 7, 14 end
ImGui.GetCursorScreenPos = function() return 10, 10 end
ImGui.GetCursorPosX = function() return 10 end
ImGui.GetCursorPosY = function() return 10 end
ImGui.GetContentRegionAvail = function() return 900, 500 end
ImGui.GetWindowPos = function() return 0, 0 end
ImGui.GetItemRectMin = function() return 10, 10 end
ImGui.GetItemRectMax = function() return 100, 30 end
ImGui.GetWindowSize = function() return 1100, 720 end
ImGui.GetWindowWidth = function() return 1100 end
ImGui.GetTextLineHeight = function() return 14 end
ImGui.GetFrameHeightWithSpacing = function() return 28 end
ImGui.GetFrameHeight = function() return 22 end
ImGui.GetKeyMods = function() return frame == 20 and ImGui.Mod_Ctrl or 0 end
ImGui.IsItemHovered = function() return true end
ImGui.IsItemActive = function() return false end
ImGui.IsItemDeactivatedAfterEdit = function() return pressed('Deactivate', 'slider') end
ImGui.IsAnyItemActive = function() return false end
ImGui.IsWindowFocused = function() return true end
ImGui.IsKeyPressed = function(_, key) return pressed('Key', key) end
ImGui.Button = function(_, label) return pressed('Button', label) end
ImGui.SmallButton = function(_, label) return pressed('Button', label) end
ImGui.InvisibleButton = function(_, id) return pressed('Invisible', id) end
ImGui.Selectable = function(_, label) return pressed('Selectable', label) end
ImGui.Checkbox = function(_, label, v) if pressed('Checkbox', label) then return true, not v end return false, v end
ImGui.InputText = function(_, _, buf) return false, buf end
ImGui.InputTextWithHint = function(_, id, _, buf)
  for _, p in ipairs(presses) do
    if p.at == frame and p.kind == 'Type' and p.id == id and not p.used then p.used = true; return true, p.text end
  end
  return false, buf
end
ImGui.InputInt = function(_, _, v) return false, v end
ImGui.Combo = function(_, _, v) return false, v end
ImGui.SliderDouble = function(_, _, v) return false, v end

-- Mock REAPER ------------------------------------------------------------------------
local queue, undo_names, commands = {}, {}, {}
local tracks, ext, change = {}, {}, 1
local function track(name, input, fd, outs)
  local t = { guid = '{' .. name .. '}', name = name, selected = false, items = 0, sends = outs or {},
              info = { I_RECINPUT = input, I_RECARM = 0, I_RECMON = 1, B_MAINSEND = 1, I_NCHAN = 2, I_FOLDERDEPTH = fd or 0 } }
  tracks[#tracks + 1] = t
  return t
end
track('DRUMS', -1, 1); track('Kick', 0); track('Snare', 1); track('OH', 1024 + 2, -1)
track('Synth', 4096 + 63 * 32); track('Click', -1, 0, { { I_DSTCHAN = 48, I_SRCCHAN = 0, I_SENDMODE = 0, D_VOL = 1, B_MUTE = 0 } })
local master = { guid = 'M', name = 'MASTER', selected = false, info = { I_NCHAN = 2 },
                 sends = { { I_DSTCHAN = 0, I_SRCCHAN = 0, I_SENDMODE = 0, D_VOL = 1, B_MUTE = 0 } } }
local valid = {}
for _, t in ipairs(tracks) do valid[t] = true end
local api = {
  ImGui_GetBuiltinPath = function() return '/nonexistent' end,
  ImGui_GetVersion = function() return '1.92.1', 19210, '0.10.0.5' end,
  ShowMessageBox = function(msg) error('unexpected message box: ' .. msg) end,
  set_action_options = noop, atexit = noop,
  defer = function(fn) queue[#queue + 1] = fn end,
  EnumProjects = function() return 'proj', '/tmp/x.rpp' end,
  GetProjectName = function() return 'Session.rpp' end,
  GetProjectStateChangeCount = function() return change end,
  time_precise = function() return frame * 0.03 end,
  GetNumAudioInputs = function() return 1 end, GetNumAudioOutputs = function() return 2 end,
  CountTracks = function() return #tracks end, GetTrack = function(_, i) return tracks[i + 1] end,
  GetTrackName = function(t) return true, t.name end, GetTrackGUID = function(t) return t.guid end,
  GetTrackColor = function() return 0 end, ColorFromNative = function() return 0, 0, 0 end,
  CountTrackMediaItems = function(t) return t.items end,
  IsTrackSelected = function(t) return t.selected end, SetTrackSelected = function(t, v) t.selected = v end,
  GetMediaTrackInfo_Value = function(t, k) return (t.info[k] or 0) + 0.0 end,
  SetMediaTrackInfo_Value = function(t, k, v) t.info[k] = v; change = change + 1 end,
  GetMasterTrack = function() return master end,
  GetTrackNumSends = function(t) return #t.sends end,
  GetTrackSendInfo_Value = function(t, _, i, k) return (t.sends[i + 1][k] or 0) + 0.0 end,
  SetTrackSendInfo_Value = function(t, _, i, k, v) t.sends[i + 1][k] = v; change = change + 1 end,
  RemoveTrackSend = function(t, _, i) table.remove(t.sends, i + 1) end,
  CreateTrackSend = function(t) t.sends[#t.sends + 1] = { I_DSTCHAN = 0, I_SRCCHAN = 0, I_SENDMODE = 0, D_VOL = 1, B_MUTE = 0 }; return #t.sends - 1 end,
  ValidatePtr = function(p) return p == 'proj' end, ValidatePtr2 = function(_, t) return valid[t] == true end,
  Undo_BeginBlock2 = noop, Undo_EndBlock2 = function(_, name) undo_names[#undo_names + 1] = name end,
  PreventUIRefresh = noop, TrackList_AdjustWindows = noop, UpdateArrange = noop,
  GetProjExtState = function(_, s, k) local v = ext[s .. k]; return v and 1 or 0, v or '' end,
  SetProjExtState = function(_, s, k, v) ext[s .. k] = v end,
  GetMIDIInputName = function() return true, 'Keyboard' end,
  Main_OnCommand = function(id) commands[#commands + 1] = id end,
  SelectProjectInstance = noop,
}
local env = setmetatable({ reaper = api, require = function(name)
  assert(name == 'imgui'); return function(version) assert(version == '0.10'); return ImGui end
end }, { __index = _G })

-- Scenario ------------------------------------------------------------------------------
tracks[2].selected, tracks[3].selected = true, true
ext['JG_Routing_Matrixblocks_out'] = '0\t31\tStagebox\n48\t49\tPhones'
for _, label in ipairs({ 'Number...', 'Shift...', 'Add output...', 'Send mode', 'Master send', 'Arm', 'Monitor', 'Setup' }) do
  press(2, 'Button', label)            -- every bulk action popup and the setup popup
end
press(3, 'Invisible', '##in')          -- input picker of the first track (DRUMS)
press(4, 'Type', '##type'); presses[#presses].text = '41'
press(5, 'Button', 'Stage')            -- number popup
press(6, 'Button', 'Output = Input')
press(7, 'Invisible', '##fc')          -- collisions filter on/off
press(8, 'Invisible', '##fc')
press(9, 'Invisible', '##o1')          -- output popup of the first output chip
press(10, 'Checkbox', 'Mute')
press(11, 'Invisible', '##out5')       -- strip channel filter Out 6 on/off
press(12, 'Invisible', '##out5')
press(13, 'Key', ImGui.Key_Escape)     -- closes the output popup
press(14, 'Button', 'Apply')
press(15, 'Invisible', '##mon')        -- stage monitoring on DRUMS ...
local conflict_frame = 16              -- ... REAPER changes it meanwhile
press(17, 'Button', '1 conflict')
press(18, 'Button', 'Keep mine')
press(19, 'Invisible', '##mainsend')
press(20, 'Key', ImGui.Key_Z)          -- Cmd+Z: undo the staged change, not REAPER's undo
press(21, 'Invisible', '##mainsend')
press(22, 'Close', 'window')           -- close with staged changes -> modal
press(24, 'Button', 'Discard and close')

local script = assert(loadfile('Tools/JG_Routing_Matrix.lua', 't', env))
script()
local guard = 0
while #queue > 0 do
  frame = frame + 1
  guard = guard + 1
  if guard >= 100 then
    for _, p in ipairs(presses) do if not p.used then print('unused', p.at, p.kind, tostring(p.id)) end end
    error('loop did not finish')
  end
  if frame == conflict_frame then tracks[1].info.I_RECMON = 0; change = change + 1 end
  if frame == 14 then open_popups = {} end -- a click outside closes the remaining popups
  local fn = table.remove(queue, 1)
  local ok, err = pcall(fn)
  if not ok then error('frame ' .. frame .. ': ' .. tostring(err), 0) end
  for name, depth in pairs(stacks) do assert(depth == 0, name .. ' unbalanced after frame ' .. frame) end
end
for _, p in ipairs(presses) do assert(p.used, 'scripted interaction not reached: ' .. p.kind .. ' ' .. tostring(p.id) .. ' at ' .. p.at) end
assert(tracks[1].info.I_RECINPUT == 40, 'typed input 41 applied to DRUMS')
assert(tracks[2].sends[1] and tracks[2].sends[1].I_DSTCHAN == 1024, 'Kick out = in (Out 1)')
assert(tracks[3].sends[1] and tracks[3].sends[1].I_DSTCHAN == 1024 + 1, 'Snare out = in (Out 2)')
assert(#undo_names == 1 and undo_names[1]:find('Routing Matrix'), 'one undo step')
assert(tracks[1].info.B_MAINSEND == 1, 'discarded change not written')
assert(tracks[1].info.I_RECMON == 0, 'conflicting staged value was discarded')
assert(#commands == 0, 'Cmd+Z undid the staged change instead of calling REAPER undo')
print(string.format('Routing Matrix UI loop passed (%d frames, all popups rendered)', frame))
