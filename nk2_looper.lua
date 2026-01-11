-- nk2_looper.lua
-- Intuitive 8-lane MIDI looper
-- mapped to Korg
-- NanoKontrol2.
-- Each lane follows one strip
-- (fader/knob/R/M/S) and transport
-- /marker buttons
-- drive global start/stop
-- and length nudging.
--
-- Changelog:
-- - Added reliable MIDI device routing with params and all-notes-off panic.
-- - Refined NK2 CC handling (latching vs momentary) and global record logic.
-- - Rebuilt UI to fit screen with selected-step and current-step note display.
--
-- Operator quick guide
-- (step/pitch editing):
-- - E1: select track.
--   E2: move step cursor (wrap).
--   E3: edit pitch at cursor.
-- - Hold K1 + E3:
--   change selected track
--   MIDI channel
--   instead of pitch.
-- - Marker buttons:
--   when selected track is
--   rec/ovr, they change
--   length/reset (old behavior).
--   Otherwise: left/right
--   move step cursor,
--   set clears the
--   step (all events).
-- - R still cycles
--   idle->rec->play->ovr->play,
--   but idle tracks with
--   content jump idle->play.
-- - Params: "knob mode"
--   CC (default) or PITCH;
--   in PITCH mode the selected
--   track's knob writes
--   pitch to the step cursor.

local m_ctrl
local m_notes

local selected_track = 1
local selected_step = 1
local shift_k1 = false
local transport_running = false
local process_alive = true
local ui_dirty = true

local NUM_TRACKS    = 8
local BAR_CHOICES   = {1, 2, 4, 8, 16}
local BAR_LABELS    = {"1", "2", "4", "8", "16"}
local STEPS_PER_BAR = 16
local STEP_FRACTION = 4 / STEPS_PER_BAR
local DEFAULT_BARS  = 4
local DEFAULT_NOTE_LEN_STEPS = 4
local DEFAULT_NOTE  = 60
local DEFAULT_VEL   = 100

local record_bars_target = DEFAULT_BARS
local knob_mode = "cc"

local last_cc_val = {}
local active_notes = {}
local function index_of(tbl, val)
  if not tbl then return nil end
  for i, v in ipairs(tbl) do
    if v == val then return i end
  end
  return nil
end

----------------------------------------------------------------
-- NK2 MAPPING (CC BASED)
----------------------------------------------------------------

local NK2 = {
  FADER_CC = {0,1,2,3,4,5,6,7},
  KNOB_CC  = {16,17,18,19,20,21,22,23},
  SOLO_CC  = {32,33,34,35,36,37,38,39},
  MUTE_CC  = {48,49,50,51,52,53,54,55},
  REC_CC   = {64,65,66,67,68,69,70,71},

  CC_PLAY        = 41,
  CC_STOP        = 42,
  CC_REWIND      = 43,
  CC_FF          = 44,
  CC_REC         = 45,
  CC_CYCLE       = 46,

  CC_TRACK_LEFT  = 58,
  CC_TRACK_RIGHT = 59,

  CC_MARKER_SET  = 60,
  CC_MARKER_LEFT = 61,
  CC_MARKER_RIGHT= 62,
}

local CC_OUT = {
  FADER = {7,7,7,7,7,7,7,7},
  KNOB  = {74,74,74,74,74,74,74,74},
}

----------------------------------------------------------------
-- TRACK DATA
----------------------------------------------------------------

local tracks = {}

local function reset_track_events(t)
  t.events = {}
  for s = 1, t.steps do t.events[s] = {} end
end

local function init_tracks()
  tracks = {}
  active_notes = {}
  for i = 1, NUM_TRACKS do
    tracks[i] = {
      midi_ch = i,
      bars    = DEFAULT_BARS,
      steps   = DEFAULT_BARS * STEPS_PER_BAR,
      pos     = 1,
      state   = "idle",
      muted   = false,
      level   = 1.0,
      knob    = 0.0,
      events  = {},
      flash   = 0,
      rec_cleared_step = nil,
    }
    reset_track_events(tracks[i])
    active_notes[i] = {}
  end
end

local function wrap_step(step, steps)
  if step < 1 then return steps end
  if step > steps then return 1 end
  return step
end

local function clamp_selected_step()
  local t = tracks[selected_track]
  if t then
    selected_step = util.clamp(selected_step, 1, t.steps)
  end
end

local function select_track(idx)
  selected_track = util.clamp(idx, 1, NUM_TRACKS)
  clamp_selected_step()
