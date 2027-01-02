#!/usr/bin/env python3
"""Record the Pearl feature demo GIFs.

Runs a private headless Vulkan Aqueous session (no host Wayland display, its own
runtime/config/home under a work directory), starts Pearl with a controlled
D-Bus fixture (MPRIS player, system tray with real DBusMenu, notifications),
drives the shell through pearlctl and real pointer/keyboard input, captures
frames with grim, composites captions with Pillow, and encodes optimized GIFs.

The tour is split into three short GIFs that share one visual language:

    shell     bar, workspaces, dock and desktop icons, launcher search, calculator
    panels    control center, calendar, notifications, media, tray menus, clipboard
    settings  Pearl Settings, live light/dark, Aqueous pages, workspace overview

The scene uses the devario-os default Pearl preferences for appearance: the
Seafoam Labs underwater wallpaper in cover mode with `theme.source = wallpaper`
and `theme.mode = dynamic`, so the Material palette derives from the image.

Requirements: built pearl binaries in zig-out/bin (pearl, pearlctl, pearl-settings),
an Aqueous binary (pass --aqueous; defaults to a sibling Aqueous checkout),
wlr-randr, grim, wtype, wl-copy, Python 3 with Pillow, ffmpeg, and the Inter font
family. gifsicle is optional; when available (or supplied with --gifsicle) it runs
-O3 --lossy optimization to shrink the GIFs.

Usage:
    python3 scripts/demo/record-demo.py
    python3 scripts/demo/record-demo.py --tour panels
    python3 scripts/demo/record-demo.py --tour shell --width 1920 --fps 12.5
    python3 scripts/demo/record-demo.py --wallpaper /path/to/background.png
"""

from __future__ import annotations

import argparse
import bisect
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

from pearl_session import PrivateSession, wait_for  # noqa: E402
from wayland_test_input import configure_output, pointer_click, pointer_move, pointer_scroll  # noqa: E402

INTRO_END = 2.4
OUTPUT_WIDTH = 1920
OUTPUT_HEIGHT = 1080
# Pearl Settings is sized to the usable 1920×1080 desktop (below the 52 px bar,
# above the 80 px bottom strut) instead of Aqueous's 60% floating default.
SETTINGS_WINDOW_WIDTH = 1760
SETTINGS_WINDOW_HEIGHT = 900

WM_EXTRA = """[decoration]
corner_radius = 16
[blur]
enabled = true
radius = 16
passes = 10
[opacity]
enabled = true
value = 1.0
focus_sensitive = true
focused = 1.0
unfocused = 0.88
[workspace_transition]
enabled = true
axis = "horizontal"
rate = 10.0
[struts]
bottom = 80
"""

# ---------------------------------------------------------------------------
# Overlay / timeline definitions
# ---------------------------------------------------------------------------

# (start, end, section label, title, subtitle, key hint)
TOURS = {
    "shell": {
        "output": "docs/pearl-shell-demo.gif",
        "description": "Bar, dock, desktop icons, launcher search and calculator",
        "duration": 16.4,
        "outro_start": 13.4,
        "intro": {
            "label": "DESKTOP SHELL  ·  GTK4 + ZIG",
            "tagline": "A complete desktop shell for Aqueous — bar, dock, launcher, panels, settings.",
            "pills": ["Material You theming", "Launcher & calculator",
                      "Control center & media", "Built in Zig"],
        },
        "outro": {
            "tagline": "The desktop shell for Aqueous.",
            "left": [
                "Dynamic bar, islands & nine workspaces",
                "Dock with pins, running dots & tooltips",
                "Launcher search with calculator",
                "Desktop icons & workspace titles",
                "MPRIS media, tray icons & live clock",
            ],
            "right": [
                "Material You theming · light & dark",
                "Settings app with live previews",
                "Lock screen, OSD & on-screen keyboard",
                "Bundled apps: Coral, Dome, Phyto",
                "pearlctl CLI · plugin host",
            ],
        },
        "captions": [
            (2.4, 5.4, "DESKTOP · 1 / 3", "Bar, dock & desktop icons",
             "Workspaces, clock, media, tray and live system status", None),
            (5.4, 8.0, "LAUNCHER · 2 / 3", "Search apps as you type",
             "One centered launcher for apps, settings and actions", "pearlctl launcher show"),
            (8.0, 10.6, "LAUNCHER · 3 / 3", "Built-in calculator",
             "Type any expression; Enter copies the result", "48 * 17"),
            (10.6, 13.4, "DESKTOP · 3 / 3", "Dock & pinned apps",
             "Pin favorite apps; running windows join the dock", "pearlctl dock pin"),
        ],
        "workspace_timeline": [(0.0, 1), (2.75, 2), (3.9, 1)],
    },
    "panels": {
        "output": "docs/pearl-panels-demo.gif",
        "description": "Control center, calendar, notifications, media, tray menus, clipboard",
        "duration": 22.6,
        "outro_start": 19.6,
        "intro": {
            "label": "PANELS & SESSION SERVICES  ·  GTK4 + ZIG",
            "tagline": "Every panel you need, one click away.",
            "pills": ["Control center", "Calendar", "Notifications",
                      "Media · tray · clipboard"],
        },
        "outro": {
            "tagline": "Everything in its place.",
            "left": [
                "Control center with quick toggles",
                "Calendar with month navigation",
                "Actionable notification toasts",
                "Notification history & Do Not Disturb",
                "MPRIS media with seek and transport",
            ],
            "right": [
                "Tray icons with real DBusMenu submenus",
                "Clipboard history with live filtering",
                "Screenshot capture: output, region, window",
                "On-screen keyboard, OSD & Night Light",
                "Private in-memory history · cleared on lock",
            ],
        },
        "captions": [
            (2.4, 5.4, "CONTROL CENTER · 1 / 6", "Quick settings",
             "Volume, brightness, Night Light, keep awake and workspace layout",
             "pearlctl control-center show"),
            (5.4, 8.2, "CALENDAR · 2 / 6", "Month at a glance",
             "Browse months and jump back to today", None),
            (8.2, 11.0, "NOTIFICATIONS · 3 / 6", "Toasts & notification history",
             "Actionable toasts; history keeps everything until dismissed",
             "pearlctl notifications toggle"),
            (11.0, 13.6, "MEDIA · 4 / 6", "MPRIS media controls",
             "Play, pause, seek or skip without leaving the desktop",
             "pearlctl media toggle"),
            (13.6, 16.0, "SYSTEM TRAY · 5 / 6", "Real tray menus",
             "StatusNotifierItem icons with DBusMenu submenus", "pearlctl tray toggle"),
            (16.0, 19.6, "CLIPBOARD · 6 / 6", "Clipboard history & capture",
             "Private in-memory history with text, image and capture tabs",
             "pearlctl clipboard show"),
        ],
        "workspace_timeline": [(0.0, 1)],
    },
    "settings": {
        "output": "docs/pearl-settings-demo.gif",
        "description": "Settings app, live light/dark theming, Aqueous pages, workspace overview",
        "duration": 35.2,
        "outro_start": 32.2,
        "settings_app": True,
        "intro": {
            "label": "SETTINGS & THEMING  ·  GTK4 + ZIG",
            "tagline": "Make it yours — preferences, themes and Aqueous settings in one place.",
            "pills": ["Pearl & Aqueous settings", "Light & dark themes",
                      "Live previews", "Atomic saves"],
        },
        "outro": {
            "tagline": "Preferences, themes and compositor settings — together.",
            "left": [
                "Appearance: palettes, wallpaper, fonts",
                "Bar, dock, notifications & defaults",
                "Aqueous layouts, input, rules & displays",
                "Live light and dark variant switching",
                "Drafts survive crashes and external edits",
            ],
            "right": [
                "Workspace overview & frozen thumbnails",
                "Dynamic Material palettes from one seed",
                "Community themes & per-app profiles",
                "Night Light, Qt theming & color profiles",
                "Keyboard shortcut recording · typed editors",
            ],
        },
        "captions": [
            (2.4, 9.4, "SETTINGS · 1 / 5", "Appearance",
             "Material palettes, wallpapers, typography and density",
             "pearlctl settings show --page appearance"),
            (9.4, 15.4, "SETTINGS · 2 / 5", "Bar & dock",
             "Visibility, edge, dock mode and bar item groups",
             "pearlctl settings show --page bar"),
            (15.4, 21.6, "SETTINGS · 3 / 5", "Light & dark, live",
             "Switch variant and the whole desktop follows", None),
            (21.6, 28.6, "SETTINGS · 4 / 5", "Aqueous settings",
             "Layouts, input, keybinds, rules and displays in the same window",
             "pearlctl settings show --page aqueous"),
            (28.6, 32.2, "WORKSPACE · 5 / 5", "Workspace overview",
             "See every window on the workspace at a glance",
             "pearlctl overview toggle"),
        ],
        "workspace_timeline": [(0.0, 1)],
    },
}

