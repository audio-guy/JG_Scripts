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
for _, n in ipairs({ 'Attach', 'SetConfigVar', 'SetWindowFocus', 'SetNextFrameWantCaptureKeyboard', 'SetNextWindowSize', 'SetNextWindowSizeConstraints', 'SetNextWindowPos', 'Text', 'TextColored',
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
ImGui.BeginPopupModal = function(_, id) return begin_popup(id), true end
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
local item_rects = {}   -- screen rects of specific chips, for the list lasso
ImGui.GetItemRectMin = function() local r = item_rects[last_item]; if r then return r[1], r[2] end return -1000, -1000 end
ImGui.GetItemRectMax = function() local r = item_rects[last_item]; if r then return r[3], r[4] end return -990, -990 end
ImGui.GetWindowSize = function() return 1100, 720 end
ImGui.GetWindowWidth = function() return 1100 end
ImGui.GetScrollY = function() return 0 end
ImGui.SetScrollY = noop
ImGui.GetScrollX = function() return 0 end
ImGui.SetScrollX = noop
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
local unfocused = {}   -- frames where another REAPER window has the keyboard
ImGui.IsWindowFocused = function() return not unfocused[frame] end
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
  GetSetMediaTrackInfo_String = function(t, k, v, set)
    t.ext = t.ext or {}
    if set then t.ext[k] = v ~= '' and v or nil; change = change + 1; return true, v end
    return t.ext[k] ~= nil, t.ext[k] or ''
  end,
  GetMasterTrack = function() return master end,
  GetTrackNumSends = function(t, cat) return cat == 1 and #t.sends or 0 end,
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
-- list rows: DRUMS (folder), Kick, Snare, OH, Synth (MIDI), Click; Kick and Snare selected
-- matrix table rows: 0 header, 1 master, 2 DRUMS, 3 Kick, 4 Snare, 5 OH, 6 Synth, 7 Click
tracks[2].selected, tracks[3].selected = true, true
local checks, gestures, rgestures = {}, {}, {}
local function outs(t)
  local l = {}
  for _, x in ipairs(t.sends) do l[#l + 1] = string.format('%d/%d', x.I_DSTCHAN, x.I_SRCCHAN) end
  return table.concat(l, ' ')
end
local function expect(at, fn) checks[at] = fn end
local KICK, SNARE, OH, CLICK, DRUMS = tracks[2], tracks[3], tracks[4], tracks[6], tracks[1]

press(2, 'Invisible', '{Kick}/##in')                            -- input cell of a selected row: both tracks
press(3, 'Invisible', '##p0')                                   -- grid: sequential from In 1
expect(3, function() assert(KICK.info.I_RECINPUT == 0 and SNARE.info.I_RECINPUT == 1, 'grid In 1-2') end)
press(4, 'ItemClick', '{Kick}/##arm'); down[4], down[5] = true, true  -- press Arm on a selected row ...
hover_items[5] = '{OH}/##arm'                                   -- ... and drag over OH
expect(6, function() assert(KICK.info.I_RECARM == 1 and SNARE.info.I_RECARM == 1 and OH.info.I_RECARM == 1
  and DRUMS.info.I_RECARM == 0, 'arm click on the selection plus drag over OH') end)
press(7, 'Button', 'Filter')
press(8, 'Checkbox', 'Has items')
press(9, 'Invisible', '##pill1')
press(10, 'Key', ImGui.Key_Escape)
press(11, 'Invisible', '{Kick}/##in')
press(12, 'Checkbox', 'Outputs follow (main output on the same channels)')
press(13, 'Invisible', '##p4')                                  -- In 5-6, outputs follow
expect(13, function()
  assert(KICK.info.I_RECINPUT == 4 and outs(KICK) == '1028/1024', 'Kick In 5 + Out 5: ' .. outs(KICK))
  assert(SNARE.info.I_RECINPUT == 5 and outs(SNARE) == '1029/1024', 'Snare In 6 + Out 6: ' .. outs(SNARE))
end)
local close_all = 14
press(15, 'Invisible', '{DRUMS}/##in')                          -- unselected row: single-track picker
press(16, 'Type', '##type', '41')                               -- (outputs follow is remembered)
expect(16, function() assert(DRUMS.info.I_RECINPUT == 40 and outs(DRUMS) == '1064/1024', 'DRUMS In 41 + Out 41') end)
press(17, 'Invisible', 'MASTER/##o1')
press(18, 'Checkbox', 'Mute')
press(19, 'Key', ImGui.Key_Escape)
press(20, 'ItemClick', 'MASTER/##send'); down[20] = true        -- master send mode: post -> pre-FX
mods_at[23] = ImGui.Mod_Alt
press(23, 'Key', ImGui.Key_RightArrow)                          -- no cell selection: Kick/Snare inputs +1
expect(23, function() assert(KICK.info.I_RECINPUT == 5 and SNARE.info.I_RECINPUT == 6, 'Alt+Right on the tracks') end)
-- list lasso over the two input cells, then Alt+Right moves only those cells
item_rects['{Kick}/##in'] = { 100, 100, 150, 120 }
item_rects['{Snare}/##in'] = { 100, 130, 150, 150 }
item_rects['{Snare}/##o1'] = { 200, 130, 250, 150 }
rgestures[#rgestures + 1] = { at = 25, from = { 90, 95 }, to = { 160, 155 } }
mods_at[28] = ImGui.Mod_Alt
press(28, 'Key', ImGui.Key_RightArrow)
expect(28, function()
  assert(KICK.info.I_RECINPUT == 6 and SNARE.info.I_RECINPUT == 7, 'cell selection moved by one')
  assert(outs(KICK) == '1028/1024', 'outputs not selected stay: ' .. outs(KICK))
end)
press(29, 'Key', ImGui.Key_Escape)                              -- clear the cell selection
rgestures[#rgestures + 1] = { at = 30, from = { 190, 125 }, to = { 260, 160 } }  -- lasso Snare's output
press(33, 'Key', ImGui.Key_Delete)
expect(33, function() assert(outs(SNARE) == '' and SNARE.info.I_RECINPUT == 7, 'Delete removed the selected output only') end)
press(34, 'Invisible', '{Snare}/##add')                         -- + on a selected row: add to both
press(35, 'Invisible', '##p30')
expect(35, function()
  assert(outs(KICK) == '1028/1024 1054/1024' and outs(SNARE) == '1055/1024', 'added Out 31/32')
  assert(KICK.sends[2].I_SENDMODE == 0, 'new output inherits the track mode')
end)
press(37, 'Invisible', '##viewmatrix')
gestures[#gestures + 1] = { at = 39, from = { 3, 9 }, base = 1 }   -- Kick: click In 10
expect(42, function() assert(KICK.info.I_RECINPUT == 9, 'matrix click Kick In 10') end)
press(43, 'Invisible', '##sideout')
gestures[#gestures + 1] = { at = 45, from = { 1, 0 }, base = 2 }   -- master click on Out 1 removes 1/2
gestures[#gestures + 1] = { at = 48, from = { 4, 20 }, to = { 2, 20 }, base = 2 }  -- up from Snare over Kick to DRUMS
expect(51, function()
  assert(#master.sends == 0, 'master Out 1/2 removed')
  assert(outs(SNARE) == '1044/1024' and outs(KICK) == '1045/1024 1054/1024', 'diagonal Snare 21, Kick 22: '
    .. outs(SNARE) .. ' | ' .. outs(KICK))
  assert(outs(DRUMS) == '1064/1024', 'the folder track was skipped')
end)
rgestures[#rgestures + 1] = { at = 52, from = { 3, 21 }, to = { 4, 20 }, base = 2 }  -- matrix lasso: 2 patches
mods_at[56] = ImGui.Mod_Alt
press(56, 'Key', ImGui.Key_RightArrow)                          -- move the patch selection by one
gestures[#gestures + 1] = { at = 58, from = { 3, 22 }, to = { 3, 24 }, base = 2 }  -- drag a selected patch +2
expect(61, function()
  assert(outs(KICK) == '1048/1024 1054/1024' and outs(SNARE) == '1047/1024', 'selection moved by +3 in total: '
    .. outs(KICK) .. ' | ' .. outs(SNARE))
end)
press(62, 'Key', ImGui.Key_Escape)
press(63, 'Key', ImGui.Key_Delete)                              -- selected tracks without a lasso: confirm
press(64, 'Button', 'Remove')
expect(65, function() assert(outs(KICK) == '' and outs(SNARE) == '', 'confirmed removal of all outputs') end)
press(66, 'Invisible', '##viewlist')
sort_at[67] = { col = 1, user_id = 2 }
sort_at[69] = false
press(71, 'Button', 'Filter')
press(72, 'Checkbox', 'Post-fader outputs')
press(73, 'Key', ImGui.Key_Escape)
press(74, 'RClick', '{Click}/##send')
press(75, 'Menu', 'Pre-FX')
expect(75, function() assert(CLICK.sends[1].I_SENDMODE == 1, 'Send menu with filter set Click to pre-FX') end)
press(76, 'Invisible', '##pill11')                              -- remove the send mode filter
press(77, 'Invisible', '{Synth}/##send')                        -- Send "-" without outputs: add one
press(78, 'Invisible', '##p40')
expect(78, function() assert(outs(tracks[5]) == '1064/1024', 'Send click added Out 41 to Synth: ' .. outs(tracks[5])) end)
press(80, 'Invisible', '{DRUMS}/##in')                          -- single picker: None
press(81, 'Invisible', '##none')
expect(81, function() assert(DRUMS.info.I_RECINPUT == -1, 'None chip cleared DRUMS input') end)
press(82, 'Invisible', '{Kick}/##in')                           -- multi popup: pattern None + Apply
press(83, 'Invisible', '##patnone')
press(84, 'Button', 'Apply')
expect(84, function() assert(KICK.info.I_RECINPUT == -1 and SNARE.info.I_RECINPUT == -1, 'None for both selected') end)
press(85, 'RClick', '{Kick}/##arm')                             -- right-click Arm: record mode
press(86, 'Menu', 'Record disabled (input monitoring only)')
expect(86, function() assert(KICK.info.I_RECMODE == 2 and SNARE.info.I_RECMODE == 2 and OH.info.I_RECMODE == nil,
  'record mode for the selected tracks only') end)
-- list lasso over the MIDI input chip: it can't move, but Delete clears it
item_rects['{Synth}/##in'] = { 100, 300, 180, 320 }
rgestures[#rgestures + 1] = { at = 88, from = { 90, 290 }, to = { 190, 330 } }
mods_at[91] = ImGui.Mod_Alt
press(91, 'Key', ImGui.Key_RightArrow)
expect(91, function() assert(tracks[5].info.I_RECINPUT == 4096 + 63 * 32, 'MIDI input is not moved') end)
unfocused[92] = true                                             -- Backspace with the mouse over the window
press(92, 'Key', ImGui.Key_Backspace)
expect(92, function() assert(tracks[5].info.I_RECINPUT == -1 and outs(tracks[5]) == '1064/1024',
  'Backspace cleared the lassoed MIDI input only') end)
-- multichannel: drag sideways across 3 output cells (-> 4 channels), 6 input cells, Multi chip in the picker
press(95, 'Invisible', '##viewmatrix')
gestures[#gestures + 1] = { at = 97, from = { 7, 10 }, to = { 7, 12 }, base = 2 }  -- Click: Out 11-14
expect(100, function()
  assert(outs(CLICK) == '48/0 10/2048' and CLICK.info.I_NCHAN == 4, 'Click multichannel output: ' .. outs(CLICK)
    .. ' nchan ' .. tostring(CLICK.info.I_NCHAN))
end)
press(100, 'Invisible', '##sidein')
gestures[#gestures + 1] = { at = 102, from = { 6, 0 }, to = { 6, 5 }, base = 1 }   -- Synth: In 1-6
expect(105, function()
  assert(tracks[5].info.I_RECINPUT == 2048 and tracks[5].info.I_NCHAN == 6, 'Synth multichannel input In 1-6')
end)
press(105, 'Invisible', '##viewlist')
press(106, 'Invisible', '{DRUMS}/##in')
press(107, 'Invisible', '##multi')
press(108, 'Invisible', '##p2')
expect(108, function()
  assert(DRUMS.info.I_RECINPUT == 2048 + 2 and DRUMS.info.I_NCHAN == 4, 'picker Multi: DRUMS In 3-6')
end)
press(110, 'Invisible', '##viewmatrix')
SNARE.info.I_NCHAN = 16                                         -- a wide track: the input sets its width
gestures[#gestures + 1] = { at = 112, from = { 4, 0 }, to = { 4, 3 }, base = 1 }   -- Snare: In 1-4
expect(115, function()
  assert(SNARE.info.I_RECINPUT == 2048 and SNARE.info.I_NCHAN == 4, 'Snare In 1-4 on a 16-channel track: '
    .. tostring(SNARE.info.I_RECINPUT) .. ' nchan ' .. tostring(SNARE.info.I_NCHAN))
end)
gestures[#gestures + 1] = { at = 116, from = { 4, 3 }, to = { 4, 1 }, base = 1 }   -- drag its right end in: resize
expect(119, function() assert(SNARE.info.I_RECINPUT == 1024, 'Snare resized to In 1/2: ' .. tostring(SNARE.info.I_RECINPUT)) end)
-- locks: OH's input is skipped by a drag down, flagged when REAPER changes it, restored
local LOCK_IN = 'P_EXT:JG_Routing_Matrix_lock_in'
local oh_input
expect(120, function() for _, t in ipairs(tracks) do t.selected = false end end)
press(121, 'Invisible', '{OH}/##lockin')
expect(121, function()
  oh_input = OH.info.I_RECINPUT
  assert(OH.ext and OH.ext[LOCK_IN] == 'in:' .. math.floor(oh_input), 'OH input locked: ' .. tostring(OH.ext and OH.ext[LOCK_IN]))
end)
gestures[#gestures + 1] = { at = 123, from = { 3, 5 }, to = { 6, 5 }, base = 1 }   -- Kick ... Synth, diagonal
expect(126, function()
  assert(KICK.info.I_RECINPUT == 5 and SNARE.info.I_RECINPUT == 6 and tracks[5].info.I_RECINPUT == 7,
    'drag down skips the locked track: ' .. KICK.info.I_RECINPUT .. ' ' .. SNARE.info.I_RECINPUT .. ' ' .. tracks[5].info.I_RECINPUT)
  assert(OH.info.I_RECINPUT == oh_input, 'locked input unchanged')
  OH.info.I_RECINPUT = 9; change = change + 1                   -- changed in REAPER itself
end)
press(128, 'Button', 'Restore all')
expect(128, function() assert(OH.info.I_RECINPUT == oh_input, 'locked input restored') end)
press(129, 'Invisible', '{OH}/##lockin')
expect(129, function() assert(OH.ext[LOCK_IN] == nil, 'unlocked') end)
press(131, 'Close', 'window')

local script = assert(loadfile('Tools/JG_Routing_Matrix.lua', 't', env))
script()
local guard = 0
while #queue > 0 do
  frame = frame + 1
  guard = guard + 1
  if guard >= 160 then error('loop did not finish') end
  if frame == close_all then open_popups = {} end
  for _, g in ipairs(rgestures) do
    local function pos(pt) if g.base then return cell(pt[1], pt[2], g.base) end return pt[1], pt[2] end
    if frame == g.at then mouse.x, mouse.y = pos(g.from); rclicks[frame], rdown[frame] = true, true end
    if frame == g.at + 1 then mouse.x, mouse.y = pos(g.to); rdown[frame] = true end
  end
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
  if checks[frame] then
    local ok2, err2 = pcall(checks[frame])
    if not ok2 then error('check after frame ' .. frame .. ': ' .. tostring(err2) .. '\nundo: ' .. table.concat(undo_names, ' | '), 0) end
  end
end
for _, p in ipairs(presses) do assert(p.used, 'scripted interaction not reached: ' .. p.kind .. ' ' .. tostring(p.id) .. ' at ' .. p.at) end
assert(extstate['JG_Routing_Matrixview'] == 'matrix' and extstate['JG_Routing_Matrixside'] == 'in', 'view remembered')
for _, name in ipairs(undo_names) do assert(name:find('^Routing Matrix: '), name) end
assert(#undo_names == 31, 'one undo step per action, got ' .. #undo_names .. ': ' .. table.concat(undo_names, ' | '))
assert(#commands == 0)
print(string.format('Routing Matrix UI loop passed (%d frames, %d undo steps)', frame, #undo_names))
