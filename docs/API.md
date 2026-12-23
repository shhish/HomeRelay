# HomeRelay API (v1)

HomeRelay serves Apple Home on the local network from the Mac mini, so any device on the network can see and control what the Home app shows.

- **Base URL:** `http://<mac>.local:18796/api/v1`, or the Mac's LAN IP on port 18796. IPv4 and IPv6 both work.
- **Connections:** HTTP/1.1 keep-alive. A connection with no traffic for 2 minutes is closed; event streams stay open because of their keepalives.
- **Discovery:** Bonjour/mDNS service `_homerelay._tcp`, TXT `api=/api/v1`.
- **Auth:** `Authorization: Bearer <token>` on everything except GET `/health`, `/health/ready`, `/health/history` and `/health/bridge`. Create tokens with `scripts/homerelay-token add NAME`. Tokens are `control` (full access) or `--read-only` (`read`: reads and events; `/bridge` requires control).
- **Format:** JSON in and out. Errors are `{"error": {"code": "...", "message": "...", "candidates": [...]}}`.

## Referring to things

Wherever a path takes `{ref}`, use an id or a name:

- Ids are HomeKit UUIDs. A scene can receive a new id when PUT replaces its HomeKit action set. Prefer ids in firmware and retain the id returned by a scene PUT.
- Names match case-insensitively. If two accessories share a name, use `Room/Name` (URL-encoded, so `Office%2FDesk%20Lamp`), or you get `409 ambiguous` listing each candidate as `Room/Name (id)`. Twins in the same room need their id.
- `?home=` (id or name) narrows to one home. Without it, every home is searched.

## Endpoints

| Method | Path | Scope | What it does |
|---|---|---|---|
| GET | `/health` | none | `{"status":"ok"\|"degraded","homekit":"ready"\|"starting"\|"notAuthorized"\|"noHomes","eventLog":"ok"\|"failing"\|"off","bridge":"ok"\|"unpaired"\|"starting"\|"failing"\|"off","history":{…},"service","version"}`; `degraded` when HomeKit isn't ready or the bridge is failing |
| GET | `/health/ready` | none | The same body; `503` unless HomeKit is ready (for monitors) |
| GET | `/homes` | read | Homes with room, accessory and scene counts |
| GET | `/snapshot?refresh=1&compact=1` | read | Everything: rooms, accessories (with services and characteristics) and scenes, per home |
| GET | `/rooms` | read | Rooms with the ids of their accessories |
| GET | `/accessories?room=&category=&refresh=1&compact=1` | read | Accessories, optionally filtered |
| GET | `/accessories/{ref}` | read | One accessory, with values freshly read from the device (`?refresh=0` to use cached values) |
| POST | `/accessories/{ref}` | control | Set values by name, e.g. `{"on": true, "brightness": 40}`; returns the accessory |
| PATCH | `/accessories/{ref}` | control | Alias of POST `/accessories/{ref}` |
| POST | `/accessories/{ref}/toggle` | control | Flip `on`, `active` or the lock, whichever the accessory has |
| PUT | `/characteristics/{id}` | control | Low-level write: `{"value": ...}` to one characteristic by id |
| GET | `/scenes?home=&detail=true` | read | Scenes as the Home app shows them, with actions when `detail=true` |
| GET | `/scenes/{id}` | read | One scene with its actions |
| PUT | `/scenes/{name-or-id}` | control | Replace a user scene's characteristic actions, optionally creating the scene by name |
| DELETE | `/scenes/{id}` | control | Delete a user scene, returning `204 No Content` |
| POST | `/scenes/{ref}/run` | control | Run a scene |
| GET | `/automations?home=&enabled=true` | read | Apple Home automations with their triggers and actions |
| GET | `/automations/{id}?home=` | read | One Apple Home automation, with its triggers and actions |
| POST | `/automations/{id}` | control | Set `{"enabled": false}` or `{"enabled": true}` and return the updated automation |
| GET | `/events?accessory=ID,ID&since=SEQ` | read | Server-sent events stream of changes, resumable (see below) |
| GET | `/events/stats?hours=24` | read | Event log size, position and event counts by type and origin over the window |
| GET | `/states` | read | Virtual accessories ("States") and their values |
| GET | `/states/{ref}` | read | One State by id, `state:<id>` or name |
| GET | `/bridge` | control | HomeKit bridge status; while unpaired, its setup code and `X-HM://` payload |
| POST | `/states` | control | Create one: `{"name": "Guest mode", "kind": "switch", "resetAfter": 3600}` |
| PUT | `/states/{ref}` | control | `{"on": true}`; also `name` and `resetAfter` (seconds, or null) |
| POST, PATCH | `/states/{ref}` | control | Aliases of PUT `/states/{ref}` |
| DELETE | `/states/{ref}` | control | Remove a State |
| GET | `/history/series?accessory=ID&type=` | read | Recorded series: id, characteristic id, kind, unit, names, first and last seen |
| GET | `/history?series=ID,ID&from=&to=&step=auto` | read | Values over a time range (see History) |
| GET | `/history/summary?series=ID&window=1h` | read | One series summarised over a recent window, up to `14d` |
| GET | `/health/history` | none | History status; `503` when unhealthy (for monitors) |
| GET | `/health/bridge` | none | `{"state":…,"reason"?}` for the HomeKit bridge (states as in `/health`); while failing, `reason` is `localNetwork`, `portInUse` or `other` and the status is `503` (for monitors). The setup code and full error are only in `GET /bridge` |