# ---------------------------------------------------------------------------
# Small utilities (shared look with the Aqueous demo)
# ---------------------------------------------------------------------------

def find_inter_font() -> Path | None:
    for candidate in (
        "/usr/share/fonts/inter/Inter.ttc",
        "/usr/share/fonts/TTF/Inter.ttc",
        "/usr/share/fonts/opentype/inter/Inter.ttc",
        "/usr/share/fonts/inter/InterVariable.ttf",
    ):
        path = Path(candidate)
        if path.exists():
            return path
    return None


class FontBook:
    """Loads Inter weights by TTC index with a DejaVu fallback."""

    def __init__(self):
        self.inter = find_inter_font()
        self.cache: dict[tuple[str, int], ImageFont.FreeTypeFont] = {}
        self.fallback_bold = Path("/usr/share/fonts/TTF/DejaVuSans-Bold.ttf")
        self.fallback_regular = Path("/usr/share/fonts/TTF/DejaVuSans.ttf")

    def get(self, weight: str, size: float) -> ImageFont.FreeTypeFont:
        px = max(6, int(round(size)))
        key = (weight, px)
        if key in self.cache:
            return self.cache[key]
        indexes = {
            "regular": 0,
            "medium": 10,
            "semibold": 12,
            "bold": 14,
            "extrabold": 16,
        }
        font = None
        if self.inter:
            try:
                if self.inter.suffix.lower() == ".ttc":
                    font = ImageFont.truetype(str(self.inter), px, index=indexes[weight])
                elif weight in ("regular", "medium"):
                    font = ImageFont.truetype(str(self.inter), px)
            except OSError:
                font = None
        if font is None:
            path = self.fallback_bold if weight in ("semibold", "bold", "extrabold") else self.fallback_regular
            font = ImageFont.truetype(str(path), px)
        self.cache[key] = font
        return font


def smoothstep(x: float) -> float:
    x = max(0.0, min(1.0, x))
    return x * x * (3.0 - 2.0 * x)


def fade_alpha(image: Image.Image, factor: float) -> Image.Image:
    factor = max(0.0, min(1.0, factor))
    if factor >= 0.999:
        return image
    alpha = image.getchannel("A").point(lambda value: int(value * factor))
    faded = image.copy()
    faded.putalpha(alpha)
    return faded


def lerp_color(a: tuple[int, int, int], b: tuple[int, int, int], t: float) -> tuple[int, int, int]:
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))


# Seafoam → sky → sea blue, matching the dynamic Material palette derived
# from the devario-os default Seafoam Labs wallpaper.
GRADIENT_STOPS = [
    (0.0, (0x5E, 0xEA, 0xD4)),
    (0.5, (0x7D, 0xD3, 0xFC)),
    (1.0, (0x60, 0xA5, 0xFA)),
]
ACCENT = (125, 211, 252)
ACCENT_SOFT = (186, 230, 253)
INK = (10, 16, 28)
VEIL = (6, 12, 22)


def gradient_color(t: float) -> tuple[int, int, int]:
    t = max(0.0, min(1.0, t))
    for index in range(len(GRADIENT_STOPS) - 1):
        start_t, start_color = GRADIENT_STOPS[index]
        end_t, end_color = GRADIENT_STOPS[index + 1]
        if t <= end_t:
            local = (t - start_t) / max(1e-6, end_t - start_t)
            return lerp_color(start_color, end_color, local)
    return GRADIENT_STOPS[-1][1]


def draw_tracked(draw: ImageDraw.ImageDraw, x: float, y: float, text: str,
                 font: ImageFont.FreeTypeFont, fill, tracking: float) -> float:
    cursor = x
    for char in text:
        draw.text((cursor, y), char, font=font, fill=fill)
        cursor += draw.textlength(char, font=font) + tracking
    return cursor - tracking - x


def tracked_width(draw: ImageDraw.ImageDraw, text: str, font: ImageFont.FreeTypeFont,
                  tracking: float) -> float:
    if not text:
        return 0.0
    return sum(draw.textlength(char, font=font) for char in text) + tracking * (len(text) - 1)


def gradient_text(text: str, font: ImageFont.FreeTypeFont, pad: int = 4) -> Image.Image:
    probe = ImageDraw.Draw(Image.new("L", (1, 1)))
    bbox = probe.textbbox((0, 0), text, font=font)
    width = max(1, bbox[2] - bbox[0] + pad * 2)
    height = max(1, bbox[3] - bbox[1] + pad * 2)
    mask = Image.new("L", (width, height), 0)
    ImageDraw.Draw(mask).text((pad - bbox[0], pad - bbox[1]), text, font=font, fill=255)
    row = Image.new("RGB", (width, 1))
    pixels = row.load()
    for x in range(width):
        pixels[x, 0] = gradient_color(x / max(1, width - 1))
    gradient = row.resize((width, height))
    result = gradient.convert("RGBA")
    result.putalpha(mask)
    return result


def paste_centered_text(draw: ImageDraw.ImageDraw, text: str, font: ImageFont.FreeTypeFont,
                        fill, center_x: float, top_y: float):
    bbox = draw.textbbox((0, 0), text, font=font)
    x = center_x - (bbox[2] - bbox[0]) / 2 - bbox[0]
    draw.text((x, top_y - bbox[1]), text, font=font, fill=fill)


