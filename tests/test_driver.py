"""Run the Zidoo driver in Lua 5.1 (lupa) against a stubbed Control4 API and a
fake Zidoo HTTP API. Stub adapted from HomelabEngineer/Kodi-Control4-Driver (MIT)."""
import json
import os
import re
import sys
import xml.etree.ElementTree as ET
from urllib.parse import urlparse, parse_qs

from lupa import lua51

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
SRC = os.path.join(ROOT, "src")

STUB = r"""
local py = ...
CLOCK_MS = 0
local timers, timerSeq = {}, 0
os.time = function(t) if t then return 0 end return math.floor(CLOCK_MS / 1000) + 1800000000 end
local Timer = {} Timer.__index = Timer
function Timer:Cancel() self.cancelled = true return nil end
function C4TEST_advance(ms)
  local target = CLOCK_MS + ms
  while true do
    local best
    for _, t in ipairs(timers) do
      if not t.cancelled and t.due <= target and (best == nil or t.due < best.due or (t.due == best.due and t.seq < best.seq)) then best = t end
    end
    if not best then break end
    CLOCK_MS = math.max(CLOCK_MS, best.due)
    if best.rep then best.due = best.due + best.ms else best.cancelled = true end
    local ok, err = pcall(best.fn, best)
    if not ok then py.error("timer error: " .. tostring(err)) end
  end
  CLOCK_MS = target
end
C4 = {}
function C4:SetTimer(ms, fn, rep)
  timerSeq = timerSeq + 1
  local t = setmetatable({ due = CLOCK_MS + ms, ms = ms, fn = fn, rep = rep and true or false, seq = timerSeq }, Timer)
  table.insert(timers, t) return t
end
function C4:UpdateProperty(name, value) Properties[name] = value; py.property(name, tostring(value)) end
function C4:SendToProxy(binding, cmd, params, kind) py.to_proxy(binding, cmd, params) end
function C4:SendToDevice(id, cmd, params) py.to_device(id, cmd, params) end
function C4:GetDeviceID() return 1001 end
function C4:GetBoundConsumerDevices(dev, binding) return py.bound(binding) end
function C4:FireEvent(name) py.event(name) end
function C4:JsonDecode(s) return py.json_decode(s) end
function C4:ParseXml(s) return py.parse_xml(s) end
function C4:urlSetTimeout(s) end
function C4:urlGet(url, headers, flag, cb) py.url_get(url, headers, cb) end
function C4:GetDevicesByC4iName(n) return py.rooms() end
function C4:GetDeviceDisplayName(id) return py.dev_name(id) end
function C4:GetDeviceVariable(dev, var) return py.room_var(dev, var) end
function C4:CreateNetworkConnection(b, addr, kind) py.net("create", addr) end
function C4:NetConnect(b, port, kind) py.net("connect", port); OnConnectionStatusChanged(b, port, "ONLINE") end
function C4:NetDisconnect(b, port, kind) py.net("disconnect", port); OnConnectionStatusChanged(b, port, "OFFLINE") end
function C4:SendToNetwork(b, port, data) py.net("send", (data:gsub(".", function(c) return string.format("%02x", c:byte()) end))) end
function C4:CreateServer(port) py.server("create", port) OnServerStatusChanged(port, "ONLINE") end
function C4:DestroyServer(port) py.server("destroy", port) end
function C4:ServerSend(handle, data) py.server("send", data) end
function C4:ServerCloseClient(handle) py.server("close", handle) end
print = function(...)
  local t = {}
  for i = 1, select("#", ...) do t[#t + 1] = tostring(select(i, ...)) end
  py.log(table.concat(t, " "))
end
"""

PLAYER_PROXY, SWITCH_PROXY, MSP_PROXY_DEV = 1011, 1012, 1013


def make_library(n_movies=120):
    movies = [{"id": i, "name": f"Movie {i:03d} & <Friends>", "type": 1, "aggregationId": 0,
               "releaseDate": f"{1990 + i % 30}-05-01", "voteAverage": round((i % 90) / 10, 1)}
              for i in range(1, n_movies + 1)]
    shows = [{"id": 5000 + s, "name": f"Show {s}", "type": 2} for s in range(1, 4)]
    return movies, shows


class Fake:
    def __init__(self, movie_filter_works=True):
        self.movies, self.shows = make_library()
        self.movie_filter_works = movie_filter_works
        self.online = True
        self.requests = []
        self.queue = []
        self.play_state = None  # None | 1 playing | 2 paused
        self.search_works = True
        self.asleep = False
        self.play_fails = False
        self.collection = {"id": 7001, "name": "Alien Collection", "type": 3}
        self.collection_members = [
            {"id": 901, "name": "Aliens", "type": 1, "releaseDate": "1986-07-18"},
            {"id": 902, "name": "Alien: Romulus", "type": 1, "releaseDate": "2024-08-16"},
            {"id": 900, "name": "Alien", "type": 1, "releaseDate": "1979-05-25"},
        ]
        self.played = []

    def handle(self, url):
        u = urlparse(url)
        if self.asleep:
            return None
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        path = u.path.lstrip("/")
        self.requests.append((path, q))
        if path == "ZidooControlCenter/getModel":
            return {"status": 200, "model": "Z9X Pro", "firmware": "6.4.42", "net_mac": "80:0a:80:12:34:56"}
        if path == "ZidooPoster/v2/getAggregations":
            t = int(q["type"])
            if t == 12:
                return {"status": 200, "data": (self.movies + [self.collection]) if self.movie_filter_works else []}
            if t == 3:
                return {"status": 200, "data": [self.collection]}
            if t == 0:
                return {"status": 200, "array": self.movies + self.shows}
            if t == 4:
                return {"status": 200, "data": self.shows}
            if t == 9:
                return {"status": 200, "data": self.movies[:5]}
            return {"status": 200, "data": []}
        if path == "ZidooPoster/v2/searchAggregation":
            if not self.search_works:
                return {"status": 404}
            ql, t = q["q"].lower(), int(q["type"])
            mv = [{"aggregation": m} for m in self.movies if ql in m["name"].lower()]
            tv = [{"aggregation": x} for x in self.shows if ql in x["name"].lower()]
            out = {"status": 200, "key": q["q"]}
            if t in (0, 1):
                out["movies"] = mv
            if t in (0, 2):
                out["tvs"] = tv
            return out
        if path == "ZidooPoster/getCollection":
            i = int(q["id"])
            if i == 7001:
                return {"status": 200, "type": 3, "name": "Alien Collection", "data": self.collection_members}
            if 5000 < i < 6000:  # show -> seasons
                return {"status": 200, "type": 2, "name": "Show",
                        "data": [{"id": i * 10 + s, "name": f"Season {s}", "type": 4} for s in (1, 2)]}
            if i > 50000:  # season -> episodes via getDetail
                return {"status": 200, "type": 4, "data": []}
            return {"status": 200, "type": 1, "data": [{"id": i + 1, "type": 0, "aggregationId": i + 70000, "name": "file"}]}
        if path == "ZidooPoster/v2/getDetail":
            i = int(q["id"])
            if i == 900:
                return {"status": 200, "data": {"info": {"title": "Alien", "introduction": "In space no one can hear you scream.",
                        "first": {"year": "1979"}, "vote_average": "8.5", "duration": 7020000,
                        "genreList": ["Horror", "Sci-Fi"], "director": "Ridley Scott",
                        "actors": [{"name": "Sigourney Weaver"}, {"name": "Tom Skerritt"}]}}}
            if i == 7001:
                return {"status": 200, "aggregation": {"name": "Alien Collection", "overview": "Four films."}}
            if i > 50000:
                return {"aggregations": [
                    {"id": i * 10 + e, "name": f"Ep {e}", "type": 5,
                     "aggregation": {"episodeNumber": e, "seasonNumber": i % 10}} for e in (3, 1, 2)]}
            return {"aggregation": {"name": f"Movie {i:03d}", "overview": "A plot.", "tagLine": "Tag!",
                                    "releaseDate": "2001-01-01", "voteAverage": 7.5,
                                    "genres": [{"name": "Drama"}, {"name": "Action"}]}}
        if path == "ZidooPoster/PlayVideo":
            self.played.append(int(q["id"]))
            if self.play_fails:
                return {"status": 500}
            self.play_state = 1
            return {"status": 200}
        if path == "ZidooVideoPlay/getPlayStatus":
            if self.play_state is None:
                return {"status": 806}
            return {"status": 200, "video": {"status": self.play_state, "title": "Movie 007"}}
        if path == "ZidooVideoPlay/changeStatus":
            self.play_state = 1 if q["status"] == "1" else 2
            return {"status": 200}
        if path == "ZidooControlCenter/RemoteControl/sendkey":
            if q["key"] == "Key.MediaStop":
                self.play_state = None
            return {"status": 200}
        return {"status": 404}


