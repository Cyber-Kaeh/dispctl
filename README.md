# dispctl

Move displays, change their resolution, and pick the main display from a terminal.
Works with physical displays and BetterDisplay virtual screens (VC1, VirtSpan, …), locally or over SSH.

It's one ~1 MB universal binary (Apple Silicon + Intel, macOS 13+). It talks to CoreGraphics directly,
so **BetterDisplay doesn't need to be installed** and nothing else has to be set up on the target Mac.
The one exception is hidden refresh rates (59.94 & co.) and color modes: those go through BetterDisplay
when it's there (see [Refresh rate and color mode](#refresh-rate-and-color-mode)).

## The lost-main-display fix

When Screen Sharing drops you onto the wrong display and System Settings is out of reach,
run this from **your own Mac** (no Screen Sharing needed):

```bash
dispctl remote user@other-mac
```

That copies dispctl to `~/.dispctl/dispctl` on the other Mac (only when it changed) and opens the
arranger over SSH. Or fix it in one shot:

```bash
dispctl remote user@other-mac rescue
```

`rescue` makes the largest display (or the built-in one, on a laptop) the main one, puts it on the left,
and lines up every other display in a row to its right.

## The arranger

Run `dispctl` with no arguments:

```
 dispctl  ·  other-mac  ·  2 displays  ·  ? help  ·  q quit

  ┌──────────────────────────────┐╔══════════════════════════════╗
  │ 1 ★                          │║ 2                            ║
  │ AVF-8650                     │║ VirtSpan                     ║
  │ 1920x1080                    │╚══════════════════════════════╝
  └──────────────────────────────┘

     #   Display   Resolution                Position      Notes
   1 ★  AVF-8650  1920x1080 HiDPI 59.94Hz   0,0           main
 ▸ 2    VirtSpan  1920x540 60Hz             1920,0
```

