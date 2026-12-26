# The 50-second film

Three films of Niu, with the interface and the captions in Catalan, Spanish and English: 1920 × 1080, 30 frames a
second, no sound. The middle part is one continuous recording of the real app on invented data; the cover, the captions, the
pointer and the closing card are drawn over it by `film.swift`.

```bash
./build-app.sh                                  # a release build, if there is none
tools/film/film.sh record build/Niu.app         # the takes, then the films (about three minutes)
tools/film/film.sh render build/film/record.XXXXXX   # the films again, from takes already recorded (about one minute)
```

Every run writes to a new folder under `build/film` (not in git) and prints its path: the three `.mp4`, their covers
(`Mosaic-*.png`) and a sheet with a frame of every scene (`*-scenes.jpg`). Look at the sheets before using a film.

`record` needs an Apple silicon Mac with Xcode 26, Python 3 and the ports 39872 to 39874 and 38192 free. It starts
three MongoDB (one per language) and a GraphQL server on 127.0.0.1 and stops them when it ends. It opens three Niu
windows in the background, with temporary profiles; your connections are not read.

## What to change where

| To change | Edit | Then |
|---|---|---|
| Captions, cover, pointer, closing card | `film.swift` | `render` |
| What the app does in the recording and when, its tables and documents | `Story.swift` | `record` |
| The invoices of the payments API | `payments.py` | `record` |
| Nothing: the app itself has changed | nothing | `record` |

`Story.swift` and `film.patch` go on a copy of `Sources/Niu`, never into the product. The patch is four small changes:
it hands the `log` screenshot scene and its window to `Story.swift`, gives the chart more height, and calls the demo
shop ERP, a name that fits whole in the sidebar. If the sources have
moved on and it no longer fits, `record` stops before anything opens: adapt the patch, keeping the product's changes.

Every time in `Story.swift` and in `film.swift` is a second of the film. Move a step in one and move it in the other.

In `film.swift`:

- `steps` has the caption of every step, with the second it starts. It is the only text around the window, so it names
  what is on screen (MongoDB, a GraphQL API, Global SQL) and leaves about a second for every 17 letters.
- `pointer` holds the path of the pointer in a window of 440 × 275. If a control moves, or its name gets longer in one
  language, measure it again on a frame. The history, `checkout` and the payments' `orders` are clicked in the sidebar.
- `readLine` reveals each caption from left to right in 0.3 to 1.5 seconds, by its length, never word by word.
- `windowButtons` draws the red, yellow and green buttons, because a window in the background is recorded without them.
- The recorded window is 1360 × 850 points, with the sidebar at 230. In the film it takes 1440 × 900 pixels from (240, 80); the caption sits under it, on the line 1046.

The films are H.264 at a set quality, not a set bit rate: about 4 MB each, small enough for a README or the website. A
GIF of the same film weighs as much at half the width and a third of the frames, and its text is blurred.

## The story

| Seconds | Scene |
|---|---|
| 0–4.5 | The cover: a mosaic of 14 panels, with what Niu is in the middle |
| 4.5–13.5 | The schema map: among twenty tables, Niu finds the path from cities to invoices and writes the SQL |
| 13.5–20.5 | The change history: you typed 15.49 € by mistake instead of 154.90 €; the change is reviewed and the old amount comes back |
| 20.5–26 | The sales channel, in MongoDB: a card sums up its document in two columns, then opens with every nested object |
| 26–30 | The payments API: INV-1004 is pending and INV-1006 is paid |
| 30–37.6 | One Global SQL query over SQLite, MongoDB and GraphQL keeps the five paid invoices |
| 37.6–42 | A pivot table, by city and channel, with colours: where did you earn the most? |
| 42–47 | The bar chart: Reus comes first with 154.90 € |
| 47–50 | The closing card |

`record` counts the frames of every second of the takes, and records them again when the system delivered too few (it
happens now and then, and the moving dots of the schema look cut). It also checks what the captions say
(twenty tables, the path, the restored amount, five invoices, Reus with 154.9) and stops if it is not true.