class Harness:
    def __init__(self, props=None, fake=None):
        self.fake = fake or Fake()
        self.props_log, self.proxy, self.events, self.logs, self.devices = {}, [], [], [], []
        self.room_current = {}
        self.lua = lua51.LuaRuntime(unpack_returned_tuples=True)
        lua = self.lua
        lua.execute('package.path = "%s/?.lua;" .. package.path' % SRC)
        p = {
            "IP Address": "10.0.0.60", "API Port": "9529", "API Key (PSK)": "", "Movie Tap Action": "Play Movie",
            "Movies Tab Shows": "Movies Only", "Poster Size": "Small (Halo)",
            "Turn Room On When Playing From Library": "ON", "Play Delay After Room On (seconds)": "4", "Play Delay After Source Change (seconds)": "1",
            "Library Play Timeout (seconds)": "30", "Library Cache (minutes)": "10", "Status Poll (seconds)": "5",
            "Power Off Mode": "Standby", "Stop Playback When Room Turns Off": "OFF",
            "Hide Virtual Switcher": "ON", "Debug Mode": "ON",
        }
        p.update(props or {})
        t = lua.table()
        for k, v in p.items():
            t[k] = v
        lua.globals().Properties = t
        lua.eval("function(...) " + STUB + " end")(self._hooks())
        with open(os.path.join(SRC, "driver.lua"), encoding="utf-8") as f:
            lua.execute(f.read())

    def to_lua(self, o):
        if isinstance(o, dict):
            t = self.lua.table()
            for k, v in o.items():
                t[k] = self.to_lua(v)
            return t
        if isinstance(o, list):
            t = self.lua.table()
            for i, v in enumerate(o, 1):
                t[i] = self.to_lua(v)
            return t
        return o

    @staticmethod
    def to_py(t):
        if t is None or isinstance(t, (str, int, float, bool)):
            return t
        try:
            return {k: Harness.to_py(v) for k, v in t.items()}
        except AttributeError:
            return t

    def _hooks(self):
        h = self.lua.table()
        me = self

        def err(s):
            raise RuntimeError(s)

        def log(s):
            me.logs.append(s)
            if os.environ.get("VERBOSE"):
                print("  lua:", s)

        def url_get(url, headers, cb):
            me.last_headers = Harness.to_py(headers)
            me.fake.queue.append((url, cb))

        h.log = log
        h.error = err
        h.property = lambda k, v: me.props_log.__setitem__(k, v)
        h.to_proxy = lambda b, c, p: me.proxy.append((b, c, Harness.to_py(p)))
        h.to_device = lambda d, c, p: me.devices.append((d, c, Harness.to_py(p)))
        h.bound = lambda b: me.to_lua({5001: {MSP_PROXY_DEV: "Zidoo Movies"}, 5002: {PLAYER_PROXY: "Zidoo"}, 5003: {SWITCH_PROXY: "Switch"}}.get(b, {}))
        h.event = lambda n: me.events.append(n)
        h.json_decode = lambda s: me.to_lua(json.loads(s))
        h.parse_xml = lambda s: me._parse_xml(s)
        h.url_get = url_get
        h.rooms = lambda: me.to_lua({33: "Theater", 34: "Living"})
        h.dev_name = lambda i: {2001: "Theater Halo", 2002: "Living Room iPhone"}.get(int(i), "")
        h.room_var = lambda d, v: str(me.room_current.get(d, ""))
        me.net = []
        me.server = []
        h.server = lambda kind, v: me.server.append((kind, v))
        h.net = lambda kind, v: me.net.append((kind, v))
        return h

    def _parse_xml(self, s):
        root = ET.fromstring(s)
        nodes = [{"Name": c.tag, "Attributes": dict(c.attrib), "Value": c.text or ""} for c in root]
        return self.to_lua({"Name": root.tag, "ChildNodes": nodes})

    def pump(self):
        n = 0
        while self.fake.queue:
            url, cb = self.fake.queue.pop(0)
            n += 1
            resp = None if not self.fake.online else self.fake.handle(url)
            if resp is None:
                cb(1, "", 0, self.lua.table(), "Connection refused")
                continue
            cb(1, json.dumps(resp), 200, self.lua.table(), "")
        return n

    def advance(self, ms):
        done = 0
        while done < ms:
            d = min(100, ms - done)
            self.lua.globals().C4TEST_advance(d)
            self.pump()
            done += d

    def call(self, fn, *args):
        return self.lua.globals()[fn](*[self.to_lua(a) if isinstance(a, (dict, list)) else a for a in args])

    def start(self):
        self.call("OnDriverInit")
        self.call("OnDriverLateInit")
        self.pump()

    def nav(self, command, seq, args=None, room=33, nav_id="nav-1"):
        x = "<args>" + "".join(f'<arg name="{k}">{v}</arg>' for k, v in (args or {}).items()) + "</args>"
        self.call("ReceivedFromProxy", 5001, command, {"NAVID": nav_id, "SEQ": str(seq), "ROOMID": str(room), "ARGS": x})
        for _ in range(6):
            self.pump()
        for b, c, p in reversed(self.proxy):
            if c == "DATA_RECEIVED" and str(p.get("SEQ")) == str(seq):
                return p
        return None

    def keys(self):
        return [q["key"] for path, q in self.fake.requests if path.endswith("sendkey")]


def parse_list(data):
    root = ET.fromstring(data)
    assert root.tag == "List", data[:200]
    items = []
    for it in root.findall("item"):
        d = {c.tag: c.text for c in it if c.tag != "image_list"}
        d["images"] = [i.text for i in it.findall("image_list")]
        items.append(d)
    return int(root.get("length")), items


TESTS = []


def test(fn):
    TESTS.append(fn)
    return fn


@test
def connects_and_reports_model():
    h = Harness()
    h.start()
    assert h.props_log.get("Zidoo Model") == "Z9X Pro (6.4.42)", h.props_log
    assert h.props_log.get("Connection Status") == "Online"
    assert h.props_log.get("Driver Version") == "1.11.1"
    # switcher hidden in both rooms
    hides = [d for d in h.devices if d[1] == "SET_DEVICE_HIDDEN_STATE"]
    assert len(hides) == 2 and hides[0][2]["DEVICE_ID"] == SWITCH_PROXY