class Overlay:
    """Per-frame intro, outro and caption-bar compositor for one tour.

    The canvas is the full 16:9 desktop plus a caption band underneath, so
    Pearl's own bar and bottom dock are never covered by the tour overlay.
    """

    def __init__(self, width: int, tour: dict):
        self.width = width
        self.scale = width / 1280.0
        self.desktop_height = int(round(width * 9 / 16))
        if self.desktop_height % 2:
            self.desktop_height += 1
        self.bar_height = int(round(80 * self.scale))
        self.height = self.desktop_height + self.bar_height
        self.fonts = FontBook()
        self.tour = tour
        self.captions = tour["captions"]
        self.outro_start = tour["outro_start"]
        self.duration = tour["duration"]
        self.workspace_timeline = tour.get("workspace_timeline", [(0.0, 1)])
        self._bar_cache: dict[tuple[int, int], Image.Image] = {}
        self._intro = self._build_intro()
        self._outro = self._build_outro()

    # -- scaled helpers -----------------------------------------------------
    def s(self, value: float) -> float:
        return value * self.scale

    def font(self, weight: str, design_px: float) -> ImageFont.FreeTypeFont:
        return self.fonts.get(weight, design_px * self.scale)

    # -- caption bar --------------------------------------------------------
    def _caption_at(self, t: float):
        for index, segment in enumerate(self.captions):
            if segment[0] <= t < segment[1]:
                return index, segment
        return None, None

    def _workspace_at(self, t: float) -> int:
        active = 1
        for start, number in self.workspace_timeline:
            if t >= start:
                active = number
        return active

    def _bar_image(self, segment_index: int, segment, workspace: int) -> Image.Image:
        key = (segment_index, workspace)
        if key in self._bar_cache:
            return self._bar_cache[key]
        start, end, label, title, subtitle, key_hint = segment
        width, bar_height, s = self.width, self.bar_height, self.s
        image = Image.new("RGBA", (width, bar_height), (0, 0, 0, 0))
        draw = ImageDraw.Draw(image)
        draw.rectangle((0, 0, width, bar_height), fill=(*INK, 240))

        # Gradient hairline along the top edge of the bar.
        for x in range(width):
            r, g, b = gradient_color(x / max(1, width - 1))
            draw.point((x, 0), fill=(r, g, b, 220))
            draw.point((x, 1), fill=(r, g, b, 70))

        left_x = s(28)
        row_y = s(10)
        label_font = self.font("semibold", 10.2)
        label_tracking = s(1.25)
        # Brand diamond + wordmark + section label
        diamond_font = self.font("bold", 10.5)
        draw.text((left_x, row_y - s(0.5)), "◆", font=diamond_font, fill=(*ACCENT, 255))
        cursor = left_x + draw.textlength("◆", font=diamond_font) + s(9)
        cursor += draw_tracked(draw, cursor, row_y, "PEARL", label_font,
                               (236, 245, 255, 240), label_tracking) + s(10)
        draw.text((cursor, row_y), "·", font=label_font, fill=(112, 132, 162, 255))
        cursor += draw.textlength("·", font=label_font) + s(10)
        draw_tracked(draw, cursor, row_y, label.upper(), label_font,
                     (*ACCENT_SOFT, 255), label_tracking)

        title_font = self.font("bold", 21.0)
        draw.text((left_x, s(26)), title, font=title_font, fill=(250, 252, 255, 255))
        subtitle_font = self.font("regular", 12.4)
        draw.text((left_x, s(54)), subtitle, font=subtitle_font, fill=(164, 186, 212, 255))

        # Right side: nine workspace pills echoing Pearl's bar.
        right_x = width - s(28)
        pill_font = self.font("semibold", 9.4)
        pill_w, pill_h, pill_gap = s(20), s(18), s(4)
        count = 9
        total_w = count * pill_w + (count - 1) * pill_gap
        pill_y = s(11)
        label_right = right_x - total_w - s(10)
        ws_font = self.font("semibold", 8.4)
        ws_text = "WORKSPACE"
        ws_tracking = s(1.4)
        ws_width = tracked_width(draw, ws_text, ws_font, ws_tracking)
        draw_tracked(draw, label_right - ws_width, s(15.5), ws_text, ws_font,
                     (122, 142, 172, 255), ws_tracking)
        for index in range(count):
            number = index + 1
            x = right_x - total_w + index * (pill_w + pill_gap)
            active = number == workspace
            if active:
                draw.rounded_rectangle((x, pill_y, x + pill_w, pill_y + pill_h),
                                       radius=s(4.5), fill=(*ACCENT, 255))
                text_color = (8, 22, 34, 255)
            else:
                draw.rounded_rectangle((x, pill_y, x + pill_w, pill_y + pill_h),
                                       radius=s(4.5), fill=(255, 255, 255, 16),
                                       outline=(140, 166, 196, 85), width=max(1, int(round(s(1)))))
                text_color = (206, 224, 242, 220)
            text = str(number)
            bbox = draw.textbbox((0, 0), text, font=pill_font)
            tx = x + (pill_w - (bbox[2] - bbox[0])) / 2 - bbox[0]
            ty = pill_y + (pill_h - (bbox[3] - bbox[1])) / 2 - bbox[1]
            draw.text((tx, ty), text, font=pill_font, fill=text_color)

        # Right side, second row: key hint pill
        if key_hint:
            hint_font = self.font("medium", 10.6)
            padding_x = s(10)
            hint_h = s(22)
            text_w = draw.textlength(key_hint, font=hint_font)
            pill_width = text_w + padding_x * 2
            x0 = right_x - pill_width
            y0 = s(43)
            draw.rounded_rectangle((x0, y0, right_x, y0 + hint_h),
                                   radius=s(6), fill=(*ACCENT, 28),
                                   outline=(*ACCENT, 120), width=max(1, int(round(s(1)))))
            bbox = draw.textbbox((0, 0), key_hint, font=hint_font)
            ty = y0 + (hint_h - (bbox[3] - bbox[1])) / 2 - bbox[1]
            draw.text((x0 + padding_x, ty), key_hint, font=hint_font, fill=(*ACCENT_SOFT, 255))

        self._bar_cache[key] = image
        return image

    # -- full-screen intro / outro -----------------------------------------
    def _veil(self, base_alpha: float, edge_alpha: float) -> Image.Image:
        import numpy as np
        width, height = self.width, self.height
        yy, xx = np.mgrid[0:height, 0:width].astype("float32")
        distance = np.sqrt(((xx - width / 2) / (width * 0.62)) ** 2
                           + ((yy - height / 2) / (height * 0.62)) ** 2)
        alpha = np.clip(base_alpha + (edge_alpha - base_alpha) * np.clip(distance, 0, 1), 0, 255)
        rgba = np.zeros((height, width, 4), dtype="uint8")
        rgba[..., 0] = VEIL[0]
        rgba[..., 1] = VEIL[1]
        rgba[..., 2] = VEIL[2]
        rgba[..., 3] = alpha.astype("uint8")
        return Image.fromarray(rgba, "RGBA")

    def _accent_line(self, line_w: int, line_h: int) -> Image.Image:
        line = Image.new("RGBA", (line_w, line_h), (0, 0, 0, 0))
        ldraw = ImageDraw.Draw(line)
        for x in range(line_w):
            r, g, b = gradient_color(x / max(1, line_w - 1))
            ldraw.line((x, 0, x, line_h), fill=(r, g, b, 225))
        return line

    def _build_intro(self) -> Image.Image:
        s = self.s
        intro = self.tour["intro"]
        image = self._veil(150, 235)
        draw = ImageDraw.Draw(image)
        cx = self.width / 2

        label_font = self.font("semibold", 12.0)
        label = intro["label"]
        tracking = s(2.6)
        width = tracked_width(draw, label, label_font, tracking)
        draw_tracked(draw, cx - width / 2, s(250), label, label_font,
                     (*ACCENT_SOFT, 245), tracking)

        title_font = self.font("extrabold", 112.0)
        title = gradient_text("PEARL", title_font, pad=max(2, int(s(4))))
        image.alpha_composite(title, (int(cx - title.width / 2), int(s(280))))

        line_w, line_h = int(s(260)), max(2, int(s(3)))
        image.alpha_composite(self._accent_line(line_w, line_h),
                              (int(cx - line_w / 2), int(s(434))))

        tagline_font = self.font("regular", 20.0)
        paste_centered_text(draw, intro["tagline"], tagline_font,
                            (228, 244, 252, 245), cx, s(464))

        # Feature pills
        pill_font = self.font("medium", 12.0)
        pill_texts = intro["pills"]
        gap = s(10)
        pad_x = s(14)
        widths = [draw.textlength(text, font=pill_font) + pad_x * 2 for text in pill_texts]
        total = sum(widths) + gap * (len(pill_texts) - 1)
        x = cx - total / 2
        y = s(530)
        pill_h = s(28)
        for text, pill_w in zip(pill_texts, widths):
            draw.rounded_rectangle((x, y, x + pill_w, y + pill_h), radius=s(14),
                                   fill=(255, 255, 255, 18),
                                   outline=(150, 180, 210, 95), width=max(1, int(round(s(1)))))
            bbox = draw.textbbox((0, 0), text, font=pill_font)
            tx = x + (pill_w - (bbox[2] - bbox[0])) / 2 - bbox[0]
            ty = y + (pill_h - (bbox[3] - bbox[1])) / 2 - bbox[1]
            draw.text((tx, ty), text, font=pill_font, fill=(228, 243, 252, 235))
            x += pill_w + gap

        footer_font = self.font("regular", 11.8)
        paste_centered_text(draw, "github.com/Seafoam-Labs/pearl", footer_font,
                            (146, 170, 198, 225), cx, s(728))
        return image

    def _build_outro(self) -> Image.Image:
        s = self.s
        outro = self.tour["outro"]
        image = self._veil(175, 238)
        draw = ImageDraw.Draw(image)
        cx = self.width / 2

        title_font = self.font("extrabold", 78.0)
        title = gradient_text("PEARL", title_font, pad=max(2, int(s(4))))
        image.alpha_composite(title, (int(cx - title.width / 2), int(s(168))))

        line_w, line_h = int(s(200)), max(2, int(s(3)))
        image.alpha_composite(self._accent_line(line_w, line_h),
                              (int(cx - line_w / 2), int(s(278))))

        tagline_font = self.font("regular", 17.5)
        paste_centered_text(draw, outro["tagline"], tagline_font,
                            (228, 244, 252, 240), cx, s(302))

        left_items = outro["left"]
        right_items = outro["right"]
        item_font = self.font("medium", 14.0)
        row_h = s(36)
        check_font = self.font("bold", 13.0)
        columns = [s(300), s(690)]
        top = s(376)
        for column_x, items in zip(columns, (left_items, right_items)):
            y = top
            for text in items:
                radius = s(8)
                draw.ellipse((column_x - radius, y + s(2) - radius + s(5),
                              column_x + radius, y + s(2) + radius + s(5)),
                             fill=(*ACCENT, 34), outline=(*ACCENT, 150),
                             width=max(1, int(round(s(1)))))
                draw.text((column_x - s(4.5), y - s(2)), "✓", font=check_font,
                          fill=(*ACCENT_SOFT, 255))
                draw.text((column_x + s(20), y), text, font=item_font,
                          fill=(224, 240, 250, 240))
                y += row_h

        footer_font = self.font("regular", 12.5)
        paste_centered_text(draw, "github.com/Seafoam-Labs/pearl", footer_font,
                            (152, 176, 204, 235), cx, s(728))
        return image

    # -- per-frame compositing ---------------------------------------------
    def apply(self, frame: Image.Image, t: float) -> Image.Image:
        base = Image.new("RGBA", (self.width, self.height), (*INK, 255))
        base.paste(frame.convert("RGB"), (0, 0))
        if t < INTRO_END:
            if t < 0.25:
                factor = smoothstep(t / 0.25)
            elif t > INTRO_END - 0.3:
                factor = 1.0 - smoothstep((t - (INTRO_END - 0.3)) / 0.3)
            else:
                factor = 1.0
            if t < 0.02 and factor == 0:
                return base.convert("RGB")
            return Image.alpha_composite(base, fade_alpha(self._intro, factor)).convert("RGB")
        if t >= self.outro_start:
            if t < self.outro_start + 0.25:
                factor = smoothstep((t - self.outro_start) / 0.25)
            elif t > self.duration - 0.2:
                factor = 1.0 - smoothstep((t - (self.duration - 0.2)) / 0.2)
            else:
                factor = 1.0
            return Image.alpha_composite(base, fade_alpha(self._outro, factor)).convert("RGB")
        segment_index, segment = self._caption_at(t)
        if segment is not None:
            workspace = self._workspace_at(t)
            bar = self._bar_image(segment_index, segment, workspace)
            base.paste(bar, (0, self.desktop_height), bar)
        return base.convert("RGB")


