#!/usr/bin/env python3
"""Generate src/driver.xml for the Zidoo Movies Control4 driver.

One driver, three proxies (topology of the hardware-verified JRiver driver):
  5001 media_service  - Navigator / Halo movie browser
  5002 media_player   - the Zidoo as a Watch source (remote, transport)
  5003 avswitch       - hidden virtual switcher that owns the one HDMI output
"""
import os

NS = "zidoo_movies"  # must match the .c4z filename
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
OUT = os.path.join(ROOT, "src", "driver.xml")
VERSION = 124
MODIFIED = "12/25/2026 3:15 PM"  # change together with VERSION

ICON_SIZES = (20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120, 130, 140, 300)


def icon(name, size):
    return f"controller://driver/{NS}/icons/{name}_{size}.png"


def icon_group(gid, name, sizes=(70, 140, 300)):
    lines = [f'        <IconGroup id="{gid}">']
    for s in sizes:
        lines.append(f'          <Icon width="{s}" height="{s}">{icon(name, s)}</Icon>')
    lines.append("        </IconGroup>")
    return "\n".join(lines)


def param(name, ptype, value=None):
    v = f"<Value>{value}</Value>" if value is not None else ""
    return f"              <Param><Name>{name}</Name><Type>{ptype}</Type>{v}</Param>"


LIST_DEF = """          <List>
            <ItemDefaultActionProperty>default_action</ItemDefaultActionProperty>
            <ItemActionIdsProperty>actions_list</ItemActionIdsProperty>
            <TitleProperty>title</TitleProperty>
            <SubTitleProperty>subtitle</SubTitleProperty>
            <ImageProperty>image_list</ImageProperty>
            <IsLink><Property>isLink</Property><ValidValues><Value>true</Value></ValidValues></IsLink>
            <IsHeader><Property>isHeader</Property><ValidValues><Value>true</Value></ValidValues></IsHeader>
          </List>"""

SEL_PARAMS = [
    param("screenId", "SYSTEM", "screenId"),
    param("tabId", "SYSTEM", "tabId"),
    param("id", "FIRST_SELECTED", "id"),
    param("itemType", "FIRST_SELECTED", "itemType"),
]


def list_screen(sid):
    params = SEL_PARAMS[:2] + [param("screenDepth", "SYSTEM", "screenDepth")] + SEL_PARAMS[2:] + [
        param("start", "DATA_OFFSET"),
        param("count", "DATA_COUNT"),
    ]
    return f"""        <Screen xsi:type="ListScreenType">
          <Id>{sid}</Id>
          <DataCommand>
            <Name>Browse</Name>
            <Type>PROTOCOL</Type>
            <Params>
{chr(10).join(params)}
            </Params>
          </DataCommand>
          <RequiresRefresh>true</RequiresRefresh>
          <PaginationStyle>OFFSET</PaginationStyle>
{LIST_DEF}
        </Screen>"""


def search_screen():
    params = SEL_PARAMS[:2] + SEL_PARAMS[2:] + [
        param("search", "SEARCH"),
        param("search_filter", "SEARCH_FILTER"),
        param("start", "DATA_OFFSET"),
        param("count", "DATA_COUNT"),
    ]
    return f"""        <Screen xsi:type="ListScreenType">
          <Id>SearchResultsScreen</Id>
          <DataCommand>
            <Name>SearchResults</Name>
            <Type>PROTOCOL</Type>
            <Params>
{chr(10).join(params)}
            </Params>
          </DataCommand>
          <RequiresRefresh>true</RequiresRefresh>
          <PaginationStyle>OFFSET</PaginationStyle>
{LIST_DEF}
        </Screen>"""


SEARCH_FILTERS = [("all", "All"), ("movie", "Movies"), ("tvshow", "TV Shows"), ("collection", "Collections")]