@test
def movies_tab_pages_with_posters():
    h = Harness()
    h.start()
    p = h.nav("Browse", 1, {"screenId": "MoviesScreen", "tabId": "Movies", "start": 0, "count": 50})
    total, items = parse_list(p["DATA"])
    assert total == 121 and len(items) == 50
    assert items[0]["title"] == "Movie 001 & <Friends>"
    assert items[0]["itemType"] == "movie" and items[0]["default_action"] == "PlayMovie"
    assert items[0]["images"][0] == "http://10.0.0.60:9529/ZidooPoster/v2/getPoster?id=1&w=200&h=300"
    assert "★" in items[0]["subtitle"] and "1991" in items[0]["subtitle"]
    p = h.nav("Browse", 2, {"screenId": "MoviesScreen", "start": 100, "count": 50})
    total, items = parse_list(p["DATA"])
    assert total == 121 and len(items) == 21
    # second page served from cache: only one aggregations request
    aggs = [r for r in h.fake.requests if r[0].endswith("getAggregations")]
    assert len(aggs) == 1, aggs


@test
def movie_filter_falls_back_to_all():
    h = Harness(fake=Fake(movie_filter_works=False))
    h.start()
    total, items = parse_list(h.nav("Browse", 1, {"screenId": "MoviesScreen", "start": 0, "count": 500})["DATA"])
    assert total == 123
    assert items[-1]["itemType"] == "folder" and items[-1]["isLink"] == "true"


@test
def tv_drilldown_to_sorted_episodes():
    h = Harness()
    h.start()
    _, shows = parse_list(h.nav("Browse", 1, {"screenId": "TvScreen", "tabId": "TV", "start": 0, "count": 50})["DATA"])
    assert shows[0]["id"] == "c:5001" and shows[0]["itemType"] == "folder"
    assert h.nav("SelectItem", 2, {"id": "c:5001", "itemType": "folder"})["DATA"] == "<NextScreen>BrowseScreen</NextScreen>"
    _, seasons = parse_list(h.nav("Browse", 3, {"screenId": "BrowseScreen", "id": "c:5001", "start": 0, "count": 50})["DATA"])
    assert [s["title"] for s in seasons] == ["Season 1", "Season 2"]
    _, eps = parse_list(h.nav("Browse", 4, {"screenId": "BrowseScreen", "id": seasons[0]["id"], "start": 0, "count": 50})["DATA"])
    assert [e["title"] for e in eps] == ["Ep 1", "Ep 2", "Ep 3"], eps
    assert eps[0]["itemType"] == "movie" and eps[0]["subtitle"].startswith("S01E01")


@test
def details_screen():
    h = Harness()
    h.start()
    h.nav("Browse", 1, {"screenId": "MoviesScreen", "start": 0, "count": 10})
    d = h.nav("GetDetails", 2, {"id": "7", "itemType": "movie"})["DATA"]
    root = ET.fromstring(d)
    assert root.findtext("title") == "Movie 007"
    assert root.findtext("subtitle") == "Drama, Action"
    assert root.findtext("release_date") == "2001"
    assert "Tag!" in root.findtext("description") and "A plot." in root.findtext("description")
    assert root.findtext("image").endswith("getPoster?id=7&w=400&h=600")


@test
def play_selects_room_then_plays_resolved_video():
    h = Harness()
    h.start()
    h.nav("Browse", 1, {"screenId": "MoviesScreen", "start": 0, "count": 10})
    assert h.nav("PlayMovie", 2, {"id": "7", "itemType": "movie"})["DATA"] == "<NextScreen>#nowplaying</NextScreen>"
    sel = [d for d in h.devices if d[1] == "SELECT_VIDEO_DEVICE"]
    assert sel == [(33, "SELECT_VIDEO_DEVICE", {"deviceid": PLAYER_PROXY})], sel
    assert "Movie Selected" in h.events
    h.advance(3000)
    assert h.fake.played == []          # still waiting for the TV/AVR to settle
    h.advance(1500)
    assert h.fake.played == [70007], h.fake.played
    h.advance(6000)
    assert "Playback Started" in h.events
    assert h.props_log["Now Playing"] == "Movie 007"


@test
def play_skips_delay_when_room_already_on_zidoo():
    h = Harness()
    h.start()
    h.room_current[33] = PLAYER_PROXY
    h.nav("PlayMovie", 1, {"id": "9", "itemType": "movie"})
    h.advance(500)
    assert h.fake.played == [70009]
    assert not [d for d in h.devices if d[1] == "SELECT_VIDEO_DEVICE"]


@test
def play_retries_until_zidoo_wakes():
    h = Harness()
    h.start()
    h.fake.online = False
    h.nav("PlayMovie", 1, {"id": "9", "itemType": "movie"})
    h.advance(10000)
    assert h.fake.played == []
    h.fake.online = True
    h.advance(4000)
    assert h.fake.played == [70009]
    assert [k for k, v in h.net if k == "send"] and "Key.PowerOn" not in h.keys()


@test
def play_gives_up_and_notifies():
    h = Harness()
    h.start()
    h.fake.online = False
    h.nav("PlayMovie", 1, {"id": "9", "itemType": "movie"})
    h.advance(40000)
    notes = [p for b, c, p in h.proxy if c == "SEND_EVENT"]
    assert notes and "start item 9" in notes[-1]["EVTARGS"]
    h.fake.online = True
    h.advance(10000)
    assert h.fake.played == []


@test
def remote_keys_and_hold_repeat():
    h = Harness()
    h.start()
    for cmd in ("UP", "ENTER", "CANCEL", "MENU", "NUMBER_5", "PROGRAM_A", "GUIDE"):
        h.call("ReceivedFromProxy", 5002, cmd, {})
    h.pump()
    assert h.keys() == ["Key.Up", "Key.Ok", "Key.Back", "Key.Menu", "Key.Number_5", "Key.UserDefine_A", "Key.Home"]
    h.fake.requests.clear()
    h.call("ReceivedFromProxy", 5002, "START_DOWN", {})
    h.advance(1000)
    h.call("ReceivedFromProxy", 5002, "STOP_DOWN", {})
    n = len(h.keys())
    h.advance(1000)
    assert n >= 4 and len(h.keys()) == n and set(h.keys()) == {"Key.Down"}


@test
def room_buttons_on_movie_service_reach_zidoo():
    h = Harness()
    h.start()
    h.call("ReceivedFromProxy", 5001, "LEFT", {"ROOM_ID": "33"})
    h.call("ReceivedFromProxy", 5001, "DEVICE_SELECTED", {"ROOM_ID": "33"})
    h.pump()
    assert h.keys() == ["Key.Left"]


@test
def pause_resume_events_via_status():
    h = Harness()
    h.start()
    h.fake.play_state = 1
    h.advance(6000)
    assert h.props_log["Player State"] == "playing"
    h.call("ReceivedFromProxy", 5002, "PAUSE", {})
    h.advance(2000)
    assert h.fake.play_state == 2 and h.props_log["Player State"] == "paused"
    h.call("ReceivedFromProxy", 5002, "PAUSE", {})  # toggles back
    h.advance(2000)
    h.call("ReceivedFromProxy", 5002, "STOP", {})
    h.advance(6000)
    assert h.events[-3:] == ["Playback Paused", "Playback Resumed", "Playback Stopped"], h.events


