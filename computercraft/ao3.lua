-- ao3.lua - Archive of Our Own reader with text-to-speech
-- For ComputerCraft: Tweaked (All the Mods 10 / Minecraft 1.21.1)
--
--   * Search AO3, browse tags, open works by ID/link, keep bookmarks
--   * Read chapters on the computer screen or an attached monitor
--   * Read aloud through a Speaker:
--       server : real speech from tts_server.py (DFPWM audio over HTTP)
--       blips  : Animal-Crossing-style "talking" noises, no server needed
--
-- Run:  ao3

local VERSION = "1.0"
local DATA_FILE = "/.ao3_data"

local SORTS = {
  { "_score", "Best match" }, { "kudos_count", "Kudos" }, { "hits", "Hits" },
  { "revised_at", "Date updated" }, { "word_count", "Word count" },
}

local defaults = {
  base = "https://archiveofourown.org",
  tts_url = "http://127.0.0.1:8808",
  tts_token = "",
  voice = "server", -- server | blips | off
  speed = 1.0,      -- blip speed
  autonext = true,  -- keep reading into the next chapter
  sort = "_score",
  use_monitor = true,
  scale = 1,
}

local data = { settings = {}, bookmarks = {} }
local cfg = data.settings

---------------------------------------------------------------------------
-- Text helpers (pure functions, no ComputerCraft APIs)
---------------------------------------------------------------------------

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

local function trunc(s, n)
  if n < 1 then return "" end
  if #s > n then return s:sub(1, math.max(0, n - 1)) .. ">" end
  return s
end

local function urlenc(s)
  return (s:gsub("[^%w%-_%.~]", function(c) return string.format("%%%02X", c:byte()) end))
end

local function tagenc(s)
  s = s:gsub("/", "*s*"):gsub("&", "*a*"):gsub("%.", "*d*"):gsub("%?", "*q*"):gsub("#", "*h*")
  return urlenc(s)
end

-- The terminal only has a Latin-ish font, so fold unicode down to ASCII.
local FOLD = "AAAAAAACEEEEIIIIDNOOOOOxOUUUUYTsaaaaaaaceeeeiiiidnooooo/ouuuuyty"
local CP = {
  [0xA0] = " ", [0xAB] = '"', [0xBB] = '"', [0xB7] = "*",
  [0x2018] = "'", [0x2019] = "'", [0x201A] = ",", [0x201B] = "'",
  [0x201C] = '"', [0x201D] = '"', [0x201E] = '"',
  [0x2010] = "-", [0x2011] = "-", [0x2012] = "-", [0x2013] = "-", [0x2014] = "--", [0x2015] = "--",
  [0x2022] = "*", [0x2026] = "...", [0x2192] = "->", [0x2190] = "<-", [0x2764] = "<3",
  [0x2002] = " ", [0x2003] = " ", [0x2009] = " ", [0x202F] = " ",
}

local function cpAscii(cp)
  if not cp then return "" end
  if cp < 32 then return " " end
  if cp < 128 then return string.char(cp) end
  if CP[cp] then return CP[cp] end
  if cp >= 0xC0 and cp <= 0xFF then
    local i = cp - 0xC0 + 1
    return FOLD:sub(i, i)
  end
  return "" -- zero-width characters, emoji, scripts we can't draw
end

local UTF8_SEQ = "[" .. string.char(0xC2) .. "-" .. string.char(0xF4) .. "][" ..
    string.char(0x80) .. "-" .. string.char(0xBF) .. "]*"

local function utf8cp(s)
  local b1, b2, b3 = s:byte(1, 3)
  if b1 < 0xE0 then
    return (b1 - 0xC0) * 64 + ((b2 or 0x80) - 0x80)
  elseif b1 < 0xF0 then
    return (b1 - 0xE0) * 4096 + ((b2 or 0x80) - 0x80) * 64 + ((b3 or 0x80) - 0x80)
  end
  return 0x10000
end

local function foldUtf8(s)
  s = s:gsub(UTF8_SEQ, function(seq) return cpAscii(utf8cp(seq)) end)
  s = s:gsub("[\128-\255]", "")
  return s
end

local ENT = {
  amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " ",
  hellip = "...", mdash = "--", ndash = "-", lsquo = "'", rsquo = "'",
  ldquo = '"', rdquo = '"', bull = "*", middot = "*", copy = "(c)", reg = "(R)",
  trade = "(TM)", hearts = "<3", times = "x", deg = " degrees",
}

local function decodeEntities(s)
  s = s:gsub("&#[xX](%x+);", function(h) return cpAscii(tonumber(h, 16)) end)
  s = s:gsub("&#(%d+);", function(d) return cpAscii(tonumber(d)) end)
  s = s:gsub("&(%a+);", function(n) return ENT[n] or "" end)
  return s
end

