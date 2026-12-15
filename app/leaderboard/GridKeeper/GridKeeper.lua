-- GridKeeper Leaderboard: live race score (laps driven - penalty laps) for GridKeeper servers.
-- The server's plugin sends the data as private chat messages starting with "~GK1|"; they are
-- hidden from chat here. The message format is described in plugin.ps1 (Get-BoardMessages).

local sim = ac.getSim()

local now = 0                -- seconds since the script started
local board = nil            -- { phase, breaks, rows = { { id, laps, pen, brk, brkLeft, name } } }
local boardAt = 0
local incoming = nil         -- update being received
local penalties = {}         -- name -> last known penalty laps
local flash = {}             -- name -> time until which the penalty is highlighted
local record = nil           -- all-time best lap in your car on this track: { ms, name, car }
local recordFlash = 0
local asksLeft, nextAsk = 0, 0

-- The server only sends data to cars that ask for it.
local function askForData(tries)
  asksLeft, nextAsk = tries, now
end

local function finishUpdate(u)
  -- Keep the final result on screen until the next race starts.
  if u.phase == 'W' and board and board.phase == 'F' then return end
  for _, r in ipairs(u.rows) do
    local before = penalties[r.name]
    if u.phase == 'R' and before and r.pen > before then flash[r.name] = now + 6 end
    penalties[r.name] = r.pen
  end
  board, boardAt = u, now
end

local function readRows(text)
  for part in string.gmatch(text, '[^;]+') do
    local id, laps, pen, brk, name = string.match(part, '^(%-?%d+),(%d+),(%d+),(%w*),(.*)$')
    if id then
      incoming.rows[#incoming.rows + 1] = {
        id = tonumber(id), laps = tonumber(laps), pen = tonumber(pen),
        brk = string.sub(brk, 1, 1), brkLeft = tonumber(string.sub(brk, 2)) or 0, name = name
      }
    end
  end
end

local function onData(message)
  asksLeft = 0
  local ms, driver, car = string.match(message, '^~GK1|L|(%d+)|(.*)|(.*)$')
  if ms then
    ms = tonumber(ms)
    if record and record.car == car and ms ~= record.ms and ms > 0 then recordFlash = now + 10 end
    record = { ms = ms, name = driver, car = car }
    return
  end
  local seq, phase, count, breaks = string.match(message, '^~GK1|H|(%d+)|(%a)|(%d+)|(%d)')
  if seq then
    incoming = { seq = seq, phase = phase, count = tonumber(count), breaks = breaks == '1', rows = {} }
  else
    local rowSeq, first, rows = string.match(message, '^~GK1|R|(%d+)|(%d+)|(.*)$')
    if not rowSeq or not incoming or incoming.seq ~= rowSeq or tonumber(first) ~= #incoming.rows then return end
    readRows(rows)
  end
  if incoming and #incoming.rows >= incoming.count then
    finishUpdate(incoming)
    incoming = nil
  end
end

ac.onChatMessage(function (message, senderCarIndex)
  if senderCarIndex and senderCarIndex >= 0 then
    return message == '!board'          -- another player's app asking for data
  end
  if string.sub(message, 1, 5) == '~GK1|' then
    onData(message)
    return true
  end
  if string.find(message, 'Welcome to GridKeeper', 1, true) then askForData(3) end
  return false
end)

function script.update(dt)
  now = now + dt
  if asksLeft > 0 and now >= nextAsk then
    asksLeft, nextAsk = asksLeft - 1, now + 6
    ac.sendChatMessage('!board')
  end
end

-- ---------------------------------------------------------------- drawing

local REGULAR = 'Segoe UI:@System'
local BOLD = 'Segoe UI:@System;Weight=Bold'

local cPanel = rgbm(0.067, 0.094, 0.153, 0.93)
local cHeader = rgbm(0.035, 0.051, 0.09, 0.97)
local cMine = rgbm(1, 1, 1, 0.1)
local cLine = rgbm(1, 1, 1, 0.07)
local cText = rgbm(1, 1, 1, 1)
local cDim = rgbm(0.62, 0.67, 0.75, 1)
local cGone = rgbm(0.45, 0.49, 0.56, 1)
local cRed = rgbm(0.937, 0.267, 0.267, 1)
local cPen = rgbm(1, 0.48, 0.48, 1)
local cFlash = rgbm(0.937, 0.267, 0.267, 0.32)
local cRecord = rgbm(0.29, 0.87, 0.5, 0.22)
local cGreen = rgbm(0.29, 0.87, 0.5, 1)
local cAmber = rgbm(0.98, 0.75, 0.14, 1)