def search_block():
    f = "\n".join(f"""          <SearchFilter>
            <Id>{i}</Id>
            <Name>{n}</Name>
            <ScreenId>SearchResultsScreen</ScreenId>
          </SearchFilter>""" for i, n in SEARCH_FILTERS)
    return f"""      <Search>
        <Filters>
{f}
        </Filters>
        <History>
          <DataCommand>
            <Name>GetSearchHistory</Name>
            <Type>PROTOCOL</Type>
            <Params>
              <Param><Name>filter</Name><Type>SEARCH_FILTER</Type></Param>
            </Params>
          </DataCommand>
          <TextProperty>name</TextProperty>
        </History>
      </Search>"""


DETAILS_SCREEN = """        <Screen xsi:type="DetailScreenType">
          <Id>DetailsScreen</Id>
          <DataCommand>
            <Name>GetDetails</Name>
            <Type>PROTOCOL</Type>
            <Params>
""" + "\n".join(SEL_PARAMS) + """
            </Params>
          </DataCommand>
          <DefaultActionProperty>default_action</DefaultActionProperty>
          <TitleProperty>title</TitleProperty>
          <SubTitleProperty>subtitle</SubTitleProperty>
          <ImageProperty>image</ImageProperty>
          <AttributionImage>attribution_image</AttributionImage>
          <YearProperty>release_date</YearProperty>
          <RatingProperty>rating</RatingProperty>
          <LengthProperty>duration</LengthProperty>
          <Paragraph>
            <HeaderTxt>Overview</HeaderTxt>
            <ContentProperty>description</ContentProperty>
          </Paragraph>
        </Screen>"""


def action(aid, name, command, icon_id=None):
    ic = f"\n          <IconId>{icon_id}</IconId>" if icon_id else ""
    return f"""        <Action>
          <Id>{aid}</Id>
          <Name>{name}</Name>{ic}
          <Command>
            <Name>{command}</Name>
            <Type>PROTOCOL</Type>
            <Params>
{chr(10).join(SEL_PARAMS)}
            </Params>
          </Command>
        </Action>"""


ACTIONS = [
    action("SelectItem", "Open", "SelectItem"),
    action("PlayMovie", "Play", "PlayMovie", "act_play"),
    action("ViewDetails", "Details", "ViewDetails", "act_info"),
    action("RetryLoad", "Try Again", "RetryLoad"),
]

# (tab id, label, icon, screen)
TABS = [
    ("Movies", "Movies", "tab_movies", "MoviesScreen"),
    ("Recent", "Recent", "tab_recent", "RecentScreen"),
    ("Continue", "Continue", "tab_continue", "ContinueScreen"),
    ("TV", "TV Shows", "tab_tv", "TvScreen"),
    ("More", "More", "tab_more", "MoreScreen"),
]
SCREENS = [t[3] for t in TABS] + ["BrowseScreen"]


def tabs():
    # Built per session by the driver (GetTabs) so order/visibility follow
    # the Tab Order and Show TV Shows Tab properties.
    return """      <Tabs>
        <Command>
          <Name>GetTabs</Name>
          <Type>PROTOCOL</Type>
        </Command>
      </Tabs>"""


def device_icons():
    return "\n".join(f'        <Icon width="{s}" height="{s}">{icon("device", s)}</Icon>' for s in ICON_SIZES)


def p_list(name, items, default):
    its = "".join(f"<item>{i}</item>" for i in items)
    return f"""      <property>
        <name>{name}</name>
        <type>LIST</type>
        <default>{default}</default>
        <items>{its}</items>
      </property>"""


def p_str(name, default="", readonly=False, password=False):
    ro = "\n        <readonly>true</readonly>" if readonly else ""
    pw = "\n        <password>true</password>" if password else ""
    return f"""      <property>
        <name>{name}</name>
        <type>STRING</type>{pw}{ro}
        <default>{default}</default>
      </property>"""


def p_room(name):
    return f"""      <property>
        <name>{name}</name>
        <type>DEVICE_SELECTOR</type>
        <items><item>roomdevice.c4i</item></items>
        <multiselect>false</multiselect>
        <readonly>false</readonly>
        <default></default>
      </property>"""