@test
def off_puts_zidoo_in_standby_when_room_is_off():
    h = Harness()
    h.start()
    h.call("ReceivedFromProxy", 5002, "OFF", {})
    h.advance(1000)
    assert h.keys() == []
    h.advance(3000)
    assert h.keys() == ["Key.PowerOn.Standby"]


@test
def switch_acknowledges_input():
    h = Harness()
    h.start()
    h.call("ReceivedFromProxy", 5003, "SET_INPUT", {"INPUT": "1001", "OUTPUT": "2000"})
    cmds = [c for b, c, p in h.proxy if b == 5003]
    assert cmds == ["INPUT_CHANGED", "INPUT_OUTPUT_CHANGED"]


@test
def unreachable_shows_retry_item():
    h = Harness()
    h.start()
    h.fake.online = False
    total, items = parse_list(h.nav("Browse", 1, {"screenId": "MoviesScreen", "start": 0, "count": 50})["DATA"])
    assert items[0]["isHeader"] == "true" and items[1]["id"] == "retry"
    h.fake.online = True
    assert h.nav("SelectItem", 2, {"id": "retry", "itemType": "action"})["DATA"] == "<RefreshScreen>true</RefreshScreen>"
    total, items = parse_list(h.nav("Browse", 3, {"screenId": "MoviesScreen", "start": 0, "count": 50})["DATA"])
    assert total == 121


@test
def more_tab_links():
    h = Harness()
    h.start()
    total, items = parse_list(h.nav("Browse", 1, {"screenId": "MoreScreen", "start": 0, "count": 50})["DATA"])
    assert [i["id"] for i in items][:3] == ["f:favorite", "f:unwatched", "f:collections"]
    total, items = parse_list(h.nav("Browse", 2, {"screenId": "BrowseScreen", "id": "f:all", "start": 0, "count": 5})["DATA"])
    assert total == 123


@test
def programming_commands():
    h = Harness()
    h.start()
    h.call("ExecuteCommand", "Send Zidoo Key", {"KEY": "MENU"})
    h.call("ExecuteCommand", "Send Zidoo Key", {"KEY": "Key.Home"})
    h.pump()
    assert h.keys() == ["Key.Menu", "Key.Home"]
    h.call("ExecuteCommand", "Play Library Item By ID", {"ID": "12", "ROOM_ID": ""})
    h.advance(1000)
    assert h.fake.played == [70012]
    h.call("ExecuteCommand", "LUA_ACTION", {"ACTION": "DumpSample"})
    h.pump()
    h.pump()
    assert any("getAggregations sample" in l for l in h.logs)


@test
def psk_header_sent():
    h = Harness(props={"API Key (PSK)": "abc"})
    h.start()
    assert h.last_headers.get("X-Auth-PSK") == "abc", h.last_headers


@test
def search_uses_zidoo_api_with_filters():
    h = Harness()
    h.start()
    total, items = parse_list(h.nav("SearchResults", 1, {"search": "movie 01", "search_filter": "movie", "start": 0, "count": 5})["DATA"])
    assert total == 10 and len(items) == 5, (total, len(items))   # Movie 010-019
    assert items[0]["title"].startswith("Movie 010") and items[0]["itemType"] == "movie"
    req = [r for r in h.fake.requests if r[0].endswith("searchAggregation")][-1][1]
    assert req["q"] == "movie 01" and req["type"] == "1"
    # second page from cache, no new request
    n = len(h.fake.requests)
    total, items = parse_list(h.nav("SearchResults", 2, {"search": "movie 01", "search_filter": "movie", "start": 5, "count": 5})["DATA"])
    assert len(items) == 5 and len(h.fake.requests) == n
    total, items = parse_list(h.nav("SearchResults", 3, {"search": "show", "search_filter": "all", "start": 0, "count": 50})["DATA"])
    assert total == 3 and items[0]["itemType"] == "folder" and items[0]["id"] == "c:5001"
    # results drill down like any folder
    _, seasons = parse_list(h.nav("Browse", 4, {"screenId": "BrowseScreen", "id": "c:5001", "start": 0, "count": 50})["DATA"])
    assert seasons[0]["title"] == "Season 1"


@test
def search_falls_back_to_local_titles():
    f = Fake()
    f.search_works = False
    h = Harness(fake=f)
    h.start()
    total, items = parse_list(h.nav("SearchResults", 1, {"search": "SHOW 2", "search_filter": "tvshow", "start": 0, "count": 50})["DATA"])
    assert total == 1 and items[0]["title"] == "Show 2"
    total, items = parse_list(h.nav("SearchResults", 2, {"search": "show 2", "search_filter": "movie", "start": 0, "count": 50})["DATA"])
    assert items[0]["isHeader"] == "true" and "No matches" in items[0]["title"]


@test
def search_history_and_empty_query():
    h = Harness()
    h.start()
    _, items = parse_list(h.nav("SearchResults", 1, {"search": "  ", "search_filter": "all", "start": 0, "count": 5})["DATA"])
    assert items[0]["isHeader"] == "true"
    for i, q in enumerate(["alien", "Batman", "ALIEN"]):
        h.nav("SearchResults", 10 + i, {"search": q, "search_filter": "all", "start": 0, "count": 5})
    hist = ET.fromstring(h.nav("GetSearchHistory", 20, {"filter": "all"})["DATA"])
    assert [n.findtext("name") for n in hist.findall("item")] == ["ALIEN", "Batman"]
    h.call("ExecuteCommand", "LUA_ACTION", {"ACTION": "ClearSearchHistory"})
    hist = ET.fromstring(h.nav("GetSearchHistory", 21, {"filter": "all"})["DATA"])
    assert hist.findall("item") == []


@test
def search_offline_offers_retry():
    h = Harness()
    h.start()
    h.fake.online = False
    _, items = parse_list(h.nav("SearchResults", 1, {"search": "x", "search_filter": "all", "start": 0, "count": 5})["DATA"])
    assert items[1]["id"] == "retry"


@test
def driver_xml_declares_search():
    import subprocess
    subprocess.check_call([sys.executable, os.path.join(ROOT, "tools", "gen_xml.py")], stdout=subprocess.DEVNULL)
    root = ET.parse(os.path.join(SRC, "driver.xml")).getroot()
    ui = root.find("capabilities/UI")
    assert root.findtext("capabilities/ui_selects_device") == "False"
    filters = [f.findtext("Id") for f in ui.findall("Search/Filters/SearchFilter")]
    assert filters == ["all", "movie", "tvshow", "collection"]
    screens = {s.findtext("Id"): s for s in ui.iter("Screen")}
    params = {p.findtext("Name"): p.findtext("Type") for p in screens["SearchResultsScreen"].iter("Param")}
    assert params["search"] == "SEARCH" and params["search_filter"] == "SEARCH_FILTER"


@test
def on_never_toggles_an_awake_zidoo():
    h = Harness()
    h.start()
    h.call("ReceivedFromProxy", 5002, "ON", {})
    h.call("ReceivedFromProxy", 5001, "ON", {"ROOM_ID": "33"})
    h.advance(5000)
    assert "Key.PowerOn" not in h.keys(), h.keys()
    assert not [n for n in h.net if n[0] == "send"]