Health routes accept GET only. Other methods, including HEAD, return `405 method_not_allowed` with `Allow: GET`; the server does not currently implement HEAD response semantics. Other routes support unauthenticated OPTIONS for CORS preflight.

`refresh=1` reads from the devices any value that HomeKit isn't already keeping current through change notifications; values under notification are already live. Battery-powered devices are only read for values never seen before, since each read wakes the sensor (seconds of delay, and battery drain). A value that doesn't answer within 6 s is skipped, and not retried for 5 minutes, so one dead device doesn't slow every request. Vendor-defined (`custom.*`) values are never read; their `value` is whatever HomeKit last cached. Without `refresh`, values come from HomeKit's cache. In the background, values without notifications are re-read every 30 s, and mains-powered devices are fully re-read every 10 minutes. If a re-read finds that a motion, occupancy or contact sensor changed without notifying, HomeRelay renews all notification registrations (at most once an hour), because HomeKit can drop them when a home hub restarts. It also renews them whenever HomeKit reports that the hub has reconnected.

Right after a write, a bridged device (Hue, Homebridge) can briefly report its previous value if read directly. Trust the write's response, or wait for the change event.

## Accessories

```json
{
  "id": "6D3A…",
  "name": "Floor Lamp",
  "home": "Home",
  "room": "Bedroom",
  "category": "lightbulb",
  "reachable": true,
  "bridged": true,
  "manufacturer": "Govee",
  "model": "H6076",
  "state": {"on": true, "brightness": 60, "hue": 30, "saturation": 80},
  "services": [
    {"id": "…", "type": "lightbulb", "name": "Floor Lamp", "primary": true,
     "characteristics": [
       {"id": "…", "type": "brightness", "label": "Brightness", "value": 60,
        "format": "int", "unit": "percentage", "min": 0, "max": 100, "step": 1,
        "readable": true, "writable": true, "notifies": true}
     ]}
  ]
}
```

`state` is the short version most clients need: characteristic type to value, primary service first, with device-information and vendor-specific values left out. `services` has everything, including ids and limits for building controls. Add `?compact=1` to `/accessories`, `/accessories/{ref}` or `/snapshot` to return `services: []` and keep responses small (useful on the ESP32); `state` and the other accessory fields remain.

