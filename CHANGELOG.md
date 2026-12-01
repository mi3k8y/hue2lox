# Changelog

## 0.7.0 - 2026-12-01
- Start smart scenes from Loxone: `grouped_light/<uuid>/smart_scene=<number|name>` activates the smart scene of that room or zone via `PUT /clip/v2/resource/smart_scene/<id>` with `{"recall":{"action":"activate"}}`; names may contain spaces and UTF-8 (`%20` in URLs), the exact name wins over a numbered variant ("Natural light 2"); `smart_scene=0` stops the smart scenes of that room; optional `&bri=` / `&tt=` set the brightness right after
- Smart scenes are numbered like scenes (by name, "Natural light 2" counts as "Natural light"; numbers never change by themselves) and the numbers are shown in the Smart scenes section
- State back to Loxone: `hue/grouped_light/<uuid>/smart_scene_no=<n>` (analog, 0 = none, in the Virtual UDP Input template) and `hue/grouped_light/<uuid>/smart_scene=<name|0>`
- New template fields: input "smart scene number" and output "smart scene number" for every room and zone that has smart scenes
- UDP datagrams to the Miniserver are always sent as UTF-8 bytes

## 0.6.1 - 2026-12-01
- Fixed: bulk delete now also keeps every scene assigned to a switch (Tap Dial, dimmer switch) or an automation in the Hue app - any scene referenced by a `behavior_instance` configuration and any scene recalled by a v1 rule of older switches. 0.6.0 protected only the scenes used by smart scenes.
- Preview, dry run and log show separately how many scenes are kept because of smart scenes and because of switches or automations

## 0.6.0 - 2026-11-30
- Bulk delete of scenes ("Delete scenes" on the Scene numbers tab): keep list of numbers, ranges and names (e.g. `1,2,3,4,5,6,101-108`), every other scene is a candidate; optionally one bridge only and selected rooms and zones only
- Smart scenes and every scene a smart scene switches to are never deleted
- "Preview" lists scene, rooms and zones, bridge and count without deleting anything; "Delete" appears only after the preview, asks for confirmation and deletes exactly the previewed scenes (refused if the scenes changed in between)
- Deletes via CLIP v2 `DELETE /clip/v2/resource/scene/<id>` with a 0.3 s pause between requests; every failure goes to the log and the summary
- Scenes are re-read afterwards; numbers of the kept scenes never change
- New command for scripts (UDP command port or `ctrl.cgi?c=`): `bridge/<bridge id|all>/scene_delete_except=<list>[&dry_run=1]`; runs in the background, `dry_run=1` only logs what would be deleted
- HTTP 507 from the bridge when creating or copying a scene is now logged as "bridge scene storage full - delete unused scenes"
- Bridge ids are shown in the bridge choice of the delete section

## 0.5.1 - 2026-11-29
- Copy smart scenes (e.g. Natural light) between rooms and zones: the scenes its timeslots point to are copied first (a scene of the same name already in the target is reused), then the smart scene is created with the same timeslots, recurrence, transition and image; a smart scene of the same name is never overwritten
- New "Smart scenes" section on the Scene numbers tab with source choice and "Copy to..."

## 0.5.0 - 2026-11-29
- Copy scenes between rooms and zones (Hue API v2): "Copy to..." on the Scene numbers tab, with a choice of target rooms and zones on every bridge, including "all rooms and zones where it is missing"
- The copy takes the palette (color, color_temperature, dimming, effects), the per-light looks (on, brightness, xy colour, colour temperature, gradient points and mode), auto-dynamic, speed and the scene image from the source, spreads the looks over the target's lights and adapts them to each light (gradient only on gradient lights, xy converted to colour temperature for white-ambiance lights, brightness only for white lights)
- The copy gets the same name and therefore the same scene number; a scene of the same name that already exists in the target is never overwritten, only reported
- Source per scene selectable on the Scene numbers tab (default: the room or zone with the most lights)
- New Loxone command `grouped_light/<uuid>/scene_copy=<number>` (template field, off by default); results go to the live events and the plugin log
- Fixed: commands from Loxone now see scene numbers and sources assigned after the daemon started

## 0.4.0
- Scene numbers: one number per scene name, the same in every room, zone and bridge; `grouped_light/<uuid>/scene=<number>` and a state input with the active scene number per room

## 0.3.0
- Selection of exported resources and fields (rooms and zones by default), per-field Loxone templates

## 0.2.0
- Rewrite: event daemon with one listener per bridge, UDP states and commands, Tap Dial buttons and rotary, sensors, scenes, smart scenes, entertainment areas