@test
def on_wakes_sleeping_zidoo_with_wol_learned_mac():
    h = Harness()
    h.start()   # learns MAC from getModel
    assert h.props_log.get("MAC Address (Wake On LAN)") == "80:0A:80:12:34:56"
    h.fake.asleep = True
    h.call("ReceivedFromProxy", 5002, "ON", {})
    h.pump()
    sends = [v for k, v in h.net if k == "send"]
    assert len(sends) == 3 and len(set(sends)) == 1
    pkt = bytes.fromhex(sends[0])
    assert pkt[:6] == b"\xff" * 6 and pkt[6:12] == bytes.fromhex("800a80123456") and len(pkt) == 102
    assert "Key.PowerOn" not in h.keys()


@test
def switching_between_movies_and_player_keeps_zidoo_on():
    h = Harness()
    h.start()
    # watching on the player, user opens Zidoo Movies: room now on the browser
    h.room_current[33] = MSP_PROXY_DEV
    h.call("ReceivedFromProxy", 5001, "ON", {"ROOM_ID": "33"})
    h.call("ReceivedFromProxy", 5002, "OFF", {})
    h.advance(5000)
    # picks a new movie: room back on the player, browser gets OFF
    h.nav("PlayMovie", 1, {"id": "8", "itemType": "movie"})
    h.room_current[33] = PLAYER_PROXY
    h.call("ReceivedFromProxy", 5001, "OFF", {"ROOM_ID": "33"})
    h.advance(10000)
    keys = h.keys()
    assert not any(k.startswith("Key.PowerOn") for k in keys), keys
    assert h.fake.played == [70008]


@test
def room_off_right_after_play_still_stops():
    h = Harness(props={"Power Off Mode": "Never (Wake Only)", "Stop Playback When Room Turns Off": "ON"})
    h.start()
    h.room_current[33] = PLAYER_PROXY
    h.nav("PlayMovie", 1, {"id": "8", "itemType": "movie"})
    h.advance(2000)
    assert h.fake.played == [70008] and h.fake.play_state == 1
    h.room_current[33] = ""          # room off 2 seconds after starting
    h.call("ReceivedFromProxy", 5002, "OFF", {})
    h.advance(5000)
    assert h.fake.play_state is None and "Key.MediaStop" in h.keys()


@test
def room_off_during_launch_cancels_it():
    h = Harness(props={"Stop Playback When Room Turns Off": "ON"})
    h.start()
    h.nav("PlayMovie", 1, {"id": "8", "itemType": "movie"})   # room off -> 4s delay
    h.call("ReceivedFromProxy", 5002, "OFF", {})
    h.advance(10000)
    assert h.fake.played == []


@test
def stop_retries_until_zidoo_stops():
    h = Harness(props={"Stop Playback When Room Turns Off": "ON"})
    h.start()
    h.fake.play_state = 1
    stubborn = {"n": 0}
    orig = h.fake.handle
    def handle(url):
        if "sendkey" in url and "MediaStop" in url:
            stubborn["n"] += 1
            h.fake.requests.append(("ZidooControlCenter/RemoteControl/sendkey", {"key": "Key.MediaStop"}))
            return {"status": 200}        # ignored by the Zidoo
        if "sendkey" in url and "Key.Back" in url:
            h.fake.play_state = None
        return orig(url)
    h.fake.handle = handle
    h.call("ReceivedFromProxy", 5002, "OFF", {})
    h.advance(15000)
    assert stubborn["n"] == 2 and h.fake.play_state is None
    assert h.keys()[-2:] == ["Key.Back", "Key.PowerOn.Standby"], h.keys()   # stop confirmed, then sleep


@test
def stop_uses_live_status_not_stale_state():
    h = Harness(props={"Stop Playback When Room Turns Off": "ON"})
    h.start()
    h.advance(6000)                    # driver believes: stopped
    h.fake.play_state = 1              # but a movie started (e.g. from the Zidoo remote)
    h.call("ReceivedFromProxy", 5002, "OFF", {})
    h.advance(3500)
    assert "Key.MediaStop" in h.keys()


@test
def off_ignored_when_room_still_on_zidoo():
    h = Harness(props={"Stop Playback When Room Turns Off": "ON"})
    h.start()
    h.fake.play_state = 1
    h.room_current[34] = PLAYER_PROXY   # another room still watching
    h.call("ReceivedFromProxy", 5002, "OFF", {})
    h.advance(6000)
    assert "Key.MediaStop" not in h.keys() and h.fake.play_state == 1


@test
def collections_browse_in_release_order_and_play():
    h = Harness()
    h.start()
    _, items = parse_list(h.nav("Browse", 1, {"screenId": "MoviesScreen", "start": 0, "count": 500})["DATA"])
    coll = next(i for i in items if i["title"] == "Alien Collection")
    assert coll["itemType"] == "folder" and coll["subtitle"].startswith("Collection")
    assert "ViewDetails" in coll["actions_list"]
    _, members = parse_list(h.nav("Browse", 2, {"screenId": "BrowseScreen", "id": coll["id"], "start": 0, "count": 50})["DATA"])
    assert [m["title"] for m in members] == ["Alien", "Aliens", "Alien: Romulus"]
    h.room_current[33] = PLAYER_PROXY
    h.nav("PlayMovie", 3, {"id": members[1]["id"], "itemType": "movie"})
    h.advance(1000)
    assert h.fake.played == [70901]
    # Collections link under More
    _, cl = parse_list(h.nav("Browse", 4, {"screenId": "BrowseScreen", "id": "f:collections", "start": 0, "count": 50})["DATA"])
    assert cl[0]["title"] == "Alien Collection"
    d = ET.fromstring(h.nav("GetDetails", 5, {"id": "c:7001", "itemType": "folder"})["DATA"])
    assert d.findtext("description") == "Four films." and d.findtext("itemType") == "folder"
    assert d.findtext("default_action") == "SelectItem"


@test
def details_found_in_unusual_response_shapes():
    h = Harness()
    h.start()
    h.nav("Browse", 1, {"screenId": "BrowseScreen", "id": "c:7001", "start": 0, "count": 50})
    d = ET.fromstring(h.nav("GetDetails", 2, {"id": "900", "itemType": "movie"})["DATA"])
    assert d.findtext("title") == "Alien"
    assert "no one can hear you scream" in d.findtext("description")
    assert "Starring Sigourney Weaver, Tom Skerritt" in d.findtext("description")
    assert d.findtext("subtitle") == "Horror, Sci-Fi · Directed by Ridley Scott"
    assert d.findtext("release_date") == "1979" and d.findtext("rating") == "★ 8.5"
    assert d.findtext("duration") == "1h 57m"


@test
def never_mode_never_sleeps_but_still_wakes():
    h = Harness(props={"Power Off Mode": "Never (Wake Only)"})
    h.start()
    h.fake.play_state = 1
    h.call("ReceivedFromProxy", 5002, "OFF", {})
    h.call("ReceivedFromProxy", 5001, "OFF", {"ROOM_ID": "33"})
    h.advance(10000)
    assert not any(k.startswith("Key.PowerOn") or k == "Key.MediaStop" for k in h.keys()), h.keys()
    # awake: ON sends nothing
    h.call("ReceivedFromProxy", 5002, "ON", {})
    h.advance(2000)
    assert not [k for k, v in h.net if k == "send"]
    # asleep: ON sends Wake-on-LAN only
    h.fake.asleep = True
    h.call("ReceivedFromProxy", 5002, "ON", {})
    h.advance(2000)
    assert len([k for k, v in h.net if k == "send"]) == 3
    assert not any(k.startswith("Key.PowerOn") for k in h.keys())