# ---------------------------------------------------------------------------
# Session scene
# ---------------------------------------------------------------------------

def make_cover(path: Path) -> None:
    """Album art for the fixture's 'Night drive' track."""
    width = height = 256
    image = Image.new("RGB", (width, height))
    pixels = image.load()
    horizon = 166
    for y in range(height):
        if y < horizon:
            t = y / horizon
            top = (10, 12, 40)
            bottom = (86, 42, 132)
            color = tuple(int(top[i] + (bottom[i] - top[i]) * (t ** 1.5)) for i in range(3))
        else:
            t = (y - horizon) / (height - horizon)
            top, bottom = (26, 14, 46), (8, 7, 18)
            color = tuple(int(top[i] + (bottom[i] - top[i]) * t) for i in range(3))
        for x in range(width):
            pixels[x, y] = color
    draw = ImageDraw.Draw(image, "RGBA")
    # Stars
    for i in range(46):
        x = (i * 97 + 13) % width
        y = (i * 53 + 7) % (horizon - 26)
        r = 1 if i % 5 else 2
        draw.ellipse((x - r, y - r, x + r, y + r), fill=(236, 228, 255, 160 if i % 3 else 230))
    # Glowing moon above the horizon
    for radius, alpha in ((74, 26), (56, 40), (42, 255)):
        fill = (244, 190, 240, alpha) if alpha < 255 else (255, 226, 246, 255)
        draw.ellipse((178 - radius, 108 - radius, 178 + radius, 108 + radius), fill=fill)
    draw.ellipse((160, 90, 172, 102), fill=(232, 196, 236, 255))
    draw.ellipse((190, 116, 199, 125), fill=(232, 196, 236, 255))
    # Road lines converging to the horizon
    draw.polygon([(104, 256), (152, horizon), (168, horizon), (196, 256)], fill=(30, 20, 54, 180))
    for i in range(5):
        y0 = horizon + 8 + i * 18
        w = 2 + i
        draw.rectangle((126 - i * 3, y0, 130 + i * 3, y0 + 8 + i * 2), fill=(250, 230, 255, 190))
    # Subtle vignette frame
    draw.rectangle((0, 0, width - 1, height - 1), outline=(255, 255, 255, 18))
    image.save(path)