end

local function track_has_any_content(t)
  if not t or not t.events then return false end
  for _, evs in ipairs(t.events) do
    if #evs > 0 then return true end
  end
  return false
end

local function set_track_bars(t, bars)
  if not t then return end
  local new_steps = bars * STEPS_PER_BAR
  if new_steps == t.steps then
    t.bars = bars
    return
  end
  if new_steps < t.steps then
    for s = new_steps + 1, t.steps do
      t.events[s] = nil
    end
  else
    for s = t.steps + 1, new_steps do
      t.events[s] = {}
    end
  end
  t.bars = bars
  t.steps = new_steps
  t.pos = util.clamp(t.pos, 1, t.steps)
  t.rec_cleared_step = nil
end

local function nudge_record_bars(d)
  local idx = index_of(BAR_CHOICES, record_bars_target) or 1
  idx = util.clamp(idx + d, 1, #BAR_CHOICES)
  record_bars_target = BAR_CHOICES[idx]
  params:set("record_bars", idx)
end

local function nudge_track_bars(track_idx, d)
  local t = tracks[track_idx]
  if not t then return end
  local idx = index_of(BAR_CHOICES, t.bars) or 1
  idx = util.clamp(idx + d, 1, #BAR_CHOICES)
  set_track_bars(t, BAR_CHOICES[idx])
  clamp_selected_step()
end

----------------------------------------------------------------
-- MIDI OUTPUT HELPERS
----------------------------------------------------------------

local function send_note_on(track_idx, note, vel)
  if m_notes and tracks[track_idx] then
    m_notes:note_on(note, vel, tracks[track_idx].midi_ch)
  end
end

local function send_note_off(track_idx, note)
  if m_notes and tracks[track_idx] then
    m_notes:note_off(note, 0, tracks[track_idx].midi_ch)
  end
end

local function send_cc(track_idx, cc, val)
  if m_notes and cc and tracks[track_idx] then
    m_notes:cc(cc, val, tracks[track_idx].midi_ch)
  end
end

local function send_all_notes_off()
  if not m_notes then return end
  local used = {}
  for i = 1, NUM_TRACKS do
    used[tracks[i].midi_ch] = true
  end
  for ch, _ in pairs(used) do
    m_notes:cc(123, 0, ch)
    m_notes:cc(120, 0, ch)
  end
end

----------------------------------------------------------------
-- STEP EDITING
----------------------------------------------------------------

local function ensure_event(track_idx, step)
  local evs = tracks[track_idx].events[step]
  if #evs == 0 then
    evs[1] = {note = DEFAULT_NOTE, vel = DEFAULT_VEL, len_steps = DEFAULT_NOTE_LEN_STEPS}
  end
  return evs[1]
end

local function track_step_has_content(t, step)
  if not t or not t.events or not t.events[step] then return false end
  return #t.events[step] > 0
end

local function clear_step(track_idx, step)
  local evs = tracks[track_idx].events[step]
  for _, ev in ipairs(evs) do
    send_note_off(track_idx, ev.note)
  end
  tracks[track_idx].events[step] = {}
end

local function move_selected_step(d)
  local t = tracks[selected_track]
  if t then
    selected_step = wrap_step(selected_step + d, t.steps)
  end
end

----------------------------------------------------------------
-- RECORDING
----------------------------------------------------------------

local function record_note_on(track_idx, note, vel)
  local t = tracks[track_idx]
  if not t then return end
  if t.state == "rec" and t.rec_cleared_step ~= t.pos then
    clear_step(track_idx, t.pos)
    t.rec_cleared_step = t.pos
  end
  local evs = t.events[t.pos]
  evs[#evs + 1] = {note = note, vel = vel, len_steps = DEFAULT_NOTE_LEN_STEPS}
  active_notes[track_idx][note] = {step = t.pos, idx = #evs, beat = clock.get_beats()}
  t.flash = 2
end

local function record_note_off(track_idx, note)
  local t = tracks[track_idx]
  if not t then return end
  local an = active_notes[track_idx][note]
  if not an then return end
  local beats = clock.get_beats() - an.beat
  local steps = util.clamp(math.floor((beats / STEP_FRACTION) + 0.5), 1, t.steps)
  local evs = t.events[an.step]
  local ev = evs[an.idx]
  if ev then ev.len_steps = steps end
  active_notes[track_idx][note] = nil
end

----------------------------------------------------------------
-- SEQUENCER
----------------------------------------------------------------

local function play_events_for_track(i)
  local t = tracks[i]
  if t.muted then return end
  for _, ev in ipairs(t.events[t.pos]) do
    send_note_on(i, ev.note, ev.vel)
    clock.run(function()
      clock.sleep(ev.len_steps * STEP_FRACTION)
      send_note_off(i, ev.note)
    end)
  end
end

local function advance_tracks()
  if not transport_running then return end
  for i = 1, NUM_TRACKS do
    local t = tracks[i]
    if t.state ~= "idle" then
      if t.state ~= "rec" then play_events_for_track(i) end
      t.pos = wrap_step(t.pos + 1, t.steps)
      t.rec_cleared_step = nil
    end
  end
end

local function clock_loop()
  while process_alive do
    clock.sync(STEP_FRACTION)
    if transport_running then
      advance_tracks()
      ui_dirty = true
    end
    if ui_dirty then
      redraw()
      ui_dirty = false
    end
  end
end

----------------------------------------------------------------
-- TRANSPORT / STATE
----------------------------------------------------------------

local function reset_positions()
  for i = 1, NUM_TRACKS do
    tracks[i].pos = 1
    tracks[i].rec_cleared_step = nil
  end
end

local function start_transport(reset_pos)
  if reset_pos then reset_positions() end
  transport_running = true
  ui_dirty = true
end

local function stop_transport()
  transport_running = false
  reset_positions()
  send_all_notes_off()
  active_notes = {}
  for i = 1, NUM_TRACKS do active_notes[i] = {} end
  ui_dirty = true
end

local function cycle_track_state(track_idx)
  local t = tracks[track_idx]
  if not t then return end
  if t.state == "idle" then
    if track_has_any_content(t) then
      t.state = "play"
    else
      set_track_bars(t, record_bars_target)
      t.state = "rec"
    end
  elseif t.state == "rec" then
    t.state = "play"
  elseif t.state == "play" then
    t.state = "ovr"
  elseif t.state == "ovr" then
    t.state = "play"
  else
    t.state = "idle"
  end
  t.rec_cleared_step = nil
  ui_dirty = true
end

local function toggle_global_record()
  local any_rec = false
  for i = 1, NUM_TRACKS do
    if tracks[i].state == "rec" then
      any_rec = true
      break
    end
  end

  if any_rec then
    for i = 1, NUM_TRACKS do
      if tracks[i].state == "rec" then tracks[i].state = "play" end
      tracks[i].rec_cleared_step = nil
    end
  else
    for i = 1, NUM_TRACKS do
      local t = tracks[i]
      if t.state == "idle" and not track_has_any_content(t) then
        set_track_bars(t, record_bars_target)
        t.state = "rec"
        t.pos = 1
        t.rec_cleared_step = nil
      end
    end
    transport_running = true
  end
  ui_dirty = true
end

----------------------------------------------------------------
-- NK2 CC HANDLER
----------------------------------------------------------------

local function cc_edge(cc, val, latching)
  if latching then
    if last_cc_val[cc] == val then return false end
    last_cc_val[cc] = val
    return true
  end
  if val == 0 then return false end
  return true
end

local function handle_nk2_cc(msg)
  local cc, val = msg.cc, msg.val

  if cc == NK2.CC_PLAY then
    if cc_edge(cc, val, true) then start_transport(true) end
    return
  elseif cc == NK2.CC_STOP then
    if cc_edge(cc, val, true) then stop_transport() end
    return
  elseif cc == NK2.CC_REC then
    if cc_edge(cc, val, true) then toggle_global_record() end
    return
  elseif cc == NK2.CC_REWIND then
    if cc_edge(cc, val, true) then reset_positions(); ui_dirty = true end
    return
  elseif cc == NK2.CC_FF then
    if cc_edge(cc, val, true) then
      for i = 1, NUM_TRACKS do tracks[i].pos = tracks[i].steps end
      ui_dirty = true
    end
    return
  elseif cc == NK2.CC_CYCLE then
    if cc_edge(cc, val, true) then
      params:set("knob_mode", knob_mode == "cc" and 2 or 1)
    end
    return
  elseif cc == NK2.CC_TRACK_LEFT then
    if cc_edge(cc, val, false) then select_track(selected_track - 1); ui_dirty = true end
    return
  elseif cc == NK2.CC_TRACK_RIGHT then
    if cc_edge(cc, val, false) then select_track(selected_track + 1); ui_dirty = true end
    return
  elseif cc == NK2.CC_MARKER_LEFT then
    if not cc_edge(cc, val, false) then return end
    local t = tracks[selected_track]
    if t and (t.state == "rec" or t.state == "ovr") then
      nudge_track_bars(selected_track, -1)
    else
      move_selected_step(-1)
    end
    ui_dirty = true
    return
  elseif cc == NK2.CC_MARKER_RIGHT then
    if not cc_edge(cc, val, false) then return end
    local t = tracks[selected_track]
    if t and (t.state == "rec" or t.state == "ovr") then
      nudge_track_bars(selected_track, 1)
    else
      move_selected_step(1)
    end
    ui_dirty = true
    return
  elseif cc == NK2.CC_MARKER_SET then
    if not cc_edge(cc, val, false) then return end
    local t = tracks[selected_track]
    if t and (t.state == "rec" or t.state == "ovr") then
      set_track_bars(t, DEFAULT_BARS)
      clamp_selected_step()
    else
      clear_step(selected_track, selected_step)
    end
    ui_dirty = true
    return
  end

  local r = index_of(NK2.REC_CC, cc)
  if r then
    if cc_edge(cc, val, true) then cycle_track_state(r) end
    return
  end

  local m = index_of(NK2.MUTE_CC, cc)
  if m then
    if cc_edge(cc, val, true) then tracks[m].muted = (val > 0); ui_dirty = true end
    return
  end

  local s = index_of(NK2.SOLO_CC, cc)
  if s then
    if cc_edge(cc, val, true) then select_track(s); ui_dirty = true end
    return
  end

  local f = index_of(NK2.FADER_CC, cc)
  if f then
    tracks[f].level = val / 127
    send_cc(f, CC_OUT.FADER[f], val)
    ui_dirty = true
    return
  end

  local k = index_of(NK2.KNOB_CC, cc)
  if k then
    if knob_mode == "pitch" and k == selected_track then
      local ev = ensure_event(k, selected_step)
      ev.note = util.clamp(val, 0, 127)
      ui_dirty = true
    else
      send_cc(k, CC_OUT.KNOB[k], val)
    end
    return
  end
end

----------------------------------------------------------------
-- MIDI ROUTING
----------------------------------------------------------------

local function midi_ctrl_event(data)
  local msg = midi.to_msg(data)
  if msg.type == "cc" then handle_nk2_cc(msg) end
end

local function midi_notes_event(data)
  local msg = midi.to_msg(data)
  if msg.type == "note_on" and msg.vel > 0 then
    if not transport_running then return end
    for i = 1, NUM_TRACKS do
      local t = tracks[i]
      if t.midi_ch == msg.ch and (t.state == "rec" or t.state == "ovr") then
        local vel = util.clamp(math.floor(msg.vel * t.level + 0.5), 1, 127)
        record_note_on(i, msg.note, vel)
        ui_dirty = true
      end
    end
  elseif msg.type == "note_off" or (msg.type == "note_on" and msg.vel == 0) then
    if not transport_running then return end
    for i = 1, NUM_TRACKS do
      local t = tracks[i]
      if t.midi_ch == msg.ch and (t.state == "rec" or t.state == "ovr") then
        record_note_off(i, msg.note)
      end
    end
  end
end

----------------------------------------------------------------
-- PARAMS / MIDI CONNECTIONS
----------------------------------------------------------------

local function midi_device_names()
  local names = {}
  for i = 1, #midi.vports do names[i] = midi.vports[i].name end
  if #names == 0 then names = {"none"} end
  return names
end

local function connect_midi_ctrl(dev)
  if m_ctrl then m_ctrl.event = nil end
  if midi.vports and midi.vports[dev] then
    m_ctrl = midi.connect(dev)
    m_ctrl.event = midi_ctrl_event
  else
    m_ctrl = nil
  end
end

local function connect_midi_notes(dev)
  if m_notes then m_notes.event = nil end
  if midi.vports and midi.vports[dev] then
    m_notes = midi.connect(dev)
    m_notes.event = midi_notes_event
  else
    m_notes = nil
  end
end

function init_params()
  params:add_group("nk2_looper", 4)
  local devs = midi_device_names()
  params:add_option("nk2_midi_dev", "NK2 MIDI", devs, 1)
  params:set_action("nk2_midi_dev", function(idx) connect_midi_ctrl(idx) end)
  params:add_option("notes_midi_dev", "Notes MIDI", devs, 1)
  params:set_action("notes_midi_dev", function(idx) connect_midi_notes(idx) end)
  params:add_option("knob_mode", "Knob mode", {"cc", "pitch"}, knob_mode == "cc" and 1 or 2)
  params:set_action("knob_mode", function(idx)
    knob_mode = (idx == 1) and "cc" or "pitch"
    ui_dirty = true
  end)
  params:add_option("record_bars", "Record bars", BAR_LABELS, index_of(BAR_CHOICES, record_bars_target) or 1)
  params:set_action("record_bars", function(idx)
    record_bars_target = BAR_CHOICES[idx]
    ui_dirty = true
  end)
  params:bang()
end

----------------------------------------------------------------
-- UI
----------------------------------------------------------------

local function step_note_label(evs)
  local count = #evs
  if count == 0 then return "---" end
  if count == 1 then return string.format("%03d", util.clamp(evs[1].note, 0, 127)) end
  return string.format("+%02d", util.clamp(count, 0, 99))
end

local function build_step_row(t, window_start)
  local row = {}
  for i = 0, STEPS_PER_BAR - 1 do
    local step = window_start + i
    if step > t.steps then
      row[#row + 1] = " "
    else
      local has = #t.events[step] > 0
      local is_sel = step == selected_step
      local is_play = transport_running and t.state ~= "idle" and step == t.pos
      local ch
      if is_sel and is_play then ch = "*"
      elseif is_sel then ch = "S"
      elseif is_play then ch = ">"
      elseif has then ch = "o"
      else ch = "." end
      row[#row + 1] = ch
    end
  end
  return table.concat(row)
end

local function draw_header(t)
  screen.level(15)
  screen.move(2, 8)
  local transport_label = transport_running and "PLAY" or "STOP"
  screen.text(string.format("%s b:%d", transport_label, record_bars_target))
  screen.move(84, 8)
  screen.text(string.format("K:%s", knob_mode))

  screen.level(15)
  screen.move(2, 16)
  screen.text(string.format("T%d ch%02d st%03d", selected_track, t.midi_ch, selected_step))
  local sel_note = step_note_label(t.events[selected_step])
  local cur_note = step_note_label(t.events[t.pos])
  screen.move(78, 16)
  screen.text(string.format("s%s c%s", sel_note, cur_note))

  local window_start = math.floor((selected_step - 1) / STEPS_PER_BAR) * STEPS_PER_BAR + 1
  screen.level(10)
  screen.move(2, 24)
  screen.text(build_step_row(t, window_start))
end

local function draw_track_overview(i, x, y)
  local t = tracks[i]
  if i == selected_track then screen.level(15) else screen.level(5) end
  local state_char = "."
  if t.state == "rec" then state_char = "R"
  elseif t.state == "play" then state_char = "P"
  elseif t.state == "ovr" then state_char = "O"
  end
  local mute_char = t.muted and "M" or "."
  local line = string.format("%d%s%s%02d%02d%02d", i, state_char, mute_char, t.midi_ch, t.pos, t.bars)
  screen.move(x, y)
  screen.text(line)
end

function redraw()
  screen.clear()
  local t = tracks[selected_track]
  if t then
    draw_header(t)
  end

  local y = 32
  for row = 0, 3 do
    draw_track_overview(row + 1, 2, y)
    draw_track_overview(row + 5, 66, y)
    y = y + 6
  end

  for i = 1, NUM_TRACKS do
    local t_i = tracks[i]
    t_i.flash = math.max(0, (t_i.flash or 0) - 1)
  end

  screen.update()
end

----------------------------------------------------------------
-- Norns I/O
----------------------------------------------------------------

function init()
  init_tracks()
  init_params()
  connect_midi_ctrl(params:get("nk2_midi_dev"))
  connect_midi_notes(params:get("notes_midi_dev"))
  clock.run(clock_loop)
  ui_dirty = true
end

function enc(n, d)
  if n == 1 then
    select_track(selected_track + d)
  elseif n == 2 then
    move_selected_step(d)
  elseif n == 3 then
    local t = tracks[selected_track]
    if not t then return end
    if shift_k1 then
      t.midi_ch = util.clamp(t.midi_ch + d, 1, 16)
    else
      local ev = ensure_event(selected_track, selected_step)
      ev.note = util.clamp(ev.note + d, 0, 127)
    end
  end
  ui_dirty = true
end

function key(n, z)
  if n == 1 then
    shift_k1 = (z == 1)
  end
end

function cleanup()
  process_alive = false
  stop_transport()
  if m_ctrl then m_ctrl.event = nil end
  if m_notes then m_notes.event = nil end
end