@test
def never_mode_can_still_stop_playback():
    h = Harness(props={"Power Off Mode": "Never (Wake Only)", "Stop Playback When Room Turns Off": "ON"})
    h.start()
    h.fake.play_state = 1
    h.advance(6000)
    h.call("ReceivedFromProxy", 5002, "OFF", {})
    h.advance(5000)
    assert h.keys() == ["Key.MediaStop"], h.keys()


@test
def source_change_uses_short_delay():
    h = Harness()
    h.start()
    h.room_current[33] = 4242          # room on another source (e.g. Apple TV)
    h.nav("PlayMovie", 1, {"id": "9", "itemType": "movie"})
    assert [d for d in h.devices if d[1] == "SELECT_VIDEO_DEVICE"]
    h.advance(900)
    assert h.fake.played == []
    h.advance(600)
    assert h.fake.played == [70009]


def events(h, name):
    return [p for b, c, p in h.proxy if c == "SEND_EVENT" and p.get("NAME") == name]


@test
def play_request_is_sent_only_once_even_if_rejected():
    h = Harness()
    h.start()
    h.fake.play_fails = True
    h.room_current[33] = PLAYER_PROXY
    h.nav("PlayMovie", 1, {"id": "9", "itemType": "movie"})
    h.advance(60000)
    assert h.fake.played == [70009], h.fake.played


@test
def stops_current_movie_before_starting_another():
    h = Harness()
    h.start()
    h.fake.play_state = 1
    h.advance(6000)
    h.room_current[33] = PLAYER_PROXY
    h.nav("PlayMovie", 1, {"id": "9", "itemType": "movie"})
    h.advance(1000)
    assert h.keys() == ["Key.MediaStop"] and h.fake.played == []
    h.advance(3000)
    assert h.fake.played == [70009]


@test
def rapid_repeat_taps_do_not_resend():
    h = Harness()
    h.start()
    h.room_current[33] = PLAYER_PROXY
    h.nav("PlayMovie", 1, {"id": "9", "itemType": "movie"})
    h.advance(1000)
    h.fake.play_state = None
    h.nav("PlayMovie", 2, {"id": "9", "itemType": "movie"})
    h.advance(5000)
    assert h.fake.played == [70009]


@test
def now_playing_screen_queue_dashboard_progress():
    h = Harness()
    h.start()
    h.nav("Browse", 1, {"screenId": "MoviesScreen", "start": 0, "count": 10})
    h.room_current[33] = PLAYER_PROXY
    h.nav("PlayMovie", 2, {"id": "7", "itemType": "movie"})
    q = events(h, "QueueChanged")[-1]["EVTARGS"]
    assert "Movie 007" in q and "getPoster?id=7&amp;w=400" in q and "Starting" in q
    info = [p for b, c, p in h.proxy if c == "UPDATE_MEDIA_INFO"][-1]
    assert info["TITLE"].startswith("Movie 007")
    h.advance(1000)
    assert "Starting" not in events(h, "QueueChanged")[-1]["EVTARGS"]
    h.advance(6000)
    assert events(h, "DashboardChanged")[-1]["EVTARGS"] == "<Items>SkipRev Pause Stop SkipFwd</Items>"
    # navigator asks for the queue when the Now Playing screen opens
    n = len(events(h, "QueueChanged"))
    h.nav("GetQueue", 3, {})
    assert len(events(h, "QueueChanged")) == n + 1 and events(h, "QueueChanged")[-1].get("NAVID") == "nav-1"
    # dashboard buttons reach the Zidoo
    h.nav("PAUSE", 4, {})
    h.advance(2000)
    assert h.fake.play_state == 2
    assert events(h, "DashboardChanged")[-1]["EVTARGS"] == "<Items>SkipRev Play Stop SkipFwd</Items>"


@test
def progress_bar_from_status():
    h = Harness()
    h.start()
    orig = h.fake.handle
    def handle(url):
        r = orig(url)
        if "getPlayStatus" in url and r.get("video"):
            r["video"].update({"duration": 7200000, "currentPosition": 600000})
        return r
    h.fake.handle = handle
    h.fake.play_state = 1
    h.advance(6000)
    p = events(h, "ProgressChanged")[-1]["EVTARGS"]
    assert "<length>7200</length><offset>600</offset>" in p and "10:00 / -1:50:00" in p


@test
def after_selecting_modes():
    for mode, want in (("Show Now Playing", "<NextScreen>#nowplaying</NextScreen>"),
                       ("Stay on Posters", ""),
                       ("Room Home (Experimental)", "<NextScreen>#home</NextScreen>")):
        h = Harness(props={"After Selecting a Movie": mode})
        h.start()
        h.room_current[33] = PLAYER_PROXY
        assert h.nav("PlayMovie", 1, {"id": "9", "itemType": "movie"})["DATA"] == want, mode
        assert h.nav("SelectItem", 2, {"id": "10", "itemType": "movie"})["DATA"] == want, mode


def tab_ids(h, seq=90):
    root = ET.fromstring("<r>" + h.nav("GetTabs", seq, {})["DATA"] + "</r>")
    return [(t.findtext("Id"), t.findtext("ScreenId")) for t in root.iter("Tab")]


@test
def tabs_follow_order_and_tv_toggle():
    h = Harness()
    h.start()
    assert [i for i, _ in tab_ids(h)] == ["Movies", "Recent", "Continue", "TV", "More"]
    h = Harness(props={"Tab Order": " more ,Movies, tv shows, bogus, movies", "Show TV Shows Tab": "ON"})
    h.start()
    assert tab_ids(h) == [("More", "MoreScreen"), ("Movies", "MoviesScreen"), ("TV", "TvScreen")]
    h = Harness(props={"Show TV Shows Tab": "OFF"})
    h.start()
    assert [i for i, _ in tab_ids(h)] == ["Movies", "Recent", "Continue", "More"]
    h = Harness(props={"Tab Order": "nonsense"})
    h.start()
    assert [i for i, _ in tab_ids(h)] == ["Movies"]
    # driver.xml asks the driver for tabs
    root = ET.parse(os.path.join(SRC, "driver.xml")).getroot()
    assert root.find("capabilities/UI/Tabs/Command").findtext("Name") == "GetTabs"


@test
def details_can_be_turned_off():
    h = Harness(props={"Show Details Option": "OFF", "Movie Tap Action": "Show Details"})
    h.start()
    _, items = parse_list(h.nav("Browse", 1, {"screenId": "MoviesScreen", "start": 0, "count": 500})["DATA"])
    movie = items[0]
    coll = next(i for i in items if i["itemType"] == "folder")
    assert movie["actions_list"] == "PlayMovie" and movie["default_action"] == "PlayMovie"
    assert "ViewDetails" not in coll["actions_list"]
    h.room_current[33] = PLAYER_PROXY
    assert h.nav("SelectItem", 2, {"id": movie["id"], "itemType": "movie"})["DATA"] == "<NextScreen>#nowplaying</NextScreen>"
    h.advance(1000)
    assert h.fake.played == [70001]