def p_range(name, lo, hi, default):
    return f"""      <property>
        <name>{name}</name>
        <type>RANGED_INTEGER</type>
        <minimum>{lo}</minimum>
        <maximum>{hi}</maximum>
        <default>{default}</default>
      </property>"""


PROPERTIES = "\n".join([
    p_str("Driver Version", readonly=True),
    p_str("Connection Status", "Not configured", readonly=True),
    p_str("Zidoo Model", readonly=True),
    p_str("Library Status", "Not loaded", readonly=True),
    p_str("Player State", "Unknown", readonly=True),
    p_str("Now Playing", readonly=True),
    p_str("IP Address"),
    p_range("API Port", 1, 65535, 9529),
    p_str("API Key (PSK)", password=True),
    p_list("Movie Tap Action", ["Play Movie", "Show Details"], "Play Movie"),
    p_list("Show Details Option", ["ON", "OFF"], "ON"),
    p_str("Tab Order", "Movies, Recent, Continue, TV Shows, More"),
    p_list("Show TV Shows Tab", ["ON", "OFF"], "ON"),
    p_str("More Tab Items", "Favorites, Unwatched, Collections, 4K, Blu-ray, Kids, All Videos"),
    p_list("Sort Movies By", ["Zidoo Order", "Title", "Year (Newest First)", "Year (Oldest First)", "Rating"], "Zidoo Order"),
    p_list("Movies Tab Shows", ["Movies Only", "All Videos"], "Movies Only"),
    p_list("Poster Size", ["Small (Halo)", "Large"], "Small (Halo)"),
    p_list("Turn Room On When Playing From Library", ["ON", "OFF"], "ON"),
    p_range("Play Delay After Room On (seconds)", 0, 30, 4),
    p_range("Play Delay After Source Change (seconds)", 0, 30, 1),
    p_range("Library Play Timeout (seconds)", 10, 300, 90),
    p_list("After Selecting a Movie", ["Show Now Playing", "Stay on Posters", "Room Home (Experimental)"], "Show Now Playing"),
    p_list("Stop Current Movie Before Starting Another", ["ON", "OFF"], "ON"),
    p_range("Wait After Stop (seconds)", 1, 15, 3),
    p_list("Cinema Intro", ["OFF", "ON"], "OFF"),
    p_str("Cinema Intro File"),
    p_range("Library Cache (minutes)", 0, 1440, 10),
    p_range("Status Poll (seconds)", 2, 60, 5),
    p_str("MAC Address (Wake On LAN)"),
    p_str("Wake On LAN Broadcast", "255.255.255.255"),
    p_list("Power Off Mode", ["Never (Wake Only)", "Standby", "Power Off"], "Never (Wake Only)"),
    p_list("Stop Playback When Room Turns Off", ["OFF", "ON"], "OFF"),
    p_list("Hide Virtual Switcher", ["ON", "OFF"], "ON"),
    p_list("Poster Display Requests", ["OFF", "ON"], "OFF"),
    p_str("Poster Display Status", "Off", readonly=True),
    p_room("Poster Display Room"),
    p_str("Poster Display Key"),
    p_range("Poster Display Port", 1024, 65535, 8377),
    p_list("Debug Mode", ["OFF", "ON"], "OFF"),
])

TRANSPORT_BUTTONS = "\n".join(
    f"          <button><id>{b}</id><name>{b}</name><command>{b}</command><type>PROXY</type></button>"
    for b in ("SCAN_REV", "SKIP_REV", "PLAY", "PAUSE", "STOP", "SKIP_FWD", "SCAN_FWD")
)

AUDIO_CLASSES = "".join(
    f"<class><classname>{c}</classname><autobind>True</autobind></class>"
    for c in ("STEREO", "DIGITAL_OPTICAL", "DIGITAL_COAX", "MULTI_STEREO")
)
VIDEO_CLASSES = "".join(
    f"<class><classname>{c}</classname><autobind>True</autobind></class>"
    for c in ("HDMI", "COMPONENT", "COMPOSITE")
)