local ox, oy, k = 0, 0, 1     -- window origin and scale

local function rect(x1, y1, x2, y2, color, rounding)
  ui.drawRectFilled(vec2(ox + x1 * k, oy + y1 * k), vec2(ox + x2 * k, oy + y2 * k), color, (rounding or 0) * k)
end

local function text(str, size, x1, x2, y1, y2, align, color)
  ui.dwriteDrawTextClipped(str, size * k, vec2(ox + x1 * k, oy + y1 * k), vec2(ox + x2 * k, oy + y2 * k),
    align, ui.Alignment.Center, false, color)
end

local function clock(sec)
  sec = math.max(0, math.floor(sec))
  local h, m, s = math.floor(sec / 3600), math.floor(sec / 60) % 60, sec % 60
  if h > 0 then return string.format('%d:%02d:%02d', h, m, s) end
  return string.format('%d:%02d', m, s)
end

local function lapTime(ms)
  return string.format('%d:%02d.%03d', math.floor(ms / 60000), math.floor(ms / 1000) % 60, math.floor(ms % 1000))
end

local function breakLabel(r)
  if r.brk == 'b' then
    local left = r.brkLeft - (now - boardAt)
    if board.phase == 'F' then return '-', cDim end
    return clock(left), cAmber
  end
  if r.brk == 'd' then return 'done', cGreen end
  if r.brk == 'm' then return 'missed', cPen end
  return '-', cDim
end

local HEADER, COLUMNS, ROW, FOOTER = 38, 22, 30, 44
local L, C, R = ui.Alignment.Start, ui.Alignment.Center, ui.Alignment.End

local function drawHeader(w, title, right)
  rect(0, 0, w, HEADER, cHeader, 8)
  rect(12, 11, 16, HEADER - 11, cRed, 2)
  ui.pushDWriteFont(BOLD)
  text(title, 15, 25, w - 90, 0, HEADER, L, cText)
  text(right, 15, w - 100, w - 14, 0, HEADER, R, cText)
  ui.popDWriteFont()
end

local function drawNote(w, h, line1, line2)
  ui.pushDWriteFont(REGULAR)
  text(line1, 14, 14, w - 14, HEADER + 12, HEADER + 36, L, cText)
  text(line2, 12, 14, w - 14, HEADER + 34, HEADER + 54, L, cDim)
  ui.popDWriteFont()
end

-- All-time record for the car you are driving; the server knows which one that is.
local function drawRecord(w, bottom)
  local y = bottom - FOOTER
  rect(0, y, w, bottom, cHeader, 8)
  rect(0, y, w, y + 1, cLine)
  if recordFlash > now then rect(0, y, w, bottom, cRecord, 8) end
  ui.pushDWriteFont(REGULAR)
  text('ALL-TIME RECORD', 10, 14, 130, y + 5, y + 21, L, cDim)
  text(record.car, 12, 14, w - 130, y + 20, y + 39, L, cText)
  if record.ms > 0 then text(record.name, 11, w - 180, w - 14, y + 25, y + 41, R, cDim) end
  ui.popDWriteFont()
  ui.pushDWriteFont(BOLD)
  if record.ms > 0 then text(lapTime(record.ms), 16, w - 130, w - 14, y + 4, y + 25, R, cAmber)
  else text('no lap yet', 12, w - 130, w - 14, y + 4, y + 25, R, cDim) end
  ui.popDWriteFont()
end

