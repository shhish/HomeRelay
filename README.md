<div align="center">

# HomeRelay

**Your Apple Home, as a local API anything can talk to.**

An ESP32 on your desk, a Raspberry Pi, a dashboard, a shell script: none of them can speak HomeKit.<br/>
HomeRelay runs on an always-on Mac and lets them read and control every light, lock, sensor and scene in your Home app.

[![MIT](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](LICENSE)
![Swift](https://img.shields.io/badge/Swift-F05138?style=flat-square&logo=swift&logoColor=white)
![macOS 26+](https://img.shields.io/badge/macOS-26+-000000?style=flat-square&logo=apple&logoColor=white)
![REST + SSE](https://img.shields.io/badge/API-REST_+_live_events-2ea44f?style=flat-square)

[What you can do](#what-you-can-do) · [Devices](#every-device-in-your-home-app) · [How it works](#how-it-works) · [Setup](#setup) · [API reference](docs/API.md)

</div>

---

## What you can do

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/readme/demo-dark.svg">
    <img src="docs/readme/demo-light.svg" alt="Four requests to HomeRelay: read the Floor Lamp, turn it on at 40 percent, run the Good Night scene and read the Front Door lock. The live event stream shows the lamp turning on and dimming, then the scene turning it off and locking the door." width="100%">
  </picture>
</p>
<p align="center"><sub>Real requests and the live events they caused, captured from HomeRelay's server running against a demo home.</sub></p>

A few more:

| Ask HomeRelay… | …with one request |
| --- | --- |
| What's on in the living room? | `GET /accessories?room=Living Room` |
| Floor lamp on, 40% | `POST /accessories/Floor Lamp` `{"on": true, "brightness": 40}` |
| Run "Good Night" | `POST /scenes/Good Night/run` |
| Is the front door locked? | `GET /accessories/Front Door` → `"lockState": 1` |
| Set the thermostat to 21 °C | `POST /accessories/Thermostat` `{"targetTemperature": 21}` |
| Tell me the moment anything changes | `GET /events` (a live stream) |
| What happened while I was offline? | `GET /events?since=4182` (replays the last 14 days) |
| How warm was the office this week? | `GET /history?series=…&from=2026-11-01` (charts-ready, years back) |
| Show "Guest mode" as a switch in the Home app | `POST /states` `{"name": "Guest mode"}` (with the HomeKit bridge on) |
| Has the garage been open for the last 10 minutes? | `GET /history/summary?series=…&window=10m` |

Use the names from the Home app (URL-encoded, and `Bedroom/Lamp` if two rooms both have one), or ids that never change.

## Every device in your Home app

If it shows up in the Home app, HomeRelay can see it, whether it's native HomeKit, **Matter**, **Thread**, Wi-Fi, a **Hue** bridge or something brought in through **Homebridge**.

![Apple Home](https://img.shields.io/badge/Apple_Home-000000?style=flat-square&logo=apple&logoColor=white)
![Matter](https://img.shields.io/badge/Matter-4B5563?style=flat-square)
![Thread](https://img.shields.io/badge/Thread-4B5563?style=flat-square)
![Philips Hue](https://img.shields.io/badge/Philips_Hue-0065D3?style=flat-square&logo=philipshue&logoColor=white)
![Homebridge](https://img.shields.io/badge/Homebridge-491F59?style=flat-square&logo=homebridge&logoColor=white)
![ESP32](https://img.shields.io/badge/ESP32_clients-E7352C?style=flat-square&logo=espressif&logoColor=white)
![Raspberry Pi](https://img.shields.io/badge/Raspberry_Pi_clients-A22846?style=flat-square&logo=raspberrypi&logoColor=white)

| Kind | What you can read and change |
| --- | --- |
| 💡 Lights | on/off, brightness, colour, colour temperature |
| 🔌 Outlets & switches | on/off, in-use, stateless buttons |
| 🌡️ Climate | thermostats, heaters and AC, fans, air purifiers, humidifiers |
| 🔒 Security | locks, garage doors, security systems, doorbells |
| 🪟 Doors & blinds | doors, windows, window coverings, valves |
| 📡 Sensors | motion, occupancy, contact, temperature, humidity, light, leak, smoke, air quality, battery |
| 📺 Entertainment | TVs and speakers |
| 🎬 Scenes | everything you've set up in the Home app |

Values are made to fit: `"on"`, `1` and `true` all work, and a brightness of 150 becomes 100. Turning a light on happens before changing its brightness, and turning it off happens last, so lights don't flicker back on.

## How it works

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/readme/how-it-works-dark.svg">
    <img src="docs/readme/how-it-works-light.svg" alt="ESP32 gadgets, a Raspberry Pi, dashboards and AI agents call HomeRelay over REST and live events, with a token per client. HomeRelay runs on an always-on Mac and controls Apple Home through HomeKit: native HomeKit accessories, Matter and Thread devices, Homebridge plugins, and Hue and Wi-Fi bridges." width="100%">
  </picture>
</p>

Every client talks plain HTTP with its own token: REST to read and change things, and a live event stream to hear about changes.

Only Apple devices can control an Apple Home, and HomeKit accessories can't be shared with anything else. So a Mac that stays on, signed in to your Home, does it on everyone else's behalf.

## What you get

- **Live events.** A Server-Sent Events stream pushes every change: a light turned on, a door opened, a sensor tripped, a device going offline.
- **Resumable.** Events are kept on disk for 14 days. Reconnect with the last number you saw and get what you missed, without duplicates.
- **Long-term history.** Point it at a second disk to keep raw changes for 60 months, 5-minute summaries for 5 years, and hourly and daily summaries for good (time-weighted averages, time on, time in each state). Times HomeRelay was off show as gaps in charts.
- **States in the Home app.** Make your own switches and sensors ("Guest mode", "Laundry done") that clients and routines set, and pair them into Apple Home once as a HomeKit bridge, where Siri, scenes and Home automations can use them.
- **Apple Home automations.** Read any automation's triggers and actions, inspect the class of unfamiliar actions such as Shortcuts, and enable or disable an automation through the API.
- **Apple Home scenes.** Read scene actions and use the API to create, update or delete your own scenes for the Home app and Siri.
- **Who did what.** Live events and raw history can match a light or other actuator change to a HomeRelay client or Apple Home automation. Other actuator changes are marked as outside, where HomeKit can't distinguish the Home app, Siri or a physical switch.
- **A token per device.** `control` or `read-only`, stored only as hashes. A dashboard can look but not touch.
- **Bonjour discovery.** Advertised over Bonjour as `_homerelay._tcp`, so gadgets don't need a hard-coded IP.
- **Easy on batteries.** Battery sensors are only woken when needed, and one dead device can't stall every request.
- **Compact responses.** `?compact=1` returns only the state, which suits a microcontroller.

> [!WARNING]
> HomeRelay is meant for your home network. Don't expose it to the internet.

## Setup

**You need:**

- a Mac on macOS 26+ that stays on and is signed in to the iCloud account that owns the Home;
- Xcode 26+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen);
- a paid [Apple Developer Program](https://developer.apple.com/programs/) membership, with the HomeKit capability turned on for your App ID.

> [!NOTE]
> A free Apple account (Xcode's "Personal Team") can't build HomeRelay. Apple only gives Mac apps the HomeKit capability through the paid program ([macOS capability table](https://developer.apple.com/help/account/reference/supported-capabilities-macos)). The free tier allows HomeKit only in iPhone and iPad apps, with signing that expires every 7 days.

```bash
cp Config/Local.xcconfig.example Config/Local.xcconfig   # your bundle prefix and team ID
scripts/install.sh                      # build, install to ~/Applications, start at login
scripts/homerelay-token add desk-panel  # prints a control token once
scripts/homerelay-token add dash --read-only
scripts/smoke.py                        # checks the read paths
scripts/history-setup /Volumes/Data/homerelay && scripts/install.sh --no-build   # optional: long-term history
```

The first time it starts, macOS asks whether HomeRelay may use your Home data. Allow it; if you didn't, change it in System Settings → Privacy & Security → Home.

```bash
curl -H "Authorization: Bearer $TOKEN" http://my-mac.local:18796/api/v1/scenes
```

The whole API, with examples, is in [docs/API.md](docs/API.md).

<details>
<summary><b>Running it, settings and layout</b></summary>

<br/>

**Keeping it running.** A LaunchAgent (`<bundle id>.backend`) runs `scripts/run.sh`, which starts the app through LaunchServices (HomeKit needs a real app launch) and relaunches it within about 5 seconds if it exits. The wrapper does the restarting because launchd delays its own restarts when the Mac is busy.

- Stop: `launchctl bootout gui/$(id -u)/<bundle id>.backend`
- Start again: `scripts/install.sh --no-build`
- Test a write: `scripts/smoke.py --write "Floor Lamp"` toggles it twice and checks the event.

**Settings** (LaunchAgent environment):

| Variable | Default | What |
| --- | --- | --- |
| `HOMERELAY_PORT` | `18796` | Port |
| `HOMERELAY_HOST` | `::` | Listen address (IPv6 and IPv4) |
| `HOMERELAY_POLL_SECONDS` | `30` | Re-read values that don't send change notifications; `0` turns it off |
| `HOMERELAY_LOG_READS` | off | `1` also logs successful GETs |
| `HOMERELAY_TOKENS_FILE` | Application Support | Token hashes, reloaded on change |
| `HOMERELAY_EVENT_LOG` | `…/HomeRelay/hot.sqlite` | Event log path; `off` disables it and stream resume |
| `HOMERELAY_SAMPLE_MINUTES` | `60` | How often an unchanged value is still logged |
| `HOMERELAY_HISTORY_DIR` | off | Long-term history directory on another disk; set by `scripts/history-setup` |
| `HOMERELAY_BRIDGE` | off | `1` publishes States into Apple Home as a HomeKit bridge on `HOMERELAY_BRIDGE_PORT` (51827). It needs Local Network access; `/health/bridge` says whether it runs |
| `HOMERELAY_BACKUP_DIR` | `…/HomeRelay/backups` | Nightly history backups (internal disk) |

Machine-specific values go in `Config/local.env` (one `KEY=VALUE` per line, not in git); `scripts/install.sh` passes them to the LaunchAgent.

**Layout**

| Path | What |
| --- | --- |
| `Packages/HomeRelayCore` | HTTP server (SwiftNIO), router, auth, values, events. No HomeKit, so `swift test` runs it against a fake home. |
| `Sources/HomeRelay` | The Mac Catalyst app: HomeKit, naming, config, Bonjour. |
| `scripts/` | Build, install, LaunchAgent wrapper, token tool, smoke test. |

**Tests**

```bash
cd Packages/HomeRelayCore && swift test
```
</details>

## Related projects

- **[Orb](https://github.com/shhish/orb)**: a round ESP32 display that shows your rooms and runs scenes through HomeRelay.
- **[Switchboard](https://github.com/shhish/switchboard)**: gives AI agents (Claude, Codex, ChatGPT) Apple Home tools through HomeRelay, with approvals for locks and garage doors.

Issues and pull requests are welcome. The repo is mirrored from a private Gitea, so merged PRs come back with the next sync. MIT licensed, see [LICENSE](LICENSE).