def conn(cid, ctype, name, consumer, classes, binding=None, facing=None, audio=None, video=None,
         line=True, hidden=False, autobind=None):
    pb = f' proxybindingid="{binding}"' if binding else ""
    out = [f"    <connection{pb}>", f"      <id>{cid}</id>"]
    if facing is not None:
        out.append(f"      <facing>{facing}</facing>")
    out += [
        f"      <type>{ctype}</type>",
        f"      <connectionname>{name}</connectionname>",
        f"      <consumer>{consumer}</consumer>",
    ]
    if audio is not None:
        out.append(f"      <audiosource>{audio}</audiosource>")
    if video is not None:
        out.append(f"      <videosource>{video}</videosource>")
    out.append(f"      <linelevel>{line}</linelevel>")
    if hidden:
        out.append("      <hidden>True</hidden>")
    if autobind:
        out.append(f"      <idautobind>{autobind}</idautobind>")
    out.append(f"      <classes>{classes}</classes>")
    out.append("    </connection>")
    return "\n".join(out)


def cls(*names, autobind=False):
    ab = "<autobind>True</autobind>" if autobind else ""
    return "".join(f"<class><classname>{n}</classname>{ab}</class>" for n in names)


CONNECTIONS = "\n".join([
    "    <!-- 5001 media_service: Navigator movie browser -->",
    conn(5001, 2, "Zidoo Movies", "False", cls("MediaService"), facing=6, audio="False", video="False", line="False"),
    conn(1, 1, "Movie Library", "False", cls("LINK_ZIDOO_MOVIES", autobind=True), binding=5001, facing=6,
         audio="False", video="False", line="False", hidden=True, autobind=62001),
    conn(2001, 5, "Movie Library", "False", cls("RF_ZIDOO_MOVIES", autobind=True), binding=5001,
         line="False", hidden=True, autobind=62002),
    "    <!-- 5002 media_player: the Zidoo as a Watch source -->",
    conn(5002, 2, "MEDIA_PLAYER", "False", cls("MEDIA_PLAYER"), line="False"),
    conn(4001, 6, "Zidoo Audio to Virtual Switcher", "False", AUDIO_CLASSES, binding=5002, facing=6,
         audio="True", video="False", autobind=62003),
    conn(2002, 6, "Zidoo Video to Virtual Switcher", "False", VIDEO_CLASSES, binding=5002, facing=6,
         audio="False", video="True", autobind=62004),
    "    <!-- 5003 avswitch: hidden virtual switcher, owns the real outputs -->",
    conn(5003, 2, "AVSWITCH", "False", cls("AVSWITCH")),
    conn(3001, 6, "Audio from Zidoo", "True", AUDIO_CLASSES, binding=5003, audio="False", video="False",
         autobind=62003),
    conn(1001, 6, "Video from Zidoo", "True", VIDEO_CLASSES, binding=5003, audio="False", video="False",
         autobind=62004),
    conn(201, 1, "Movie Library", "True", cls("LINK_ZIDOO_MOVIES", autobind=True), binding=5003, facing=6,
         audio="False", video="False", line="False", hidden=True, autobind=62001),
    conn(3101, 6, "Movie Library", "True", cls("RF_ZIDOO_MOVIES", autobind=True), binding=5003,
         line="False", hidden=True, autobind=62002),
    "    <!-- Bind HDMI OUTPUT to the TV/AVR input the Zidoo is plugged into. -->",
    conn(4000, 6, "Audio OUTPUT", "False", cls("STEREO", "DIGITAL_OPTICAL", "DIGITAL_COAX"), binding=5003,
         audio="True", video="False"),
    conn(7000, 7, "Room Selection - OUTPUT", "False", cls("AUDIO_SELECTION", "AUDIO_VOLUME", "VIDEO_SELECTION"),
         binding=5003, audio="True", video="True"),
    conn(2000, 5, "HDMI OUTPUT", "False", cls("HDMI", "COMPONENT", "COMPOSITE"), binding=5003,
         audio="False", video="True"),
])