class Scene:
    """Private headless Pearl session with fixture, preferences and helpers."""

    def __init__(self, work: Path, args, tour: dict):
        self.work = work
        self.args = args
        self.tour = tour
        self.s = None
        self.fixture = None
        self.settings = None
        self.connector = None
        self.oid = None
        self.traygen = None
        self.wallpaper = None

    # -- lifecycle ----------------------------------------------------------
    def __enter__(self):
        self.start()
        return self

    def __exit__(self, *_):
        self.close()

    def start(self):
        args = self.args
        session = PrivateSession(self.work / "session", aqueous=args.aqueous,
                                 backend="headless", renderer="vulkan", wm_extra=WM_EXTRA)
        s = session.__enter__()
        self.session = session
        self.s = s

        # Keep a single 1280×720 headless output.
        outputs = None
        for candidate in (Path(args.aqueous).parent / "aqueousctl",
                          ROOT / ".cache/aqueous/bin/aqueousctl"):
            if candidate.exists():
                result = s.run([candidate, "outputs", "--json"], check=False)
                if result.returncode == 0:
                    try:
                        outputs = json.loads(result.stdout)
                    except json.JSONDecodeError:
                        outputs = None
                if outputs:
                    break
        if not outputs:
            raise RuntimeError("record-demo: no aqueousctl able to list outputs")
        keep = next((o for o in outputs if o["name"] == "HEADLESS-2"), outputs[0])
        for output in outputs:
            if output["name"] != keep["name"]:
                s.run(["wlr-randr", "--output", output["name"], "--off"])
        self.connector = keep["name"]
        time.sleep(0.2)
        configure_output(s, self.connector, mode=f"{OUTPUT_WIDTH}x{OUTPUT_HEIGHT}@60")
        time.sleep(0.3)

        # Private system bus + login/polkit authority fixture so the lifecycle
        # gate unlocks clipboard history and capture.
        s.env["DBUS_SYSTEM_BUS_ADDRESS"] = "unix:path=" + str(s.runtime / "system-bus")
        s.child("system-bus", ["dbus-daemon", "--session", "--nofork",
                               "--address=" + s.env["DBUS_SYSTEM_BUS_ADDRESS"]])
        wait_for(lambda: s.run(["busctl", "--address=" + s.env["DBUS_SYSTEM_BUS_ADDRESS"],
                                "list"], check=False).returncode == 0)
        s.env["PEARL_SECURITY_LOG"] = str(self.work / "security.jsonl")
        Path(s.env["PEARL_SECURITY_LOG"]).write_text("")
        if args.locker.exists():
            s.env["PEARL_TEST_LOCKER"] = str(args.locker)
        pam = s.base / "pam"
        pam.mkdir()
        (pam / "pearl").write_text("auth required /bin/true\naccount required /bin/true\n")
        s.env["PEARL_TEST_PAM_DIR"] = str(pam)
        s.child("authority", ["python3", str(ROOT / "tests/fixtures/session_security.py")],
                input_pipe=True).expect("event=ready")

        # Desktop files and album art.
        home = Path(s.env["HOME"])
        desktop = home / "Desktop"
        desktop.mkdir(exist_ok=True)
        (desktop / "Notes").mkdir(exist_ok=True)
        (desktop / "Notes" / "meeting.md").write_text("# Notes\n\n- ship the demo\n")
        (desktop / "Roadmap.md").write_text("# Roadmap\n\n- polish shell\n- ship demo\n")
        cfg = Path(s.env["XDG_CONFIG_HOME"])
        cfg.mkdir(parents=True, exist_ok=True)
        (cfg / "user-dirs.dirs").write_text('XDG_DESKTOP_DIR="$HOME/Desktop"\n')
        art = self.work / "cover.png"
        make_cover(art)

        s.env["PEARL_TEST_SESSION_LOG"] = str(self.work / "clients.jsonl")
        Path(s.env["PEARL_TEST_SESSION_LOG"]).write_text("")
        s.env["PEARL_TEST_ART"] = art.as_uri()
        self.fixture = s.child("clients", ["python3", str(ROOT / "tests/fixtures/session/desktop.py")],
                               input_pipe=True)
        self.fixture.expect("event=ready")

        # Size Pearl Settings to the usable desktop instead of Aqueous's 60%
        # floating default, so its pages fit without cramped scrolling.
        if self.tour.get("settings_app"):
            rules = s.base / "config/aqueous/rules.toml"
            rules.parent.mkdir(parents=True, exist_ok=True)
            rules.write_text(
                '[[window]]\n'
                'app_id = "org.aqueous.Pearl.Settings"\n'
                'layout = "float"\n'
                'floating = true\n'
                f'width = {SETTINGS_WINDOW_WIDTH}\n'
                f'height = {SETTINGS_WINDOW_HEIGHT}\n')
            time.sleep(0.3)

        # Pearl itself.
        self.app = s.child("pearl", [args.pearl], G_DEBUG="fatal-warnings")

        def ready():
            if self.app.proc.poll() is not None:
                raise RuntimeError("pearl exited during startup\n" + "\n".join(self.app.lines[-20:]))
            result = s.run([args.ctl, "status"], check=False)
            if result.returncode != 0:
                return False
            value = json.loads(result.stdout)["result"]
            if (value.get("availability") == "ready" and value.get("apps", {}).get("ready")
                    and len(value.get("outputs", [])) == 1):
                return value
            return False
        status = wait_for(ready, 30)
        self.oid = status["outputs"][0]["id"]

        self.fixture_command(register=True)
        state = wait_for(lambda: (lambda v: v if (v["media"]["count"] >= 1
                                                  and v["tray"]["count"] >= 1
                                                  and v["tray"]["items"][0]["ready"]) else False)(
            json.loads(s.run([args.ctl, "session", "status"]).stdout)["result"]), 15)
        self.traygen = state["tray"]["items"][0]["generation"]

        # The devario-os wallpaper is 7680×2160; a 2560-wide copy gives the same
        # 1280×720 cover crop and palette while making variant switches ~3× faster.
        if args.wallpaper:
            source = Path(args.wallpaper)
            with Image.open(source) as image:
                if image.width > 2560:
                    resized = image.convert("RGB").resize(
                        (2560, max(1, round(image.height * 2560 / image.width))),
                        Image.Resampling.LANCZOS)
                    self.wallpaper = self.work / "wallpaper.png"
                    resized.save(self.wallpaper, optimize=True)
                else:
                    self.wallpaper = source

        # Rich bar + dock pins + desktop icons, plus the devario-os default
        # Seafoam Labs wallpaper with its wallpaper-derived dynamic palette.
        def configure(prefs):
            prefs["bar"]["groups"] = {
                "left": "launcher,workspaces,title",
                "center": "clock",
                "right": "media,tray,audio,network,battery,notifications,clipboard,keyboard,control",
            }
            prefs["dock"].update(enabled=True, mode="always", icon_size=42)
            prefs["desktop_icons"].update(enabled=True)
            prefs["pinned_apps"] = [
                "org.aqueous.Coral.desktop",
                "org.aqueous.Dome.desktop",
                "org.aqueous.Phyto.desktop",
                "org.aqueous.Pearl.Settings.desktop",
            ]
            if self.wallpaper:
                prefs["wallpaper"].update(mode="cover", path=str(self.wallpaper))
                prefs["theme"].update(mode="dynamic", source="wallpaper", sync_borders=True)
        self.apply_preferences(configure)
        time.sleep(1.4)
        pins = self.settled_preferences()["preferences"].get("pinned_apps", [])
        if len(pins) != 4:
            raise RuntimeError(f"record-demo: dock pins did not apply: {pins}")
        time.sleep(1.0)

        # Pre-open the tray menu so `tray toggle` shows the DBusMenu directly.
        s.run([args.ctl, "session", "action", "--command", "tray_menu",
               "--generation", str(self.traygen)], check=False)
        wait_for(lambda: json.loads(s.run([args.ctl, "session", "status"]).stdout)["result"]
                 ["tray"]["items"][0]["menu_ready"], 10)

        if self.tour.get("settings_app"):
            self.settings = s.child("settings", [args.settings, "--page", "appearance"],
                                    G_DEBUG="fatal-warnings")
            self.settings.expect("event=settings-window-created", timeout=15)
            time.sleep(1.2)
        if self.tour.get("clipboard_seed"):
            self.seed_clipboard(self.tour["clipboard_seed"])
        if self.tour.get("media_title"):
            self.fixture_command(title=self.tour["media_title"], art=s.env["PEARL_TEST_ART"])
        time.sleep(0.4)

    def close(self):
        if self.session is not None:
            try:
                self.session.close()
            finally:
                self.session = None
                self.s = None

    # -- CLI + fixture helpers ---------------------------------------------
    def ctl(self, *args, check=False):
        return self.s.run([self.args.ctl, *args], check=check)

    def fixture_command(self, **data):
        payload = json.dumps(data, sort_keys=True)
        reply = "command=" + payload
        count = sum(reply in line for line in self.fixture.lines)
        self.fixture.proc.stdin.write(payload + "\n")
        self.fixture.proc.stdin.flush()
        wait_for(lambda: sum(reply in line for line in self.fixture.lines) > count, 8)

    def settled_preferences(self):
        def check():
            value = json.loads(self.ctl("preferences", "status").stdout)["result"]
            return value if not value["busy"] else False
        return wait_for(check, 20)

    def apply_preferences(self, mutate):
        value = self.settled_preferences()
        prefs = value["preferences"]
        mutate(prefs)
        self.ctl("preferences", "apply", "--revision", str(value["revision"]),
                 "--text", json.dumps(prefs))

        def done():
            current = self.settled_preferences()
            return current if current["revision"] > value["revision"] else False
        return wait_for(done, 20)

    def set_variant(self, variant: str):
        def mutate(prefs):
            prefs["theme"]["variant"] = variant
        self.apply_preferences(mutate)

    def settings_page(self, page: str):
        start = len(self.settings.lines) if self.settings else 0
        self.ctl("settings", "show", "--page", page)
        wait_for(lambda: any(f"event=settings-page page={page}" in line
                             for line in self.settings.lines[start:]), 8)
        time.sleep(0.25)

    def seed_clipboard(self, entries):
        for text in entries:
            self.s.run(["sh", "-c", 'exec >/dev/null 2>&1 </dev/null; printf %s "$1" | wl-copy',
                        "sh", text], check=False)
            time.sleep(0.32)
        wait_for(lambda: len(json.loads(self.ctl("clipboard", "status").stdout)["result"]
                             ["entries"]) >= len(entries), 10)

    # -- input helpers ------------------------------------------------------
    def click(self, x: float, y: float):
        pointer_move(self.s, x, y)
        time.sleep(0.08)
        pointer_click(self.s)
        time.sleep(0.25)

    def move(self, x: float, y: float):
        pointer_move(self.s, x, y)

    def scroll(self, vertical: float):
        pointer_scroll(self.s, vertical)

    def type_text(self, text: str, delay_ms: int = 90):
        self.s.run(["wtype", "-s", str(delay_ms), text])

    def clear_text(self):
        self.s.run(["wtype", "-M", "ctrl", "-k", "a", "-m", "ctrl", "-k", "BackSpace"])

    def key(self, name: str):
        self.s.run(["wtype", "-k", name])

    def popup_hide(self):
        self.ctl("popup", "hide")
        time.sleep(0.2)

    def notify(self, summary: str, body: str, app: str = "Pipeline", timeout: int = 6000):
        self.fixture_command(notify=dict(summary=summary, body=body, app=app,
                                         actions=["default", "Open"], timeout=timeout))

    def dismiss_toasts(self):
        state = json.loads(self.ctl("session", "status").stdout)["result"]["notifications"]
        for record in state["records"]:
            self.ctl("session", "action", "--command", "dismiss",
                     "--notification", str(record["id"]))

    def close_settings(self):
        import socket
        with socket.socket(socket.AF_UNIX) as wire:
            wire.settimeout(5)
            wire.connect(self.s.env["AQUEOUS_SOCKET"])
            with wire.makefile("rb") as stream:
                wire.sendall(b'{"ipc":1,"id":"1","op":"hello","params":{}}\n')
                hello = json.loads(stream.readline())
                wire.sendall((json.dumps(dict(ipc=1, id="2", op="snapshot",
                                              session=hello["result"]["session"],
                                              params={})) + "\n").encode())
                snapshot = json.loads(stream.readline())
        windows = [entity for entity in snapshot["result"]["batch"]["upsert"]
                   if entity["kind"] == "window"]
        target = next((w for w in windows
                       if "settings" in (w.get("app_id") or "").lower()
                       or "settings" in (w.get("title") or "").lower()), None)
        if target is not None:
            self.ctl("wm", "action", "--text", json.dumps({"window_close": {"id": target["id"]}}))
            time.sleep(0.25)


