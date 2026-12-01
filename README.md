# hue2lox

[![Buy Me A Coffee](https://img.shields.io/badge/Buy%20me%20a%20coffee-jan__hajek-FFDD00?logo=buymeacoffee&logoColor=black)](https://buymeacoffee.com/jan_hajek)

A [LoxBerry](https://wiki.loxberry.de) plugin that connects **Philips Hue bridges** (CLIP API v2) to a **Loxone Miniserver** in both directions – local network only, no cloud. States arrive in Loxone as UDP datagrams the moment the bridge reports them (event stream, no polling); commands go back over UDP or HTTP.

## Features
- Several bridges at once, pairing from the web UI (press the link button)
- Live states of lights, rooms, zones, scenes, smart scenes, entertainment areas, motion / temperature / light level / contact sensors and batteries
- **Tap Dial and other switches**: button events (press, repeat, short / long release) and the rotary dial (direction, steps), as event codes and pulses
- **Flexible selection**: only what you tick is exported – by default just rooms and zones; buttons and dials report when used
- **Scene numbers**: every scene name gets one number that means the same scene in every room, zone and bridge – `grouped_light/<uuid>/scene=<number>` from a single analog Virtual Output, plus the active scene number per room as a state
- **Smart scenes** (e.g. *Natural light*) by number or name, with the active one reported back as a number
- **Copy scenes** between rooms and zones (also across bridges): palette, colours, brightness, gradients, auto-dynamic and speed, spread over the target's lights, under the same name and number; existing scenes are never overwritten; smart scenes such as *Natural light* are copied together with the scenes they switch between
- **Delete scenes** in bulk by keep list (preview first; smart scenes and the scenes they use are never touched) – handy when a bridge reports "507 Insufficient Storage"
- Downloadable Loxone templates (Virtual UDP Input, Virtual Output) for exactly the selected resources and fields
- Live event monitor and command tester in the web UI

## Requirements
- LoxBerry 3.0 or newer
- Hue Bridge (square, v2) with a recent firmware, fixed IP address

## Installation
1. LoxBerry → **Plugin Management** → install the ZIP from the [latest release](https://github.com/mi3k8y/hue2lox/releases/latest).
2. Open the plugin → **Bridges & settings** → search or enter the bridge IP → press the link button on the bridge → **Pair**.
3. Enter the Miniserver IP and the UDP ports, tick the rooms and zones you want on the **Devices** tab, download the templates on the **Loxone templates** tab and import them in Loxone Config.

## Loxone
### States – Virtual UDP Input
`hue/<type>/<uuid>/<field>=<value>`, e.g. `hue/grouped_light/<uuid>/on=1`, `hue/grouped_light/<uuid>/scene=3`, `hue/relative_rotary/<uuid>/steps=30`.

### Commands – Virtual Output (UDP or HTTP)
`<type>/<uuid>/<key>=<value>[&...]`

| Command | Example |
|---|---|
| on / off, brightness % | `light/<uuid>/on=1`, `grouped_light/<uuid>/bri=60&tt=2000` |
| colour (Loxone RGB / colour temperature) | `light/<uuid>/rgb=<v>`, `light/<uuid>/ctk=2700` (Kelvin) or `ct=370` (mirek) |
| scene by number | `grouped_light/<uuid>/scene=<v>` (`&dynamic=1&bri=60&tt=2000`) |
| smart scene by number or name | `grouped_light/<uuid>/smart_scene=1`, `grouped_light/<uuid>/smart_scene=Natural light&bri=60` (0 stops) |
| copy a scene into this room / zone | `grouped_light/<uuid>/scene_copy=<v>` |
| bulk delete (script) | `bridge/<bridge id or all>/scene_delete_except=1,2,101-108&dry_run=1` |
| scene / smart scene / entertainment | `scene/<uuid>/recall=1`, `smart_scene/<uuid>/on=1`, `entertainment_configuration/<uuid>/on=0` |

The full list per resource is in the plugin (**Loxone templates** and **Help**). HTTP: `http://<loxberry>/plugins/hue2lox/ctrl.cgi?c=<command>`.

## Limitations
- Scene numbers come from the scene names on your bridges; renaming a scene in the Hue app gives it a new number unless you assign the old one.
- A copied scene is a static spread of the source's looks over the target lights – the Hue app's own "smart" placement of colours per light is not reproduced.
- Entertainment streaming is not supported, only starting and stopping areas.

## Disclaimer
Unofficial community project, **not affiliated with, endorsed by or supported by Signify / Philips Hue**. Philips and Hue are trademarks of their owners. Use at your own risk.

## Support the project
If the plugin saves you time, you can [buy me a coffee](https://buymeacoffee.com/jan_hajek).

## License
MIT, see [LICENSE](LICENSE).
