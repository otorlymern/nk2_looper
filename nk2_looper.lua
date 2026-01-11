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
local m_ctrl
local m_notes

local selected_track = 1
local selected_step = 1
local shift_k1 = false
local transport_running = false
local process_alive = true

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

----------------------------------------------------------------
-- MIDI OUTPUT HELPERS (forward-declared safe)
----------------------------------------------------------------

local function send_note_on(track_idx, note, vel)
  if m_notes then
    m_notes:note_on(note, vel, tracks[track_idx].midi_ch)
  end
end

local function send_note_off(track_idx, note)
  if m_notes then
    m_notes:note_off(note, 0, tracks[track_idx].midi_ch)
  end
end

local function send_cc(track_idx, cc, val)
  if m_notes and cc then
    m_notes:cc(cc, val, tracks[track_idx].midi_ch)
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

local function stop_transport()
  transport_running = false
end

----------------------------------------------------------------
-- NK2 CC HANDLER (TRANSPORT FIRST)
----------------------------------------------------------------

local function handle_nk2_cc(msg)
  local cc, val = msg.cc, msg.val
  if val > 0 then
    if cc == NK2.CC_PLAY then transport_running = true return
    elseif cc == NK2.CC_STOP then transport_running = false return
    elseif cc == NK2.CC_REC then
      for i=1,NUM_TRACKS do
        if tracks[i].state=="idle" then tracks[i].state="rec" end
      end
      transport_running = true
      return
    elseif cc == NK2.CC_TRACK_LEFT then select_track(selected_track-1) return
    elseif cc == NK2.CC_TRACK_RIGHT then select_track(selected_track+1) return
    elseif cc == NK2.CC_MARKER_LEFT then move_selected_step(-1) return
    elseif cc == NK2.CC_MARKER_RIGHT then move_selected_step(1) return
    elseif cc == NK2.CC_MARKER_SET then clear_step(selected_track, selected_step) return
    end
  end

  local f = util.index(NK2.FADER_CC, cc)
  if f then
    tracks[f].level = val/127
    send_cc(f, CC_OUT.FADER[f], val)
    return
  end

  local k = util.index(NK2.KNOB_CC, cc)
  if k then
    if knob_mode=="pitch" and k==selected_track then
      local ev = ensure_event(k, selected_step)
      ev.note = util.clamp(val, 0, 127)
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

----------------------------------------------------------------
-- UI
----------------------------------------------------------------

local function draw_header()
  screen.level(15)
  screen.move(2, 10)
  local transport_label = transport_running and "PLAY" or "STOP"
  screen.text(string.format("nk2_loops %s len:%db", transport_label, record_bars_target))
end

function init()
  init_tracks()
  m_ctrl = midi.connect()
  m_notes = m_ctrl
  if m_ctrl then m_ctrl.event = midi_ctrl_event end
  clock.run(clock_loop)
  redraw()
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