# ---------------------------------------------------------------------------
# Timelines (times match TOURS[...]["captions"])
# ---------------------------------------------------------------------------

def timeline_shell(scene: Scene, at):
    at(2.25)
    scene.move(107, 27)                       # hover workspace 2
    at(2.75)
    scene.click(107, 27)                      # switch to workspace 2
    at(3.9)
    scene.click(70, 27)                       # back to workspace 1
    at(4.7)
    scene.move(960, 200)

    at(5.35)
    scene.ctl("launcher", "show", "--output", scene.oid)
    at(5.75)
    scene.type_text("coral")
    at(8.0)
    scene.clear_text()
    at(8.25)
    scene.type_text("48*17")
    at(9.7)
    scene.key("Return")                       # copies 816 and closes the launcher

    at(10.5)
    scene.move(872, 1037)                     # dock hover tooltip (Coral)
    at(11.9)
    scene.move(998, 1037)                     # Phyto
    at(13.2)
    scene.move(960, 620)


def timeline_panels(scene: Scene, at):
    at(2.35)
    scene.ctl("control-center", "show", "--output", scene.oid)
    at(3.35)
    scene.click(1310, 348)                    # Night Light card → active
    at(5.2)
    scene.popup_hide()

    at(5.45)
    scene.ctl("calendar", "toggle", "--output", scene.oid)
    at(5.95)
    scene.click(1060, 127)                    # next month
    at(6.55)
    scene.click(1122, 127)                    # Today
    at(7.85)
    scene.move(960, 620)
    at(8.0)
    scene.popup_hide()

    at(8.35)
    scene.notify("Coral saved", "demo-notes.md · all changes saved", app="Coral")
    at(8.75)
    scene.notify("Build finished", "48 tests passed · 0 failed", app="Pipeline")
    at(9.55)
    scene.dismiss_toasts()
    at(10.1)
    scene.ctl("notifications", "toggle", "--output", scene.oid)
    at(10.8)
    scene.popup_hide()

    at(11.15)
    scene.ctl("media", "toggle", "--output", scene.oid)
    at(12.0)
    scene.click(1675, 458)                    # pause
    at(12.75)
    scene.click(1675, 458)                    # play
    at(13.35)
    scene.move(1600, 430)
    at(13.55)
    scene.popup_hide()

    at(13.75)
    scene.ctl("tray", "toggle", "--output", scene.oid)
    at(14.3)
    scene.click(1850, 134)                    # open Playback submenu
    at(15.9)
    scene.popup_hide()

    at(16.25)
    scene.ctl("clipboard", "show", "--output", scene.oid)
    at(17.2)
    scene.type_text("pearl")
    at(18.4)
    scene.clear_text()
    at(19.5)
    scene.popup_hide()


def timeline_settings(scene: Scene, at):
    at(2.35)
    scene.move(1876, 1024)
    # Appearance: linger, then scroll down to reveal the rest of the page.
    at(4.6)
    scene.move(1000, 600)
    at(4.85)
    scene.scroll(170)
    at(5.35)
    scene.scroll(170)
    at(7.9)
    scene.move(1876, 1024)
    at(9.55)
    scene.settings_page("bar")
    at(15.65)
    scene.set_variant("light")
    at(20.85)
    scene.settings_page("aqueous")
    at(21.0)
    scene.set_variant("dark")
    # Aqueous: let the page settle, then scroll to Window effects.
    at(24.8)
    scene.move(1000, 600)
    at(25.05)
    scene.scroll(150)
    at(27.6)
    scene.move(1876, 1024)
    at(28.75)
    scene.ctl("overview", "toggle")
    at(31.7)
    scene.ctl("overview", "toggle")
    at(31.85)
    scene.close_settings()