| Key | Does |
|---|---|
| `Tab` / `1`–`9` | pick a display (they're numbered left → right) |
| `←` `→` | swap it with its neighbour in the row |
| `↑` `↓` | put it above/below its neighbour; press the other way to bring it back |
| `m` / `Enter` | make it the main display (menu bar + Dock) |
| `r` | change resolution. It reverts by itself after 15 s unless you press `y` |
| `f` | change refresh rate (60 ↔ 59.94 etc.). Same 15 s revert |
| `c` | change color mode (RGB / YCbCr 4:4:4 / 4:2:0, bit depth, range). Same 15 s revert. Needs BetterDisplay |
| `a` | line every display up in one row: top-aligned, no gaps |
| `u` | undo (press again to go further back) |
| `i` | flash big numbers on the physical screens |
| `p` | probe the connection (see below) |
| `s` / `o` | save / open a named layout |
| `q` | quit |

Every change is applied right away and recorded, so `u` always gets you back.

## Commands (for scripts and one-liners)

```
dispctl list [--json]
dispctl main <d>
dispctl move <d> left|right|up|down
dispctl move <d> left|right|above|below <other>
dispctl move <d> <x> <y>
dispctl order <d> <d> …              # e.g. dispctl order avf virtspan
dispctl arrange
dispctl rescue [<d>]
dispctl res <d> [--all]              # list resolutions
dispctl res <d> 1920x1080[@60] [--hidpi|--lodpi]   or   dispctl res <d> <n>
dispctl hz <d> [<rate>]              # list / set refresh rate, e.g. dispctl hz avf 59.94
dispctl color <d> [<n> | <words…>]   # list / set color mode, e.g. dispctl color avf rgb full
dispctl info [<d>]                   # probe the connection
dispctl identify [secs]
dispctl undo
dispctl save <name> | restore <name> | layouts
dispctl remote <[user@]host> [command …]
dispctl push <[user@]host>
```

`<d>` can be the number from `dispctl list`, any part of the name (`vc1`, `virtspan`, `samsung`),
`main`, `builtin`, or `id:<displayID>`. In scripts, use names: the numbers change as displays move.

Options: `-n` / `--dry-run` shows the result without changing anything. `--confirm[=secs]` reverts
automatically unless you type `y` (good for risky remote changes).

## Probing the connection

`dispctl info [<d>]` (or `p` in the arranger) reads what the Mac's display engine actually programmed,
not CoreGraphics' rounded mode:

```
1  AVF-8650
   macOS says  3840x2160 60Hz   (CoreGraphics' nominal mode)
   Timing      3840x2160 @ 60.000 Hz · CEA VIC 97 · 4400x2250 total · 594.000 MHz pixel clock
   Live mode   8bit SDR YCbCr 4:4:4 Limited   (from BetterDisplay)
   Offered     at this timing: RGB 8-bit limited, RGB 8-bit full, YCbCr 8-bit, YCbCr 10-bit HDR, …
   Port        Mac's built-in HDMI port 1
   Link        DisplayPort 8.1 Gbps (HBR3) × 4 lanes → DP-to-HDMI converter (pHDMIg) → HDMI
   HDMI signal ≈ 5.94 Gbps per TMDS channel · HDMI 2.0 TMDS with scrambling   (estimated)
   HDCP        Mac can send HDCP 1.x and 2.x; no session open right now
```

The refresh rate in the main table and `list` comes from the same place, so a 59.94 Hz link shows
as `59.94Hz` instead of CoreGraphics' rounded `60Hz`. It's cached for 3 s (a read costs 10–50 ms),
so a change made outside dispctl shows up within about 3 s.

Limits (macOS doesn't publish these): the live color mode without BetterDisplay, the HDMI-side
signal (estimated from the timing), and live per-display HDCP status. Apple Silicon only.

## Refresh rate and color mode

macOS's public API only offers the modes System Settings lists, which usually means "60" and not
59.94, and nothing for color format. BetterDisplay switches these through private macOS calls, so
dispctl asks the BetterDisplay already on the Mac to do it, **if it can**:

- It looks for `BetterDisplay.app` in `~/T1VApps`, `/Applications` and `~/Applications`.
- It never launches BetterDisplay, never touches its license or settings, and never calls it in the
  background (only when you press `f`/`c`/`p` or run `hz`/`color`/`info`). Every call has a timeout.
- If it's missing, not running or not responding, dispctl says so. `hz` falls back to the rates macOS
  lists, `color` stops, and everything else works as usual. (These features don't need a Pro license.)
- BetterDisplay ignores values it doesn't like without reporting an error, so dispctl only offers
  values from BetterDisplay's own list and reads the display back afterwards. If the change didn't take,
  you get an error instead of a false "done".
- Interactive changes revert after 15 s unless you keep them. From scripts, add `--confirm[=secs]`.

Only displays connected directly to the Mac have these options (not virtual screens or AirPlay).

## Install / copy to another Mac

```bash
./build.sh                                   # only needs the Xcode Command Line Tools
ln -sf "$PWD/dispctl" /opt/homebrew/bin/dispctl   # put it on your PATH (any PATH folder works)
scp dispctl user@other-mac:~/                 # or let `dispctl remote` / `dispctl push` do it
```

On a Mac that got it through `remote`/`push`, it lives at `~/.dispctl/dispctl` and isn't on the PATH.
Run it by that path when you're sitting at that Mac.

The binary has an ad-hoc signature and scp doesn't add the quarantine flag, so it runs straight away.
State lives in `~/.dispctl/` (undo history, saved layouts, SSH connection socket).

### Machines without SSH keys

No setup needed. `dispctl remote user@<host>` asks for that user's password and then reuses that one
connection for the version check, the copy and the run, so you type it **once** per session.
(On a machine you've never connected to, ssh first asks you to confirm its host key: type `yes`.)

If SSH ever can't see the displays (nobody is logged in to the desktop, or an older macOS that
isolates SSH sessions), add `--asuser`. It reruns the command through `sudo launchctl asuser`.

Extra ssh settings can go in `DISPCTL_SSH_OPTS`, e.g. `DISPCTL_SSH_OPTS="-o Port=2222" dispctl remote …`
(they're passed to both ssh and scp, so use `-o Option=value` form).

## Notes

- Resolution, position and main changes are saved permanently, the same as in System Settings.
- If a BetterDisplay virtual screen has **protect** turned on (`-protectAll=on`),
  BetterDisplay may put back its own resolution/placement after dispctl changes it.
- Mirrored displays move with the display they mirror.
