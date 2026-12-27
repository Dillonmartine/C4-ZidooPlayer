-- Zidoo Movies for Control4
--
-- One driver, three proxies:
--   5001 media_service  Navigator / Halo browser for the Zidoo poster wall
--                       (Movies, Recent, Continue, TV Shows, More).
--   5002 media_player   The Zidoo as a Watch source: remote keys and transport.
--   5003 avswitch       Hidden virtual switcher. It owns the single HDMI output so
--                       the browser and the player share one input on the TV/AVR.
--
-- Picking a title on a Navigator selects the Zidoo as the room's video source
-- (Control4 powers the TV/AVR and switches inputs), waits for the chain to
-- settle, then asks the Zidoo to play the title through its local HTTP API
-- (port 9529, the same API the Zidoo Controller app and Home Assistant use).
--
-- MIT License. Topology follows luminationlabs/control4-jriver; the Navigator
-- UI follows HomelabEngineer/Kodi-Control4-Driver; Zidoo API calls follow
-- wizmo2/zidoo-player.

JSON = require("module.json")

DRIVER_VERSION = "1.11.1"
DRIVER_FILENAME = "zidoo_movies"   -- must match the .c4z filename (icon namespace)

MSP_PROXY = 5001
PLAYER_PROXY = 5002
SWITCH_PROXY = 5003
WOL_BINDING = 6001

local LIST_FETCH_COUNT = 3000      -- items requested per poster-wall list
local WAIT_FOR_LIST_MS = 20000
local KEY_REPEAT_MS = 250
local PLAY_RETRY_MS = 3000
local OFFLINE_POLL_S = 30

-- getAggregations ?type= values (from the Zidoo API as used by Home Assistant)
local FILTER = {
  all = 0, favorite = 1, watching = 2, collections = 3, tvshow = 4, bluray = 5,
  ["4k"] = 6, ["3d"] = 7, children = 8, recent = 9, unwatched = 10, other = 11, movie = 12,
}

-- Poster-wall item types: which can be played and which open into a list.
local PLAYABLE = { [0] = true, [1] = true, [5] = true, [6] = true }
local EXPANDABLE = { [2] = true, [3] = true, [4] = true, [6] = true }

-------------------------------------------------------------------------------
-- Utilities
-------------------------------------------------------------------------------

local function prop(name, default)
  if Properties and Properties[name] ~= nil and Properties[name] ~= "" then
    return Properties[name]
  end
  return default
end

local function propNum(name, default)
  return tonumber(prop(name, default)) or default
end

local function debugOn()
  return prop("Debug Mode", "OFF") == "ON"
end

local function logInfo(msg)
  print("Zidoo: " .. tostring(msg))
end

local function logDebug(msg)
  if debugOn() then print("Zidoo: " .. tostring(msg)) end
end

local lastProps = {}
local function updateProperty(name, value)
  value = tostring(value == nil and "" or value)
  if lastProps[name] == value then return end
  lastProps[name] = value
  pcall(function() C4:UpdateProperty(name, value) end)
end

local function cancelTimer(t)
  if t then pcall(function() t:Cancel() end) end
  return nil
end

local function setTimer(ms, fn, rep)
  return C4:SetTimer(ms, fn, rep and true or false)
end

local function fireEvent(name)
  pcall(function() C4:FireEvent(name) end)
end

local function jsonDecode(s)
  if type(s) ~= "string" or s == "" then return nil end
  local ok, v = pcall(function() return C4:JsonDecode(s) end)
  if ok and type(v) == "table" then return v end
  ok, v = pcall(function() return JSON:decode(s) end)
  if ok and type(v) == "table" then return v end
  return nil
end

local function urlEncode(s)
  return (string.gsub(tostring(s), "([^%w%-%._~])", function(c)
    return string.format("%%%02X", string.byte(c))
  end))
end

local function xmlEscape(s)
  if s == nil then return "" end
  s = tostring(s)
  s = s:gsub("[%z\1-\8\11\12\14-\31]", "")
  s = s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"):gsub("'", "&apos;")
  return s
end

local function now()
  return os.time()
end

-- First non-empty value for any of `keys` across the given tables.
local function pick(tables, keys)
  for _, t in ipairs(tables) do
    if type(t) == "table" then
      for _, k in ipairs(keys) do
        local v = t[k]
        if v ~= nil and v ~= "" and type(v) ~= "table" then return v end
      end
    end
  end
  return nil
end

local function truncate(s, maxBytes)
  s = s or ""
  if #s <= maxBytes then return s end
  local cut = maxBytes
  while cut > 0 do
    local b = s:byte(cut + 1)
    if not b or b < 0x80 or b >= 0xC0 then break end
    cut = cut - 1
  end
  local out = s:sub(1, cut)
  local lastSpace = out:match(".*()%s")
  if lastSpace and lastSpace > maxBytes * 0.6 then out = out:sub(1, lastSpace - 1) end
  return (out:gsub("[%s%p]+$", "")) .. "…"
end

local function formatRuntime(minutes)
  minutes = tonumber(minutes) or 0
  if minutes <= 0 then return "" end
  local h, m = math.floor(minutes / 60), math.floor(minutes % 60)
  if h > 0 and m > 0 then return h .. "h " .. m .. "m" end
  if h > 0 then return h .. "h" end
  return m .. "m"
end

-------------------------------------------------------------------------------
-- Zidoo HTTP API
-------------------------------------------------------------------------------

Zidoo = Zidoo or {}

local conn = {
  online = false,
  lastOk = 0,
  failures = 0,
  model = nil,
}

local function apiBase()
  local host = prop("IP Address", "")
  if host == "" then return nil end
  return "http://" .. host .. ":" .. tostring(propNum("API Port", 9529))
end

local function setOnline(ok, why)
  if ok then
    conn.lastOk = now()
    conn.failures = 0
    if not conn.online then
      conn.online = true
      logInfo("Zidoo is reachable")
    end
    updateProperty("Connection Status", "Online")
  else
    conn.failures = conn.failures + 1
    if conn.online or conn.failures == 1 then
      logInfo("Zidoo not reachable: " .. tostring(why))
    end
    conn.online = false
    updateProperty("Connection Status", "Offline (" .. tostring(why) .. ")")
  end
end

-- callback(json, err). `path` is relative, e.g. "ZidooPoster/v2/getDetail?id=5".
-- Options: allowStatus = { [806] = true } accepts those API status codes.
function Zidoo.get(path, callback, options)
  callback = callback or function() end
  options = options or {}
  local base = apiBase()
  if not base then
    updateProperty("Connection Status", "Not configured - set IP Address")
    callback(nil, "IP Address not set")
    return
  end

  local url = base .. "/" .. path
  local headers = { ["Cache-Control"] = "no-cache" }
  local psk = prop("API Key (PSK)", "")
  if psk ~= "" then headers["X-Auth-PSK"] = psk end

  logDebug("GET " .. url)
  local ok, err = pcall(function()
    C4:urlGet(url, headers, false, function(_, strData, responseCode, _, strError)
      local code = tonumber(responseCode) or 0
      if code == 0 then
        if not options.quiet or conn.online then setOnline(false, strError or "no response") end
        callback(nil, "Network error: " .. tostring(strError or "no response"))
        return
      end
      setOnline(true)
      if code ~= 200 then
        callback(nil, "HTTP " .. code)
        return
      end
      local data = jsonDecode(strData)
      if type(data) ~= "table" then
        callback(nil, "Invalid JSON from Zidoo")
        return
      end
      local status = tonumber(data.status)
      if status and status ~= 200 and not (options.allowStatus and options.allowStatus[status]) then
        callback(data, "Zidoo status " .. status)
        return
      end
      callback(data, nil)
    end)
  end)
  if not ok then callback(nil, "Request failed: " .. tostring(err)) end
end

function Zidoo.sendKey(key, callback)
  Zidoo.get("ZidooControlCenter/RemoteControl/sendkey?key=" .. urlEncode(key), function(data, err)
    if err then logDebug("Key " .. key .. " failed: " .. tostring(err)) end
    if callback then callback(err == nil) end
  end)
end

function Zidoo.posterUrl(id, large)
  local base = apiBase()
  if not base or not id then return nil end
  local w, h = 200, 300
  if large then w, h = 400, 600 end
  return base .. "/ZidooPoster/v2/getPoster?id=" .. tostring(id) .. "&w=" .. w .. "&h=" .. h
end

function Zidoo.backdropUrl(id)
  local base = apiBase()
  if not base or not id then return nil end
  return base .. "/ZidooPoster/v2/getBackdrop?id=" .. tostring(id) .. "&w=1280&h=720"
end

-------------------------------------------------------------------------------
-- Library (poster wall lists, cached per filter / collection)
-------------------------------------------------------------------------------

Library = Library or {}
local cache = {}   -- key -> { items, at, loading, waiters, error, name, kind }

local function rawList(data)
  if type(data) ~= "table" then return {} end
  local list = data.data
  if type(list) ~= "table" or #list == 0 then list = data.array end
  if type(list) ~= "table" or #list == 0 then list = data.list end
  if type(list) ~= "table" then return {} end
  return list
end

local function yearOf(a, b)
  for _, v in ipairs({ a or false, b or false }) do
    if v then
      local y = tostring(v):match("(%d%d%d%d)")
      if y then return tonumber(y) end
    end
  end
  return nil
end

-- Normalise one poster-wall entry. Only id/name/type are guaranteed by the API;
-- everything else is best-effort and simply omitted when absent.
function Library.normalize(raw)
  if type(raw) ~= "table" then return nil end
  local agg = type(raw.aggregation) == "table" and raw.aggregation or {}
  local id = tonumber(raw.id or agg.id)
  if not id then return nil end
  local t = tonumber(raw.type) or 1
  local name = pick({ raw, agg }, { "name", "title", "tvName" }) or ("Item " .. id)

  local item = {
    id = id,
    type = t,
    aggregationId = tonumber(raw.aggregationId or agg.aggregationId),
    name = tostring(name),
    year = yearOf(pick({ raw, agg }, { "year" }), pick({ raw, agg }, { "releaseDate", "airDate" })),
    rating = tonumber(pick({ raw, agg }, { "voteAverage", "rating", "score" })),
    overview = pick({ raw, agg }, { "overview", "introduction", "plot", "summary", "description" }),
    runtime = tonumber(pick({ raw, agg }, { "runtime", "runTime" })),
    episode = tonumber(pick({ raw, agg }, { "episodeNumber" })),
    season = tonumber(pick({ raw, agg }, { "seasonNumber" })),
  }
  if item.rating and item.rating <= 0 then item.rating = nil end
  -- A type-0 entry is a raw video file; it plays (and has art) by aggregationId.
  item.playId = (t == 0 and item.aggregationId) or id
  item.artId = (t == 0 and item.aggregationId) or id
  return item
end

local function listUrl(key)
  local filterKey = key:match("^f:(.+)$")
  if filterKey then
    return "ZidooPoster/v2/getAggregations?start=0&count=" .. LIST_FETCH_COUNT .. "&type=" .. tostring(FILTER[filterKey] or 0)
  end
  local collId = key:match("^c:(%d+)$")
  if collId then
    return "ZidooPoster/getCollection?id=" .. collId
  end
  return nil
end

