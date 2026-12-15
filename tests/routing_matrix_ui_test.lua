-- Run the full Routing Matrix UI loop against a fake ImGui and a mock REAPER host.
-- Every popup and menu is rendered; push/pop and begin/end pairs are checked; matrix
-- clicks and drags use real cell coordinates.
local frame, presses = 0, {}
local function press(at, kind, id, extra)
  presses[#presses + 1] = { at = at, kind = kind, id = id, extra = extra }
end
local function pressed(kind, id)
  for _, p in ipairs(presses) do
    if p.at == frame and p.kind == kind and p.id == id and not p.used then p.used = true; return true, p end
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
local open_popups, popup_requests, popup_stack = {}, {}, {}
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
  'TextDisabled', 'SameLine', 'Spacing', 'Separator', 'SeparatorText', 'AlignTextToFramePadding', 'Dummy',
  'SetCursorPosX', 'SetCursorPosY', 'SetCursorScreenPos', 'SetNextItemWidth', 'SetKeyboardFocusHere', 'SetNextItemAllowOverlap',
  'SetTooltip', 'SetScrollHereY', 'TableSetupScrollFreeze', 'TableHeadersRow', 'TableSetBgColor',
  'ListClipper_IncludeItemByIndex', 'DrawList_AddRectFilled', 'DrawList_AddRect', 'DrawList_AddLine', 'DrawList_AddText',
  'DrawList_AddCircleFilled', 'DrawList_AddTriangleFilled' }) do ImGui[n] = noop end