Vendor-defined services and characteristics (Hue, Ecobee, Eve and so on) have the type `custom.<first 8 hex digits of their UUID>`. `category` is what Apple reports, except that bridged accessories Apple calls `other` get a category from their main service.

Common `state` keys: `on`, `active` (fans, purifiers, TVs: 0/1), `brightness`, `hue`, `saturation`, `colorTemperature`, `currentTemperature`, `targetTemperature`, `currentHeatingCooling`, `targetHeatingCooling` (0 off, 1 heat, 2 cool, 3 auto), `humidity`, `lockState` / `lockTarget` (0 unsecured, 1 secured), `rotationSpeed`, `position` / `targetPosition`, `motion`, `occupancy`, `contact` (0 closed, 1 open), `batteryLevel`, `lowBattery`, `inUse`, `doorState` / `doorTarget`. Anything else gets a camelCased version of Apple's label.

Categories include `lightbulb`, `outlet`, `switch`, `fan`, `thermostat`, `doorLock`, `door`, `window`, `windowCovering`, `garageDoor`, `sensor`, `securitySystem`, `bridge`, `camera`, `doorbell`, `button`, `airPurifier`, `heater`, `airConditioner`, `humidifier`, `dehumidifier`, `television`, `speaker` and `other`.

## Setting values

`POST /accessories/{ref}` takes any writable characteristic type as a key. Values are made to fit: `"on"`, `1` and `true` all work for switches; numbers are clamped to the device's range and rounded to its step, so `150` brightness becomes `100`. Turning on is applied before other keys, so `{"brightness": 30, "on": true}` turns the light on first. Turning off is applied last, because many lights switch back on when their brightness changes. Two shortcuts:

- `on` works for accessories that use `active` instead of a power switch (most fans and purifiers).
- `locked: true|false` sets a lock's target state.

An unknown key returns `422` listing what the accessory can write.

## Scenes

`GET /scenes` returns `id`, `name`, `home` and `kind`. That summary also appears in `/snapshot` and in the response to running a scene. Use `GET /scenes?detail=true` or `GET /scenes/{id}` to include an `actions` array, which can be empty. Each entry uses the same shape as an action in an automation. A `characteristicWrite` includes a `characteristic` reference and `targetValue`. Other actions report `type: "unknown"` and their HomeKit `class`. Trigger-owned action sets are listed with their automations.

For example, `PUT /scenes/Studio%20Evening?home=Demo%20Home` with a control token creates or updates the example scene.

```json
{
  "actions": [
    {
      "accessoryId": "88888888-8888-4888-8888-888888888888",
      "values": {"on": true, "brightness": 40, "colorTemperature": 350}
    }
  ],
  "create": true
}
```

- PUT returns `200` with the detailed scene. Names match case-insensitively. Use the scene id or `?home=` to resolve an ambiguous name. Set `create: true` to create a missing scene by name. If HomeRelay sees several homes, choose the home with `?home=` when creating. A missing id or a missing name without `create: true` returns `404 not_found`.
- Each `accessoryId` must be an id in the scene's home. The same friendly names, aliases and coercion rules as accessory writes apply. HomeRelay validates the entire request before changing the scene. Invalid values and duplicate targets return `422 invalid_value`, including aliases that resolve to the same characteristic.
- PUT adds and updates actions before removing obsolete characteristic writes. Use `"actions": []` to clear all characteristic writes. Actions of unknown types stay in the scene. Editing a scene leaves accessory values alone until the scene runs.
- If HomeKit rejects an in-place edit with `alreadyExists`, HomeRelay can rebuild the scene under its original name. A successful rebuild returns the replacement's new `id`. Clients should use that id for future calls. HomeRelay skips replacement for scenes that contain actions it cannot copy or that an automation references.
- PUT and DELETE return `403 scene_protected` for built-in scenes (wake up, sleep, arrive and leave) and for trigger-owned action sets. A read token gets `403 forbidden`. A second scene edit in the same home while one is in progress returns `409 scene_busy`.
- If HomeKit rejects an edit and recovery fails, HomeRelay returns `502 scene_edit_failed`. The message lists the failed operation, any in-place changes HomeKit accepted, and any replacement or cleanup failure. Failed action edits include the HomeKit characteristic type, service type and accessory name when available. Use GET to check the scene before retrying. Successful PUT or DELETE and partial edits that changed a scene publish a `homes` event.