local function drawRow(w, y, pos, r, mine)
  local justPenalized = board.phase == 'R' and (flash[r.name] or 0) > now
  if justPenalized then rect(0, y, w, y + ROW, cFlash)
  elseif mine then rect(0, y, w, y + ROW, cMine) end
  if mine then rect(0, y, 3, y + ROW, cRed) end
  rect(12, y + ROW - 1, w - 12, y + ROW, cLine)

  local finished = board.phase == 'F'
  local nameColor = r.id < 0 and not finished and cGone or cText
  local right = board.breaks and w - 222 or w - 166

  ui.pushDWriteFont(BOLD)
  text(tostring(pos), 14, 8, 34, y, y + ROW, C, pos == 1 and cAmber or cDim)
  text(tostring(r.laps - r.pen), 16, w - 58, w - 14, y, y + ROW, R, cText)
  if r.pen > 0 then text('-' .. r.pen, 14, w - 108, w - 62, y, y + ROW, R, cPen) end
  ui.popDWriteFont()

  ui.pushDWriteFont(mine and BOLD or REGULAR)
  text(r.name, 14, 40, right, y, y + ROW, L, nameColor)
  ui.popDWriteFont()

  ui.pushDWriteFont(REGULAR)
  text(tostring(r.laps), 14, w - 160, w - 112, y, y + ROW, R, cDim)
  if r.pen == 0 then text('0', 14, w - 108, w - 62, y, y + ROW, R, cGone) end
  if board.breaks then
    local label, color = breakLabel(r)
    text(label, 12, w - 218, w - 164, y, y + ROW, R, color)
  end
  ui.popDWriteFont()
end

local function drawBoard(w, h, myId)
  local finished = board.phase == 'F'
  local left = sim.sessionTimeLeft
  drawHeader(w, finished and 'FINAL RESULT' or 'RACE SCORE',
    not finished and left and left > 0 and clock(left / 1000) or '')
  local top = HEADER

  if finished and board.rows[1] then
    ui.pushDWriteFont(BOLD)
    text('WINNER', 11, 14, 80, top, top + 34, L, cAmber)
    text(board.rows[1].name, 18, 76, w - 14, top, top + 34, L, cText)
    ui.popDWriteFont()
    top = top + 34
  end

  ui.pushDWriteFont(REGULAR)
  text('DRIVER', 10, 40, 140, top, top + COLUMNS, L, cDim)
  if board.breaks then text('BREAK', 10, w - 218, w - 164, top, top + COLUMNS, R, cDim) end
  text('LAPS', 10, w - 160, w - 112, top, top + COLUMNS, R, cDim)
  text('PENALTY', 10, w - 114, w - 62, top, top + COLUMNS, R, cDim)
  text('SCORE', 10, w - 58, w - 14, top, top + COLUMNS, R, cDim)
  ui.popDWriteFont()
  top = top + COLUMNS

  -- Show as many rows as fit; if your own row is further down, it takes the last line.
  local fit = math.max(1, math.floor((h - top) / ROW))
  local mine = nil
  for i, r in ipairs(board.rows) do if r.id == myId then mine = i end end
  for line = 1, math.min(fit, #board.rows) do
    local i = line
    if line == fit and mine and mine > fit then i = mine end
    drawRow(w, top + (line - 1) * ROW, i, board.rows[i], i == mine)
  end
end

function windowMain(dt)
  local origin, space = ui.getCursor(), ui.availableSpace()
  ox, oy = origin.x, origin.y
  k = math.max(0.6, space.x / 400)
  local w, h = space.x / k, space.y / k

  -- The panel is only as tall as it needs to be.
  local rows = board and board.phase ~= 'W' and #board.rows or 0
  local foot = record and FOOTER or 0
  if rows > 0 then
    local need = HEADER + COLUMNS + rows * ROW + (board.phase == 'F' and 34 or 0) + 6 + foot
    local bottom = math.min(h, need)
    rect(0, 0, w, bottom, cPanel, 8)
    local me = ac.getCar(0)
    drawBoard(w, bottom - foot - 4, me and me.sessionID or -1)
    if record then drawRecord(w, bottom) end
    return
  end

  local bottom = math.min(h, record and 104 + foot or 138)
  rect(0, 0, w, bottom, cPanel, 8)
  if record then drawRecord(w, bottom) end
  drawHeader(w, 'GRIDKEEPER', '')
  if board then
    drawNote(w, h, 'Connected', 'The score appears when the race starts.')
  elseif not sim.isOnlineRace then
    drawNote(w, h, 'Not online', 'Join a GridKeeper server to see the race score.')
  else
    drawNote(w, h, 'Waiting for the server', 'Nothing after a few seconds? Press Connect.')
    ui.setCursor(vec2(ox + 14 * k, oy + (HEADER + 62) * k))
    if ui.button('Connect', vec2(90 * k, 26 * k)) then askForData(1) end
  end
end