TIMELINES = {
    "shell": timeline_shell,
    "panels": timeline_panels,
    "settings": timeline_settings,
}

# Extra scene state per tour.
TOURS["panels"]["clipboard_seed"] = [
    "pearlctl preferences apply",
    "Pearl · Seafoam Labs",
    'sed -n "1,20p" README.md',
    "https://github.com/Seafoam-Labs/pearl",
]


# ---------------------------------------------------------------------------
# Frame capture + encoding
# ---------------------------------------------------------------------------

class FrameRecorder(threading.Thread):
    def __init__(self, scene: Scene, frames_dir: Path, fps: float):
        super().__init__(daemon=True)
        self.scene = scene
        self.frames_dir = frames_dir
        self.fps = fps
        self.t0: float | None = None
        self.frames: list[tuple[int, Path, float]] = []
        self.stop_event = threading.Event()
        self.error: Exception | None = None

    def run(self):
        self.t0 = time.monotonic()
        interval = 1.0 / self.fps
        next_at = self.t0
        index = 0
        env = dict(self.scene.s.env)
        connector = self.scene.connector
        while not self.stop_event.is_set():
            now = time.monotonic()
            if now < next_at:
                self.stop_event.wait(min(0.004, next_at - now))
                continue
            if self.stop_event.is_set():
                break
            path = self.frames_dir / f"{index:05d}.png"
            start = time.monotonic()
            try:
                subprocess.run(["grim", "-l", "0", "-o", connector, str(path)], env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                               timeout=5.0, check=True, stdin=subprocess.DEVNULL)
            except Exception as error:  # noqa: BLE001 - surfaced on the main thread
                self.error = error
                break
            middle = (start + time.monotonic()) / 2.0
            self.frames.append((index, path, middle - self.t0))
            index += 1
            next_at += interval
            if time.monotonic() - next_at > interval:
                next_at = time.monotonic() + interval


def at_time(recorder: FrameRecorder, t: float):
    target = recorder.t0 + t
    while True:
        remaining = target - time.monotonic()
        if remaining <= 0:
            return
        time.sleep(min(0.25, remaining))


def run_timeline(scene: Scene, recorder: FrameRecorder, tour_name: str):
    timeline = TIMELINES[tour_name]
    timeline(scene, lambda t: at_time(recorder, t))
    duration = TOURS[tour_name]["duration"]
    at_time(recorder, duration + 0.05)


def build_frame_index(recorder: FrameRecorder, fps: float, duration: float):
    stamps = [frame[2] for frame in recorder.frames]
    paths = [frame[1] for frame in recorder.frames]
    total = int(round(duration * fps))
    picks = []
    for index in range(total):
        target = index / fps
        position = bisect.bisect_left(stamps, target)
        if position <= 0:
            chosen = 0
        elif position >= len(stamps):
            chosen = len(stamps) - 1
        else:
            before = position - 1
            after = position
            chosen = after if (stamps[after] - target) < (target - stamps[before]) else before
        picks.append(paths[chosen])
    return picks


def render_processed_frames(recorder: FrameRecorder, overlay: Overlay, fps: float,
                            duration: float, processed_dir: Path) -> list[Path]:
    processed_dir.mkdir(parents=True, exist_ok=True)
    picks = build_frame_index(recorder, fps, duration)
    outputs: list[Path] = []
    total = len(picks)
    for index, raw_path in enumerate(picks):
        t = index / fps
        with Image.open(raw_path) as raw:
            frame = raw.convert("RGB").resize(
                (overlay.width, overlay.desktop_height), Image.Resampling.LANCZOS)
        frame = overlay.apply(frame, t)
        out_path = processed_dir / f"{index:05d}.png"
        frame.save(out_path, compress_level=4)
        outputs.append(out_path)
        if index % 60 == 0:
            print(f"  overlay frame {index + 1}/{total}", flush=True)
    return outputs


def resolve_ffmpeg():
    binary = shutil.which("ffmpeg")
    if not binary:
        raise SystemExit("record-demo: ffmpeg not found")

    def works(env):
        try:
            return subprocess.run([binary, "-version"], env=env, stdout=subprocess.DEVNULL,
                                  stderr=subprocess.DEVNULL, timeout=10).returncode == 0
        except Exception:
            return False

    env = dict(os.environ)
    if works(env):
        return binary, env
    candidates = [os.environ.get("PEARL_DEMO_FFMPEG_LIBS"),
                  "/home/zoey/Projects/Aqueous/.run/tools/jxl-libs"]
    for candidate in candidates:
        if candidate and Path(candidate).is_dir():
            trial = dict(env)
            trial["LD_LIBRARY_PATH"] = candidate + (
                ":" + env["LD_LIBRARY_PATH"] if env.get("LD_LIBRARY_PATH") else "")
            if works(trial):
                return binary, trial
    raise SystemExit("record-demo: ffmpeg is not runnable (missing shared libraries?). "
                     "Set PEARL_DEMO_FFMPEG_LIBS to a directory containing them.")


def encode_gif(ffmpeg: str, ffmpeg_env: dict, frames_dir: Path, fps: float, output: Path,
               dither: str, bayer_scale: int, stats_mode: str, max_colors: int):
    output.parent.mkdir(parents=True, exist_ok=True)
    dither_expr = f"bayer:bayer_scale={bayer_scale}" if dither == "bayer" else dither
    palette_filter = (
        f"[0:v]split[a][b];"
        f"[a]palettegen=max_colors={max_colors}:stats_mode={stats_mode}:reserve_transparent=0[p];"
        f"[b][p]paletteuse=dither={dither_expr}:diff_mode=rectangle"
    )
    command = [
        ffmpeg, "-y", "-loglevel", "error",
        "-framerate", f"{fps}", "-i", str(frames_dir / "%05d.png"),
        "-filter_complex", palette_filter,
        "-loop", "0", str(output),
    ]
    subprocess.run(command, check=True, env=ffmpeg_env)
    return output


def resolve_wallpaper(explicit: str | None) -> Path | None:
    """Locate the Seafoam Labs wallpaper shipped by devario-os."""
    candidates: list[Path] = []
    if explicit:
        candidates.append(Path(explicit).expanduser())
    skeleton = ROOT.parent / "devario-os/iso/late-airootfs/etc/skel/.config/pearl/preferences.json"
    if skeleton.exists():
        try:
            configured = json.loads(skeleton.read_text()).get("wallpaper", {}).get("path", "")
            if configured:
                candidates.append(Path(configured))
        except (OSError, json.JSONDecodeError):
            pass
    candidates.append(Path("/usr/share/backgrounds/devario-backgrounds/chel_scuba.png"))
    for candidate in candidates:
        if candidate.is_file():
            return candidate.resolve()
    return None


def resolve_gifsicle(explicit: str | None):
    if explicit:
        path = Path(explicit)
        return str(path) if path.exists() and os.access(path, os.X_OK) else None
    for candidate in (shutil.which("gifsicle"),
                      "/home/zoey/Projects/Aqueous/.run/tools/gifsicle-pkg/usr/bin/gifsicle"):
        if candidate and Path(candidate).exists() and os.access(candidate, os.X_OK):
            return candidate
    return None


def optimize_gif(gifsicle: str, lossy: int, gif_path: Path):
    optimized = gif_path.with_name(gif_path.stem + ".opt.gif")
    subprocess.run([gifsicle, "-O3", f"--lossy={lossy}", str(gif_path), "-o", str(optimized)],
                   check=True)
    os.replace(optimized, gif_path)
    return gif_path


