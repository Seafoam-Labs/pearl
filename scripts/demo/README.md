# Pearl demo recording

`record-demo.py` produces the three feature-tour GIFs embedded near the top of
the top-level README:

- `docs/pearl-shell-demo.gif` — bar, workspaces, dock and desktop icons, launcher
  search, and the built-in calculator.
- `docs/pearl-panels-demo.gif` — control center, calendar, notification toasts
  and history, MPRIS media controls, tray menus with DBusMenu submenus, and
  clipboard history with live filtering.
- `docs/pearl-settings-demo.gif` — Pearl Settings (Appearance, Bar & dock, live
  light/dark switching), Aqueous settings, and the workspace overview.

Each GIF is 1920×1200: the full 16:9 desktop (1920×1080, native capture) rendered
above a 120 px caption band in the same visual language as the Aqueous demo
(brand label, section title, subtitle, nine workspace pills, and a `pearlctl`
hint pill). Keeping the caption band below the desktop means Pearl's own bar and
bottom dock are never covered. The session configures the headless output to
1920×1080 and, in the settings tour, an Aqueous rule sizes Pearl Settings to
1760×900 instead of the 60% floating default, so its pages fit comfortably.

The appearance follows the devario-os default Pearl preferences: the Seafoam
Labs underwater wallpaper (`/usr/share/backgrounds/devario-backgrounds/chel_scuba.png`,
cover mode) with `theme.source = wallpaper` and `theme.mode = dynamic`, so the
Material palette is derived from the image. The caption overlay uses the
matching seafoam → sky → sea-blue accent. Pass `--wallpaper PATH` to override.
The 7680×2160 wallpaper is downscaled to 2560×720 in the session work directory;
at 1280×720 this is the same cover crop and the same derived palette, and live
light/dark palette regeneration drops from ~2.3 s to ~0.75 s.

The script starts a private headless Vulkan Aqueous session (no host Wayland
display; its own runtime, config, home, and private D-Bus under a work
directory), starts Pearl with the session fixtures (MPRIS player, tray item with
a real DBusMenu, notification server, and login/polkit authority so clipboard
history and capture unlock), drives the shell through `pearlctl` and real
pointer/keyboard input, captures frames at 30 fps with `grim`, composites
captions with Pillow, and encodes the GIFs with ffmpeg plus optional `gifsicle`
lossy optimization.

## Usage

```sh
python3 scripts/demo/record-demo.py                      # all three tours
python3 scripts/demo/record-demo.py --tour panels        # one tour
python3 scripts/demo/record-demo.py --tour shell --frames-only --work-dir /tmp/pearl-demo --keep-work
```

Useful options:

- `--tour shell|panels|settings|all` (default `all`)
- `--output-dir DIR` (default `docs`)
- `--aqueous PATH` — Aqueous binary for the private session (defaults to a
  sibling `../Aqueous/bin/aqueous`, then `.cache/aqueous/bin/aqueous`)
- `--wallpaper PATH` — override the devario-os Seafoam Labs background (by
  default the path is read from a sibling `devario-os` skel preferences file,
  falling back to `/usr/share/backgrounds/devario-backgrounds/chel_scuba.png`)
- `--pearl/--ctl/--settings/--locker PATH` — alternate binaries (default
  `zig-out/bin/*`)
- `--width 1920 --fps 12.5 --capture-fps 30 --max-colors 256 --dither bayer
  --bayer-scale 5 --stats-mode full --lossy 100` — encode settings
- `--no-gifsicle` / `--gifsicle PATH`
- `--mp4 PATH` — optional H.264 companion
- `--frames-only`, `--work-dir DIR`, `--keep-work` — inspection and debugging

The desktop is captured at 1920×1080 and, with the default `--width 1920`, is
composited 1:1 with a 120 px caption band below it (1920×1200).

## Requirements

- Built Pearl binaries in `zig-out/bin` (`pearl`, `pearlctl`, `pearl-settings`,
  `pearl-lock`) and an Aqueous build with `aqueousctl`.
- `grim`, `wlr-randr`, `wtype`, `wl-copy`, `dbus-daemon`, `busctl`,
  `python3` with PyGObject (`gi`) for the session fixtures, `ffmpeg`, and the
  Inter font family. `gifsicle` is optional.
- If `ffmpeg` is not runnable with the default library path, the script retries
  with `PEARL_DEMO_FFMPEG_LIBS` or `/home/zoey/Projects/Aqueous/.run/tools/jxl-libs`
  on `LD_LIBRARY_PATH`.

## How the scenes are driven

- `pearlctl` surface commands open the launcher, control center, calendar,
  notifications, media and tray panels, and show Settings pages.
- Real pointer input (`scripts/wayland_test_input.py`) clicks workspace pills,
  the Night Light card, calendar arrows, media transport buttons and tray
  submenu rows; `wtype` types launcher and clipboard queries.
- The D-Bus fixture (`tests/fixtures/session/desktop.py`) supplies the
  "Night drive" track and album art, tray menu, and notifications.
- Preferences (`bar.groups`, `dock`, desktop icons, pinned apps, theme variant)
  are applied through `pearlctl preferences apply` so the recorded session is the
  same preference pipeline users get.