local function finishLoad(entry, items, err)
  entry.loading = false
  if err then
    entry.error = err
  else
    entry.error = nil
    entry.items = items
    entry.at = now()
  end
  local waiters = entry.waiters
  entry.waiters = {}
  for _, fn in ipairs(waiters) do
    local ok, e = pcall(fn, entry)
    if not ok then logInfo("List callback error: " .. tostring(e)) end
  end
end

local function sortEpisodes(items)
  table.sort(items, function(a, b)
    local sa, sb = a.season or 0, b.season or 0
    if sa ~= sb then return sa < sb end
    local ea, eb = a.episode or 0, b.episode or 0
    if ea ~= eb then return ea < eb end
    return a.id < b.id
  end)
end

-- TV seasons list their episodes through getDetail rather than getCollection.
local function loadEpisodes(entry, seasonId)
  Zidoo.get("ZidooPoster/v2/getDetail?id=" .. seasonId, function(data, err)
    if err and not data then finishLoad(entry, nil, err) return end
    local eps = data and data.aggregations
    if type(eps) ~= "table" and type(data and data.aggregation) == "table" then
      eps = data.aggregation.aggregations
    end
    local items = {}
    for _, raw in ipairs(type(eps) == "table" and eps or {}) do
      local it = Library.normalize(raw)
      if it then table.insert(items, it) end
    end
    sortEpisodes(items)
    finishLoad(entry, items, nil)
  end)
end

-- fn(entry) once the list is available (entry.items) or failed (entry.error).
function Library.get(key, fn, force)
  local entry = cache[key]
  if not entry then
    entry = { waiters = {} }
    cache[key] = entry
  end
  local ttl = propNum("Library Cache (minutes)", 10) * 60
  local fresh = entry.items and entry.at and (now() - entry.at) < ttl

  if fresh and not force then
    fn(entry)
    return
  end

  table.insert(entry.waiters, fn)
  if entry.loading then return end
  entry.loading = true

  local url = listUrl(key)
  if not url then
    finishLoad(entry, {}, nil)
    return
  end

  Zidoo.get(url, function(data, err)
    if err and not data then
      finishLoad(entry, nil, err)
      return
    end
    entry.name = type(data) == "table" and data.name or nil
    local collType = type(data) == "table" and tonumber(data.type) or nil
    if collType == 4 and key:match("^c:") then
      loadEpisodes(entry, key:match("^c:(%d+)$"))
      return
    end
    local items = {}
    for _, raw in ipairs(rawList(data)) do
      local it = Library.normalize(raw)
      if it then table.insert(items, it) end
    end
    if collType == 4 then
      sortEpisodes(items)
    elseif collType == 3 then
      -- Movie collections: release order, undated titles last.
      table.sort(items, function(a, b)
        local ya, yb = a.year or 9999, b.year or 9999
        if ya ~= yb then return ya < yb end
        return a.name:lower() < b.name:lower()
      end)
    end
    finishLoad(entry, items, nil)
  end)
end

function Library.find(id)
  id = tonumber(id)
  if not id then return nil end
  for _, entry in pairs(cache) do
    for _, it in ipairs(entry.items or {}) do
      if it.id == id or it.playId == id then return it end
    end
  end
  return nil
end

function Library.clear()
  cache = {}
end