def encode_mp4(ffmpeg: str, ffmpeg_env: dict, frames_dir: Path, fps: float, output: Path):
    output.parent.mkdir(parents=True, exist_ok=True)
    command = [
        ffmpeg, "-y", "-loglevel", "error",
        "-framerate", f"{fps}", "-i", str(frames_dir / "%05d.png"),
        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "18",
        "-preset", "slow", "-movflags", "+faststart", str(output),
    ]
    subprocess.run(command, check=True, env=ffmpeg_env)
    return output


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

def record_tour(tour_name: str, args, ffmpeg: str, ffmpeg_env: dict, gifsicle: str | None) -> Path:
    tour = TOURS[tour_name]
    if args.work_dir:
        work = Path(args.work_dir).resolve() / tour_name
        if work.exists():
            shutil.rmtree(work)
    else:
        work = Path(tempfile.mkdtemp(prefix=f"pearl-demo-{tour_name}-"))
    work.mkdir(parents=True, exist_ok=True)
    frames_dir = work / "frames"
    processed_dir = work / "processed"
    frames_dir.mkdir(parents=True, exist_ok=True)

    duration = tour["duration"]

    print(f"[demo:{tour_name}] starting private session...", flush=True)
    recorder = None
    with Scene(work, args, tour) as scene:
        print(f"[demo:{tour_name}] recording {duration:.1f}s...", flush=True)
        recorder = FrameRecorder(scene, frames_dir, args.capture_fps)
        recorder.start()
        deadline = time.monotonic() + 5.0
        while recorder.t0 is None and time.monotonic() < deadline:
            time.sleep(0.002)
        if recorder.t0 is None:
            raise RuntimeError("frame recorder did not start")
        try:
            run_timeline(scene, recorder, tour_name)
        finally:
            recorder.stop_event.set()
            recorder.join(timeout=10.0)
        if recorder.error:
            raise RuntimeError(f"frame capture failed: {recorder.error}")
        print(f"[demo:{tour_name}] captured {len(recorder.frames)} raw frames", flush=True)

    if not recorder.frames:
        raise RuntimeError("no frames captured")

    print(f"[demo:{tour_name}] compositing captions and overlays...", flush=True)
    overlay = Overlay(args.width, tour)
    render_processed_frames(recorder, overlay, args.fps, duration, processed_dir)
    if args.frames_only:
        print(f"[demo:{tour_name}] processed frames: {processed_dir}", flush=True)
        return processed_dir

    output = (args.output_dir / Path(tour["output"]).name).resolve()
    print(f"[demo:{tour_name}] encoding GIF...", flush=True)
    encode_gif(ffmpeg, ffmpeg_env, processed_dir, args.fps, output, args.dither,
               args.bayer_scale, args.stats_mode, args.max_colors)
    if gifsicle and not args.no_gifsicle:
        print(f"[demo:{tour_name}] optimizing with gifsicle (lossy {args.lossy})...", flush=True)
        optimize_gif(gifsicle, args.lossy, output)
    size_mb = output.stat().st_size / (1024 * 1024)
    print(f"[demo:{tour_name}] wrote {output} ({size_mb:.2f} MiB)", flush=True)
    if args.mp4:
        mp4 = args.mp4 if len(args.tour) == 1 and args.tour != "all" else args.mp4.with_name(f"{args.mp4.stem}-{tour_name}{args.mp4.suffix}")
        encode_mp4(ffmpeg, ffmpeg_env, processed_dir, args.fps, mp4)
        print(f"[demo:{tour_name}] wrote {mp4}", flush=True)
    if args.keep_work or args.work_dir:
        print(f"[demo:{tour_name}] work directory kept at {work}", flush=True)
    else:
        shutil.rmtree(work, ignore_errors=True)
    return output


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--tour", choices=["shell", "panels", "settings", "all"], default="all")
    parser.add_argument("--output-dir", type=Path, default=ROOT / "docs")
    parser.add_argument("--mp4", type=Path, default=None,
                        help="optional H.264 companion video output")
    parser.add_argument("--width", type=int, default=1920,
                        help="GIF width (default 1920; the canvas is the 16:9 desktop plus a caption band)")
    parser.add_argument("--fps", type=float, default=12.5, help="GIF frame rate (default 12.5)")
    parser.add_argument("--capture-fps", type=float, default=30.0)
    parser.add_argument("--max-colors", type=int, default=256)
    parser.add_argument("--dither", default="bayer")
    parser.add_argument("--bayer-scale", type=int, default=5)
    parser.add_argument("--stats-mode", default="full")
    parser.add_argument("--gifsicle", default=None,
                        help="optional gifsicle path for -O3 --lossy optimization")
    parser.add_argument("--no-gifsicle", action="store_true")
    parser.add_argument("--lossy", type=int, default=100)
    parser.add_argument("--aqueous", type=Path, default=None,
                        help="Aqueous binary for the private session")
    parser.add_argument("--wallpaper", default=None,
                        help="wallpaper image (default: the devario-os Seafoam Labs background)")
    parser.add_argument("--pearl", type=Path, default=ROOT / "zig-out/bin/pearl")
    parser.add_argument("--ctl", type=Path, default=ROOT / "zig-out/bin/pearlctl")
    parser.add_argument("--settings", type=Path, default=ROOT / "zig-out/bin/pearl-settings")
    parser.add_argument("--locker", type=Path, default=ROOT / "zig-out/bin/pearl-lock")
    parser.add_argument("--work-dir", type=Path, default=None)
    parser.add_argument("--keep-work", action="store_true")
    parser.add_argument("--frames-only", action="store_true",
                        help="stop after generating processed frames")
    args = parser.parse_args()

    for tool in ("grim", "wtype", "wl-copy", "wlr-randr"):
        if not shutil.which(tool):
            raise SystemExit(f"record-demo: required tool not found: {tool}")
    for name in ("pearl", "ctl", "settings"):
        setattr(args, name, getattr(args, name).resolve())
        if not getattr(args, name).exists():
            raise SystemExit(f"record-demo: missing binary: {getattr(args, name)}")
    args.locker = args.locker.resolve()

    if args.aqueous is None:
        for candidate in (ROOT.parent / "Aqueous/bin/aqueous", ROOT / ".cache/aqueous/bin/aqueous"):
            if candidate.exists():
                args.aqueous = candidate
                break
    if args.aqueous is None or not Path(args.aqueous).exists():
        raise SystemExit("record-demo: no Aqueous binary found (pass --aqueous)")
    args.aqueous = Path(args.aqueous).resolve()

    if args.wallpaper and not Path(args.wallpaper).expanduser().is_file():
        raise SystemExit(f"record-demo: wallpaper not found: {args.wallpaper}")
    args.wallpaper = resolve_wallpaper(args.wallpaper)
    if args.wallpaper:
        print(f"[demo] wallpaper: {args.wallpaper}", flush=True)
    else:
        print("[demo] devario-os wallpaper not found; using the built-in gradient", flush=True)

    ffmpeg, ffmpeg_env = resolve_ffmpeg()
    gifsicle = None if args.no_gifsicle else resolve_gifsicle(args.gifsicle)
    if gifsicle is None and not args.no_gifsicle:
        print("[demo] gifsicle not found; skipping lossy optimization", flush=True)

    tours = list(TOURS) if args.tour == "all" else [args.tour]
    args.output_dir.mkdir(parents=True, exist_ok=True)
    for name in tours:
        record_tour(name, args, ffmpeg, ffmpeg_env, gifsicle)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