@test
def sort_movies_setting():
    for mode, first in (("Zidoo Order", "Movie 001 & <Friends>"), ("Year (Newest First)", None),
                        ("Rating", "Movie 089 & <Friends>"), ("Title", "Alien Collection")):
        h = Harness(props={"Sort Movies By": mode})
        h.start()
        _, items = parse_list(h.nav("Browse", 1, {"screenId": "MoviesScreen", "start": 0, "count": 500})["DATA"])
        if first:
            assert items[0]["title"] == first, (mode, items[0]["title"])
        else:
            assert "2019" in items[0]["subtitle"], items[0]["subtitle"]
    # Recent keeps the Zidoo's own order
    h = Harness(props={"Sort Movies By": "Title"})
    h.start()
    _, items = parse_list(h.nav("Browse", 2, {"screenId": "RecentScreen", "start": 0, "count": 50})["DATA"])
    assert items[0]["title"] == "Movie 001 & <Friends>"


@test
def more_tab_items_configurable():
    h = Harness(props={"More Tab Items": "all videos, Collections ,nonsense, collections"})
    h.start()
    _, items = parse_list(h.nav("Browse", 1, {"screenId": "MoreScreen", "start": 0, "count": 50})["DATA"])
    assert [i["title"] for i in items] == ["All Videos", "Collections"]
    assert "More" in [i for i, _ in tab_ids(h)]
    h = Harness(props={"More Tab Items": ""})
    h.start()
    _, items = parse_list(h.nav("Browse", 1, {"screenId": "MoreScreen", "start": 0, "count": 50})["DATA"])
    assert [i["title"] for i in items] == ["Favorites", "Unwatched", "Collections", "4K", "Blu-ray", "Kids", "All Videos"]
    h = Harness(props={"More Tab Items": "none"})
    h.start()
    assert "More" not in [i for i, _ in tab_ids(h)]


POSTER = {"Poster Display Requests": "ON", "Poster Display Key": "secretkey123", "Poster Display Room": "33"}


