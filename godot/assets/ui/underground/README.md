# Underground cutaway art (HPA-752)

Pictures for the full-screen underground in the picture-first HUD (HPA-868). Nothing loads them yet.

| File | Size | Use |
| --- | --- | --- |
| `room_shelter.png`, `room_greenhouse.png`, `room_coal_vein.png`, `room_geothermal_tap.png`, `room_lab.png`, `room_deep_mine.png` | 736×400 | One built room each. The bottom right corner is calm, for the room's number. |
| `room_empty.png` | 736×400 | A dug-out slot with no room. |
| `room_dig.png` | 1200×368 | The level being dug. The right half is calm, for the dig progress. |
| `rock_wall.png` | 1024×1024 | Backdrop around the rooms. Repeats across and down. |
| `shaft.png` | 128×256 | Ladder and lift shaft. Repeats down. |
| `surface_strip.png` | 2560×160 | Snow ground line, transparent above. Repeats across. |

The room pictures fill their whole rectangle, so the HUD rounds the corners if it wants a cavern shape. Set texture repeat on the nodes that draw the three repeating pictures.

Sources and scripts are in `art-src/2026-12-22/`.
