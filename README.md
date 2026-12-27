MIT LICENSE
# Serpent — snake for the VISE phone

A classic snake game as a phone app for VISE (GTA VI 1.0.2.1, every
port/install VISE supports). It lives on the iFruit home screen like a stock
app: pressing its tile opens a cloned stock screen that we take over, and
the game is drawn **on the handset in the player's hand** (690×1206 render
target) — never as a screen overlay.

**Install (extract-and-run):** merge this folder's `scripts\` tree into
`<port>\scripts\` (overwrite when asked):

```text
scripts\serpent.luau                the game
scripts\lib\phone_clone_pool.luau   stock-screen allocator (shared)
scripts\lib\phone_glyphs.luau       font metrics for the drawn text
scripts\media\serpent.png           tile icon
scripts\media\serpent_*.png         board, head, apple and effect pictures
scripts\media\phone_glyphs.png      font atlas picture
scripts\media\phone_px.png          8x8 sprite tile
```
portwatch-verify-tibxhjgkx6z2
No other files are needed. Restart the game (or hot-reload by editing the
script) and open the phone.

**More Tiles — recommended if you run many phone apps:**
[More App Slots](https://github.com/grosskeks/More-App-slots/releases)
(`vise-more-tiles.asi` → `<port>\plugins\`, then restart) — raises the core
registry 32 → 64 tiles and removes the stock-clone collision. Works with or
without it.

Files:

| File | What it is |
| --- | --- |
| `scripts\serpent.luau` | The whole game, one script |
| `scripts\lib\phone_clone_pool.luau` | Stock-screen allocator (queue, catalog, claims) |
| `scripts\lib\phone_glyphs.luau` | Font metrics for the in-handset text |
| `scripts\media\serpent.png` | Tile icon |
| `scripts\media\serpent_*.png` | Board (13/17/21), head/jaw/blink/dead sprites, apple, disc, mark |
| `scripts\media\phone_glyphs.png` | Font atlas picture |
| `scripts\media\phone_px.png` | 8×8 sprite tile used for rectangles |
| `banner.png` | Project banner |

## Controls

- **Arrows / D-pad** — steer (first press starts the run)
- **A / ENTER** — start, or retry after game over
- **B / BACKSPACE** — close the app (closing the phone pauses the run)

Eat the apple to grow; walls and your own tail end the run. Best score
persists in `vise.storage` (`best`); clone picks never persist.

## Modes & settings

15 single modes: classic, borderless, wall, portal, cheese, twin, winged,
yinyang, key, sokoban, poison, minesweeper, statue, light, shield — plus
blender presets (Dark Portals, Wrap Walls, Glass Cannon, Chaos) that mix
them. Apples per run: 1 / 3 / 5. Speeds: Slow / Normal / Fast. Boards:
13×13 / 17×17 / 21×21. Defaults every entry: Classic, 1 apple, Normal
speed, Normal board. Mode choices are made in the menu/pause and are not
persisted.

## How it works

- **Tile:** a clone of a free stock app screen, allocated by
  `phone_clone_pool` (FIFO queue across apps; the clone lands at the next
  grid fill, then persists across every phone open; live tiles are adopted
  on hot reload; claims are session-only, never saved).
- **Open/close:** detected the same tick via the phone's UIEVENTS channel
  (`ACTION_OPEN`/`ACTION_CLOSE`/`ACTION_BACK` peeked before the stock screen
  builds), with `screen_state` focus as corroboration.
- **Screen:** raw script-sprite draws (own glyph-atlas text) painted into a
  render target linked onto the handset entity. While the game is open,
  phone navigation controls are disabled every tick and action messages are
  popped off the queue, so the stock screen underneath stays inert. On
  close the handset's previous target is restored and ours freed.
- **Name:** the tile/pill label comes from registration; the stock screen's
  label hash is overridden with "Serpent" at claim time, before the phone
  is ever opened, so the name is right on the very first open.

Do not rewrite the queue, launch detection, render-target, input, or
back-handling blocks when editing the game logic — they are the proven
multi-app-safe, reopen-safe parts. Change gameplay in the snake/board/
paint code and rows/menus only.

## Validate & test

```bat
python <port>\tools\vise-manage.py validate scripts\serpent.luau
```

In-game: confirm `vise.log` shows `[stock-pool] serpent: tile … cloned from
stock …`, then `[Serpent] opened via event open`, `allocated RT …`, and
`handset linked to Serpent RT …`. Play a run, close the phone mid-run
(paused), reopen and resume, die and retry, close/reopen the phone and
press the tile again — every cycle should behave identically.