def ask(h, path, key="secretkey123", handle=7, chunks=1, method="GET"):
    """Send a request to the driver's listener; returns (status, json)."""
    raw = f"{method} {path} HTTP/1.1\r\nHost: 10.0.0.2:8377\r\nAccept: */*\r\n"
    if key is not None:
        raw += f"X-Poster-Key: {key}\r\n"
    raw += "Connection: keep-alive\r\n\r\n"
    before = len(h.server)
    size = -(-len(raw) // chunks)
    for i in range(0, len(raw), size):
        h.lua.globals().OnServerDataIn(handle, raw[i:i + size], "10.0.0.9", 5555)
    sent = [v for k, v in h.server[before:] if k == "send"]
    if not sent:
        return None, None
    head, body = sent[0].split("\r\n\r\n", 1)
    assert f"Content-Length: {len(body)}" in head
    return int(head.split()[1]), json.loads(body)


@test
def poster_listener_is_off_by_default():
    h = Harness()
    h.start()
    assert not h.server and h.props_log["Poster Display Status"] == "Off"
    h.lua.globals().Properties["Poster Display Requests"] = "ON"
    h.lua.globals().OnPropertyChanged("Poster Display Requests")
    assert ("create", 8377) in h.server
    assert len(h.props_log["Poster Display Key"]) == 20, "makes its own key"
    h.lua.globals().Properties["Poster Display Requests"] = "OFF"
    h.lua.globals().OnPropertyChanged("Poster Display Requests")
    assert h.server[-1] == ("destroy", 8377) and h.props_log["Poster Display Status"] == "Off"


@test
def poster_request_turns_room_on_and_plays_once():
    h = Harness(props=POSTER)
    h.start()
    assert ask(h, "/ping") == (200, {"driver": h.lua.globals().DRIVER_VERSION})
    code, body = ask(h, "/play?id=7&title=Alien%3A+%22Romulus%22", chunks=3)
    assert (code, body) == (200, {"start": "control4"})
    assert h.events.index("Movie Requested From Phone") < h.events.index("Movie Selected")
    assert (33, "SELECT_VIDEO_DEVICE", {"deviceid": PLAYER_PROXY}) in h.devices
    ask(h, "/play?id=7&title=Alien")     # a second tap
    h.advance(30000)
    assert h.fake.played == [70007], h.fake.played
    assert h.events.count("Movie Requested From Phone") == 1
    assert ("close", 7) in h.server


@test
def poster_requests_need_key_room_and_id():
    h = Harness(props=POSTER)
    h.start()
    assert ask(h, "/play?id=7", key="wrong")[0] == 401
    assert ask(h, "/play?id=7", key=None)[0] == 401
    assert ask(h, "/play?id=7;reboot")[0] == 400
    assert ask(h, "/elsewhere")[0] == 404
    assert ask(h, "/play?id=7", method="POST")[0] == 400
    assert ask(h, "/play?id=" + "9" * 5000)[0] == 400
    for _ in range(10):
        ask(h, "/ping", key="wrong")
    assert ask(h, "/ping")[0] == 429
    h.advance(61000)
    assert ask(h, "/ping")[0] == 200
    assert h.fake.played == [] and "Movie Requested From Phone" not in h.events
    h = Harness(props={**POSTER, "Poster Display Room": ""})
    h.start()
    code, body = ask(h, "/play?id=7")
    assert code == 409 and "Room" in body["error"]


@test
def collection_member_plays_its_own_file():
    """The list can hold the files of all movies in a collection, in any order."""
    rows = [{"id": 800 + n, "type": 0, "parentId": n, "aggregationId": 70000 + n, "name": "file"} for n in (902, 900, 901)]

    def played(order, movie):
        h = Harness()
        real = h.fake.handle

        def handle(url):
            if f"getCollection?id={movie}" in url:
                return {"status": 200, "type": 1, "data": [rows[i] for i in order]}
            return real(url)
        h.fake.handle = handle
        h.start()
        h.lua.globals().StartLibraryPlay(str(movie), 33)
        h.advance(30000)
        return h.fake.played
    for order in ([0, 1, 2], [2, 1, 0], [1, 2, 0]):
        for movie in (900, 901, 902):
            assert played(order, movie) == [70000 + movie]
    assert played([0, 1], 901) == [], "never another movie's file"


INTRO = "/mnt/nfs/192.0.2.10#Media/cinema/intro.mp4"


class IntroHarness(Harness):
    """A Zidoo that plays the intro by the clock, as the real one reports it."""
    def __init__(self, props=None, length=15000, starts=True):
        super().__init__(props={"Cinema Intro": "ON", "Cinema Intro File": INTRO, **(props or {})})
        self.opened, self.length, self.t0, self.at, self.busy = [], length, None, None, False
        real = self.fake.handle
        clock = lambda: self.lua.globals().CLOCK_MS

        def handle(url):
            path = urlparse(url).path
            if path == "/ZidooFileControl/openFile":
                self.opened.append((url, parse_qs(urlparse(url).query)["path"][0]))
                if starts:
                    self.t0 = clock() + 1500
                return {"status": 200}
            if path == "/ZidooVideoPlay/getPlayStatus" and self.t0 is not None:
                if self.busy:
                    return {"status": 804}
                pos = self.at if self.at is not None else clock() - self.t0
                if pos < 0:
                    return {"status": 806}
                if pos < self.length:
                    return {"status": 200, "video": {"status": 1 if self.at is None else 2, "title": "intro",
                                                     "path": INTRO, "currentPosition": pos, "duration": self.length}}
                self.t0 = None
            if "PlayVideo" in path:
                self.t0 = None
                self.played_at = clock()
            if "Key.MediaStop" in url:
                self.t0 = None
            return real(url)
        self.fake.handle = handle
        self.start()


def play(h, movie=7, ms=0):
    h.lua.globals().StartLibraryPlay(str(movie), 33)
    h.advance(ms)


@test
def intro_plays_before_the_movie():
    h = IntroHarness(props={"Play Delay After Room On (seconds)": "30"})
    play(h, ms=29000)
    assert not h.opened, "waits for the room"
    h.advance(12000)
    assert [p for _, p in h.opened] == [INTRO] and "%23" in h.opened[0][0] and not h.fake.played
    h.advance(20000)
    assert len(h.opened) == 1 and h.fake.played == [70007], (h.opened, h.fake.played)
    h.advance(60000)
    assert h.fake.played == [70007]
    assert h.events.count("Playback Started") == 1 and "Playback Stopped" not in h.events, h.events


@test
def intro_off_or_without_file_changes_nothing():
    for props in ({"Cinema Intro": "OFF"}, {"Cinema Intro File": ""}):
        h = IntroHarness(props=props)
        play(h, ms=10000)
        assert not h.opened and h.fake.played == [70007]


@test
def intro_path_pasted_from_json():
    h = IntroHarness(props={"Cinema Intro File": ' "' + INTRO.replace("/", "\\/") + '", '})
    play(h, ms=8000)
    assert h.opened[0][1] == INTRO, h.opened


@test
def intro_that_does_not_start_is_skipped():
    h = IntroHarness(starts=False)
    play(h, ms=40000)
    assert len(h.opened) == 1 and h.fake.played == [70007]


@test
def stopping_the_intro_cancels_the_movie():
    h = IntroHarness(length=60000)
    play(h, ms=20000)
    h.lua.globals().ReceivedFromProxy(5002, "STOP", h.to_lua({}))
    h.advance(90000)
    assert not h.fake.played and h.events[-1] == "Playback Stopped", (h.fake.played, h.events)


@test
def intro_paused_then_resumed():
    h = IntroHarness(length=60000)
    play(h, ms=20000)
    h.at = 14000
    h.advance(300000)
    assert not h.fake.played and "Playback Paused" in h.events
    h.t0, h.at = h.lua.globals().CLOCK_MS - 14000, None
    h.advance(60000)
    assert h.fake.played == [70007]


@test
def busy_answers_do_not_end_the_intro():
    h = IntroHarness(length=30000)
    play(h, ms=12000)
    h.busy = True
    h.advance(8000)
    assert not h.fake.played
    h.busy = False
    h.advance(30000)
    assert h.fake.played == [70007]


@test
def picking_during_the_intro():
    h = IntroHarness(length=30000)
    play(h, ms=12000)
    play(h, ms=1000)
    assert len(h.opened) == 1, "a second tap does not restart it"
    play(h, movie=9, ms=60000)
    assert h.fake.played == [70009] and len(h.opened) == 2


@test
def no_intro_before_an_episode():
    h = IntroHarness()
    real = h.fake.handle
    h.fake.handle = lambda url: {"status": 200, "type": 5, "data": [{"id": 1, "type": 0, "aggregationId": 88}]} \
        if "getCollection" in url else real(url)
    play(h, ms=20000)
    assert not h.opened and h.fake.played == [88]


@test
def room_off_during_the_intro_cancels():
    h = IntroHarness(props={"Stop Playback When Room Turns Off": "ON"}, length=60000)
    play(h, ms=15000)
    h.room_current = {}
    h.lua.globals().ReceivedFromProxy(5002, "OFF", h.to_lua({}))
    h.advance(90000)
    assert not h.fake.played


# Several files for one movie, some of them of another one, named the way files are. The first is right.
FILES = [
    ("Harbor Lights: Doomsday", 2026, ["Harbor.Lights.Doomsday.2026.1080p.x264.mkv", "Harbor Lights - The Long Saga V2 H.265 PART 1.mp4",
        "Harbor Lights - The Long Saga V2 H.265 PART 2.mp4", "Harbor Lights - The Long Saga V2 H.265 PART 3.mp4"]),
    ("The Lanterns", 2012, ["Studio's The Lanterns (2012) UltraHD BluRay HDR10 10Bit 2160p Dts-HDMa7.1 HEVC.mkv",
        "The Lanterns (2012) Bluray 1080p x264 DTS-HD MA.mkv", "The Lanterns 2012 DVDRip XviD AC3.avi"]),
    ("Lanterns: Age of Salt", 2015, ["Lanterns Age of Salt 2015 UHD BluRay HDR10 2160p AC-3 TrueHD 7.1 Atmos HEVC.mkv",
        "Lanterns Age of Salt Extra (2015) Bluray 1080p x264 DTSHD MA.mkv"]),
    ("Almarin", 1992, ["Almarin 1992 1080p Bluray Remux AVC DTS-HD 5.1.mkv", "Almarin.avi", "Almarin - Return of Jorin.avi"]),
    ("Almarin", 1992, ["Almarin.avi", "Almarin - Return of Jorin.avi"]),
    ("Embers: Fire and Ash", 2025, ["Embers Fire and Ash 2025 1080p WEBRip 10Bit DDP 5 1 x265.mkv", "The.Legend.of.Ang.2026.1080p.WEB-DL.AAC.H264.mkv"]),
    ("The Bookkeeper\u00b2", 2025, ["The Bookkeeper 2 2025 2160p WEB-DL DD 5 1 Atmos DoVi H 265.mkv",
        "The Bookkeeper 2 2025 1080p WEB-DL DDP5 1 x265.mkv", "The Bookkeeper 2016 UHD BluRay 2160p DDP 7 1 DV HDR x265.mkv"]),
    ("Rose and the Bear", 1991, ["Rose and the Bear 1991 REPACK UHD BluRay 2160p DDP 7 1 DV HDR x265.mkv", "Rose And The Bear.avi",
        "Rose and the Bear 1991 720p WEB-DL DDP5 1 H 264.mkv", "Rose and the Bear 2017 2160p.mkv"]),
    ("Saga: Part 1", 2010, ["Saga Part 1 2010 720p DDP5 1.mkv", "Saga Part 2 2011 1080p DDP5 1.mkv"]),
    ("Night Runner 2049", 2017, ["Night Runner 2049 2017 1080p.mkv", "Night Runner 1982 2160p.mkv"]),
]


@test
def the_right_one_of_several_files_plays():
    import itertools
    sys.path.insert(0, os.path.join(ROOT, "..", "zidooposterv2"))
    try:
        from lobby import own_file
    except ImportError:
        own_file = None  # the poster display is not beside this project
    for title, year, names in FILES:
        rows = [{"id": 900 + i, "type": 0, "parentId": 7, "aggregationId": 80 - i, "name": n} for i, n in enumerate(names)]
        for order in itertools.permutations(rows):
            h = Harness()
            real = h.fake.handle
            h.fake.handle = lambda url: {"status": 200, "type": 1, "id": 7, "name": title, "year": year, "data": list(order)} \
                if "getCollection" in url else real(url)
            h.start()
            h.lua.globals().StartLibraryPlay("7", 33)
            h.advance(8000)
            assert h.fake.played == [80], (title, [r["name"] for r in order], h.fake.played)
            if own_file:
                assert own_file(7, list(order), title, year) == 80, ("lobby", title)


def main():
    failed = 0
    for t in TESTS:
        try:
            t()
            print("ok  ", t.__name__)
        except Exception as e:  # noqa
            failed += 1
            print("FAIL", t.__name__, "-", repr(e))
    print(f"{len(TESTS) - failed}/{len(TESTS)} passed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