## Automations

`GET /automations` lists every trigger that HomeKit exposes. Use `?home=` with a home id or name, `?enabled=true` for enabled automations or `?enabled=false` for disabled automations. The filters can be combined. An event trigger with an empty `events` array is included in the list.

`GET /automations/{id}` returns one automation by its id, with a read or control token. Use `?home=` to narrow the lookup. An unknown id returns `404 not_found`.

`POST /automations/{id}` takes the automation id from the list and a body such as `{"enabled": false}`. It requires a control token and returns one automation in the same shape as a list entry. `?home=` can narrow the lookup. An unknown id returns `404 not_found`. An invalid `enabled` filter or a body with missing, extra or non-boolean fields returns `400 bad_request`.

```json
[
  {
    "id": "11111111-1111-4111-8111-111111111111",
    "name": "Light the studio on motion",
    "home": "Demo Home",
    "enabled": true,
    "lastFired": null,
    "kind": "event",
    "events": [
      {
        "type": "characteristic",
        "characteristic": {
          "id": "22222222-2222-4222-8222-222222222222",
          "type": "motion",
          "label": "Motion Detected",
          "serviceId": "33333333-3333-4333-8333-333333333333",
          "accessoryId": "44444444-4444-4444-8444-444444444444",
          "accessory": "Studio Motion Sensor",
          "room": "Studio"
        },
        "triggerValue": true
      }
    ],
    "endEvents": [{"type": "duration", "duration": 300}],
    "recurrences": [{"weekday": 2}, {"weekday": 3}],
    "executeOnce": false,
    "predicate": {
      "type": "comparison", "operator": ">",
      "left": {"type": "now"},
      "right": {"type": "dateComponents", "value": {"hour": 17, "minute": 30}}
    },
    "actionSets": [
      {
        "id": "55555555-5555-4555-8555-555555555555",
        "name": "Studio light",
        "type": "triggerOwned",
        "actions": [
          {
            "type": "characteristicWrite",
            "characteristic": {
              "id": "66666666-6666-4666-8666-666666666666",
              "type": "on",
              "label": "Power State",
              "serviceId": "77777777-7777-4777-8777-777777777777",
              "accessoryId": "88888888-8888-4888-8888-888888888888",
              "accessory": "Studio Floor Lamp",
              "room": "Studio"
            },
            "targetValue": true
          }
        ]
      }
    ]
  }
]
```