local function htmlToText(html)
  if not html then return "" end
  local s = html:gsub("\r", ""):gsub("\n", " ")
  s = s:gsub("<[bB][rR]%s*/?>", "\n")
  s = s:gsub("</[pP]>", "\n\n")
  s = s:gsub("</[bB][lL][oO][cC][kK][qQ][uU][oO][tT][eE]>", "\n\n")
  s = s:gsub("</[dD][iI][vV]>", "\n")
  s = s:gsub("<[hH][rR]%s*/?>", "\n* * *\n")
  s = s:gsub("</[hH]%d>", "\n\n")
  s = s:gsub("<[lL][iI][^>]*>", "\n- ")
  s = s:gsub("<[^>]*>", "")
  s = decodeEntities(s)
  s = foldUtf8(s)
  s = s:gsub("[ \t]+", " ")
  s = s:gsub(" ?\n ?", "\n")
  s = s:gsub("\n\n\n+", "\n\n")
  return trim(s)
end

local function oneLine(html) return (htmlToText(html):gsub("%s*\n%s*", " ")) end

-- Word-wrap `text` into lines that remember which character offsets they cover.
local function wrap(text, width)
  width = math.max(4, width)
  local lines, pos, n = {}, 1, #text
  while true do
    local nl = text:find("\n", pos, true)
    local pEnd = (nl or (n + 1)) - 1
    if pEnd < pos then
      lines[#lines + 1] = { t = "", s = pos, e = pos }
    else
      local ls = pos
      while ls <= pEnd do
        local le, nextStart
        if pEnd - ls + 1 <= width then
          le, nextStart = pEnd, pEnd + 1
        else
          local sp
          for k = ls + width, ls + 1, -1 do
            if text:sub(k, k) == " " then sp = k; break end
          end
          if sp then
            le, nextStart = sp - 1, sp + 1
          else
            le = ls + width - 1
            nextStart = le + 1
          end
        end
        lines[#lines + 1] = { t = text:sub(ls, le), s = ls, e = le }
        ls = nextStart
        while ls <= pEnd and text:sub(ls, ls) == " " do ls = ls + 1 end
      end
    end
    if not nl then break end
    pos = nl + 1
  end
  return lines
end

-- Split text into sentence-ish chunks for the speech engine.
local function makeChunks(text, maxlen)
  local chunks, n, pos = {}, #text, 1
  local function add(s, e)
    local speak = text:sub(s, e):gsub("%s+", " ")
    speak = trim(speak)
    chunks[#chunks + 1] = { s = s, e = e, text = speak, skip = not speak:find("%w") }
  end
  while pos <= n do
    while pos <= n and text:sub(pos, pos):match("%s") do pos = pos + 1 end
    if pos > n then break end
    local limit = pos + maxlen - 1
    local cut
    if limit >= n then
      cut = n
    else
      local seg = text:sub(pos, limit + 1)
      local best
      for q in seg:gmatch("[%.%!%?][\"')%]]*[ \n]()") do best = q end
      for q in seg:gmatch("\n()") do if not best or q > best then best = q end end
      if not best then
        for q in seg:gmatch(" ()") do best = q end
      end
      cut = best and (pos + best - 2) or limit
      if cut < pos then cut = limit end
    end
    add(pos, cut)
    pos = cut + 1
  end
  return chunks
end

---------------------------------------------------------------------------
-- AO3 page parsing
---------------------------------------------------------------------------

local function unamp(s) return (s:gsub("&amp;", "&")) end

local function checkPage(html)
  local isAo3 = html:find('id="main"', 1, true)
  if not isAo3 and (html:find("Just a moment", 1, true) or html:find("cf_chl", 1, true)) then
    return "AO3 sent a Cloudflare challenge instead of the page. Wait a bit, or point Settings > AO3 address at a proxy."
  end
  if html:find("only available to registered users", 1, true) and not html:find('id="work">', 1, true) then
    return "This work is restricted to logged-in AO3 users, so it can't be read here."
  end
  if html:find("Retry later", 1, true) and not html:find('id="main"', 1, true) then
    return "AO3 says to retry later (rate limited). Wait a minute and try again."
  end
  return nil
end

local function parseWork(html)
  local p = {}
  p.title = oneLine(html:match('<h2 class="title heading">(.-)</h2>') or "Untitled")
  p.author = oneLine(html:match('<h3 class="byline heading">(.-)</h3>') or "Anonymous")
  local ch = html:match('<div class="chapter preface group"[^>]*>%s*<h3 class="title">(.-)</h3>')
  if ch then p.chapterTitle = oneLine(ch) end
  p.nextUrl = html:match('class="chapter next"[^>]*>%s*<a[^>]-href="([^"]+)"')
  p.prevUrl = html:match('class="chapter previous"[^>]*>%s*<a[^>]-href="([^"]+)"')
  if p.nextUrl then p.nextUrl = unamp(p.nextUrl) end
  if p.prevUrl then p.prevUrl = unamp(p.prevUrl) end
  p.chapters = oneLine(html:match('<dd class="chapters">(.-)</dd>') or "")

  local _, bodyStart = html:find('id="work">[^<]*</h3>')
  if not bodyStart then
    _, bodyStart = html:find('<div class="userstuff module" role="article">', 1, true)
  end
  if not bodyStart then
    return nil, "Couldn't find the story text on that page."
  end
  local bodyEnd = #html
  for _, marker in ipairs({ "<!--/chapter-->", '<div class="end notes module"', '<div id="feedback"',
    '<div id="comments_placeholder"', '<ul class="work navigation actions"' }) do
    local at = html:find(marker, bodyStart, true)
    if at and at < bodyEnd then bodyEnd = at end
  end
  local body = htmlToText(html:sub(bodyStart + 1, bodyEnd - 1))
  if body == "" then return nil, "That chapter has no readable text." end

  local intro = p.title .. ", by " .. p.author .. ".\n\n"
  if p.chapterTitle then intro = intro .. p.chapterTitle .. ".\n\n" end
  p.text = intro .. body
  return p
end

local function parseBlurbs(html)
  local works, starts = {}, {}
  for pos, id in html:gmatch('()<li id="work_(%d+)"') do starts[#starts + 1] = { pos = pos, id = id } end
  for i, st in ipairs(starts) do
    local blk = html:sub(st.pos, starts[i + 1] and (starts[i + 1].pos - 1) or #html)
    local w = { id = st.id }
    w.title = oneLine(blk:match('<h4 class="heading">%s*<a href="/works/%d+[^"]*">(.-)</a>') or "Untitled")
    w.author = oneLine(blk:match('rel="author"[^>]*>(.-)</a>') or "Anonymous")
    local fan = oneLine(blk:match('<h5 class="fandoms heading">(.-)</h5>') or "")
    w.fandom = fan:gsub("^Fandoms?:%s*", "")
    w.rating = oneLine(blk:match('<span class="rating[^"]*"[^>]*><span class="text">(.-)</span>') or "")
    w.words = oneLine(blk:match('<dd class="words">(.-)</dd>') or "?")
    w.chapters = oneLine(blk:match('<dd class="chapters">(.-)</dd>') or "?")
    w.kudos = oneLine(blk:match('<dd class="kudos">(.-)</dd>') or "0")
    w.summary = oneLine(blk:match('<blockquote class="userstuff summary">(.-)</blockquote>') or "")
    works[#works + 1] = w
  end
  local nextUrl = html:match('<li class="next"[^>]*>%s*<a[^>]-href="([^"]+)"')
  local prevUrl = html:match('<li class="previous"[^>]*>%s*<a[^>]-href="([^"]+)"')
  return works, nextUrl and unamp(nextUrl), prevUrl and unamp(prevUrl)
end

local function parseChapterList(html)
  local out = {}
  for href, label in html:gmatch('<li><a href="(/works/%d+/chapters/%d+)">(.-)</a>') do
    out[#out + 1] = { href = href, label = oneLine(label) }
  end
  return out
end

---------------------------------------------------------------------------
-- Everything below needs ComputerCraft
---------------------------------------------------------------------------

if _G.__AO3_TEST then
  return {
    htmlToText = htmlToText, wrap = wrap, makeChunks = makeChunks, parseWork = parseWork,
    parseBlurbs = parseBlurbs, parseChapterList = parseChapterList, checkPage = checkPage,
    tagenc = tagenc, urlenc = urlenc, foldUtf8 = foldUtf8,
    _init = function() return { cfg = cfg, data = data } end,
    _ui = function() return _G.__AO3_UI end,
  }
end

local function loadData()
  if fs.exists(DATA_FILE) then
    local f = fs.open(DATA_FILE, "r")
    local t = textutils.unserialize(f.readAll())
    f.close()
    if type(t) == "table" then data = t end
  end
  data.settings = data.settings or {}
  data.bookmarks = data.bookmarks or {}
  cfg = data.settings
  for k, v in pairs(defaults) do
    if cfg[k] == nil then cfg[k] = v end
  end
end

local function saveData()
  local f = fs.open(DATA_FILE, "w")
  f.write(textutils.serialize(data))
  f.close()
end

-- Display -----------------------------------------------------------------

local W, H = 51, 19
local function size() W, H = term.getSize() end

local function pal()
  local c = term.isColor()
  return {
    bg = colors.black, fg = colors.white,
    dim = c and colors.lightGray or colors.white,
    headBg = c and colors.red or colors.white, headFg = c and colors.white or colors.black,
    selBg = c and colors.gray or colors.white, selFg = c and colors.white or colors.black,
    hiBg = c and colors.gray or colors.black, accent = c and colors.yellow or colors.white,
  }
end

local function header(title, right)
  local p = pal()
  term.setBackgroundColor(p.headBg); term.setTextColor(p.headFg)
  term.setCursorPos(1, 1); term.clearLine()
  right = right or ""
  term.setCursorPos(2, 1); term.write(trunc(title, W - #right - 3))
  if right ~= "" then term.setCursorPos(W - #right, 1); term.write(right) end
  term.setBackgroundColor(p.bg); term.setTextColor(p.fg)
end

local function footer(text)
  local p = pal()
  term.setBackgroundColor(p.headBg); term.setTextColor(p.headFg)
  term.setCursorPos(1, H); term.clearLine()
  term.setCursorPos(2, H); term.write(trunc(text, W - 2))
  term.setBackgroundColor(p.bg); term.setTextColor(p.fg)
end

local function cls()
  local p = pal(); size()
  term.setBackgroundColor(p.bg); term.setTextColor(p.fg); term.clear()
end

local function status(msg)
  cls(); header("Archive of Our Own")
  local p = pal()
  term.setTextColor(p.dim)
  term.setCursorPos(2, 4); term.write(trunc(msg, W - 2))
end

local function message(title, msg)
  cls(); header(title)
  local p = pal()
  for i, ln in ipairs(wrap(msg, W - 2)) do
    if i + 2 >= H - 1 then break end
    term.setTextColor(p.fg); term.setCursorPos(2, i + 2); term.write(ln.t)
  end
  footer("Press any key")
  while true do
    local ev = os.pullEvent()
    if ev == "key" or ev == "mouse_click" or ev == "monitor_touch" then return end
  end
end

local function prompt(label, default)
  cls(); header(label)
  local p = pal()
  term.setTextColor(p.dim); term.setCursorPos(2, 3); term.write("Enter to confirm, leave empty to cancel")
  term.setTextColor(p.fg); term.setCursorPos(2, 5); term.write("> ")
  local s = read(nil, nil, nil, default)
  s = s and trim(s) or ""
  if s == "" then return nil end
  return s
end

-- Scrollable list. items = { { lines = {...} } }. Returns "select", idx | "key", char, idx | "back"
local function pickList(o)
  local items = o.items
  local sel, top = o.sel or 1, 1
  local rowsPer = o.rowsPer or 1
  while true do
    size()
    local p = pal()
    local perPage = math.max(1, math.floor((H - 2) / rowsPer))
    if #items > 0 then
      sel = math.max(1, math.min(#items, sel))
      if sel < top then top = sel end
      if sel > top + perPage - 1 then top = sel - perPage + 1 end
    end
    term.setBackgroundColor(p.bg); term.setTextColor(p.fg); term.clear()
    header(o.title or "", o.right)
    if #items == 0 then
      term.setTextColor(p.dim); term.setCursorPos(2, 3); term.write(o.empty or "(nothing here)")
    end
    for n = 0, perPage - 1 do
      local idx = top + n
      local it = items[idx]
      if not it then break end
      for l = 1, rowsPer do
        local y = 2 + n * rowsPer + l - 1
        if y > H - 1 then break end
        local isSel = idx == sel
        term.setBackgroundColor(isSel and p.selBg or p.bg)
        term.setCursorPos(1, y); term.clearLine()
        local text = it.lines[l]
        if text then
          term.setTextColor(isSel and p.selFg or (l == 1 and p.fg or p.dim))
          term.setCursorPos(2, y); term.write(trunc(text, W - 2))
        end
      end
    end
    term.setBackgroundColor(p.bg)
    footer(o.hint or "Up/Down + Enter, Backspace = back")

    local ev, a, b, c = os.pullEvent()
    if ev == "key" then
      if a == keys.up then sel = sel - 1
      elseif a == keys.down then sel = sel + 1
      elseif a == keys.pageUp then sel = sel - perPage
      elseif a == keys.pageDown then sel = sel + perPage
      elseif a == keys.home then sel = 1
      elseif a == keys["end"] then sel = #items
      elseif (a == keys.enter or a == keys.right) and #items > 0 then return "select", sel
      elseif a == keys.backspace or a == keys.left then return "back"
      end
    elseif ev == "char" then
      if o.hotkeys and o.hotkeys[a] then return "key", a, sel end
      if a == "q" then return "back" end
    elseif ev == "mouse_scroll" then
      sel = sel + a
    elseif ev == "mouse_click" or ev == "monitor_touch" then
      if c >= 2 and c <= H - 1 then
        local idx = top + math.floor((c - 2) / rowsPer)
        if items[idx] then return "select", idx end
      end
    end
  end
end

-- Networking --------------------------------------------------------------

local function absUrl(href)
  if href:match("^https?://") then
    return (href:gsub("^https?://archiveofourown%.org", cfg.base))
  end
  return cfg.base .. href
end

local function relPath(url)
  local s = url:gsub("^https?://[^/]+", ""):gsub("[?&]view_adult=true", "")
  return s
end

local function addAdult(url)
  if url:find("view_adult=true", 1, true) then return url end
  return url .. (url:find("?", 1, true) and "&" or "?") .. "view_adult=true"
end

local function fetch(url)
  local res, err, fail = http.get({
    url = url,
    headers = { ["User-Agent"] = "Mozilla/5.0 (compatible; CC-AO3-Reader/" .. VERSION .. ")", ["Accept"] = "text/html" },
    timeout = 30,
  })
  if not res then
    if fail then
      local code = fail.getResponseCode()
      fail.close()
      if code == 429 then return nil, "AO3 is rate limiting you (HTTP 429). Wait a minute and try again." end
      return nil, "AO3 answered with HTTP " .. tostring(code) .. "."
    end
    return nil, "Couldn't reach AO3: " .. tostring(err) ..
        " (is the HTTP API enabled, and is " .. cfg.base .. " allowed?)"
  end
  local body = res.readAll()
  res.close()
  if not body or body == "" then return nil, "Empty response from AO3." end
  return body
end

-- Reader ------------------------------------------------------------------

local function reader(page)
  local text = page.text
  local chunks = makeChunks(text, 240)
  local R = { top = 1, width = 0, lines = {} }
  local S = { on = false, paused = false, idx = 1, jump = nil, err = nil }
  local audio, failed, asked = {}, {}, {}
  local sid = tostring(math.random(100000, 999999))
  local result = "back"
  local flash, flashUntil = nil, 0
  local speaker = peripheral.find("speaker")
  local dfpwmLib, decoderFor
  if cfg.voice == "server" then
    dfpwmLib = require("cc.audio.dfpwm")
    decoderFor = dfpwmLib.make_decoder
  end

  local function viewH() return H - 2 end
  local function maxTop() return math.max(1, #R.lines - viewH() + 1) end

  local function lineOfOffset(o)
    for i, ln in ipairs(R.lines) do if ln.e >= o then return i end end
    return #R.lines
  end

  local function draw()
    size()
    local p = pal()
    if R.width ~= W - 2 then
      local anchor = R.lines[R.top] and R.lines[R.top].s or 1
      R.width = W - 2
      R.lines = wrap(text, R.width)
      R.top = lineOfOffset(anchor)
    end
    R.top = math.max(1, math.min(R.top, maxTop()))
    term.setBackgroundColor(p.bg); term.setTextColor(p.fg); term.clear()
    local title = page.title .. (page.chapterTitle and (" - " .. page.chapterTitle) or "")
    local pct = #R.lines > 0 and math.floor(math.min(#R.lines, R.top + viewH() - 1) * 100 / #R.lines) or 100
    header(title, pct .. "%")
    local hiS, hiE
    if S.on and chunks[S.idx] then hiS, hiE = chunks[S.idx].s, chunks[S.idx].e end
    for row = 1, viewH() do
      local ln = R.lines[R.top + row - 1]
      if ln then
        local hi = hiS and ln.e >= hiS and ln.s <= hiE
        term.setBackgroundColor(hi and p.hiBg or p.bg)
        term.setCursorPos(1, row + 1); term.clearLine()
        if hi then
          term.setTextColor(p.accent); term.setCursorPos(1, row + 1); term.write(">")
        end
        term.setTextColor(p.fg); term.setCursorPos(2, row + 1); term.write(ln.t)
      end
    end
    term.setBackgroundColor(p.bg)
    local f
    if flash and os.clock() < flashUntil then f = flash
    elseif S.err then f = S.err
    elseif S.on then
      f = (S.paused and "PAUSED " or "Reading ") .. S.idx .. "/" .. #chunks ..
          "  Space=pause  </>=skip  s=stop  q=back"
    else
      f = "Space=read aloud  n/p=chapter  c=list  b=bookmark  q=back"
    end
    footer(f)
  end

  local function showFlash(msg)
    flash, flashUntil = msg, os.clock() + 3
    os.startTimer(3.1)
    draw()
  end

  local function ensureVisible()
    local c = chunks[S.idx]
    if not c then return end
    local first = lineOfOffset(c.s)
    if first < R.top or first > R.top + viewH() - 3 then
      R.top = math.max(1, math.min(first - 1, maxTop()))
    end
  end

  local function wake() os.queueEvent("tts_ctl") end

  -- speech engines ---------------------------------------------------------
  local function stopped() return S.jump or not S.on end

  local function playServer(i)
    while not audio[i] do
      if failed[i] then
        S.err = "TTS server error: " .. tostring(failed[i])
        S.on = false
        return
      end
      if stopped() then return end
      os.pullEvent()
    end
    local bytes = audio[i]
    local dec = decoderFor()
    local pos = 1
    while pos <= #bytes do
      if stopped() then return end
      if S.paused then
        while S.paused and not stopped() do os.pullEvent() end
        if stopped() then return end
        pos, dec = 1, decoderFor() -- resume from the start of this chunk
      end
      local buf = dec(bytes:sub(pos, pos + 16383))
      pos = pos + 16384
      while not speaker.playAudio(buf) do
        os.pullEvent("speaker_audio_empty")
        if stopped() or S.paused then break end
      end
    end
  end

  local VOWEL = { a = true, e = true, i = true, o = true, u = true }
  local function playBlips(c)
    local speed = cfg.speed or 1
    local t = c.text
    for k = 1, #t do
      while S.paused and not stopped() do os.pullEvent() end
      if stopped() then return end
      local ch = t:sub(k, k)
      local d
      if ch:match("%a") then
        local l = ch:lower()
        local pitch = 4 + (l:byte() * 7) % 14 + (VOWEL[l] and 5 or 0)
        speaker.playNote("bit", 1, math.min(24, pitch))
        d = 0.065
      elseif ch == " " then d = 0.07
      elseif ch:match("[,;:]") then d = 0.22
      elseif ch:match("[%.!%?]") then d = 0.4
      else d = 0.03 end
      sleep(d / speed)
    end
  end

  local function playChunk(i)
    local c = chunks[i]
    if c.skip then return end
    if cfg.voice == "server" then playServer(i) else playBlips(c) end
  end

  local function speechLoop()
    while true do
      while not S.on do os.pullEvent() end
      local i = S.idx
      while S.on and i <= #chunks do
        S.idx = i
        ensureVisible(); draw(); wake()
        playChunk(i)
        if not S.on then break end
        if S.jump then i, S.jump = S.jump, nil else i = i + 1 end
      end
      if S.on then -- reached the end
        if cfg.voice == "server" then
          local t = os.startTimer(4)
          repeat
            local ev, id = os.pullEvent()
          until ev == "speaker_audio_empty" or (ev == "timer" and id == t) or not S.on
        end
        S.on = false
        if cfg.autonext and page.nextUrl then result = "next"; return end
        S.idx = 1
        draw()
      end
    end
  end

  local function fetchLoop()
    if cfg.voice ~= "server" then while true do os.pullEvent() end end
    local prefix = cfg.tts_url:gsub("/+$", "") .. "/tts?s=" .. sid .. "&i="
    while true do
      if S.on then
        for j in pairs(audio) do
          if j < S.idx - 1 then audio[j] = nil; asked[j] = nil end
        end
        for i = S.idx, math.min(#chunks, S.idx + 2) do
          if not audio[i] and not asked[i] and not failed[i] and not chunks[i].skip then
            asked[i] = true
            local headers = { ["Content-Type"] = "text/plain; charset=utf-8" }
            if cfg.tts_token ~= "" then headers["X-Token"] = cfg.tts_token end
            local ok, err = http.request({ url = prefix .. i, body = chunks[i].text, headers = headers, binary = true })
            if ok == false then failed[i] = err or "request refused"; os.queueEvent("tts_ready") end
          end
        end
      end
      local ev, url, h, h2 = os.pullEvent()
      if (ev == "http_success" or ev == "http_failure") and type(url) == "string" and url:sub(1, #prefix) == prefix then
        local i = tonumber(url:sub(#prefix + 1))
        if ev == "http_success" then
          audio[i] = h.readAll(); h.close()
          if not audio[i] or #audio[i] == 0 then audio[i] = nil; failed[i] = "empty audio" end
        else
          failed[i] = tostring(h)
          if type(h2) == "table" and h2.close then h2.close() end
        end
        os.queueEvent("tts_ready")
      end
    end
  end

  -- controls ---------------------------------------------------------------
  local function chunkAtTop()
    local ln = R.lines[R.top]
    if not ln then return 1 end
    for i, c in ipairs(chunks) do if c.e >= ln.s then return i end end
    return 1
  end

  local function toggleSpeech()
    if cfg.voice == "off" then return showFlash("Voice is off - change it in Settings") end
    if not speaker then return showFlash("No speaker attached to this computer") end
    S.err = nil
    if not S.on then
      S.on, S.paused, S.idx, S.jump = true, false, chunkAtTop(), nil
    else
      S.paused = not S.paused
      if S.paused then speaker.stop(); os.queueEvent("speaker_audio_empty") end
    end
    wake()
  end

  local function stopSpeech()
    S.on, S.paused, S.jump = false, false, nil
    if speaker then speaker.stop() end
    wake(); os.queueEvent("speaker_audio_empty")
    draw()
  end

  local function skip(delta)
    if not S.on then return false end
    S.jump = math.max(1, math.min(#chunks, S.idx + delta))
    S.paused = false
    if speaker then speaker.stop() end
    wake(); os.queueEvent("speaker_audio_empty")
    return true
  end

  local function scroll(delta)
    R.top = math.max(1, math.min(maxTop(), R.top + delta))
    draw()
  end

  local function bookmark()
    if not page.url then return showFlash("Nothing to bookmark here") end
    local path = relPath(page.url)
    for _, b in ipairs(data.bookmarks) do
      if b.path == path then return showFlash("Already bookmarked") end
    end
    data.bookmarks[#data.bookmarks + 1] = {
      title = page.title, author = page.author, path = path, chapter = page.chapterTitle,
    }
    saveData()
    showFlash("Bookmarked!")
  end

  local function inputLoop()
    draw()
    while true do
      local ev, a, b, c = os.pullEvent()
      if ev == "key" then
        if a == keys.up then scroll(-1)
        elseif a == keys.down then scroll(1)
        elseif a == keys.pageUp then scroll(-(viewH() - 1))
        elseif a == keys.pageDown then scroll(viewH() - 1)
        elseif a == keys.home then scroll(-1e6)
        elseif a == keys["end"] then scroll(1e6)
        elseif a == keys.space then toggleSpeech()
        elseif a == keys.left then if not skip(-1) then scroll(-(viewH() - 1)) end
        elseif a == keys.right then if not skip(1) then scroll(viewH() - 1) end
        elseif a == keys.backspace then result = "back"; return
        end
      elseif ev == "char" then
        if a == "q" then result = "back"; return
        elseif a == "s" then stopSpeech()
        elseif a == "," then skip(-1)
        elseif a == "." then skip(1)
        elseif a == "n" then
          if page.nextUrl then result = "next"; return else showFlash("This is the last chapter") end
        elseif a == "p" then
          if page.prevUrl then result = "prev"; return else showFlash("This is the first chapter") end
        elseif a == "c" then
          if page.url then result = "list"; return else showFlash("No chapter list here") end
        elseif a == "b" then bookmark()
        elseif a == " " then -- handled via key event
        end
      elseif ev == "mouse_scroll" then
        scroll(a * 3)
      elseif ev == "mouse_click" or ev == "monitor_touch" then
        if c <= math.floor(H / 4) then scroll(-(viewH() - 1))
        elseif c >= H - math.floor(H / 4) then scroll(viewH() - 1)
        else toggleSpeech() end
      elseif ev == "term_resize" or ev == "monitor_resize" or ev == "tts_ctl" then
        draw()
      elseif ev == "timer" then
        if flash and os.clock() >= flashUntil then flash = nil; draw() end
      end
    end
  end

  parallel.waitForAny(inputLoop, speechLoop, fetchLoop)
  if speaker then speaker.stop() end
  return result
end

-- App screens -------------------------------------------------------------

local function chooseChapter(workId)
  status("Loading chapter list...")
  local html, err = fetch(addAdult(cfg.base .. "/works/" .. workId .. "/navigate"))
  if not html then message("Error", err); return nil end
  local list = parseChapterList(html)
  if #list == 0 then message("Chapters", "This work has no chapter list."); return nil end
  local items = {}
  for i, ch in ipairs(list) do items[i] = { lines = { ch.label } } end
  local act, idx = pickList({ title = "Chapters", items = items, hint = "Enter = read, Backspace = back" })
  if act == "select" then return cfg.base .. list[idx].href end
  return nil
end

local function openWork(url)
  url = addAdult(url)
  local workId = url:match("/works/(%d+)")
  while true do
    status("Fetching chapter...")
    local html, err = fetch(url)
    if not html then message("Error", err); return end
    local bad = checkPage(html)
    if bad then message("Can't open work", bad); return end
    local page, perr = parseWork(html)
    if not page then message("Can't read page", perr); return end
    page.url, page.workId = url, workId
    local res = reader(page)
    if res == "next" and page.nextUrl then url = addAdult(absUrl(page.nextUrl))
    elseif res == "prev" and page.prevUrl then url = addAdult(absUrl(page.prevUrl))
    elseif res == "list" then
      local u = chooseChapter(workId)
      if u then url = addAdult(u) end
    else return end
  end
end

local function browseWorks(url, title)
  local html, works, nextUrl, prevUrl
  local sel = 1
  while true do
    if not html then
      status("Loading " .. title .. "...")
      local body, err = fetch(url)
      if not body then message("Error", err); return end
      local bad = checkPage(body)
      if bad then message("Error", bad); return end
      html = body
      works, nextUrl, prevUrl = parseBlurbs(html)
      sel = 1
    end
    local items = {}
    for i, w in ipairs(works) do
      items[i] = { lines = {
        w.title .. " by " .. w.author,
        w.fandom ~= "" and w.fandom or "(no fandom)",
        w.words .. " words | ch " .. w.chapters .. " | " .. w.kudos .. " kudos" ..
        (w.rating ~= "" and (" | " .. w.rating) or ""),
        w.summary,
      } }
    end
    local hint = "Enter=open b=bookmark" .. (nextUrl and " n=next" or "") .. (prevUrl and " p=prev" or "") .. " q=back"
    local act, v, idx = pickList({
      title = title, items = items, rowsPer = 4, sel = sel, hint = hint,
      hotkeys = { n = true, p = true, b = true }, empty = "No works found.",
    })
    if act == "back" then return
    elseif act == "select" then
      sel = v
      openWork(cfg.base .. "/works/" .. works[v].id)
    elseif act == "key" then
      sel = idx or sel
      if v == "n" and nextUrl then url, html = absUrl(nextUrl), nil
      elseif v == "p" and prevUrl then url, html = absUrl(prevUrl), nil
      elseif v == "b" and works[sel] then
        local path = "/works/" .. works[sel].id
        local dup = false
        for _, b in ipairs(data.bookmarks) do if b.path == path then dup = true end end
        if not dup then
          data.bookmarks[#data.bookmarks + 1] = { title = works[sel].title, author = works[sel].author, path = path }
          saveData()
        end
        message("Bookmarks", dup and "Already bookmarked." or ("Bookmarked: " .. works[sel].title))
      end
    end
  end
end

local function doSearch()
  local q = prompt("Search AO3 (title, author, tag, anything)")
  if not q then return end
  local url = cfg.base .. "/works/search?commit=Search&work_search%5Bquery%5D=" .. urlenc(q)
  if cfg.sort ~= "_score" then
    url = url .. "&work_search%5Bsort_column%5D=" .. cfg.sort .. "&work_search%5Bsort_direction%5D=desc"
  end
  browseWorks(url, "Search: " .. q)
end

local function doTag()
  local t = prompt("Tag name (e.g. Tony Stark, or a fandom)")
  if not t then return end
  local url = cfg.base .. "/tags/" .. tagenc(t) .. "/works"
  if cfg.sort ~= "_score" then
    url = url .. "?work_search%5Bsort_column%5D=" .. cfg.sort .. "&work_search%5Bsort_direction%5D=desc"
  end
  browseWorks(url, "Tag: " .. t)
end

local function doOpen()
  local s = prompt("Work ID or AO3 link")
  if not s then return end
  local id = s:match("/works/(%d+)") or s:match("^(%d+)$")
  if not id then return message("Open work", "I couldn't find a work ID in that.") end
  local chap = s:match("/works/%d+/chapters/(%d+)")
  openWork(cfg.base .. "/works/" .. id .. (chap and ("/chapters/" .. chap) or ""))
end

local function doBookmarks()
  local sel = 1
  while true do
    local items = {}
    for i, b in ipairs(data.bookmarks) do
      items[i] = { lines = { b.title .. " by " .. b.author, b.chapter or "" } }
    end
    local act, v, idx = pickList({
      title = "Bookmarks", items = items, rowsPer = 2, sel = sel,
      hint = "Enter=open d=delete q=back", hotkeys = { d = true }, empty = "No bookmarks yet - press b while reading.",
    })
    if act == "back" then return
    elseif act == "select" then sel = v; openWork(absUrl(data.bookmarks[v].path))
    elseif act == "key" and v == "d" and data.bookmarks[idx] then
      table.remove(data.bookmarks, idx); saveData(); sel = math.max(1, idx - 1)
    end
  end
end

local mon
local function applyDisplay()
  term.redirect(term.native())
  mon = nil
  if cfg.use_monitor then
    mon = peripheral.find("monitor")
    if mon then
      mon.setTextScale(cfg.scale)
      term.redirect(mon)
    end
  end
  size()
end

local function cycle(list, cur)
  for i, v in ipairs(list) do
    if v == cur then return list[i % #list + 1] end
  end
  return list[1]
end

local function sortName(key)
  for _, s in ipairs(SORTS) do if s[1] == key then return s[2] end end
  return key
end

local function doSettings()
  local sel = 1
  while true do
    local rows = {
      { "Voice", cfg.voice == "server" and "server (real speech)" or cfg.voice == "blips" and "blips (no server)" or "off" },
      { "TTS server", cfg.tts_url },
      { "TTS token", cfg.tts_token ~= "" and "(set)" or "(none)" },
      { "Blip speed", tostring(cfg.speed) .. "x" },
      { "Auto-next chapter", cfg.autonext and "on" or "off" },
      { "Search sort", sortName(cfg.sort) },
      { "AO3 address", cfg.base },
      { "Use monitor", cfg.use_monitor and "yes" or "no" },
      { "Monitor text scale", tostring(cfg.scale) },
    }
    local items = {}
    for i, r in ipairs(rows) do items[i] = { lines = { r[1] .. ": " .. r[2] } } end
    local act, v = pickList({ title = "Settings", items = items, sel = sel, hint = "Enter = change, q = back" })
    if act ~= "select" then saveData(); return end
    sel = v
    if v == 1 then cfg.voice = cycle({ "server", "blips", "off" }, cfg.voice)
    elseif v == 2 then cfg.tts_url = prompt("TTS server URL", cfg.tts_url) or cfg.tts_url
    elseif v == 3 then cfg.tts_token = prompt("TTS token (empty = none)", cfg.tts_token) or ""
    elseif v == 4 then cfg.speed = cycle({ 0.5, 0.75, 1.0, 1.5, 2.0 }, cfg.speed)
    elseif v == 5 then cfg.autonext = not cfg.autonext
    elseif v == 6 then
      local keysList = {}
      for i, s in ipairs(SORTS) do keysList[i] = s[1] end
      cfg.sort = cycle(keysList, cfg.sort)
    elseif v == 7 then cfg.base = (prompt("AO3 address", cfg.base) or cfg.base):gsub("/+$", "")
    elseif v == 8 then cfg.use_monitor = not cfg.use_monitor; applyDisplay()
    elseif v == 9 then cfg.scale = cycle({ 0.5, 1, 1.5, 2, 3 }, cfg.scale); applyDisplay()
    end
  end
end

local DEMO = "Hello from the Archive.\n\n" ..
    "If you can hear this, your speaker and text to speech setup are working. " ..
    "Press space to start or pause reading, the left and right arrows to skip between sentences, " ..
    "and the s key to stop.\n\n" ..
    "Once upon a time, in a world made entirely of cubes, a very small computer learned how to read stories aloud. " ..
    "It was, everyone agreed, a very good computer."

local function doDemo()
  reader({ title = "Voice test", author = "the Archive", text = DEMO })
end

local function main()
  if not http then error("The HTTP API is disabled on this computer.", 0) end
  loadData()
  applyDisplay()
  math.randomseed(os.epoch and os.epoch("utc") or os.clock() * 1000)

  local menu = {
    { "Search works", doSearch }, { "Browse a tag", doTag }, { "Open work by ID or link", doOpen },
    { "Bookmarks", doBookmarks }, { "Voice test (demo text)", doDemo }, { "Settings", doSettings },
    { "Quit" },
  }
  local sel = 1
  while true do
    local items, hotkeys = {}, {}
    for i, m in ipairs(menu) do items[i] = { lines = { i .. ". " .. m[1] } }; hotkeys[tostring(i)] = true end
    local act, v = pickList({
      title = "Archive of Our Own  v" .. VERSION, items = items, sel = sel, hotkeys = hotkeys,
      hint = "Up/Down + Enter, or press a number",
    })
    if act == "back" then return end
    local idx = act == "key" and tonumber(v) or v
    if idx and menu[idx] then
      sel = idx
      if not menu[idx][2] then return end
      menu[idx][2]()
    end
  end
end

local ok, err = pcall(main)
pcall(function()
  local sp = peripheral.find("speaker")
  if sp then sp.stop() end
  term.redirect(term.native())
  term.setBackgroundColor(colors.black); term.setTextColor(colors.white)
  term.clear(); term.setCursorPos(1, 1)
end)
if not ok and tostring(err) ~= "Terminated" then
  printError(err)
end
