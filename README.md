# Zidoo Movies for Control4

An open-source Control4 driver for Zidoo media players (built against Zidoo Home Theater 5.x on a Z9X Pro). Browse the Zidoo poster wall from Control4 touchscreens, the Control4 app and Halo remotes. Pick a movie and the room switches to the Zidoo and the movie starts.

Talks to the Zidoo's local HTTP API (port 9529), the same API the Zidoo Controller app uses.

> Not affiliated with Zidoo or Snap One. Use at your own risk.

## Features

- **Movie browser** (Media Service): Movies, Recent, Continue, TV Shows and More tabs, with posters, years and ratings
  - Collections and TV shows open into their movies, seasons and episodes
  - Details page with plot, genres, director, cast, year, rating and runtime
  - Search (phones, tablets, touchscreens) using the Zidoo's own search, with a title-match fallback and recent-search history
- **One tap to watch**: selects the Zidoo as the room's video source (projector/TV and AVR power up), waits for them, then starts the movie
  - Short wait when only the input changes; no switch at all if the room is already on the Zidoo
  - The play request is sent once (never repeated while the Zidoo's player starts); a playing movie is stopped first
- **Now Playing** screen with poster, progress bar and play/pause/stop/skip
- **Zidoo as a Watch source** (Media Player): D-pad with hold-to-repeat, OK, Back, Menu, Info, Home, numbers, colour keys, transport
- **Power**: never presses the Zidoo's power *toggle* blindly. Wakes it with Wake-on-LAN only if it doesn't answer (MAC learned automatically). Default *Never (Wake Only)* mode never puts it to sleep.
- **Customisable**: tab order, hide TV Shows, choose the More lists, sort order, turn Details off, what the phone shows after selecting a movie
- **Poster display** (optional, off by default): movies picked on a phone through the [Zidoo poster display](https://github.com/Dillonmartine/ZidooPosterV2) start like any other, with the room turned on first
- **Programming**: events for Movie Selected, Movie Requested From Phone, Playback Started / Paused / Resumed / Stopped; commands Play Library Item By ID and Send Zidoo Key

## Install

1. Download `zidoo_movies.c4z` from [Releases](../../releases). Keep that exact filename, because Composer finds the driver's icons by it.
2. Give the Zidoo a fixed IP (DHCP reservation). Use wired Ethernet if you want Wake-on-LAN.
3. Composer Pro: add the driver to the room. Three devices appear: **Zidoo Movies** (browser), **Zidoo** (player), **Zidoo Virtual Switcher** (hidden plumbing).
4. Set **IP Address** (port 9529; leave API Key blank unless your Zidoo needs one).
5. Connections: bind **Zidoo Virtual Switcher → HDMI OUTPUT** to the TV/AVR input the Zidoo is plugged into. Internal connections autobind.
6. Make sure the room's video endpoint is set so **Zidoo** appears under Watch, then **File → Refresh Navigators**.
7. Run the **Test Connection** action: *Connection Status* should be Online and *Zidoo Model* filled in.

Navigators load posters directly from the Zidoo, so touchscreens, phones and Halos must be able to reach it on port 9529.

The full property reference is on the driver's Documentation tab in Composer ([src/www/documentation.html](src/www/documentation.html)).

## Cinema intro (optional)

Plays one video of your own, such as a theater intro, before each movie started from this driver or from the poster display. Movies started on the Zidoo's own screen, and TV episodes, play without it.

1. Play the intro once from the Zidoo's file browser and open `http://<zidoo-ip>:9529/VideoPlay/getPlayStatus`.
2. Copy its `path` into **Cinema Intro File** and set **Cinema Intro** to ON.

The intro plays after the room-on delay. Stopping it cancels the movie; skipping to its end starts the movie. If it doesn't start within 15 seconds, the movie starts without it. *Playback Started* fires once, when the intro begins.

## Poster display (optional)

1. In the driver's properties set **Poster Display Requests** to ON and choose the **Poster Display Room**.
2. Copy the **Poster Display Key** (the driver makes one).
3. On the poster display's `/config` page, turn on *Start movies through Control4* and enter this controller's address and the key.

The driver then listens on **Poster Display Port** (8377) for one command: play this movie. **Movie Requested From Phone** fires just before the room turns on, for lights and scenes.

## Details on the Halo

The Halo's Details page shows only the title and poster (OK plays the movie). Set **Show Details Option → OFF** to skip Details and play on tap. This applies to every device: the driver can't reliably tell a Halo from a phone, because navigators without their own driver send a generated session ID rather than a device ID.

## Building

Requires Python 3 with `lupa`, `pillow` and `lxml`.

```bash
pip install lupa pillow lxml
python build.py            # generate driver.xml + icons, run tests, package dist/zidoo_movies.c4z
python build.py --no-test  # package only
python tests/test_driver.py
```

`driver.xml` is generated by `tools/gen_xml.py`; edit that, not the XML. Icons are generated by `tools/make_icons.py`.

The test suite runs `driver.lua` in Lua 5.1 against a stubbed Control4 API and a fake Zidoo: browsing, paging, collections, TV drill-down, details parsing, search, the room-on → play sequence, single-shot play, wake/sleep rules, remote keys, Now Playing events and per-device settings.

GitHub Actions builds and tests on every push and attaches the `.c4z` to published releases.

## Layout

```
src/                 the driver as packaged into the .c4z
  driver.lua         all driver logic
  driver.xml         generated: proxies, connections, UI, properties
  module/json.lua    JSON fallback (Jeffrey Friedl, CC-BY 3.0)
  www/               documentation + icons
tools/               gen_xml.py, make_icons.py
tests/               test_driver.py (simulated Control4 + Zidoo)
build.py             generate, test, validate, package
```

## Known limits

- Built against the Zidoo API as used by public integrations; field names vary by firmware. If details are missing, turn on **Debug Mode** and open Details. The Lua output lists every field the Zidoo returned.
- A Media Service driver can't open another device's remote screen, so after picking a movie the phone shows Now Playing, stays on the posters, or goes "home" (setting: *After Selecting a Movie*).
- Wake-on-LAN needs wired Ethernet; full Power Off on the Zidoo may not be wakeable.

## Credits

- Topology (media service + media player + hidden virtual switcher): [luminationlabs/control4-jriver](https://github.com/luminationlabs/control4-jriver) (MIT)
- Navigator UI patterns and test harness approach: [HomelabEngineer/Kodi-Control4-Driver](https://github.com/HomelabEngineer/Kodi-Control4-Driver) (MIT)
- Zidoo API usage: [wizmo2/zidoo-player](https://github.com/wizmo2/zidoo-player)
- Media Service Proxy documentation and samples: [snap-one/docs-driverworks](https://github.com/snap-one/docs-driverworks)

## License

MIT. See [LICENSE](LICENSE).