- `lastFired` is ISO 8601 when HomeKit supplies a value, otherwise `null`. `kind` is `event`, `timer` or `other`. Timers have an ISO 8601 `fireDate` and may include a `timeZone` identifier and a `recurrence` object such as `{"day": 1}`.
- Event triggers have `events`, `recurrences` and `executeOnce`. `endEvents` are present when configured and describe when HomeKit restores the previous state. Date components use fields such as `hour`, `minute` and `weekday` (1 is Sunday). When set, a component object's `timeZone` is an object with an `identifier` field.
- `characteristic` events use the same friendly characteristic types and value encoding as accessories. A missing `triggerValue` means any change. `buttonEvent` values are numeric (0 single press, 1 double press, 2 long press). For `thresholdRange`, an absent `min` or `max` leaves that side unbounded.
- `significantTime` has a `significantEvent` of `sunrise` or `sunset` and an optional `offset` in date components. `calendar` has `dateComponents`. `duration` is measured in seconds. `presence` has a `userType` (`currentUser`, `homeUsers`, `customUsers`) and a `presenceType` (`everyEntry`, `everyExit`, `firstEntry`, `lastExit`). A `location` event includes `region` when HomeKit supplies it, with `identifier`, `notifyOnEntry` and `notifyOnExit` and, for a circular region, `latitude`, `longitude` and `radius` in metres. Other events include `type: "unknown"`, `class` (the Objective-C class name) and `description`.
- `predicate` is present when HomeKit supplies a condition. `and`, `or` and `not` nodes have a `predicates` array. A `comparison` has an `operator` (`==`, `!=`, `<`, `<=`, `>`, `>=`) and `left` and `right` operands. Operands include `keyPath` (with `keyPath`), `constant`, `date`, `dateComponents` and `characteristic` (with `value`), `presence` (with event fields) and `now` (with optional additive `offset`). A `characteristic` condition pairs a `characteristic` reference with an `operator` and `value`. Conditions outside the structured form are returned as HomeKit's `predicateFormat` string.
- Action set types are `wakeUp`, `sleep`, `homeArrival`, `homeDeparture`, `user` and `triggerOwned`. Unsupported actions include their Objective-C class name, for example `{"type":"unknown","class":"HMShortcutAction"}`.

## Events