ImGui.CreateContext = function() return {} end
ImGui.CreateFont = function() return {} end
ImGui.CreateListClipper = function() return { step = 0 } end
ImGui.ValidatePtr = function(p) return p ~= nil end
ImGui.GetWindowDrawList = function() return {} end
ImGui.PushStyleVar = function() push('stylevar') end
ImGui.PopStyleVar = function(_, n) pop('stylevar', n) end
ImGui.PushStyleColor = function() push('color') end
ImGui.PopStyleColor = function(_, n) pop('color', n) end
ImGui.PushFont = function(_, _, size) assert(type(size) == 'number', 'PushFont needs a size'); push('font') end
ImGui.PopFont = function() pop('font') end
local id_stack, last_item = {}, nil
ImGui.PushID = function(_, id) assert(type(id) == 'string', 'PushID needs a string'); push('id'); id_stack[#id_stack + 1] = id end
ImGui.PopID = function() pop('id'); id_stack[#id_stack] = nil end
ImGui.BeginDisabled = function() push('disabled') end
ImGui.EndDisabled = function() pop('disabled') end
ImGui.Begin = function() push('window'); return true, not pressed('Close', 'window') end
ImGui.End = function() pop('window') end
ImGui.BeginChild = function() push('child'); return true end
ImGui.EndChild = function() pop('child') end
ImGui.BeginTooltip = function() push('tooltip'); return true end
ImGui.EndTooltip = function() pop('tooltip') end
ImGui.BeginCombo = function() push('combo'); return true end
ImGui.EndCombo = function() pop('combo') end
ImGui.BeginMenu = function() push('menu'); return true end
ImGui.EndMenu = function() pop('menu') end
-- like ImGui: the selected tab is remembered; if it is not submitted, the first tab is selected
local active_tab, bar_first, bar_hit = 'Assign', nil, false
ImGui.BeginTabBar = function() push('tabbar'); bar_first, bar_hit = nil, false; return true end
ImGui.EndTabBar = function()
  pop('tabbar')
  if not bar_hit and bar_first then active_tab = bar_first end
end
ImGui.BeginTabItem = function(_, label)
  bar_first = bar_first or label
  if pressed('Tab', label) then active_tab = label end
  if label ~= active_tab then return false end
  bar_hit = true
  push('tabitem'); return true
end
ImGui.EndTabItem = function() pop('tabitem') end
local sort_at = {}
ImGui.TableNeedSort = function() local s = sort_at[frame]; if s ~= nil then return true, s ~= false end return false, false end
ImGui.TableGetColumnSortSpecs = function() local s = sort_at[frame]; return true, s.col, s.user_id, ImGui.SortDirection_Ascending end
ImGui.OpenPopup = function(_, id) popup_requests[id] = true end
local function begin_popup(id)
  if popup_requests[id] then open_popups[id], popup_requests[id] = true, nil end
  if not open_popups[id] then return false end
  push('popup'); popup_stack[#popup_stack + 1] = id
  return true
end
ImGui.BeginPopup = function(_, id) return begin_popup(id) end
ImGui.EndPopup = function() pop('popup'); popup_stack[#popup_stack] = nil end
ImGui.CloseCurrentPopup = function() open_popups[popup_stack[#popup_stack]] = nil end
ImGui.IsPopupOpen = function() return next(open_popups) ~= nil end
-- tables with real cell coordinates from the column widths (+2 px cell padding), rows 22 px
local tables, matrix_widths = {}, {}
ImGui.BeginTable = function(_, id)
  push('table')
  tables[#tables + 1] = { id = id, row = -1, col = 0, widths = {} }
  if id == 'matrix' then matrix_widths = tables[#tables].widths end
  return true
end
ImGui.EndTable = function() pop('table'); tables[#tables] = nil end
ImGui.TableSetupColumn = function(_, _, _, w) local t = tables[#tables]; t.widths[#t.widths + 1] = w or 0 end
ImGui.TableNextRow = function() local t = tables[#tables]; t.row, t.col = t.row + 1, 0 end
ImGui.TableSetColumnIndex = function(_, c) tables[#tables].col = c; return true end
local function column_x(widths, col)
  local x = 10
  for i = 1, col do x = x + (widths[i] or 0) + 2 end
  return x
end
ImGui.GetCursorScreenPos = function()
  local t = tables[#tables]
  if t and t.id == 'matrix' then return column_x(t.widths, t.col), 10 + t.row * 22 end
  return 10, 10
end
-- base: frozen columns before channel 1 (1 = name; 2 = name + send for outputs)
local function cell(row, ch, base) return column_x(matrix_widths, ch + base) + 5, 10 + row * 22 + 5 end
ImGui.ListClipper_Begin = function(c, n) c.n, c.step = n, 0 end
ImGui.ListClipper_Step = function(c) c.step = c.step + 1; return c.step == 1 end
ImGui.ListClipper_GetDisplayRange = function(c) return 0, c.n end
ImGui.ListClipper_End = noop
ImGui.CalcTextSize = function(_, s) return #s * 7, 14 end
ImGui.GetCursorPosX = function() return 10 end
ImGui.GetCursorPosY = function() return 10 end
ImGui.GetContentRegionAvail = function() return 900, 500 end
ImGui.GetWindowPos = function() return 0, 0 end
ImGui.GetItemRectMin = function() return 10, 10 end
ImGui.GetItemRectMax = function() return 100, 30 end
ImGui.GetWindowSize = function() return 1100, 720 end
ImGui.GetWindowWidth = function() return 1100 end
ImGui.GetScrollY = function() return 0 end
ImGui.SetScrollY = noop
ImGui.GetTextLineHeight = function() return 14 end
ImGui.GetFrameHeight = function() return 22 end
ImGui.GetFrameHeightWithSpacing = function() return 28 end
local mods_at = {}
ImGui.GetKeyMods = function() return mods_at[frame] or 0 end
local mouse = { x = -100, y = -100 }
local clicks, releases, down, rclicks, rdown = {}, {}, {}, {}, {}
ImGui.GetMousePos = function() return mouse.x, mouse.y end
ImGui.IsMouseClicked = function(_, b)
  if b == ImGui.MouseButton_Right then return rclicks[frame] or false end
  return b == ImGui.MouseButton_Left and clicks[frame] or false
end
ImGui.IsMouseReleased = function(_, b) return b == ImGui.MouseButton_Left and releases[frame] or false end
ImGui.IsMouseDown = function(_, b)
  if b == ImGui.MouseButton_Right then return rdown[frame] or false end
  return b == ImGui.MouseButton_Left and down[frame] or false
end
ImGui.IsWindowHovered = function() return true end
local hover_items = {}
ImGui.IsItemHovered = function(_, flags)
  if flags == ImGui.HoveredFlags_AllowWhenBlockedByActiveItem then return hover_items[frame] == last_item end
  return true
end
ImGui.IsItemClicked = function(_, b)
  if b == ImGui.MouseButton_Right then return (pressed('RClick', last_item)) end
  return (pressed('ItemClick', last_item))
end
ImGui.IsItemActive = function() return false end
ImGui.IsItemDeactivatedAfterEdit = function() return false end
ImGui.IsAnyItemActive = function() return false end
ImGui.IsWindowFocused = function() return true end
ImGui.IsKeyPressed = function(_, key) return (pressed('Key', key)) end
ImGui.Button = function(_, label) return (pressed('Button', label)) end
ImGui.SmallButton = function(_, label) return (pressed('Button', label)) end
ImGui.InvisibleButton = function(_, id)
  last_item = table.concat(id_stack, '/') .. '/' .. id
  return (pressed('Invisible', id)) or (pressed('Invisible', last_item))
end
ImGui.Selectable = function(_, label) return (pressed('Selectable', label)) end
ImGui.MenuItem = function(_, label) return (pressed('Menu', label)) end
ImGui.RadioButton = function(_, label) return (pressed('Radio', label)) end
ImGui.Checkbox = function(_, label, v) if pressed('Checkbox', label) then return true, not v end return false, v end
ImGui.InputText = function(_, _, buf) return false, buf end
ImGui.InputTextWithHint = function(_, id, _, buf)
  local hit, p = pressed('Type', id)
  if hit then return true, p.extra end
  return false, buf
end
ImGui.InputInt = function(_, _, v) return false, v end
ImGui.Combo = function(_, _, v) return false, v end
ImGui.SliderDouble = function(_, _, v) return false, v end

-- Mock REAPER ------------------------------------------------------------------------
local queue, undo_names, commands, extstate = {}, {}, {}, {}
local tracks, projext, change = {}, {}, 1
local function track(name, input, fd, outs)
  local t = { guid = '{' .. name .. '}', name = name, selected = false, items = 0, sends = outs or {},
              info = { I_RECINPUT = input, I_RECARM = 0, I_RECMON = 1, B_MAINSEND = 1, I_NCHAN = 2, I_FOLDERDEPTH = fd or 0 } }
  tracks[#tracks + 1] = t
  return t
end
track('DRUMS', -1, 1); track('Kick', -1); track('Snare', -1); track('OH', 1024 + 2, -1)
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
  GetExtState = function(s, k) return extstate[s .. k] or '' end,
  SetExtState = function(s, k, v) extstate[s .. k] = v end,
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
  RemoveTrackSend = function(t, _, i) table.remove(t.sends, i + 1); change = change + 1 end,
  CreateTrackSend = function(t) t.sends[#t.sends + 1] = { I_DSTCHAN = 0, I_SRCCHAN = 0, I_SENDMODE = 0, D_VOL = 1, B_MUTE = 0 }; return #t.sends - 1 end,
  ValidatePtr = function(p) return p == 'proj' end, ValidatePtr2 = function(_, t) return valid[t] == true end,
  Undo_BeginBlock2 = noop, Undo_EndBlock2 = function(_, name) undo_names[#undo_names + 1] = name end,
  Undo_CanUndo2 = function() return undo_names[#undo_names] end, Undo_CanRedo2 = function() return nil end,
  PreventUIRefresh = noop, TrackList_AdjustWindows = noop, UpdateArrange = noop,
  GetProjExtState = function(_, s, k) local v = projext[s .. k]; return v and 1 or 0, v or '' end,
  SetProjExtState = function(_, s, k, v) projext[s .. k] = v end,
  GetMIDIInputName = function() return true, 'Keyboard' end,
  Main_OnCommand = function(id) commands[#commands + 1] = id end,
}
local env = setmetatable({ reaper = api, require = function(name)
  assert(name == 'imgui'); return function(version) assert(version == '0.10'); return ImGui end
end }, { __index = _G })

-- Scenario ------------------------------------------------------------------------------
tracks[2].selected, tracks[3].selected = true, true            -- Kick and Snare
press(2, 'Invisible', '{Kick}/##in')                            -- input cell of a selected row: both tracks
press(3, 'Invisible', '##p0')                                   -- grid: sequential from In 1
press(4, 'ItemClick', '{Kick}/##arm')                           -- press Arm on a selected row ...
hover_items[5] = '{OH}/##arm'                                   -- ... and drag over OH
press(7, 'Button', 'Filter')
press(8, 'Checkbox', 'Has items')                               -- filter menu
press(9, 'Invisible', '##pill1')                                -- remove the pill again
press(10, 'Key', ImGui.Key_Escape)
press(11, 'Invisible', '{Kick}/##in')                           -- reopen for both tracks:
press(12, 'Tab', 'Shift')                                       -- Shift tab ...
press(13, 'Button', 'Shift')                                    -- ... by +3
press(14, 'Invisible', '{DRUMS}/##in')                          -- unselected row: single-track picker
press(15, 'Type', '##type', '41')
press(16, 'Invisible', 'MASTER/##o1')                           -- master output popup
press(17, 'Checkbox', 'Mute')
press(18, 'Key', ImGui.Key_Escape)
press(19, 'ItemClick', 'MASTER/##send')                         -- master send mode: post -> pre-FX
mods_at[21] = ImGui.Mod_Alt
press(21, 'Key', ImGui.Key_RightArrow)                          -- Alt+Right: inputs of Kick/Snare +1
press(22, 'Invisible', '{Snare}/##add')                         -- + on a selected row: add outputs to both
press(23, 'Invisible', '##p30')                                 -- grid: Out 31, 32
press(25, 'Invisible', '##viewmatrix')                          -- switch to the crossbar
-- matrix rows: 0 header, 1 master, 2 DRUMS, 3 Kick, 4 Snare
local gestures = {
  { at = 27, from = { 3, 6 }, base = 1 },                       -- Kick: click In 7
  { at = 31, from = { 1, 0 }, base = 2 },                       -- outputs: master click on Out 1 removes 1/2
  { at = 34, from = { 3, 10 }, to = { 4, 11 }, base = 2 },      -- diagonal: Kick Out 11, Snare Out 12 (replace main)
  { at = 38, from = { 4, 20 }, to = { 4, 21 }, base = 2 },      -- Snare: drag across two = stereo Out 21/22
  { at = 44, from = { 3, 10 }, to = { 4, 11 }, base = 2 },      -- drag starting on a patch removes Out 11 and Out 12
}
press(30, 'Invisible', '##sideout')
press(41, 'ItemClick', '{Snare}/##send')                        -- matrix Send column: selected rows -> pre-FX
-- right-drag lasso over Snare's stereo Out 21/22, then Delete
local lasso = { at = 47, from = { 4, 20 }, to = { 4, 21 } }
press(50, 'Key', ImGui.Key_Delete)
-- a diagonal that ends below the last row reaches the last track
gestures[#gestures + 1] = { at = 52, from = { 3, 30 }, to = { 40, 30 }, base = 2 }
press(56, 'Invisible', '##viewlist')
sort_at[57] = { col = 1, user_id = 2 }                          -- sort by input (list view) ...
sort_at[59] = false                                             -- ... and back to the tree
press(61, 'Button', 'Filter')
press(62, 'Checkbox', 'Post-fader outputs')                     -- send mode filter
press(63, 'Key', ImGui.Key_Escape)
press(64, 'RClick', '{Click}/##send')                           -- right-click Send: choose a mode
press(65, 'Menu', 'Pre-FX')
press(67, 'Close', 'window')
down[4], down[5], down[19], down[41] = true, true, true, true

local script = assert(loadfile('Tools/JG_Routing_Matrix.lua', 't', env))
script()
local guard = 0
while #queue > 0 do
  frame = frame + 1
  guard = guard + 1
  if guard >= 100 then error('loop did not finish') end
  if frame == close_all then open_popups = {} end
  if frame == lasso.at then mouse.x, mouse.y = cell(lasso.from[1], lasso.from[2], 2); rclicks[frame], rdown[frame] = true, true end
  if frame == lasso.at + 1 then mouse.x, mouse.y = cell(lasso.to[1], lasso.to[2], 2); rdown[frame] = true end
  for _, g in ipairs(gestures) do
    if frame == g.at then mouse.x, mouse.y = cell(g.from[1], g.from[2], g.base); clicks[frame], down[frame] = true, true end
    if frame == g.at + 1 then
      if g.to then mouse.x, mouse.y = cell(g.to[1], g.to[2], g.base) end
      down[frame] = true
    end
    if frame == g.at + 2 then releases[frame] = true end
  end
  local fn = table.remove(queue, 1)
  local ok, err = pcall(fn)
  if not ok then error('frame ' .. frame .. ': ' .. tostring(err), 0) end
  for name, depth in pairs(stacks) do assert(depth == 0, name .. ' unbalanced after frame ' .. frame) end
end
for _, p in ipairs(presses) do assert(p.used, 'scripted interaction not reached: ' .. p.kind .. ' ' .. tostring(p.id) .. ' at ' .. p.at) end

local function outs(t)
  local l = {}
  for _, s in ipairs(t.sends) do l[#l + 1] = string.format('%d/%d', s.I_DSTCHAN, s.I_SRCCHAN) end
  return table.concat(l, ' ')
end
assert(tracks[1].info.I_RECINPUT == 40, 'typed input 41 on DRUMS')
assert(tracks[2].info.I_RECINPUT == 6, 'matrix click set Kick to In 7, got ' .. tracks[2].info.I_RECINPUT)
assert(tracks[3].info.I_RECINPUT == 5, 'grid In 2, Shift +3, Alt+Right +1 gave Snare In 6, got ' .. tracks[3].info.I_RECINPUT)
assert(tracks[2].info.I_RECARM == 1 and tracks[3].info.I_RECARM == 1, 'arm click applies to the selected rows')
assert(tracks[4].info.I_RECARM == 1, 'arm drag painted OH')
assert(tracks[1].info.I_RECARM == 0 and tracks[5].info.I_RECARM == 0, 'rows not passed stay unarmed')
assert(#master.sends == 0, 'master Out 1/2 removed in the matrix: ' .. outs(master))
assert(outs(tracks[2]) == '1054/1024', 'Kick Out 31 from the diagonal past the last row: ' .. outs(tracks[2]))
assert(outs(tracks[3]) == '1055/1024', 'lasso removed Out 21/22, diagonal set Out 32: ' .. outs(tracks[3]))
assert(outs(tracks[6]) == '1058/1024', 'the diagonal reached Click, the last track: ' .. outs(tracks[6]))
local found = false
for _, n in ipairs(undo_names) do if n:find('assign outputs 31%-35 %(5 tracks%)') then found = true end end
assert(found, 'diagonal past the last row: ' .. table.concat(undo_names, ' | '))
assert(tracks[6].sends[1].I_SENDMODE == 1, 'Send right-click menu set Click to pre-FX')
assert(extstate['JG_Routing_Matrixview'] == 'list' and extstate['JG_Routing_Matrixside'] == 'out', 'view remembered')
for _, name in ipairs(undo_names) do assert(name:find('^Routing Matrix: '), name) end
assert(#undo_names == 17, 'one undo step per action, got ' .. #undo_names .. ': ' .. table.concat(undo_names, ' | '))
assert(#commands == 0)
print(string.format('Routing Matrix UI loop passed (%d frames, %d undo steps)', frame, #undo_names))