XML = f"""<?xml version="1.0" encoding="UTF-8"?>
<devicedata>
  <copyright>MIT License</copyright>
  <creator>Open Source</creator>
  <manufacturer>Zidoo</manufacturer>
  <name>Zidoo Movies</name>
  <model>Zidoo Movies (IP)</model>
  <created>12/01/2026 12:00 PM</created>
  <modified>{MODIFIED}</modified>
  <version>{VERSION}</version>
  <control>lua_gen</control>
  <controlmethod>ip</controlmethod>
  <driver>DriverWorks</driver>
  <minimum_os_version>3.1.0</minimum_os_version>
  <small image_source="c4z">icons/device_sm.png</small>
  <large image_source="c4z">icons/device_lg.png</large>
  <composer_categories>
    <category>media_player</category>
  </composer_categories>

  <proxies qty="3">
    <proxy proxybindingid="5001" name="Zidoo Movies" image_source="c4z" small_image="icons/device_sm.png" large_image="icons/device_lg.png">media_service</proxy>
    <proxy proxybindingid="5002" name="Zidoo" image_source="c4z" small_image="icons/device_sm.png" large_image="icons/device_lg.png">media_player</proxy>
    <proxy proxybindingid="5003" name="Zidoo Virtual Switcher" image_source="c4z" small_image="icons/device_sm.png" large_image="icons/device_lg.png">avswitch</proxy>
  </proxies>

  <capabilities>
    <hide_in_list_nav>False</hide_in_list_nav>
    <hide_in_media>True</hide_in_media>
    <digital_audio_support>False</digital_audio_support>
    <can_scan_media>False</can_scan_media>
    <media_type>2</media_type>
    <!-- Browsing selects nothing; picking a title switches the room to the
         Zidoo player (a normal Watch source). Selecting the browser as a source
         made Control4 treat it as audio-only and fight the player for the
         shared HDMI path ("Media Interrupted"). -->
    <ui_selects_device>False</ui_selects_device>
    <list_nowplaying_non_c4>True</list_nowplaying_non_c4>
    <has_discrete_input_select>False</has_discrete_input_select>

    <navigator_display_option proxybindingid="5001">
      <display_icons>
{device_icons()}
      </display_icons>
    </navigator_display_option>
    <navigator_display_option proxybindingid="5002">
      <display_icons>
{device_icons()}
      </display_icons>
    </navigator_display_option>

    <transports>
      <supported>PLAY, PAUSE, STOP, SKIP_FWD, SKIP_REV, SCAN_FWD, SCAN_REV, DPAD</supported>
      <dashboard>
        <buttons>
{TRANSPORT_BUTTONS}
        </buttons>
        <default_large>SCAN_REV, SKIP_REV, PLAY, PAUSE, SKIP_FWD, SCAN_FWD</default_large>
        <default_small>SKIP_REV, PLAY, PAUSE, SKIP_FWD</default_small>
      </dashboard>
      <button_bar>
        <buttons>
          <button><id>HOME</id><name>Home</name><command>GUIDE</command><type>PROXY</type></button>
          <button><id>MENU</id><name>Menu</name><command>MENU</command><type>PROXY</type></button>
          <button><id>INFO</id><name>Info</name><command>INFO</command><type>PROXY</type></button>
        </buttons>
        <default_buttons>HOME, MENU, INFO</default_buttons>
      </button_bar>
    </transports>

    <UI xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" proxybindingid="5001">
      <DeviceIcon>device</DeviceIcon>
      <BrandingIcon>branding</BrandingIcon>

      <Icons>
{icon_group("device", "device")}
{icon_group("branding", "branding")}
{icon_group("tab_movies", "tab_movies", (70, 140))}
{icon_group("tab_recent", "tab_recent", (70, 140))}
{icon_group("tab_continue", "tab_continue", (70, 140))}
{icon_group("tab_tv", "tab_tv", (70, 140))}
{icon_group("tab_more", "tab_more", (70, 140))}
{icon_group("act_play", "act_play", (70, 140))}
{icon_group("act_info", "act_info", (70, 140))}
      </Icons>

{search_block()}

{tabs()}

      <Screens>
{chr(10).join(list_screen(s) for s in SCREENS)}
{search_screen()}
{DETAILS_SCREEN}
      </Screens>

      <NowPlaying>
        <List>
          <TitleProperty>title</TitleProperty>
          <SubTitleProperty>subtitle</SubTitleProperty>
          <ImageProperty>image_list</ImageProperty>
          <IsHeader><Property>isHeader</Property><ValidValues><Value>true</Value></ValidValues></IsHeader>
        </List>
      </NowPlaying>

      <Actions>
{chr(10).join(ACTIONS)}
      </Actions>
      <Dashboard>
        <Transport>
          <Id>Play</Id>
          <ButtonType>PLAY</ButtonType>
          <ReleaseCommand>
            <Name>PLAY</Name>
            <Type>PROTOCOL</Type>
          </ReleaseCommand>
        </Transport>
        <Transport>
          <Id>Pause</Id>
          <ButtonType>PAUSE</ButtonType>
          <ReleaseCommand>
            <Name>PAUSE</Name>
            <Type>PROTOCOL</Type>
          </ReleaseCommand>
        </Transport>
        <Transport>
          <Id>Stop</Id>
          <ButtonType>STOP</ButtonType>
          <ReleaseCommand>
            <Name>STOP</Name>
            <Type>PROTOCOL</Type>
          </ReleaseCommand>
        </Transport>
        <Transport>
          <Id>SkipRev</Id>
          <ButtonType>SKIP_REV</ButtonType>
          <ReleaseCommand>
            <Name>SKIP_REV</Name>
            <Type>PROTOCOL</Type>
          </ReleaseCommand>
        </Transport>
        <Transport>
          <Id>SkipFwd</Id>
          <ButtonType>SKIP_FWD</ButtonType>
          <ReleaseCommand>
            <Name>SKIP_FWD</Name>
            <Type>PROTOCOL</Type>
          </ReleaseCommand>
        </Transport>
      </Dashboard>
    </UI>
  </capabilities>

  <connections>
{CONNECTIONS}
  </connections>

  <config>
    <script file="driver.lua"/>
    <documentation file="www/documentation.html"/>

    <actions>
      <action><name>Test Connection</name><command>TestConnection</command></action>
      <action><name>Refresh Library</name><command>RefreshLibrary</command></action>
      <action><name>Dump Library Sample To Lua Output</name><command>DumpSample</command></action>
      <action><name>Clear Search History</name><command>ClearSearchHistory</command></action>
      <action><name>Wake Zidoo (Wake On LAN)</name><command>WakeZidoo</command></action>
    </actions>

    <commands>
      <command>
        <name>Play Library Item By ID</name>
        <description>Play Zidoo library item NAME</description>
        <params>
          <param><name>ID</name><type>STRING</type></param>
          <param><name>ROOM_ID</name><type>STRING</type></param>
        </params>
      </command>
      <command>
        <name>Send Zidoo Key</name>
        <description>Send key NAME to the Zidoo</description>
        <params>
          <param><name>KEY</name><type>STRING</type></param>
        </params>
      </command>
    </commands>

    <events>
      <event><id>1</id><name>Movie Selected</name><description>A title was picked from a Navigator or Halo</description></event>
      <event><id>2</id><name>Playback Started</name><description>The Zidoo started playing video</description></event>
      <event><id>3</id><name>Playback Paused</name><description>Video was paused</description></event>
      <event><id>4</id><name>Playback Resumed</name><description>Video resumed after a pause</description></event>
      <event><id>5</id><name>Playback Stopped</name><description>Video stopped or ended</description></event>
      <event><id>6</id><name>Movie Requested From Phone</name><description>Someone picked a movie on the poster display's phone page; fires before the room turns on</description></event>
    </events>

    <properties>
{PROPERTIES}
    </properties>
  </config>
</devicedata>
"""

with open(OUT, "w", encoding="utf-8") as f:
    f.write(XML)
print("wrote", OUT)
