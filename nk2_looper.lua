-- nk2_loops.lua
-- Intuitive 8-lane MIDI looper
-- mapped to Korg
-- NanoKontrol2.
-- Each lane follows one strip
--(fader/knob/R/M/S) and transport
--/marker buttons
-- drive global start/stop
-- and length nudging.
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
--   idle→rec→play→ovr→play,
--   but idle tracks with
--   content jump idle→play.
-- - Params: "knob mode"
--   CC (default) or PITCH;
--   in PITCH mode the selected
--   track's knob writes
--   pitch to the step cursor.


local m_ctrl      -- MIDI device for NanoKontrol2
local m_notes     -- MIDI device for note input + outgoing synth

local selected_track = 1
local selected_step = 1
local shift_k1 = false
local transport_running = false
local process_alive = true

local NUM_TRACKS    = 8
local BAR_CHOICES   = {1, 2, 4, 8, 16}
local BAR_LABELS    = {"1", "2", "4", "8", "16"}
local MIN_BARS      = BAR_CHOICES[1]
local MAX_BARS      = BAR_CHOICES[#BAR_CHOICES]
local STEPS_PER_BAR = 16 -- 16th notes in 4/4
local STEP_FRACTION = 4 / STEPS_PER_BAR -- beats per step
local DEFAULT_BARS  = 4
local DEFAULT_NOTE_LEN_STEPS = 4 -- 1 beat
local DEFAULT_NOTE  = 60 -- middle C, musical and safe default
local DEFAULT_VEL   = 100

local record_bars_target = DEFAULT_BARS

local tracks = {}

----------------------------------------------------------------
-- NANO KONTROL 2 MAPPING (EDIT THESE FOR YOUR UNIT)
----------------------------------------------------------------
-- The defaults below match the stock NK2 CC layout; confirm with a MIDI monitor.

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

-- Optional outgoing CCs per lane (sent on the lane's MIDI channel).
-- nil disables sending; adjust per synth.
local CC_OUT = {
  FADER = {7,7,7,7,7,7,7,7}, -- volume-style CC
  KNOB  = {74,74,74,74,74,74,74,74}, -- filter-style CC
}

local knob_mode = "cc" -- "cc" or "pitch"

----------------------------------------------------------------
-- TRACK DATA MODEL
----------------------------------------------------------------
-- tracks[i] = {
--   midi_ch, bars, steps, pos, state ("idle"|"rec"|"play"|"ovr"),
--   muted, level, knob, events[step] = { {note, vel, len_steps}, ... },
--   flash (ui activity frames)
-- }

local function reset_track_events(t)
  t.events = {}
  for s = 1, t.steps do
    t.events[s] = {}
  end
end

local function get_selected_track()
  return tracks[selected_track]
end

local function wrap_step(step, steps)
  if steps < 1 then return 1 end
  if step < 1 then return steps end
  if step > steps then return 1 end
  return step
end

local function clamp_selected_step()
  local t = get_selected_track()
  if not t then return end
  selected_step = util.clamp(selected_step, 1, t.steps)
end

local function ensure_step_table(t, step)
  if not t.events[step] then t.events[step] = {} end
  return t.events[step]
end

local function ensure_event_at_step(track_idx, step)
  local t = tracks[track_idx]
  if not t then return nil end
  local evs = ensure_step_table(t, step)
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
  local t = tracks[track_idx]
  if not t then return end
  local evs = t.events[step]
  if evs then
    for _, ev in ipairs(evs) do
      send_note_off(track_idx, ev.note)
    end
  end
  t.events[step] = {}
end

local function move_selected_step(delta)
  local t = get_selected_track()
  if not t then return end
  selected_step = wrap_step(selected_step + delta, t.steps)
end

local function init_tracks()
  tracks = {}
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
    }
    reset_track_events(tracks[i])
  end
end

local function find_index(t, value)
  for i, v in ipairs(t) do
    if v == value then return i end
  end
  return nil
end

local function clamp_bars(bars)
  bars = math.floor(bars or DEFAULT_BARS)
  if bars < MIN_BARS then return MIN_BARS end
  if bars > MAX_BARS then return MAX_BARS end
  return bars
end

local function set_track_bars(track_idx, bars)
  local t = tracks[track_idx]
  if not t then return end
  bars = clamp_bars(bars)
  if t.bars == bars then return end

  t.bars  = bars
  local new_steps = bars * STEPS_PER_BAR

  if new_steps < t.steps then
    for s = new_steps + 1, t.steps do
      t.events[s] = nil
    end
  elseif new_steps > t.steps then
    for s = t.steps + 1, new_steps do
      t.events[s] = {}
    end
  end

  t.steps = new_steps
  if t.pos > t.steps then t.pos = 1 end
  if track_idx == selected_track then
    clamp_selected_step()
  end
end

local function track_has_content(t)
  for _, evs in pairs(t.events) do
    if #evs > 0 then return true end
  end
  return false
end

local function nudge_bars(current, delta)
  local idx = find_index(BAR_CHOICES, clamp_bars(current)) or 1
  idx = util.clamp(idx + delta, 1, #BAR_CHOICES)
  return BAR_CHOICES[idx]
end

----------------------------------------------------------------
-- MIDI OUTPUT HELPERS
----------------------------------------------------------------

local function send_note_on(track_idx, note, vel)
  local t = tracks[track_idx]
  if not t or not m_notes then return end
  m_notes:note_on(note, vel, t.midi_ch)
end

local function send_note_off(track_idx, note)
  local t = tracks[track_idx]
  if not t or not m_notes then return end
  m_notes:note_off(note, 0, t.midi_ch)
end

local function send_cc(track_idx, cc, val)
  if not m_notes or not cc then return end
  local t = tracks[track_idx]
  m_notes:cc(cc, val, t.midi_ch)
end

----------------------------------------------------------------
-- RECORDING NOTES INTO STEPS
----------------------------------------------------------------

local function record_note(track_idx, note, vel)
  local t = tracks[track_idx]
  if not t then return end
  if t.state ~= "rec" and t.state ~= "ovr" then return end

  local step = util.clamp(t.pos, 1, t.steps)
  table.insert(t.events[step], {
    note = note,
    vel  = math.floor(util.clamp(vel * t.level, 0, 127)),
    len_steps = DEFAULT_NOTE_LEN_STEPS
  })
end

----------------------------------------------------------------
-- SEQUENCER CLOCK
----------------------------------------------------------------

local function play_events_for_track(track_idx)
  local t = tracks[track_idx]
  if not t or t.muted then return end

  local evs = t.events[t.pos]
  if not evs or #evs == 0 then return end

  t.flash = 3 -- short UI flash window

  for _, ev in ipairs(evs) do
    send_note_on(track_idx, ev.note, ev.vel)
    clock.run(function()
      clock.sleep(math.max(0.01, ev.len_steps * STEP_FRACTION))
      send_note_off(track_idx, ev.note)
    end)
  end
end

local function advance_tracks()
  if not transport_running then return end

  for i = 1, NUM_TRACKS do
    local t = tracks[i]
    if t.state == "play" or t.state == "ovr" then
      play_events_for_track(i)
    elseif t.state == "rec" then
      -- keep step position moving during record, but don't play back yet
    end

    if t.state ~= "idle" then
      t.pos = t.pos + 1
      if t.pos > t.steps then t.pos = 1 end
    end
  end
end

local function clock_loop()
  while process_alive do
    clock.sync(STEP_FRACTION)
    advance_tracks()
    redraw()
  end
end

----------------------------------------------------------------
-- TRACK STATE CHANGES
----------------------------------------------------------------

local function reset_for_record(track_idx)
  local t = tracks[track_idx]
  if not t then return end
  set_track_bars(track_idx, record_bars_target)
  t.pos = 1
  reset_track_events(t)
  t.state = "rec"
  transport_running = true
end

local function toggle_record(track_idx)
  local t = tracks[track_idx]
  if not t then return end

  if t.state == "idle" then
    if track_has_content(t) then
      t.state = "play" -- allow jumping to play when editing without MIDI input
      transport_running = true
    else
      reset_for_record(track_idx)
    end
  elseif t.state == "rec" then
    t.state = "play"
    transport_running = true
  elseif t.state == "play" then
    t.state = "ovr"
  elseif t.state == "ovr" then
    t.state = "play"
  end
end

local function toggle_mute(track_idx)
  local t = tracks[track_idx]
  if not t then return end
  t.muted = not t.muted
end

local function select_track(track_idx)
  selected_track = util.clamp(track_idx, 1, NUM_TRACKS)
end

local function start_transport(reset_pos)
  if reset_pos then
    for i = 1, NUM_TRACKS do
      tracks[i].pos = 1
    end
  end
  transport_running = true
end

local function send_all_note_off()
  if not m_notes then return end
  for i = 1, NUM_TRACKS do
    for n = 0, 127 do
      m_notes:note_off(n, 0, tracks[i].midi_ch)
    end
  end
end

local function stop_transport()
  transport_running = false
  for i = 1, NUM_TRACKS do
    tracks[i].pos = 1
  end
  send_all_note_off()
end

local function handle_global_record()
  -- Arm all idle/empty lanes; stop global record if any are already recording.
  local any_recording = false
  for i = 1, NUM_TRACKS do
    if tracks[i].state == "rec" then
      any_recording = true
      break
    end
  end

  if any_recording then
    for i = 1, NUM_TRACKS do
      if tracks[i].state == "rec" then
        tracks[i].state = "play"
      end
    end
    transport_running = true
  else
    for i = 1, NUM_TRACKS do
      local t = tracks[i]
      if t.state == "idle" and not track_has_content(t) then
        reset_for_record(i)
      end
    end
    transport_running = true
  end
end

----------------------------------------------------------------
-- NANO KONTROL 2: CC HANDLING
----------------------------------------------------------------

local function handle_nk2_cc(msg)
  local cc = msg.cc
  local val = msg.val

  -- faders
  local f_idx = find_index(NK2.FADER_CC, cc)
  if f_idx then
    local t = tracks[f_idx]
    t.level = val / 127
    send_cc(f_idx, CC_OUT.FADER[f_idx], val)
    return
  end

  -- knobs
  local k_idx = find_index(NK2.KNOB_CC, cc)
  if k_idx then
    local t = tracks[k_idx]
    t.knob = val / 127
    if knob_mode == "pitch" and k_idx == selected_track then
      local ev = ensure_event_at_step(k_idx, selected_step)
      if ev then
        ev.note = util.clamp(val, 0, 127)
        t.flash = 3
      end
    else
      send_cc(k_idx, CC_OUT.KNOB[k_idx], val)
    end
    return
  end

  -- S buttons -> select
  local s_idx = find_index(NK2.SOLO_CC, cc)
  if s_idx and val > 0 then
    select_track(s_idx)
    return
  end

  -- M buttons -> mute
  local m_idx = find_index(NK2.MUTE_CC, cc)
  if m_idx and val > 0 then
    toggle_mute(m_idx)
    return
  end

  -- R buttons -> record/overdub
  local r_idx = find_index(NK2.REC_CC, cc)
  if r_idx and val > 0 then
    toggle_record(r_idx)
    return
  end
end

----------------------------------------------------------------
-- NANO KONTROL 2: TRANSPORT / MARKER (NOTE HANDLING)
----------------------------------------------------------------

local function adjust_selected_length(delta)
  local t = tracks[selected_track]
  set_track_bars(selected_track, nudge_bars(t.bars, delta))
end

local function recording_context_active()
  local t = get_selected_track()
  return t and (t.state == "rec" or t.state == "ovr")
end

local function handle_nk2_note(msg)
  if msg.type ~= "note_on" or msg.vel == 0 then return end

  local note = msg.note

  if note == NK2.NOTE_PLAY then
    start_transport(true)
  elseif note == NK2.NOTE_STOP then
    stop_transport()
  elseif note == NK2.NOTE_REC then
    handle_global_record()
  elseif note == NK2.NOTE_MARKER_LEFT then
    if recording_context_active() then
      adjust_selected_length(-1)
    else
      move_selected_step(-1)
    end
  elseif note == NK2.NOTE_MARKER_RIGHT then
    if recording_context_active() then
      adjust_selected_length(1)
    else
      move_selected_step(1)
    end
  elseif note == NK2.NOTE_MARKER_SET then
    if recording_context_active() then
      set_track_bars(selected_track, DEFAULT_BARS)
    else
      clear_step(selected_track, selected_step)
    end
  end
end

----------------------------------------------------------------
-- MIDI EVENT ROUTING
----------------------------------------------------------------

local function midi_ctrl_event(data)
  local msg = midi.to_msg(data)
  if msg.type == "cc" then
    handle_nk2_cc(msg)
  elseif msg.type == "note_on" or msg.type == "note_off" then
    handle_nk2_note(msg)
  end
end

local function record_targets_for_msg(msg)
  local targets = {}
  for i = 1, NUM_TRACKS do
    local t = tracks[i]
    if (t.state == "rec" or t.state == "ovr") and msg.ch == t.midi_ch then
      targets[#targets + 1] = i
    end
  end
  if #targets == 0 and (tracks[selected_track].state == "rec" or tracks[selected_track].state == "ovr") then
    targets[1] = selected_track
  end
  return targets
end

local function midi_notes_event(data)
  local msg = midi.to_msg(data)
  if msg.type == "note_on" and msg.vel > 0 then
    local targets = record_targets_for_msg(msg)
    for _, idx in ipairs(targets) do
      record_note(idx, msg.note, msg.vel)
    end
  elseif msg.type == "note_off" then
    -- Note-off is handled by the scheduled timers in play_events_for_track.
  end
end

----------------------------------------------------------------
-- Norns lifecycle
----------------------------------------------------------------

function init()
  init_tracks()

  local group_size = NUM_TRACKS + 5 -- two device params + record length + knob mode + per-track ch + bpm
  params:add_group("nk2_loops", group_size)

  params:add{
    type = "number",
    id = "nk2_midi_dev",
    name = "NK2 MIDI device",
    min = 1, max = 16, default = 1,
    action = function(val)
      if m_ctrl then m_ctrl.event = nil end
      m_ctrl = midi.connect(val)
      m_ctrl.event = midi_ctrl_event
    end
  }

  params:add{
    type = "number",
    id = "notes_midi_dev",
    name = "notes MIDI device",
    min = 1, max = 16, default = 2,
    action = function(val)
      if m_notes then m_notes.event = nil end
      m_notes = midi.connect(val)
      m_notes.event = midi_notes_event
    end
  }

  params:add{
    type = "option",
    id = "record_bars",
    name = "record length (bars)",
    options = BAR_LABELS,
    default = find_index(BAR_CHOICES, DEFAULT_BARS) or 1,
    action = function(idx)
      record_bars_target = BAR_CHOICES[idx]
    end
  }

  params:add{
    type = "option",
    id = "knob_mode",
    name = "knob mode",
    options = {"CC", "PITCH"},
    default = 1,
    action = function(idx)
      knob_mode = (idx == 2) and "pitch" or "cc"
    end
  }

  for i = 1, NUM_TRACKS do
    params:add{
      type = "number",
      id = "track_"..i.."_ch",
      name = "track "..i.." MIDI ch",
      min = 1, max = 16, default = i,
      action = function(val)
        tracks[i].midi_ch = val
      end
    }
  end

  params:add{
    type = "number",
    id = "bpm",
    name = "tempo (if internal)",
    min = 20, max = 300, default = 120,
    action = function(val)
      clock.internal.set_tempo(val)
    end
  }

  params:default()

  clock.run(clock_loop)
end

function key(n, z)
  if n == 1 then
    shift_k1 = (z == 1)
    return
  end

  if z == 1 then
    if n == 2 then
      toggle_record(selected_track)
    elseif n == 3 then
      toggle_mute(selected_track)
    end
  end
end

function enc(n, d)
  if n == 1 then
    select_track(selected_track + d)
  elseif n == 2 then
    move_selected_step(d > 0 and 1 or -1)
  elseif n == 3 then
    if shift_k1 then
      tracks[selected_track].midi_ch =
        util.clamp(tracks[selected_track].midi_ch + d, 1, 16)
    else
      local ev = ensure_event_at_step(selected_track, selected_step)
      if ev then
        -- TODO: support selecting/editing multiple events per step.
        ev.note = util.clamp(ev.note + d, 0, 127)
        tracks[selected_track].flash = 3
      end
    end
  end
end

----------------------------------------------------------------
-- UI
----------------------------------------------------------------

local function draw_header()
  screen.level(15)
  screen.move(2, 10)
  local transport_label = transport_running and "PLAY" or "STOP"
  screen.text(string.format("nk2_loops %s len:%db", transport_label, record_bars_target))
end

function redraw()
  screen.clear()
  draw_header()

  local y = 24
  for i = 1, NUM_TRACKS do
    local t = tracks[i]
    if i == selected_track then screen.level(15) else screen.level(5) end

    local state_char = "."
    if t.state == "rec" then state_char = "R"
    elseif t.state == "play" then state_char = "P"
    elseif t.state == "ovr" then state_char = "O"
    end

    local mute_char = t.muted and "M" or " "
    local flash_char = (t.flash or 0) > 0 and "*" or " "
    t.flash = math.max(0, (t.flash or 0) - 1)

    local sel_suffix = ""
    if i == selected_track then
      sel_suffix = string.format(" sel:%03d%s", selected_step,
        track_step_has_content(t, selected_step) and "+" or "-")
    end

    screen.move(4, y)
    screen.text(string.format(
      "%d [%s%s%s] ch:%02d bars:%02d step:%03d%s",
      i, state_char, mute_char, flash_char, t.midi_ch, t.bars, t.pos, sel_suffix
    ))
    y = y + 7
  end

  screen.update()
end

function cleanup()
  process_alive = false
  stop_transport()
  if m_ctrl then m_ctrl.event = nil end
  if m_notes then m_notes.event = nil end
end