local function updateLibraryStatus()
  local e = cache["f:movie"] or cache["f:all"]
  if e and e.items then
    updateProperty("Library Status", #e.items .. " titles (updated " .. os.date("%H:%M", e.at) .. ")")
  elseif e and e.error then
    updateProperty("Library Status", "Error: " .. tostring(e.error))
  end
end

-------------------------------------------------------------------------------
-- Navigator list / detail building
-------------------------------------------------------------------------------

local ITEM_FIELDS = { "id", "itemType", "title", "subtitle", "isLink", "isHeader", "default_action", "actions_list" }

local function itemXml(item)
  local parts = { "<item>" }
  for _, k in ipairs(ITEM_FIELDS) do
    local v = item[k]
    if v ~= nil and v ~= "" then
      table.insert(parts, "<" .. k .. ">" .. xmlEscape(v) .. "</" .. k .. ">")
    end
  end
  for _, img in ipairs(item.images or {}) do
    table.insert(parts, '<image_list width="' .. img.width .. '" height="' .. img.height .. '">'
      .. xmlEscape(img.url) .. "</image_list>")
  end
  table.insert(parts, "</item>")
  return table.concat(parts)
end

local function listXml(items, total)
  local body = {}
  for _, it in ipairs(items) do table.insert(body, itemXml(it)) end
  return '<List length="' .. tostring(total or #items) .. '">' .. table.concat(body) .. "</List>"
end

local function iconUrl(name, size)
  return "controller://driver/" .. DRIVER_FILENAME .. "/icons/" .. name .. "_" .. size .. ".png"
end

local function iconImages(name)
  local out = {}
  for _, s in ipairs({ 70, 140, 300 }) do
    table.insert(out, { url = iconUrl(name, s), width = s, height = s })
  end
  return out
end

local function posterImages(id)
  local large = prop("Poster Size", "Small (Halo)") == "Large"
  local url = Zidoo.posterUrl(id, large)
  if not url then return {} end
  if large then return { { url = url, width = 400, height = 600 } } end
  return { { url = url, width = 200, height = 300 } }
end

local function headerItem(title)
  return { title = title, isHeader = "true" }
end

local function itemSubtitle(it)
  local bits = {}
  if it.season and it.episode then
    table.insert(bits, string.format("S%02dE%02d", it.season, it.episode))
  elseif it.episode then
    table.insert(bits, "Episode " .. it.episode)
  end
  if it.year then table.insert(bits, tostring(it.year)) end
  local rt = formatRuntime(it.runtime)
  if rt ~= "" then table.insert(bits, rt) end
  if it.rating then table.insert(bits, string.format("★ %.1f", it.rating)) end
  local head = table.concat(bits, " · ")
  if it.overview then
    local plot = truncate(tostring(it.overview), 120)
    return head ~= "" and (head .. " — " .. plot) or plot
  end
  return head
end

local function detailsEnabled()
  return prop("Show Details Option", "ON") == "ON"
end

local function tapShowsDetails()
  return detailsEnabled() and prop("Movie Tap Action", "Play Movie") == "Show Details"
end

local function toNavItem(it)
  local playable = PLAYABLE[it.type]
  local expandable = EXPANDABLE[it.type]
  if expandable then
    local kind = ({ [2] = "TV Show", [3] = "Collection", [4] = "Season" })[it.type]
    local sub = itemSubtitle(it)
    if kind then sub = (sub ~= "" and (kind .. " · " .. sub) or kind) end
    local actions = { "SelectItem" }
    if playable then table.insert(actions, "PlayMovie") end
    if detailsEnabled() then table.insert(actions, "ViewDetails") end
    return {
      id = "c:" .. it.id,
      itemType = "folder",
      title = it.name,
      subtitle = sub,
      isLink = "true",
      default_action = "SelectItem",
      actions_list = table.concat(actions, " "),
      images = posterImages(it.artId),
    }
  end
  local tapDetails = tapShowsDetails()
  return {
    id = tostring(it.id),
    itemType = playable and "movie" or "info",
    title = it.name,
    subtitle = itemSubtitle(it),
    default_action = playable and (tapDetails and "ViewDetails" or "PlayMovie") or nil,
    actions_list = playable and (detailsEnabled() and "PlayMovie ViewDetails" or "PlayMovie") or nil,
    images = posterImages(it.artId),
  }
end

local function linkItem(id, title, subtitle, icon)
  return {
    id = id, itemType = "folder", title = title, subtitle = subtitle,
    isLink = "true", default_action = "SelectItem", images = iconImages(icon),
  }
end

local function pageOf(items, start, count)
  start = math.max(0, tonumber(start) or 0)
  count = tonumber(count)
  local last = #items
  if count and count > 0 then last = math.min(#items, start + count) end
  local out = {}
  for i = start + 1, last do table.insert(out, items[i]) end
  return out
end

-- Tabs are sent per Navigator session (OS 2.9+ "GetTabs"), so the
-- "Tab Order" and "Show TV Shows Tab" properties take effect the next time
-- someone opens Zidoo Movies.
local TAB_DEFS = {
  movies = { "Movies", "Movies", "tab_movies", "MoviesScreen" },
  recent = { "Recent", "Recent", "tab_recent", "RecentScreen" },
  ["continue"] = { "Continue", "Continue", "tab_continue", "ContinueScreen" },
  tv = { "TV", "TV Shows", "tab_tv", "TvScreen" },
  more = { "More", "More", "tab_more", "MoreScreen" },
}
local TAB_ALIASES = {
  movies = "movies", movie = "movies", recent = "recent", recents = "recent",
  ["continue"] = "continue", watching = "continue", ["continue watching"] = "continue",
  tv = "tv", ["tv shows"] = "tv", ["tv show"] = "tv", shows = "tv", more = "more",
}
local DEFAULT_TAB_ORDER = "Movies, Recent, Continue, TV Shows, More"

function TabList()
  local order = prop("Tab Order", DEFAULT_TAB_ORDER)
  local out, seen = {}, {}
  for name in tostring(order):gmatch("[^,]+") do
    local k = TAB_ALIASES[name:lower():gsub("^%s+", ""):gsub("%s+$", "")]
    if k and not seen[k] and not (k == "tv" and prop("Show TV Shows Tab", "ON") ~= "ON")
      and not (k == "more" and #MoreLinks() == 0) then
      seen[k] = true
      table.insert(out, TAB_DEFS[k])
    end
  end
  if #out == 0 then out = { TAB_DEFS.movies } end
  return out
end

local function tabsXml()
  local parts = { "<Tabs>" }
  for _, t in ipairs(TabList()) do
    table.insert(parts, "<Tab><Id>" .. t[1] .. "</Id><Name>" .. xmlEscape(t[2]) .. "</Name><IconId>" .. t[3]
      .. "</IconId><ScreenId>" .. t[4] .. "</ScreenId></Tab>")
  end
  table.insert(parts, "</Tabs>")
  return table.concat(parts)
end

local TAB_SCREENS = {
  Movies = "MoviesScreen", Recent = "RecentScreen", Continue = "ContinueScreen",
  TV = "TvScreen", More = "MoreScreen",
}

local SCREEN_LISTS = {
  RecentScreen = { key = "f:recent", empty = "Nothing added recently" },
  ContinueScreen = { key = "f:watching", empty = "Nothing in progress" },
  TvScreen = { key = "f:tvshow", empty = "No TV shows on the poster wall" },
}

local MORE_LINKS = {
  favorites = { "f:favorite", "Favorites", "Titles marked as favorites", "tab_more" },
  unwatched = { "f:unwatched", "Unwatched", "Movies you haven't seen", "tab_movies" },
  collections = { "f:collections", "Collections", "Movie collections", "tab_more" },
  ["4k"] = { "f:4k", "4K", "4K titles", "tab_movies" },
  ["blu-ray"] = { "f:bluray", "Blu-ray", "Blu-ray titles", "tab_movies" },
  kids = { "f:children", "Kids", "Children's titles", "tab_movies" },
  ["all videos"] = { "f:all", "All Videos", "Everything on the poster wall", "tab_more" },
}
local MORE_ALIASES = {
  favorites = "favorites", favorite = "favorites", unwatched = "unwatched",
  collections = "collections", collection = "collections", ["4k"] = "4k", uhd = "4k",
  ["blu-ray"] = "blu-ray", bluray = "blu-ray", ["blu ray"] = "blu-ray",
  kids = "kids", children = "kids", ["all videos"] = "all videos", all = "all videos",
}
local DEFAULT_MORE_ITEMS = "Favorites, Unwatched, Collections, 4K, Blu-ray, Kids, All Videos"

-- The More tab's links, in the order given by the "More Tab Items" property.
function MoreLinks()
  local out, seen = {}, {}
  for name in tostring(prop("More Tab Items", DEFAULT_MORE_ITEMS)):gmatch("[^,]+") do
    local k = MORE_ALIASES[(name:lower():gsub("^%s+", ""):gsub("%s+$", ""))]
    if k and not seen[k] then
      seen[k] = true
      table.insert(out, MORE_LINKS[k])
    end
  end
  return out
end

local SORTERS = {
  ["Title"] = function(a, b)
    local ka = a.name:lower():gsub("^the ", ""):gsub("^an? ", "")
    local kb = b.name:lower():gsub("^the ", ""):gsub("^an? ", "")
    if ka ~= kb then return ka < kb end
    return a.id < b.id
  end,
  ["Year (Newest First)"] = function(a, b)
    local ya, yb = a.year or 0, b.year or 0
    if ya ~= yb then return ya > yb end
    return a.name:lower() < b.name:lower()
  end,
  ["Year (Oldest First)"] = function(a, b)
    local ya, yb = a.year or 9999, b.year or 9999
    if ya ~= yb then return ya < yb end
    return a.name:lower() < b.name:lower()
  end,
  ["Rating"] = function(a, b)
    local ra, rb = a.rating or 0, b.rating or 0
    if ra ~= rb then return ra > rb end
    return a.name:lower() < b.name:lower()
  end,
}

-- Copy of `list` in the user's chosen order ("Zidoo Order" keeps the
-- poster wall's own order).
local function sortedMovies(list)
  local sorter = SORTERS[prop("Sort Movies By", "Zidoo Order")]
  if not sorter then return list end
  local out = {}
  for i, v in ipairs(list) do out[i] = v end
  table.sort(out, sorter)
  return out
end

-- Lists whose order means something of its own keep it.
local SORTABLE_KEYS = { ["f:movie"] = true, ["f:all"] = true, ["f:favorite"] = true, ["f:unwatched"] = true,
  ["f:collections"] = true, ["f:4k"] = true, ["f:bluray"] = true, ["f:children"] = true, ["f:tvshow"] = true }

local function moviesKey()
  if prop("Movies Tab Shows", "Movies Only") == "All Videos" then return "f:all" end
  return "f:movie"
end

local function retryItems(err)
  return {
    headerItem("Couldn't reach the Zidoo"),
    { id = "retry", itemType = "action", title = "Try again", subtitle = tostring(err or ""),
      default_action = "RetryLoad", images = iconImages("tab_more") },
  }
end

-- done(xml)
local function buildScreen(args, done)
  local screenId = args.screenId
  if (not screenId or screenId == "") and args.tabId then screenId = TAB_SCREENS[args.tabId] end
  screenId = screenId or "MoviesScreen"

  if screenId == "MoreScreen" then
    local items = {}
    for _, l in ipairs(MoreLinks()) do table.insert(items, linkItem(l[1], l[2], l[3], l[4])) end
    if #items == 0 then items = { headerItem("Nothing to show") } end
    done(listXml(pageOf(items, args.start, args.count), #items))
    return
  end

  local key, empty
  if screenId == "MoviesScreen" then
    key, empty = moviesKey(), "No movies on the poster wall"
  elseif SCREEN_LISTS[screenId] then
    key, empty = SCREEN_LISTS[screenId].key, SCREEN_LISTS[screenId].empty
  elseif screenId == "BrowseScreen" then
    key, empty = tostring(args.id or ""), "Nothing here"
    if not listUrl(key) then key = "c:" .. key:gsub("%D", "") end
  else
    done(listXml({ headerItem("Unknown screen " .. tostring(screenId)) }))
    return
  end

  local answered = false
  local guard = setTimer(WAIT_FOR_LIST_MS, function()
    if answered then return end
    answered = true
    local items = retryItems("Timed out loading the library")
    done(listXml(items))
  end)

  Library.get(key, function(entry)
    if answered then return end
    answered = true
    cancelTimer(guard)
    updateLibraryStatus()

    if entry.error and not entry.items then
      done(listXml(retryItems(entry.error)))
      return
    end

    local function respond(list, listKey)
      if SORTABLE_KEYS[listKey or key] then list = sortedMovies(list) end
      if #list == 0 then
        done(listXml({ headerItem(empty) }))
        return
      end
      local nav = {}
      for _, it in ipairs(list) do table.insert(nav, toNavItem(it)) end
      done(listXml(pageOf(nav, args.start, args.count), #nav))
    end

    local list = entry.items or {}
    -- Some firmware lacks the "movie" filter; fall back to everything.
    if #list == 0 and key == "f:movie" then
      Library.get("f:all", function(e2) respond(e2.items or {}, "f:all") end)
      return
    end
    respond(list)
  end)
end


-------------------------------------------------------------------------------
-- Search (Navigator search box: phones, tablets, touchscreens)
-------------------------------------------------------------------------------

-- searchAggregation ?type= values
local SEARCH_TYPE = { all = 0, movie = 1, tvshow = 2, collection = 3 }
-- Which item types a local (fallback) search keeps for each filter.
local SEARCH_LOCAL_TYPES = {
  movie = { [0] = true, [1] = true },
  tvshow = { [2] = true, [4] = true, [5] = true },
  collection = { [3] = true },
}
local SEARCH_HISTORY_MAX = 10
local SEARCH_COUNT = 200

PersistData = PersistData or {}

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function pushSearchHistory(q)
  local hist = type(PersistData.searchHistory) == "table" and PersistData.searchHistory or {}
  local out = { q }
  for _, h in ipairs(hist) do
    if h:lower() ~= q:lower() and #out < SEARCH_HISTORY_MAX then table.insert(out, h) end
  end
  PersistData.searchHistory = out
end

-- The search response groups hits by kind; each hit wraps its record in
-- "aggregation". Older firmware returns a plain data/array list instead.
local function searchHits(data)
  local items, seen = {}, {}
  local function add(raw)
    local rec = (type(raw) == "table" and type(raw.aggregation) == "table" and raw.aggregation.id) and raw.aggregation or raw
    local it = Library.normalize(rec)
    if it and not seen[it.id] then
      seen[it.id] = true
      table.insert(items, it)
    end
  end
  if type(data) ~= "table" then return items end
  for _, k in ipairs({ "all", "movies", "tvs", "collections" }) do
    if type(data[k]) == "table" then
      for _, raw in ipairs(data[k]) do add(raw) end
    end
  end
  for _, raw in ipairs(rawList(data)) do add(raw) end
  return items
end

-- Case-insensitive title match against the cached All Videos list.
local function localSearch(q, filter, done)
  Library.get("f:all", function(entry)
    local needle = q:lower()
    local keep = SEARCH_LOCAL_TYPES[filter]
    local out = {}
    for _, it in ipairs(entry.items or {}) do
      if (not keep or keep[it.type]) and it.name:lower():find(needle, 1, true) then
        table.insert(out, it)
      end
    end
    done(out, entry.error)
  end)
end

-- done(items, err). Results are cached so paging and drill-down work.
function Library.search(q, filter, done)
  filter = SEARCH_TYPE[filter] and filter or "all"
  local key = "s:" .. filter .. ":" .. q:lower()
  local entry = cache[key]
  if entry and entry.items and (now() - entry.at) < 120 then
    done(entry.items)
    return
  end

  local function store(items)
    cache[key] = { items = items, at = now(), waiters = {} }
    done(items)
  end

  local url = "ZidooPoster/v2/searchAggregation?q=" .. urlEncode(q) .. "&type=" .. SEARCH_TYPE[filter]
    .. "&start=0&count=" .. SEARCH_COUNT
  Zidoo.get(url, function(data, err)
    local items = (not err) and searchHits(data) or {}
    if #items > 0 then
      store(items)
      return
    end
    if err then logDebug("searchAggregation failed (" .. tostring(err) .. "); searching titles locally") end
    localSearch(q, filter, function(local_items, lerr)
      if #local_items == 0 and err and lerr then
        done(nil, err)
        return
      end
      store(local_items)
    end)
  end)
end

local function buildSearch(args, done)
  local q = trim(args.search)
  if q == "" then
    done(listXml({ headerItem("Type a title to search the Zidoo library") }))
    return
  end
  pushSearchHistory(q)
  Library.search(q, args.search_filter, function(items, err)
    if not items then
      done(listXml(retryItems(err)))
      return
    end
    if #items == 0 then
      done(listXml({ headerItem('No matches for "' .. q .. '"') }))
      return
    end
    local nav = {}
    for _, it in ipairs(items) do table.insert(nav, toNavItem(it)) end
    done(listXml(pageOf(nav, args.start, args.count), #nav))
  end)
end

local function detailsXml(fields)
  local parts = { "<Details>" }
  for _, f in ipairs(fields) do
    if f[2] ~= nil and f[2] ~= "" then
      table.insert(parts, "<" .. f[1] .. ">" .. xmlEscape(f[2]) .. "</" .. f[1] .. ">")
    end
  end
  table.insert(parts, "</Details>")
  return table.concat(parts)
end

local function genresText(v)
  if type(v) == "string" then return v end
  if type(v) ~= "table" then return nil end
  local out = {}
  for _, g in ipairs(v) do
    if type(g) == "string" then table.insert(out, g)
    elseif type(g) == "table" and g.name then table.insert(out, tostring(g.name)) end
  end
  return #out > 0 and table.concat(out, ", ") or nil
end

-- Field names differ between Zidoo firmware builds and the detail record can
-- be nested at different depths, so search the whole response (breadth-first,
-- case-insensitive) for the first usable value under any of the given names.
local DETAIL_KEYS = {
  title = { "name", "title", "originalTitle", "originalName" },
  overview = { "overview", "introduction", "intro", "plot", "synopsis", "storyline", "summary",
    "description", "desc", "content", "brief" },
  tagline = { "tagLine", "tagline", "slogan" },
  date = { "releaseDate", "release_date", "firstAirDate", "airDate", "premiered", "date", "year" },
  rating = { "voteAverage", "vote_average", "rating", "score", "imdbRating", "rate", "grade" },
  runtime = { "runtime", "runTime", "duration", "length" },
  genres = { "genres", "genre", "genreNames", "genreList", "tags" },
  directors = { "directors", "director" },
  cast = { "actors", "casts", "cast", "stars" },
}

local function listText(v, max)
  if type(v) == "string" then return v ~= "" and v or nil end
  if type(v) ~= "table" then return nil end
  local out = {}
  for _, g in ipairs(v) do
    if type(g) == "string" and g ~= "" then table.insert(out, g)
    elseif type(g) == "table" then
      local n = g.name or g.title or g.value
      if type(n) == "string" and n ~= "" then table.insert(out, n) end
    end
    if max and #out >= max then break end
  end
  return #out > 0 and table.concat(out, ", ") or nil
end

local function deepFind(root, names, wantList)
  local lower = {}
  for i, n in ipairs(names) do lower[n:lower()] = i end
  local queue, seen = { { root, 0 } }, {}
  local best, bestRank
  local qi = 1
  while queue[qi] do
    local t, depth = queue[qi][1], queue[qi][2]
    qi = qi + 1
    if type(t) == "table" and not seen[t] then
      seen[t] = true
      local found = false
      for k, v in pairs(t) do
        local rank = type(k) == "string" and lower[k:lower()]
        if rank and (not bestRank or rank < bestRank) then
          local ok
          if wantList then ok = listText(v) ~= nil
          else ok = (type(v) == "string" and v ~= "") or type(v) == "number" end
          if ok then best, bestRank, found = v, rank, true end
        end
      end
      -- Prefer the shallowest level that has a match.
      if found and best ~= nil then return best end
      if depth < 5 then
        for k, v in pairs(t) do
          -- don't descend into episode/season child lists for movie fields
          if type(v) == "table" and k ~= "aggregations" then table.insert(queue, { v, depth + 1 }) end
        end
      end
    end
  end
  return best
end

local function runtimeMinutes(v)
  local n = tonumber(v)
  if not n or n <= 0 then return nil end
  if n > 100000 then return n / 60000 end   -- milliseconds
  if n > 600 then return n / 60 end          -- seconds
  return n                                   -- minutes
end

local function extractDetails(...)
  local d = {}
  for _, src in ipairs({ ... }) do
    if type(src) == "table" then
      d.title = d.title or deepFind(src, DETAIL_KEYS.title)
      d.overview = d.overview or deepFind(src, DETAIL_KEYS.overview)
      d.tagline = d.tagline or deepFind(src, DETAIL_KEYS.tagline)
      d.year = d.year or yearOf(deepFind(src, DETAIL_KEYS.date))
      d.rating = d.rating or tonumber(deepFind(src, DETAIL_KEYS.rating))
      d.runtime = d.runtime or runtimeMinutes(deepFind(src, DETAIL_KEYS.runtime))
      d.genres = d.genres or listText(deepFind(src, DETAIL_KEYS.genres, true), 4)
      d.directors = d.directors or listText(deepFind(src, DETAIL_KEYS.directors, true), 3)
      d.cast = d.cast or listText(deepFind(src, DETAIL_KEYS.cast, true), 6)
    end
  end
  return d
end

local function describeKeys(t, prefix, out, depth)
  out = out or {}
  depth = depth or 0
  if type(t) ~= "table" or depth > 3 then return out end
  for k, v in pairs(t) do
    local path = (prefix and (prefix .. ".") or "") .. tostring(k)
    if type(v) == "table" then
      if type(k) ~= "number" or k == 1 then describeKeys(v, path, out, depth + 1) end
    else
      table.insert(out, path .. "=" .. truncate(tostring(v), 40))
    end
  end
  return out
end

local function buildDetails(id, done)
  local isFolder = tostring(id or ""):match("^c:") ~= nil
  id = tonumber(tostring(id or ""):match("(%d+)"))
  if not id then
    done(detailsXml({ { "title", "Not found" } }))
    return
  end
  local cached = Library.find(id) or {}

  local function render(detail, coll, err)
    local d = extractDetails(detail, coll)
    if debugOn() then
      logDebug("getDetail fields for " .. id .. ": " .. table.concat(describeKeys(detail), "  "))
    end
    local title = d.title or cached.name or "Untitled"
    local overview = d.overview or cached.overview
    local year = d.year or cached.year
    local rating = d.rating or cached.rating
    if rating and rating > 10 then rating = rating / 10 end
    local runtime = d.runtime or cached.runtime

    local sub = {}
    if d.genres then table.insert(sub, d.genres) end
    if d.directors then table.insert(sub, "Directed by " .. d.directors) end

    local desc = {}
    if d.tagline and d.tagline ~= overview then table.insert(desc, tostring(d.tagline)) end
    if overview then table.insert(desc, tostring(overview)) end
    if d.cast then table.insert(desc, "Starring " .. d.cast) end
    if #desc == 0 then
      table.insert(desc, err and ("Details unavailable: " .. err)
        or "The Zidoo has no description for this title. Scrape it on the Zidoo poster wall to add one.")
    end

    done(detailsXml({
      { "id", isFolder and ("c:" .. id) or tostring(id) },
      { "itemType", isFolder and "folder" or "movie" },
      { "title", title },
      { "subtitle", table.concat(sub, " · ") },
      { "image", Zidoo.posterUrl(cached.artId or id, true) },
      { "release_date", year and tostring(year) or nil },
      { "rating", (rating and rating > 0) and string.format("★ %.1f", rating) or nil },
      { "duration", formatRuntime(runtime) },
      { "description", table.concat(desc, "\n\n") },
      { "attribution_image", iconUrl("device", 140) },
      { "default_action", (isFolder and not PLAYABLE[cached.type or -1]) and "SelectItem" or "PlayMovie" },
      { "actions_list", (isFolder and not PLAYABLE[cached.type or -1]) and "SelectItem" or "PlayMovie" },
    }))
  end

  Zidoo.get("ZidooPoster/v2/getDetail?id=" .. id, function(detail, err)
    local d = extractDetails(detail)
    if d.overview then
      render(detail, nil, nil)
      return
    end
    -- No description in getDetail on this firmware: try the collection record.
    Zidoo.get("ZidooPoster/getCollection?id=" .. id, function(coll, err2)
      render(detail, coll, (not detail and not coll) and (err or err2) or nil)
    end)
  end)
end

-------------------------------------------------------------------------------
-- Proxy messaging
-------------------------------------------------------------------------------

local function dataReceived(navId, seq, data)
  C4:SendToProxy(MSP_PROXY, "DATA_RECEIVED", { NAVID = navId, SEQ = seq, DATA = data or "" })
end

local function dataReceivedError(navId, seq, msg)
  C4:SendToProxy(MSP_PROXY, "DATA_RECEIVED", { NAVID = navId, SEQ = seq, DATA = "", ERROR = msg })
end

local function notifyUser(navId, title, message)
  if not navId then return end
  local params = {
    NAVID = navId,
    NAME = "DriverNotification",
    EVTARGS = "<Id>ZidooNotice</Id><Title>" .. xmlEscape(title) .. "</Title><Message>"
      .. xmlEscape(message) .. "</Message>",
  }
  pcall(function() C4:SendToProxy(MSP_PROXY, "SEND_EVENT", params, "COMMAND") end)
end

local function boundDevice(binding)
  local ok, devices = pcall(function() return C4:GetBoundConsumerDevices(C4:GetDeviceID(), binding) end)
  if ok and type(devices) == "table" then
    local id = next(devices)
    return tonumber(id)
  end
  return nil
end

local function playerProxyId()
  return boundDevice(PLAYER_PROXY)
end

-------------------------------------------------------------------------------
-- Playback status polling
-------------------------------------------------------------------------------

local nowPlaying = { title = nil, subtitle = "", image = nil }

local player = {
  state = "unknown",      -- playing | paused | stopped | unknown
  title = "",
  pollTimer = nil,
}

-- The cinema intro and the movie after it count as one playback, so that
-- "Playback Stopped" does not bring up the lights in between.
local intro = { on = false, hold = 0 }

local function setPlayerState(state, title)
  local prev = player.state
  player.state = state
  player.title = title or ""
  updateProperty("Player State", state)
  updateProperty("Now Playing", (state == "playing" or state == "paused") and player.title or "")
  if prev ~= state then SendDashboard(nil) end
  if (state == "playing" or state == "paused") and not nowPlaying.title and player.title ~= "" then
    SetNowPlaying(player.title, "", nil)
  end
  if prev == state or prev == "unknown" then return end
  if state == "playing" then
    fireEvent(prev == "paused" and "Playback Resumed" or "Playback Started")
  elseif state == "paused" then
    fireEvent("Playback Paused")
  elseif state == "stopped" then
    fireEvent("Playback Stopped")
  end
end


-------------------------------------------------------------------------------
-- Now Playing (media service screen: poster, title, progress, transport)
-------------------------------------------------------------------------------


local function mspEvent(navId, name, data)
  local params = { NAME = name, EVTARGS = data or "" }
  if navId then params.NAVID = navId end
  pcall(function() C4:SendToProxy(MSP_PROXY, "SEND_EVENT", params, "COMMAND") end)
end

function SendDashboard(navId)
  local items = "Play"
  if player.state == "playing" then items = "SkipRev Pause Stop SkipFwd"
  elseif player.state == "paused" then items = "SkipRev Play Stop SkipFwd" end
  mspEvent(navId, "DashboardChanged", "<Items>" .. items .. "</Items>")
end

function SendQueue(navId)
  local item = "<item><title>" .. xmlEscape(nowPlaying.title or "Zidoo") .. "</title>"
  if nowPlaying.subtitle and nowPlaying.subtitle ~= "" then
    item = item .. "<subtitle>" .. xmlEscape(nowPlaying.subtitle) .. "</subtitle>"
  end
  if nowPlaying.image then
    item = item .. '<image_list width="400" height="600">' .. xmlEscape(nowPlaying.image) .. "</image_list>"
  end
  item = item .. "</item>"
  mspEvent(navId, "QueueChanged", "<NowPlayingIndex>0</NowPlayingIndex><List>" .. item .. "</List>")
end

local function sendMediaInfo()
  pcall(function()
    C4:SendToProxy(MSP_PROXY, "UPDATE_MEDIA_INFO", {
      TITLE = nowPlaying.title or "Zidoo",
      ALBUM = nowPlaying.subtitle or "",
      ARTIST = "",
      GENRE = "",
      IMAGEURL = nowPlaying.image or "",
    }, "COMMAND", true)
  end)
end

local function clockText(sec)
  sec = math.floor(sec)
  local h, m, s2 = math.floor(sec / 3600), math.floor(sec % 3600 / 60), sec % 60
  if h > 0 then return string.format("%d:%02d:%02d", h, m, s2) end
  return string.format("%d:%02d", m, s2)
end

local function sendProgress(durationMs, positionMs)
  local len = math.floor((tonumber(durationMs) or 0) / 1000)
  local pos = math.floor((tonumber(positionMs) or 0) / 1000)
  if len <= 0 then return end
  pos = math.max(0, math.min(pos, len))
  mspEvent(nil, "ProgressChanged", "<length>" .. len .. "</length><offset>" .. pos
    .. "</offset><label>" .. clockText(pos) .. " / -" .. clockText(len - pos) .. "</label>")
end

function SetNowPlaying(title, subtitle, image)
  nowPlaying.title, nowPlaying.subtitle, nowPlaying.image = title, subtitle or "", image
  sendMediaInfo()
  SendQueue(nil)
  SendDashboard(nil)
end

local schedulePoll

local function pollStatus()
  Zidoo.get("ZidooVideoPlay/getPlayStatus", function(data, err)
    if intro.on then   -- watchIntro looks after it
      schedulePoll(propNum("Status Poll (seconds)", 5))
      return
    end
    if not data then
      if err and err:match("^Network") then setPlayerState("unknown") end
      schedulePoll(conn.online and propNum("Status Poll (seconds)", 5) or OFFLINE_POLL_S)
      return
    end
    local status = tonumber(data.status)
    if status == 200 and type(data.video) == "table" then
      local v = data.video
      local s = tonumber(v.status)
      local title = v.title or ""
      if s == 1 or s == 2 then sendProgress(v.duration, v.currentPosition) end
      if s == 1 or s == 2 then intro.hold = 0 end
      if s == 1 then setPlayerState("playing", title)
      elseif s == 2 then setPlayerState("paused", title)
      elseif now() >= intro.hold then
        setPlayerState("stopped")
      end
    elseif (status == 806 or status == 200) and now() >= intro.hold then
      setPlayerState("stopped")
    end
    schedulePoll(propNum("Status Poll (seconds)", 5))
  end, { allowStatus = { [804] = true, [806] = true }, quiet = true })
end

schedulePoll = function(seconds)
  player.pollTimer = cancelTimer(player.pollTimer)
  player.pollTimer = setTimer(math.max(1, seconds) * 1000, function()
    player.pollTimer = nil
    pollStatus()
  end)
end

local function testConnection()
  Zidoo.get("ZidooControlCenter/getModel", function(data, err)
    if err and not data then
      logInfo("Test Connection failed: " .. tostring(err))
      return
    end
    local model = pick({ data, type(data.data) == "table" and data.data or nil },
      { "model", "modelName", "name", "deviceName" })
    local fw = pick({ data, type(data.data) == "table" and data.data or nil },
      { "firmware", "firmwareVersion", "version" })
    local text = tostring(model or "Zidoo") .. (fw and (" (" .. tostring(fw) .. ")") or "")
    updateProperty("Zidoo Model", text)
    logInfo("Connected to " .. text)
    local mac = data.net_mac or data.wif_mac
    if type(mac) == "string" and mac:match("^%x%x[:%-]%x%x[:%-]%x%x[:%-]%x%x[:%-]%x%x[:%-]%x%x$")
      and prop("MAC Address (Wake On LAN)", "") == "" then
      updateProperty("MAC Address (Wake On LAN)", mac:upper():gsub("%-", ":"))
      if Properties then Properties["MAC Address (Wake On LAN)"] = mac:upper():gsub("%-", ":") end
      logInfo("Learned MAC address " .. mac .. " for Wake On LAN")
    end
  end)
end

-------------------------------------------------------------------------------
-- Library playback: select the Zidoo in the room, then play
-------------------------------------------------------------------------------

local launch = nil   -- { id, title, roomId, navId, deadline, attempts, timer }

local function clearLaunch()
  if launch then launch.timer = cancelTimer(launch.timer) end
  launch = nil
  intro.on = false
end

-- The room's current source device id (0 / nil when the room is off).
local function roomCurrentDevice(roomId)
  if not roomId then return nil end
  local ok, v = pcall(function() return C4:GetDeviceVariable(roomId, 1000) end)
  if not ok then return nil end
  local id = tonumber(v)
  if id and id > 0 then return id end
  return nil
end

local function roomShowsZidoo(roomId)
  local proxy = playerProxyId()
  if not proxy or not roomId then return false end
  local ok, v = pcall(function() return C4:GetDeviceVariable(roomId, 1000) end)
  return ok and tonumber(v) == proxy
end


-------------------------------------------------------------------------------
-- Power
--
-- Key.PowerOn is the remote's power TOGGLE: sending it to an awake Zidoo puts
-- it to sleep. So ON never presses it blindly: if the API answers, the Zidoo
-- is already awake; if not, wake it with Wake-on-LAN (the API is down while
-- the Zidoo sleeps, so a key sent over HTTP could not arrive anyway).
-------------------------------------------------------------------------------

local wol = { ready = false }
local lastWake = 0

local function macBytes(mac)
  local hex = tostring(mac or ""):gsub("[^%x]", "")
  if #hex ~= 12 then return nil end
  local out = {}
  for i = 1, 12, 2 do table.insert(out, string.char(tonumber(hex:sub(i, i + 1), 16))) end
  return table.concat(out)
end

-- Same pattern as Snap One's DLNA sample: the UDP binding is created at
-- runtime (not declared in driver.xml), opened on demand, and the packet is
-- sent once the connection reports ONLINE.
local function setupWol()
  local addr = prop("Wake On LAN Broadcast", "255.255.255.255")
  local ok, err = pcall(function() C4:CreateNetworkConnection(WOL_BINDING, addr) end)
  wol.ready = ok
  wol.online = false
  if not ok then logInfo("Wake On LAN unavailable: " .. tostring(err)) end
end

local function flushWol()
  if not wol.pending then return end
  local packet = wol.pending
  wol.pending = nil
  local ok, err = pcall(function()
    for _ = 1, 3 do C4:SendToNetwork(WOL_BINDING, 9, packet) end
  end)
  if not ok then logInfo("Wake On LAN send failed: " .. tostring(err)) end
  wol.closeTimer = cancelTimer(wol.closeTimer)
  wol.closeTimer = setTimer(10000, function()
    wol.closeTimer = nil
    pcall(function() C4:NetDisconnect(WOL_BINDING, 9, "UDP") end)
  end)
end

local function sendWol()
  local mac = macBytes(prop("MAC Address (Wake On LAN)", ""))
  if not mac then
    logInfo("Zidoo is asleep and no MAC address is set; set 'MAC Address (Wake On LAN)' or use HDMI-CEC/IR to wake it")
    return false
  end
  if not wol.ready then setupWol() end
  wol.pending = string.rep(string.char(255), 6) .. string.rep(mac, 16)
  if wol.online then
    flushWol()
  else
    local ok, err = pcall(function() C4:NetConnect(WOL_BINDING, 9, "UDP") end)
    if not ok then logInfo("Wake On LAN connect failed: " .. tostring(err)) end
  end
  return true
end

function OnConnectionStatusChanged(idBinding, nPort, strStatus)
  if idBinding ~= WOL_BINDING then return end
  wol.online = (strStatus == "ONLINE")
  if wol.online then flushWol() end
end

function ReceivedFromNetwork(idBinding, nPort, strData) end

-- Wake the Zidoo only if it does not answer. Rate-limited.
function WakeZidoo(reason)
  Zidoo.get("ZidooControlCenter/getModel", function(data, err)
    if data and not err then
      logDebug("Zidoo already awake (" .. tostring(reason) .. ")")
      return
    end
    if now() - lastWake < 10 then return end
    lastWake = now()
    logInfo("Waking Zidoo (" .. tostring(reason) .. ")")
    sendWol()
  end, { quiet = true })
end

local lastLaunchAt = -1000
local offTimer = nil

-- True if any room is currently on the Zidoo player or the movie browser.
local function zidooInUse()
  local ours = {}
  for _, b in ipairs({ MSP_PROXY, PLAYER_PROXY }) do
    local id = boundDevice(b)
    if id then ours[id] = true end
  end
  local ok, rooms = pcall(function() return C4:GetDevicesByC4iName("roomdevice.c4i") end)
  if not ok or type(rooms) ~= "table" then return false end
  for roomId, _ in pairs(rooms) do
    local okv, v = pcall(function() return C4:GetDeviceVariable(roomId, 1000) end)
    if okv and ours[tonumber(v) or -1] then return true, roomId end
  end
  return false
end

local function neverSleep()
  local mode = prop("Power Off Mode", "Never (Wake Only)")
  return mode ~= "Standby" and mode ~= "Power Off"   -- also covers the old "Do Nothing"
end

-- Stop playback and confirm it stopped. Checks the Zidoo's live status
-- first (the polled state can be stale), then retries: MediaStop twice,
-- then Back, which closes the Zidoo's player.
local STOP_KEYS = { "Key.MediaStop", "Key.MediaStop", "Key.Back" }

local function stopPlayback(done)
  local attempt = 0
  local function check()
    Zidoo.get("ZidooVideoPlay/getPlayStatus", function(data, err)
      local playing = false
      if data and tonumber(data.status) == 200 and type(data.video) == "table" then
        local st = tonumber(data.video.status)
        playing = (st == 1 or st == 2)
      elseif not data then
        logDebug("Stop: Zidoo not answering (" .. tostring(err) .. ")")
      end
      if not playing then
        if attempt > 0 then logInfo("Playback stopped") end
        setPlayerState("stopped")
        if done then done(true) end
        return
      end
      attempt = attempt + 1
      if attempt > #STOP_KEYS then
        logInfo("Zidoo is still playing after " .. #STOP_KEYS .. " stop attempts")
        if done then done(false) end
        return
      end
      logInfo("Stopping playback (" .. STOP_KEYS[attempt] .. ", attempt " .. attempt .. ")")
      Zidoo.sendKey(STOP_KEYS[attempt])
      setTimer(3000, check)
    end, { allowStatus = { [804] = true, [806] = true }, quiet = true })
  end
  check()
end

local function powerDown()
  local mode = prop("Power Off Mode", "Never (Wake Only)")
  local function power()
    if mode == "Standby" then Zidoo.sendKey("Key.PowerOn.Standby")
    elseif mode == "Power Off" then Zidoo.sendKey("Key.PowerOn.Poweroff") end
  end
  if prop("Stop Playback When Room Turns Off", "OFF") == "ON" then
    stopPlayback(function() power() end)
  else
    power()
  end
end

-- Control4 sends OFF to the old source whenever a room switches sources,
-- including between Zidoo Movies and Zidoo (two devices, one box). Wait for
-- the room to settle, then sleep the Zidoo only if no room is using it.
-- Control4 sends OFF to a source when its room turns off or switches to
-- another source. Wait for the room to settle, then act only if no room is
-- still watching the Zidoo.
local function requestOff(source)
  if neverSleep() and prop("Stop Playback When Room Turns Off", "OFF") ~= "ON" then
    logDebug("OFF from " .. source .. " ignored (Power Off Mode: Never)")
    return
  end
  offTimer = cancelTimer(offTimer)
  offTimer = setTimer(3000, function()
    offTimer = nil
    local inUse, roomId = zidooInUse()
    if inUse then
      logDebug("Ignoring OFF from " .. source .. ": room " .. tostring(roomId) .. " is still on the Zidoo")
      return
    end
    if launch then
      logInfo("Room turned off while '" .. launch.title .. "' was starting; cancelling it")
      clearLaunch()
    end
    if neverSleep() then
      logInfo("Room off: stopping playback (Zidoo stays on)")
    else
      logInfo("No room is using the Zidoo; stopping playback and putting it to sleep")
    end
    powerDown()
  end)
end

local attemptPlay

local function retryLater(l, why)
  if launch ~= l then return end
  if now() >= l.deadline then
    logInfo("Gave up starting '" .. l.title .. "': " .. tostring(why))
    notifyUser(l.navId, "Zidoo", "Couldn't start " .. l.title .. " (" .. tostring(why) .. ")")
    clearLaunch()
    return
  end
  l.timer = setTimer(PLAY_RETRY_MS, function()
    l.timer = nil
    attemptPlay(l)
  end)
end

-- Resolve a poster-wall id to the video to play the same way the Zidoo app
-- and Home Assistant do: the collection's first type-0 entry, else the id.
local PLAY_GUARD_S = 20      -- never send a second PlayVideo within this window
local lastPlaySentAt = -1000

local function verifyPlayback(title)
  -- Look, don't touch: report whether the Zidoo actually started.
  setTimer(20000, function()
    if player.state ~= "playing" and player.state ~= "paused" then
      logInfo("Play request for '" .. title .. "' was accepted but the Zidoo isn't playing yet (state: "
        .. tostring(player.state) .. "). Not resending.")
    end
  end)
end

local lastPlayVideoId = nil

local function sendPlay(l, videoId)
  local since = now() - lastPlaySentAt
  if (videoId == lastPlayVideoId and since < PLAY_GUARD_S) or since < 8 then
    logInfo("Skipping duplicate play request (" .. (now() - lastPlaySentAt) .. "s since the last one)")
    clearLaunch()
    return
  end
  lastPlaySentAt = now()
  lastPlayVideoId = videoId
  logInfo("Asking Zidoo to play '" .. l.title .. "' (video " .. videoId .. ")")
  -- Sent exactly once. Whatever the answer (or a timeout), the Zidoo has the
  -- request; resending while its player is starting is what hangs it.
  Zidoo.get("ZidooPoster/PlayVideo?id=" .. videoId .. "&type=-1", function(res, perr)
    if nowPlaying.title == l.title then
      nowPlaying.subtitle = nowPlaying.base or ""
      SendQueue(nil)
      sendMediaInfo()
    end
    logDebug("PlayVideo response: " .. tostring(perr or "ok") .. " "
      .. (type(res) == "table" and tostring(res.status) or ""))
    lastLaunchAt = now()
    if launch == l then clearLaunch() end
    schedulePoll(3)
    verifyPlayback(l.title)
  end)
end

-------------------------------------------------------------------------------
-- Cinema intro: one video file, played before each movie this driver starts
-------------------------------------------------------------------------------

local INTRO_START_S = 15   -- not playing by then: go on with the movie

-- The path as the Zidoo reports it; a pasted JSON value has "\/" for "/".
local function introPath()
  if prop("Cinema Intro", "OFF") ~= "ON" then return nil end
  local path = prop("Cinema Intro File", ""):gsub("\\/", "/"):gsub('^[%s"]+', ""):gsub('[%s",]+$', "")
  return path ~= "" and path or nil
end

local function introCancelled(l, why)
  logInfo("Intro " .. why .. "; not starting '" .. l.title .. "'")
  clearLaunch()
  setPlayerState("stopped")
  schedulePoll(1)
end

local function introDone(l, videoId, why, stopFirst)
  logInfo("Intro " .. why .. "; starting the movie")
  if stopFirst then Zidoo.sendKey("Key.MediaStop") end
  l.timer = setTimer(stopFirst and propNum("Wait After Stop (seconds)", 3) * 1000 or 1500, function()
    l.timer = nil
    if launch ~= l then return end
    intro.on = false
    intro.hold = now() + 30   -- the movie takes a moment to load
    sendPlay(l, videoId)
  end)
end

-- seen: { pos, dur, at, paused, still } once the intro is on screen.
local function watchIntro(l, videoId, path, since, seen)
  local file = (path:match("([^/]+)$") or path):gsub("%.%w+$", "")
  local function again()
    l.timer = setTimer(1000, function()
      l.timer = nil
      watchIntro(l, videoId, path, since, seen)
    end)
  end
  Zidoo.get("ZidooVideoPlay/getPlayStatus", function(data)
    if launch ~= l then return end
    local status = data and tonumber(data.status)
    local v = status == 200 and type(data.video) == "table" and data.video or nil
    local s = v and tonumber(v.status)
    local active = s == 1 or s == 2
    if active and (v.path == path or v.title == file) then
      local pos, dur = tonumber(v.currentPosition) or 0, tonumber(v.duration) or 0
      local still = seen and s == 1 and pos == seen.pos and dur > 0 and pos >= dur - 1000
      seen = { pos = pos, dur = dur, at = now(), paused = s == 2, still = still and (seen.still or 0) + 1 or 0 }
      setPlayerState(s == 2 and "paused" or "playing", l.title)
      if seen.still >= 3 then introDone(l, videoId, "is over", true) else again() end
      return
    end
    if not seen then
      if now() - since < INTRO_START_S then again()
      else introDone(l, videoId, "did not start (" .. path .. ")", active) end
      return
    end
    if not status or status == 804 then   -- no answer, or busy
      if now() - seen.at < 20 then again() else introDone(l, videoId, "can't be followed", false) end
      return
    end
    -- Gone. Where had it got to? Near its end it is over, before that somebody stopped it.
    local at = seen.pos + (seen.paused and 0 or (now() - seen.at) * 1000)
    if seen.dur <= 0 or at >= seen.dur - 2500 then
      introDone(l, videoId, "is over", active)
    else
      introCancelled(l, active and "replaced by another video" or "was stopped")
    end
  end, { allowStatus = { [804] = true, [806] = true }, quiet = true })
end

local function playIntro(l, videoId, path)
  logInfo("Playing the intro before '" .. l.title .. "'")
  l.intro, intro.on = true, true
  local url = "ZidooFileControl/openFile?videoplaymode=0&path=" .. urlEncode(path):gsub("%%2F", "/")
  -- Whatever the answer, what counts is whether it plays.
  Zidoo.get(url, function(_, err)
    logDebug("openFile response: " .. tostring(err or "ok"))
  end)
  local since = now()
  l.timer = setTimer(1000, function()
    l.timer = nil
    watchIntro(l, videoId, path, since, nil)
  end)
end

local function startVideo(l, videoId)
  local path = introPath()
  local since = now() - lastPlaySentAt
  local again = since < 8 or (videoId == lastPlayVideoId and since < PLAY_GUARD_S)
  if path and not l.episode and not again then
    playIntro(l, videoId, path)
  else
    sendPlay(l, videoId)
  end
end

-------------------------------------------------------------------------------
-- Which file is the movie? The Zidoo can hold several files for one movie, in an
-- order that changes, and other movies it took for this one. The name decides.
-- (The poster display has the same rules, in lobby.py.)
-------------------------------------------------------------------------------

local FileFit = { tags = {}, small = {} }
for w in ("2160p 1080p 1080i 720p 480p 576p 4k uhd bluray blu bdrip brrip bdremux remux web webrip webdl hdtv dvdrip "
  .. "dvd hdrip hybrid proper repack remastered x264 x265 h264 h265 hevc xvid cam hdcam telesync"):gmatch("%S+") do
  FileFit.tags[w] = true
end
for w in ("the a an and"):gmatch("%S+") do FileFit.small[w] = true end

function FileFit.words(text)
  local out, has = {}, {}
  text = tostring(text or ""):gsub("\194\178", "2"):gsub("\194\179", "3"):gsub("\226\128\153", ""):gsub("'", ""):lower()
  for w in text:gmatch("[%w]+") do table.insert(out, w) has[w] = true end
  return out, has
end

function FileFit.score(fileName, title, year)
  local want, wanted = {}, {}
  for _, w in ipairs((FileFit.words(title))) do
    if not FileFit.small[w] then table.insert(want, w) wanted[w] = true end
  end
  local name, has = FileFit.words((tostring(fileName or ""):gsub("%.%w%w%w?%w?$", "")))
  local head, others, ended, yearSeen, yearFits = {}, 0, false, false, false
  year = tonumber(year) or 0
  for i, w in ipairs(name) do
    local y = i > 1 and not wanted[w] and (w:match("^19%d%d$") or w:match("^20%d%d$"))
    if y then
      yearSeen = true
      if math.abs(tonumber(y) - year) <= 1 then yearFits = true end
    end
    if i > 1 and (y or FileFit.tags[w]) then ended = true end
    if not ended then
      head[w] = true   -- the title as the file has it
      if not wanted[w] and not FileFit.small[w] and w ~= "marvels" then others = others + 1 end
    end
  end
  local found = 0
  for _, w in ipairs(want) do if head[w] then found = found + 1 end end
  local score = #want > 0 and 100 * found / #want or 0
  score = score - math.min(15, 3 * others)
  if yearSeen and year > 0 then score = score + (yearFits and 40 or -40) end
  if has["2160p"] or has["4k"] or has["uhd"] then score = score + 20
  elseif has["1080p"] or has["1080i"] then score = score + 10
  elseif has["720p"] then score = score + 5 end
  if has["cam"] or has["hdcam"] or has["telesync"] then score = score - 15 end
  return score
end

-- Resolve a poster-wall id to the video to play: the best of the movie's own
-- files (type 0), else the id.
attemptPlay = function(l)
  if launch ~= l then return end
  l.attempts = l.attempts + 1
  logDebug("Play attempt " .. l.attempts .. " for " .. l.id)

  if not conn.online and l.attempts % 3 == 1 then WakeZidoo("library play") end

  -- This lookup is read-only, so it is the only step that is retried (it
  -- fails while the Zidoo is asleep or booting).
  Zidoo.get("ZidooPoster/getCollection?id=" .. l.id, function(data, err)
    if launch ~= l then return end
    if not data then retryLater(l, err) return end
    -- Only a file that names this movie as its parent is its own.
    local videoId, first, others = nil, nil, false
    local best, bestName, own = nil, nil, 0
    for _, raw in ipairs(rawList(data)) do
      local file = tonumber(raw.type) == 0 and tonumber(raw.aggregationId)
      if file then
        local parent = tonumber(raw.parentId)
        if parent == l.id then
          local score = FileFit.score(raw.name, data.name or l.title, data.year)
          own = own + 1
          if not best or score > best or (score == best and file < videoId) then
            best, videoId, bestName = score, file, raw.name
          end
        end
        first = first or file
        if parent and parent > 0 then others = true end
      end
    end
    if own > 1 then logInfo("'" .. l.title .. "' has " .. own .. " files; choosing " .. tostring(bestName)) end
    if not videoId and others then
      logInfo("The Zidoo listed no file of its own for '" .. l.title .. "'; not playing another movie instead")
      notifyUser(l.navId, "Zidoo", "Couldn't tell which file is " .. l.title)
      clearLaunch()
      return
    end
    videoId = videoId or first or l.id
    l.episode = tonumber(data.type) == 5 or l.episode

    local busy = player.state == "playing" or player.state == "paused"
    if busy and prop("Stop Current Movie Before Starting Another", "ON") == "ON" then
      logInfo("Stopping the current movie first")
      Zidoo.sendKey("Key.MediaStop")
      l.timer = setTimer(propNum("Wait After Stop (seconds)", 3) * 1000, function()
        l.timer = nil
        if launch == l then startVideo(l, videoId) end
      end)
      return
    end
    startVideo(l, videoId)
  end)
end

function StartLibraryPlay(id, roomId, navId, knownTitle)
  id = tonumber(tostring(id or ""):match("(%d+)"))
  if not id then return end
  roomId = tonumber(roomId)
  local it = Library.find(id)
  local title = it and it.name or knownTitle or ("item " .. id)
  if it and it.playId then id = it.playId end
  if launch and launch.intro and launch.id == id then
    logInfo("'" .. title .. "' is already on its way, after the intro")
    return
  end

  clearLaunch()
  offTimer = cancelTimer(offTimer)
  lastLaunchAt = now()
  launch = {
    id = id, title = title, roomId = roomId, navId = navId, attempts = 0,
    deadline = now() + propNum("Library Play Timeout (seconds)", 90),
  }
  logInfo("Play '" .. title .. "' (" .. id .. ") in room " .. tostring(roomId))
  fireEvent("Movie Selected")
  local base = (it and it.year) and tostring(it.year) or ""
  nowPlaying.base = base
  SetNowPlaying(title, (base ~= "" and (base .. " · ") or "") .. "Starting on the Zidoo…",
    Zidoo.posterUrl((it and it.artId) or id, true))

  local delayMs = 300
  if roomId and roomId > 0 and prop("Turn Room On When Playing From Library", "ON") == "ON" then
    local alreadyOn = roomShowsZidoo(roomId)
    local proxy = playerProxyId()
    if alreadyOn then
      -- Re-selecting the current source makes some rooms re-run their
      -- AV path (inputs drop and come back). Just play.
      logDebug("Room " .. roomId .. " is already watching the Zidoo")
    elseif proxy then
      -- Room off: wait for the projector/TV to power up. Room already on
      -- another source: only an input change, so a short wait is enough.
      local roomWasOn = roomCurrentDevice(roomId) ~= nil
      logInfo("Selecting Zidoo as the video source in room " .. roomId
        .. (roomWasOn and " (switching from another source)" or " (turning room on)"))
      pcall(function() C4:SendToDevice(roomId, "SELECT_VIDEO_DEVICE", { deviceid = proxy }) end)
      local delayS = roomWasOn and propNum("Play Delay After Source Change (seconds)", 1)
        or propNum("Play Delay After Room On (seconds)", 4)
      delayMs = math.max(300, delayS * 1000)
    else
      logInfo("Media player proxy not found; cannot select the Zidoo in the room")
    end
  end
  local l = launch
  l.timer = setTimer(delayMs, function()
    l.timer = nil
    attemptPlay(l)
  end)
end

-------------------------------------------------------------------------------
-- Remote / transport (media_player proxy, and room buttons on the service)
-------------------------------------------------------------------------------

local KEYS = {
  UP = "Key.Up", DOWN = "Key.Down", LEFT = "Key.Left", RIGHT = "Key.Right",
  ENTER = "Key.Ok", CANCEL = "Key.Back", RECALL = "Key.Back", MENU = "Key.Menu",
  INFO = "Key.Info", GUIDE = "Key.Home", PAGE_UP = "Key.PageUP", PAGE_DOWN = "Key.PageDown",
  STOP = "Key.MediaStop", SKIP_FWD = "Key.MediaNext", SKIP_REV = "Key.MediaPrev",
  SCAN_FWD = "Key.MediaForward", SCAN_REV = "Key.MediaBackward",
  STAR = "Key.Star", POUND = "Key.Pound", DASH = "Key.Dash",
  PROGRAM_A = "Key.UserDefine_A", PROGRAM_B = "Key.UserDefine_B",
  PROGRAM_C = "Key.UserDefine_C", PROGRAM_D = "Key.UserDefine_D",
  MUTE_TOGGLE = "Key.Mute", PLAYPAUSE = "Key.MediaPlay.Pause",
  SUBTITLE = "Key.Subtitle", AUDIO = "Key.Audio", REPEAT = "Key.Repeat",
  POPUP_MENU = "Key.PopMenu", TOP_MENU = "Key.PopMenu", RECORD = "Key.Record",
}
for i = 0, 9 do KEYS["NUMBER_" .. i] = "Key.Number_" .. i end

local REPEATABLE = { UP = true, DOWN = true, LEFT = true, RIGHT = true, PAGE_UP = true, PAGE_DOWN = true }
local repeatTimer = nil

local function stopRepeat()
  repeatTimer = cancelTimer(repeatTimer)
end

local function startRepeat(cmd)
  stopRepeat()
  local key = KEYS[cmd]
  if not key then return end
  Zidoo.sendKey(key)
  repeatTimer = setTimer(KEY_REPEAT_MS, function() Zidoo.sendKey(key) end, true)
end

local function videoStatus(status, fallbackKey)
  if player.state == "playing" or player.state == "paused" then
    Zidoo.get("ZidooVideoPlay/changeStatus?status=" .. status, function(_, err)
      if err then Zidoo.sendKey(fallbackKey) end
      schedulePoll(1)
    end)
  else
    Zidoo.sendKey(fallbackKey)
  end
end

PLAYER = PLAYER or {}

PLAYER.PLAY = function() videoStatus(1, "Key.MediaPlay") end
PLAYER.PAUSE = function()
  if player.state == "paused" then videoStatus(1, "Key.MediaPlay") else videoStatus(0, "Key.MediaPause") end
end

PLAYER.ON = function()
  offTimer = cancelTimer(offTimer)
  WakeZidoo("room on")
  schedulePoll(3)
end

PLAYER.OFF = function() requestOff("Zidoo") end

-- Explicit power toggle, for a custom button only.
PLAYER.POWER_TOGGLE = function() Zidoo.sendKey("Key.PowerOn") end

PLAYER.DEVICE_SELECTED = function() schedulePoll(1) end
PLAYER.DEVICE_DESELECTED = function() stopRepeat() end

local unhandled = {}

local function handlePlayerCommand(cmd, tParams)
  cmd = (cmd or ""):gsub("%s+", "_")
  if PLAYER[cmd] then
    PLAYER[cmd](tParams)
    return
  end
  local startCmd = cmd:match("^START_(.+)$")
  if startCmd and KEYS[startCmd] then
    if REPEATABLE[startCmd] then startRepeat(startCmd) else Zidoo.sendKey(KEYS[startCmd]) end
    return
  end
  if cmd:match("^STOP_") or cmd:match("^END_") then
    stopRepeat()
    return
  end
  if KEYS[cmd] then
    Zidoo.sendKey(KEYS[cmd])
    return
  end
  if not unhandled[cmd] then
    unhandled[cmd] = true
    logDebug("Unhandled player command " .. cmd)
  end
end

-------------------------------------------------------------------------------
-- Virtual switcher
-------------------------------------------------------------------------------

SWITCH = SWITCH or {}
SWITCH.SET_INPUT = function(tParams)
  local input, output = tParams.INPUT, tParams.OUTPUT
  C4:SendToProxy(SWITCH_PROXY, "INPUT_CHANGED", { INPUT = input })
  C4:SendToProxy(SWITCH_PROXY, "INPUT_OUTPUT_CHANGED", { INPUT = input, OUTPUT = output })
end

local function hideSwitcher()
  if prop("Hide Virtual Switcher", "ON") ~= "ON" then return end
  local deviceId = boundDevice(SWITCH_PROXY)
  if not deviceId then return end
  local ok, rooms = pcall(function() return C4:GetDevicesByC4iName("roomdevice.c4i") end)
  if not ok or type(rooms) ~= "table" then return end
  for roomId, _ in pairs(rooms) do
    pcall(function()
      C4:SendToDevice(roomId, "SET_DEVICE_HIDDEN_STATE", { PROXY_GROUP = "ALL", DEVICE_ID = deviceId, IS_HIDDEN = true })
    end)
  end
end

-------------------------------------------------------------------------------
-- Navigator sessions (media_service)
-------------------------------------------------------------------------------

Navigators = Navigators or {}
Navigator = Navigator or {}
Navigator.__index = Navigator

function Navigator.new(navId)
  return setmetatable({ navId = navId, roomId = 0 }, Navigator)
end

function Navigator:Browse(seq, args)
  local navId = self.navId
  buildScreen(args, function(xml) dataReceived(navId, seq, xml) end)
  return nil
end

function Navigator:GetDetails(seq, args)
  local navId = self.navId
  buildDetails(args.id, function(xml) dataReceived(navId, seq, xml) end)
  return nil
end

function Navigator:SelectItem(seq, args)
  if args.id == "retry" then return self:RetryLoad(seq, args) end
  if args.itemType == "folder" then return "<NextScreen>BrowseScreen</NextScreen>" end
  if args.itemType == "movie" then
    if tapShowsDetails() then
      return "<NextScreen>DetailsScreen</NextScreen>"
    end
    StartLibraryPlay(args.id, self.roomId, self.navId)
    return NowPlayingScreen()
  end
  return ""
end

-- Where the Navigator goes after a title is picked.
function NowPlayingScreen()
  local mode = prop("After Selecting a Movie", "Show Now Playing")
  if mode == "Stay on Posters" then return "" end
  if mode == "Room Home (Experimental)" then return "<NextScreen>#home</NextScreen>" end
  return "<NextScreen>#nowplaying</NextScreen>"
end

function Navigator:PlayMovie(seq, args)
  StartLibraryPlay(args.id, self.roomId, self.navId)
  return NowPlayingScreen()
end

function Navigator:GetTabs(seq, args)
  return tabsXml()
end

function Navigator:GetQueue(seq, args)
  SendQueue(self.navId)
  SendDashboard(self.navId)
  return nil
end

function Navigator:GetDashboard(seq, args)
  SendDashboard(self.navId)
  return nil
end
Navigator.GetDashBoard = Navigator.GetDashboard

function Navigator:ViewDetails(seq, args)
  if not detailsEnabled() then
    if args.itemType == "movie" then
      StartLibraryPlay(args.id, self.roomId, self.navId)
      return NowPlayingScreen()
    end
    return "<NextScreen>BrowseScreen</NextScreen>"
  end
  if args.itemType == "folder" and Library.find(tostring(args.id):match("(%d+)")) == nil then
    return "<NextScreen>BrowseScreen</NextScreen>"
  end
  return "<NextScreen>DetailsScreen</NextScreen>"
end

function Navigator:SearchResults(seq, args)
  local navId = self.navId
  buildSearch(args, function(xml) dataReceived(navId, seq, xml) end)
  return nil
end

function Navigator:GetSearchHistory(seq, args)
  local items = {}
  for _, h in ipairs(type(PersistData.searchHistory) == "table" and PersistData.searchHistory or {}) do
    table.insert(items, "<item><name>" .. xmlEscape(h) .. "</name></item>")
  end
  return "<List>" .. table.concat(items) .. "</List>"
end

function Navigator:RetryLoad(seq, args)
  Library.clear()
  return "<RefreshScreen>true</RefreshScreen>"
end

for _, cmd in ipairs({ "PLAY", "PAUSE", "STOP", "SKIP_FWD", "SKIP_REV", "SCAN_FWD", "SCAN_REV" }) do
  Navigator[cmd] = function(self, seq, args)
    handlePlayerCommand(cmd, {})
    return ""
  end
end

local function parseArgs(argsXml)
  local args = {}
  if type(argsXml) ~= "string" or argsXml == "" then return args end
  local ok, parsed = pcall(function() return C4:ParseXml(argsXml) end)
  if ok and type(parsed) == "table" and type(parsed.ChildNodes) == "table" then
    for _, v in pairs(parsed.ChildNodes) do
      if type(v) == "table" and v.Attributes and v.Attributes.name then
        args[v.Attributes.name] = v.Value
      end
    end
  end
  return args
end

-------------------------------------------------------------------------------
-- Control4 entry points
-------------------------------------------------------------------------------

function ReceivedFromProxy(idBinding, strCommand, tParams)
  strCommand = strCommand or ""
  tParams = tParams or {}
  local args = parseArgs(tParams.ARGS)
  tParams.ARGS = nil

  if debugOn() then
    local out = { "RFP[" .. tostring(idBinding) .. "] " .. strCommand }
    for k, v in pairs(tParams) do table.insert(out, "  " .. tostring(k) .. "=" .. tostring(v)) end
    for k, v in pairs(args) do table.insert(out, "  args." .. tostring(k) .. "=" .. tostring(v)) end
    logDebug(table.concat(out, "\n"))
  end

  if idBinding == SWITCH_PROXY then
    local h = SWITCH[strCommand]
    if h then h(tParams) end
    return
  end

  if idBinding == PLAYER_PROXY then
    handlePlayerCommand(strCommand, tParams)
    return
  end

  if idBinding ~= MSP_PROXY then return end

  local navId = tParams.NAVID
  if strCommand == "DESTROY_NAV" or strCommand == "DESTROY_NAVIGATOR" then
    if navId then Navigators[navId] = nil end
    return
  end

  if not navId then
    -- Room buttons while the movie browser is the selected device.
    if strCommand == "GetQueue" then
      SendQueue(nil) SendDashboard(nil)
    elseif strCommand == "GetDashboard" or strCommand == "GetDashBoard" then
      SendDashboard(nil)
    elseif strCommand == "OFF" then
      requestOff("Zidoo Movies")
    elseif strCommand ~= "DEVICE_SELECTED" and strCommand ~= "DEVICE_DESELECTED" then
      handlePlayerCommand(strCommand, tParams)
    end
    return
  end

  local nav = Navigators[navId]
  if not nav then
    nav = Navigator.new(navId)
    Navigators[navId] = nav
  end
  nav.roomId = tonumber(tParams.ROOMID) or tonumber(tParams.ROOM_ID) or nav.roomId
  local seq = tParams.SEQ

  local handler = Navigator[strCommand]
  if type(handler) ~= "function" or strCommand == "new" then
    if not unhandled["nav:" .. strCommand] then
      unhandled["nav:" .. strCommand] = true
      logDebug("Unhandled navigator command " .. strCommand)
    end
    dataReceived(navId, seq, "")
    return
  end

  local ok, ret = pcall(handler, nav, seq, args)
  if not ok then
    logInfo("Navigator " .. strCommand .. " failed: " .. tostring(ret))
    dataReceivedError(navId, seq, tostring(ret))
  elseif ret ~= nil then
    dataReceived(navId, seq, ret)
  end
end

local function dumpSample()
  Zidoo.get("ZidooPoster/v2/getAggregations?start=0&count=3&type=0", function(data, err)
    print("Zidoo getAggregations sample (" .. tostring(err or "ok") .. "):")
    local ok, s = pcall(function() return JSON:encode_pretty(data) end)
    print(ok and s or tostring(data))
    local first = rawList(data)[1]
    if first and first.id then
      Zidoo.get("ZidooPoster/v2/getDetail?id=" .. tostring(first.id), function(d2, e2)
        print("Zidoo getDetail sample (" .. tostring(e2 or "ok") .. "):")
        local ok2, s2 = pcall(function() return JSON:encode_pretty(d2) end)
        print(ok2 and s2 or tostring(d2))
      end)
    end
  end)
end

local ACTIONS = {
  TestConnection = function() testConnection() pollStatus() end,
  RefreshLibrary = function()
    Library.clear()
    Library.get(moviesKey(), function() updateLibraryStatus() end, true)
  end,
  DumpSample = dumpSample,
  ClearSearchHistory = function() PersistData.searchHistory = {} end,
  WakeZidoo = function() lastWake = 0; WakeZidoo("Composer action") end,
}

function ExecuteCommand(strCommand, tParams)
  tParams = tParams or {}
  if strCommand == "LUA_ACTION" then
    local a = ACTIONS[tParams.ACTION or ""]
    if a then a() end
    return
  end
  if strCommand == "Play Library Item By ID" then
    StartLibraryPlay(tParams.ID, tParams.ROOM_ID, nil)
  elseif strCommand == "Send Zidoo Key" then
    local key = tostring(tParams.KEY or "")
    if key ~= "" then
      if not key:match("^Key%.") then key = KEYS[key] or ("Key." .. key) end
      Zidoo.sendKey(key)
    end
  end
end

-------------------------------------------------------------------------------
-- Poster display (optional, off by default)
--
-- The Zidoo poster display (github.com/Dillonmartine/ZidooPosterV2) lets people
-- pick a movie on their phone. When "Poster Display Requests" is ON this driver
-- listens for that one command and starts the movie like a tap in Navigator:
-- room on, Zidoo selected, played once. "Movie Requested From Phone" fires first,
-- for lights and scenes.
--
--   GET /play?id=123&title=Alien     start a movie
--   GET /ping                        connection test
-- Both need the header  X-Poster-Key: <Poster Display Key>
-------------------------------------------------------------------------------

local Poster = { buffers = {}, port = nil, wrong = 0, lockedUntil = 0, lastId = nil, lastAt = -1000 }
local POSTER_MAX_REQUEST = 4096
local POSTER_WRONG_KEYS, POSTER_LOCK_S = 10, 60

local function posterStatus(text) updateProperty("Poster Display Status", text) end

local function newPosterKey()
  local ok, id = pcall(function() return C4:UUID("Random") end)
  local key = ok and type(id) == "string" and id:gsub("[^%w]", ""):lower():sub(1, 20) or ""
  if #key < 20 then
    math.randomseed(os.time() + (tonumber(C4:GetDeviceID()) or 0) * 7919)
    local chars = "abcdefghijkmnpqrstuvwxyz23456789"
    key = ""
    for _ = 1, 20 do
      local n = math.random(#chars)
      key = key .. chars:sub(n, n)
    end
  end
  if Properties then Properties["Poster Display Key"] = key end
  updateProperty("Poster Display Key", key)
end

local POSTER_REASON = { [200] = "OK", [400] = "Bad Request", [401] = "Unauthorized", [404] = "Not Found",
  [409] = "Conflict", [429] = "Too Many Requests" }

-- Answers {"field":"text"} and hangs up once it has had time to leave.
local function posterReply(handle, code, field, text)
  text = tostring(text):gsub('[%c"\\]', function(c) return string.format("\\u%04x", c:byte()) end)
  local body = '{"' .. field .. '":"' .. text .. '"}'
  C4:ServerSend(handle, "HTTP/1.1 " .. code .. " " .. (POSTER_REASON[code] or "Error")
    .. "\r\nContent-Type: application/json\r\nContent-Length: " .. #body .. "\r\nConnection: close\r\n\r\n" .. body)
  setTimer(500, function() pcall(function() C4:ServerCloseClient(handle) end) end)
end

local function urlDecode(s)
  return (s:gsub("+", " "):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function posterRequest(handle, text)
  local method, target = text:match("^(%u+) (%S+) HTTP/1%.%d\r\n")
  if method ~= "GET" then return posterReply(handle, 400, "error", "Unusable request") end
  if now() < Poster.lockedUntil then return posterReply(handle, 429, "error", "Too many wrong keys. Wait a minute.") end

  local given
  for name, value in text:gmatch("\r\n([%w%-]+):[ \t]*([^\r\n]*)") do
    if name:lower() == "x-poster-key" then given = value end
  end
  local key = prop("Poster Display Key", "")
  if key == "" or given ~= key then
    Poster.wrong = Poster.wrong + 1
    if Poster.wrong >= POSTER_WRONG_KEYS then
      Poster.wrong, Poster.lockedUntil = 0, now() + POSTER_LOCK_S
    end
    logInfo("Refused a poster display request with a wrong key")
    return posterReply(handle, 401, "error", "Wrong key")
  end
  Poster.wrong = 0

  local path, query = target:match("^([^?]*)%??(.*)$")
  if path == "/ping" then
    posterStatus("Connected")
    return posterReply(handle, 200, "driver", DRIVER_VERSION)
  elseif path ~= "/play" then
    return posterReply(handle, 404, "error", "Not found")
  end

  local args = {}
  for k, v in query:gmatch("([^&=]+)=([^&]*)") do args[k] = urlDecode(v) end
  if not tostring(args.id or ""):match("^%d+$") then
    return posterReply(handle, 400, "error", "Unusable movie id")
  end
  local room = tonumber(tostring(prop("Poster Display Room", "")):match("%d+"))
  if not room then
    return posterReply(handle, 409, "error", "Choose the Poster Display Room in the Zidoo Movies driver in Composer.")
  end
  -- Answer first: starting a movie can keep the driver busy for a moment.
  posterReply(handle, 200, "start", "control4")
  if args.id == Poster.lastId and now() - Poster.lastAt < PLAY_GUARD_S then
    logDebug("Ignoring a repeated phone request for " .. args.id)
    return
  end
  Poster.lastId, Poster.lastAt = args.id, now()
  local title = (args.title or ""):gsub("%c", " "):sub(1, 120)
  posterStatus("Requested: " .. (title ~= "" and title or args.id))
  fireEvent("Movie Requested From Phone")
  StartLibraryPlay(args.id, room, nil, title ~= "" and title or nil)
end

function OnServerDataIn(handle, data)
  local text = (Poster.buffers[handle] or "") .. (data or "")
  if #text > POSTER_MAX_REQUEST then
    Poster.buffers[handle] = nil
    posterReply(handle, 400, "error", "Request too long")
    return
  end
  if not text:find("\r\n\r\n", 1, true) then
    Poster.buffers[handle] = text   -- the rest is still on its way
    return
  end
  Poster.buffers[handle] = nil
  local ok, err = pcall(posterRequest, handle, text)
  if not ok then logInfo("Poster display request failed: " .. tostring(err)) end
end

function OnServerConnectionStatusChanged(handle, port, status)
  if status ~= "ONLINE" then Poster.buffers[handle] = nil end
end

function OnServerStatusChanged(port, status)
  if status == "ONLINE" then posterStatus("Listening on port " .. tostring(port))
  elseif Poster.port then posterStatus("Not listening (" .. tostring(status) .. ")") end
end

-- Opens or closes the listener to match the properties.
local function setupPoster()
  if Poster.port then
    local old = Poster.port
    Poster.port, Poster.buffers = nil, {}
    pcall(function() C4:DestroyServer(old) end)
  end
  if prop("Poster Display Requests", "OFF") ~= "ON" then
    posterStatus("Off")
    return
  end
  if prop("Poster Display Key", "") == "" then newPosterKey() end
  Poster.port = propNum("Poster Display Port", 8377)
  posterStatus("Opening port " .. Poster.port)
  C4:CreateServer(Poster.port)
end

function OnPropertyChanged(strProperty)
  if strProperty == "IP Address" or strProperty == "API Port" or strProperty == "API Key (PSK)" then
    Library.clear()
    conn.online = false
    testConnection()
    schedulePoll(1)
  elseif strProperty == "Movies Tab Shows" or strProperty == "Library Cache (minutes)" then
    Library.clear()
  elseif strProperty == "Wake On LAN Broadcast" then
    setupWol()
  elseif strProperty == "Hide Virtual Switcher" then
    hideSwitcher()
  elseif strProperty == "Poster Display Requests" or strProperty == "Poster Display Port"
    or strProperty == "Poster Display Key" then
    setupPoster()
  end
end

local hideTimer = nil

function OnDriverInit()
  pcall(function() C4:urlSetTimeout(15) end)
end

function OnDriverLateInit()
  updateProperty("Driver Version", DRIVER_VERSION)
  if prop("IP Address", "") == "" then
    updateProperty("Connection Status", "Not configured - set IP Address")
  else
    testConnection()
  end
  schedulePoll(2)
  setupWol()
  hideSwitcher()
  hideTimer = setTimer(10 * 60 * 1000, hideSwitcher, true)
  setupPoster()
end

function OnDriverDestroyed()
  player.pollTimer = cancelTimer(player.pollTimer)
  hideTimer = cancelTimer(hideTimer)
  stopRepeat()
  clearLaunch()
  if Poster.port then pcall(function() C4:DestroyServer(Poster.port) end) end
end