`GET /events` keeps the connection open and sends [server-sent events](https://html.spec.whatwg.org/multipage/server-sent-events.html):

```
id: 4182
event: characteristic
data: {"accessory":"Floor Lamp","accessoryId":"6D3A…","characteristic":"on","characteristicId":"…","home":"Home","origin":"notification","room":"Bedroom","seq":4182,"serviceId":"…","ts":"2026-10-26T22:31:04.512-0400","type":"characteristic","value":false,"via":"outside"}

id: 4183
event: characteristic
data: {…,"by":"orb","cause":"routine:hall-1","origin":"write","seq":4183,"value":true}

id: 4184
event: reachability
data: {"accessory":"Tower Fan","accessoryId":"…","reachable":false,"seq":4184,"type":"reachability",…}

id: 4185
event: homes
data: {"type":"homes","seq":4185,…}
```

- `characteristic` events come from HomeKit's change notifications, from HomeRelay's own writes and scene runs, and from the 30-second re-read for devices that don't send notifications. Vendor-defined (`custom.*`) values are not streamed.
- `origin` says where a value came from: `notification` (the device reported it), `poll` (a re-read found a change), `write` or `scene` (HomeRelay set it, so `value` is what was requested; the device's own report follows as a `notification` if it sends one). Writes and scene runs also carry `by` (the token name) and, for scenes, `scene`. A notification repeating the previous value within 10 seconds is dropped as a duplicate, except button presses.
- Send `X-HomeRelay-Cause: <id>` (up to 128 printable characters, no spaces) with a write or scene run, and the events it causes carry `cause: "<id>"`. A routine engine uses this to recognise its own actions.
- Observed actuator changes (`notification` or `poll`) carry `via`. Sensor readings and periodic samples omit it.
  - `homerelay` means a write or scene run targeted the same characteristic and value in the previous 10 seconds. The observation carries the request's `by` and `cause` when available.
  - `automation` means an observation in the previous 5 seconds matched an enabled Apple Home automation's characteristic trigger, and the change matches a write action's characteristic and target value. The observation includes `automation: {"id": "…", "name": "…"}`. When several automations match, the most recently observed trigger wins.
  - `outside` means no match was found. HomeKit doesn't identify the person or app that made an outside change. A physical switch looks the same as a change from the Home app, Siri or another controller.
- Attribution uses timing and values. Polling or missed notifications can hide a trigger or change its observed order. The matcher uses characteristic events and visible write actions, so time and presence triggers, threshold ranges, end events and shortcut actions can be missed. It does not evaluate HomeKit predicates or confirm that the home hub executed an automation.
- `homes` means accessories, rooms or scenes changed; fetch `/snapshot` again.
- `automation` carries `home`, `automationId`, `automation` (the name) and `enabled` when HomeRelay observes a change in enabled state. `origin` is `write` for an API change or `notification` for a HomeKit update. API changes can include `by` and `cause`. These events are available on streams without an `accessory` filter.
- A `: keepalive` comment line arrives every 15 s. If 45 s pass with nothing, reconnect.
- `?accessory=ID1,ID2` limits the stream to those accessories (ids only).
- The connection closes after the stream ends; open a new one for other requests.

### Resuming

Every recorded event has a `seq` (also sent as the SSE `id:`) that keeps increasing across restarts. Archived events are retained in the hot log for 14 days. Unarchived events wait for history, subject to the hot log's 2 GB logical-data cap: over the cap, oldest events are dropped even if they have not been archived. A failing disk also bounds the in-memory queue at 100,000 events.

- Reconnect with `?since=<last seq you handled>`, or send it as `Last-Event-ID` (browsers' `EventSource` does this for you). Events after it are replayed, then the stream goes live with no duplicates.
- Each install's log has an id, sent as the `X-HomeRelay-Store` response header and in `/events/stats`. Pass it back as `?store=<id>` and a position from a different install is treated as a `reset` rather than resumed.
- A client that reads too slowly to keep up isn't sent a partial stream: it catches up from the log.
- If events you asked for are no longer available, a `gap` frame comes first:

```
id: 2000
event: gap
data: {"type":"gap","missingFrom":1001,"missingTo":2000,"reason":"expired","store":"…","ts":"…"}
```

  `reason` is `expired` (older than the log keeps), `lost` (never written: a disk failure, or the last second before a crash) or `reset` (`since` is ahead of the log or `store` doesn't match, so it came from a different install; `missingTo` is absent). The range is in raw `seq` numbers and may include events your filter wouldn't have shown. After a gap, fetch `/snapshot` for current state.
- Without `since`, the stream starts live, as before.
- Sequence ranges are reserved durably before use. A crash can leave a larger `lost` gap than the number of events actually lost. If the log cannot reserve more numbers, new events are counted as dropped and are not streamed; `/health` reports `eventLog: "failing"` while the reservation error persists. Resume positions must be non-negative and below the maximum signed 64-bit integer; invalid positions return `400`.

## States

States are on/off values HomeRelay keeps itself, for things the house should remember: "Guest mode", "Movie time", "Garage open too long". Routines and clients set them; the HomeKit bridge (when enabled) shows them in the Home app, where a `switch` can be flipped by hand or with Siri and a sensor (`contact`, `motion`, `occupancy`, `leak`) can trigger Apple Home automations.

- `{ref}` is the State's `id` (a slug of its first name, such as `guest-mode`), `state:<id>`, or its name.
- A change is a `characteristic` event on accessory `state:<id>` (room `States`, characteristic `on`, characteristic id `state:<id>:on`), so the event log, history and routines treat States like any device. `origin` is `write`, `bridge` (the Home app) or `reset`.
- `resetAfter` is 1–86400 whole seconds or null. Its absolute deadline survives restarts: an overdue State is turned off at startup, and otherwise only the remaining delay is scheduled. Changing a non-null reset interval while on starts that interval from the update; clearing it cancels the timer. Older State files derive the deadline from `updatedAt`.
- State ids are never reused after deletion; recreating a name allocates a new slug. States record their initial value and a startup sample for history. Periodic device sampling is app-owned; Core does not periodically sample States.
- At most 149 States (one HomeKit bridge holds 150 accessories, one being the bridge). Each keeps its bridge accessory id (`aid`) for life, so the Home app keeps its room and automations.
- **The HomeKit bridge** (`HOMERELAY_BRIDGE=1`) publishes every State as an accessory of a bridge called "HomeRelay States" on port 51827. Pair it once: Home app → Add Accessory → More options → HomeRelay States, then type the `setupCode` from `GET /bridge` (or scan `setupURI` rendered as a QR code). The pairing survives restarts and updates. A `contact` State reads open when on. The bridge needs Local Network access: if macOS denied it, allow HomeRelay under System Settings → Privacy & Security → Local Network and restart HomeRelay (macOS only rechecks at launch). While it can't start, `/health/bridge` answers 503 and `/health` says `"bridge":"failing"`.

## History

With a history directory set up (`scripts/history-setup`), HomeRelay keeps every recorded value long-term. Without one, `/history/summary` still works from the 14-day event log.

- **Series:** one per characteristic. `GET /history/series` lists them with a numeric `id`; anywhere a series is asked for, its `id` or the characteristic id works. `kind` is `numeric` (temperature, brightness), `binary` (motion, contact, on), `enum` (lock state, door state, modes) or `text`.
- **`GET /history?series=ID,ID&from=&to=&step=`**: `from`/`to` are epoch milliseconds or ISO 8601 (defaults: the last 24 hours). `step` is `raw`, `5m`, `1h`, `1d` or `auto` (the finest that stays under about 2,000 points; raw up to 6 hours). Up to 20 series.
  - `raw` returns `points`: `{"t": ms, "value": 21.5, "origin": "notification"}` (`text` instead of `value` for text series). Values from the last minute, not yet archived, are included and merged by event sequence, including distinct events with identical timestamps and values. Responses contain at most 10,000 points per series and set `truncated: true` when more exist; database reads are bounded too. State origins `bridge` and `reset` are preserved.
  - Raw points preserve `via`, `by`, `cause` and `automation` when available, using the event shapes above. Raw rows archived before attribution omit those fields. Rollups summarize values across all sources.
  - Other steps return one entry in `buckets` per bucket from `from` to `to`: `n` (values recorded in it), `coverage` (seconds the value was known), `mean` (time-weighted), `min`, `max`, `last`, `lastMs`, `transitions`, plus `on` (seconds on) for binary and `states` (`{"0": 3600, "1": 120}`, seconds per state) for enum series. A value holds until the next one, so a quiet bucket still has a `mean`, with `n: 0`.
  - 5-minute and hourly buckets align to UTC; daily buckets start at local midnight.
  - `gaps` lists `[start, end]` ms ranges when HomeRelay wasn't running. Values don't carry across a gap.
- **`GET /history/summary?series=ID&window=1h`**: the same summary fields over the last `window` (`90s`, `15m`, `1h`, `7d`; at most `14d`), plus `current` and `since`. For conditions such as "the garage has been open for 10 minutes" (`summary.on` ≥ 600) or "the average temperature over the last hour".
- **Kept.** Raw values are kept for 60 months, 5-minute buckets for 5 years, and hourly and daily buckets forever. A raw month is removed only after its hourly buckets account for every value in it and a backup copy exists.
- `503 history_unavailable` means the history disk isn't available right now. Values wait in the event log while capacity permits; the hot-log cap and a persistently failing disk can cause loss as described above. History times outside years 1–9999 and overflowing duration inputs return `400`.

## Examples

```bash
TOKEN=hr_…
curl -H "Authorization: Bearer $TOKEN" http://my-mac.local:18796/api/v1/accessories
curl -X POST -H "Authorization: Bearer $TOKEN" -d '{"on":true,"brightness":40}' \
  "http://my-mac.local:18796/api/v1/accessories/Floor%20Lamp"
curl -X POST -H "Authorization: Bearer $TOKEN" "http://my-mac.local:18796/api/v1/scenes/Good%20Night/run"
curl -N -H "Authorization: Bearer $TOKEN" http://my-mac.local:18796/api/v1/events
```

ESP32 (ESP-IDF `esp_http_client`): set the `Authorization` header, use `HTTP_METHOD_POST` with a JSON body for writes, and for events open `/events` with a long timeout and parse lines starting with `data: `. Store the token in NVS, not in source.
