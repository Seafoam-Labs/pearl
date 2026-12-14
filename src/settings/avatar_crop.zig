//! Profile picture crop editor: place a square frame over one image before
//! it is re-encoded as the account avatar. Same drag/scroll placement as the
//! wallpaper crop editor, but a plain Settings dialog and a 1:1 frame.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const pixbuf = @import("gdkpixbuf2");
const cairo = @import("cairo1");
const w = @import("libpearl").widgets;
const crop = @import("../config/crop_policy.zig");
const a = std.heap.c_allocator;

/// One scroll notch moves the zoom by this factor.
const zoom_step: f32 = 1.15;
/// How close to a corner a press must land to resize instead of move.
const grab_radius: f64 = 18;
/// Preview decode bound. The saved avatar is 512px, so this keeps zoomed-in
/// crops sharp without decoding a huge source at full size.
const max_preview = 2048;

/// The chosen placement as fractions of the source image.
pub const Rect = struct { x: f32, y: f32, width: f32, height: f32 };

pub const Owner = struct {
    context: *anyopaque,
    applied: *const fn (*anyopaque, [:0]const u8, Rect) void,
    closed: *const fn (*anyopaque) void,
};

const Box = struct { x: f64, y: f64, width: f64, height: f64 };

pub const Window = struct {
    dialog: *gtk.Dialog,
    canvas: *gtk.DrawingArea,
    image: *pixbuf.Pixbuf,
    texture: *gdk.Texture,
    path: [:0]u8,
    image_width: u32,
    image_height: u32,
    frame: crop.Frame,
    /// Share of the square frame currently shown, 1 being the whole frame.
    zoom: f32 = 1,
    /// Crop origin as a fraction of the image.
    left: f32 = 0,
    top: f32 = 0,
    grab_x: f32 = 0,
    grab_y: f32 = 0,
    mode: enum { move, resize } = .move,
    /// The corner held fixed while resizing, as fractions of the image.
    anchor_x: f32 = 0,
    anchor_y: f32 = 0,
    dir_x: f32 = 1,
    dir_y: f32 = 1,
    start_x: f64 = 0,
    start_y: f64 = 0,
    owner: Owner,

    pub fn open(parent: *gtk.Window, path: []const u8, owner: Owner) !*Window {
        const owned = try a.dupeSentinel(u8, path, 0);
        errdefer a.free(owned);
        const image = pixbuf.Pixbuf.newFromFileAtScale(owned.ptr, max_preview, max_preview, 1, null) orelse return error.InvalidImage;
        errdefer image.unref();
        const wide: u32 = @intCast(@max(0, image.getWidth()));
        const tall: u32 = @intCast(@max(0, image.getHeight()));
        const framed = crop.frame(wide, tall, 1) orelse return error.InvalidImage;
        const texture = gdk.Texture.newForPixbuf(image);
        errdefer texture.unref();
        const self = try a.create(Window);
        self.* = .{
            .dialog = undefined,
            .canvas = undefined,
            .image = image,
            .texture = texture,
            .path = owned,
            .image_width = wide,
            .image_height = tall,
            .frame = framed,
            .left = (1 - framed.width) / 2,
            .top = (1 - framed.height) / 2,
            .owner = owner,
        };
        self.build(parent);
        return self;
    }

    fn clamp(self: *Window) void {
        self.left = @min(@max(self.left, 0), @max(0, 1 - self.frame.width * self.zoom));
        self.top = @min(@max(self.top, 0), @max(0, 1 - self.frame.height * self.zoom));
    }

    /// Where the whole image lands when the picture contains it in the canvas.
    /// GtkPicture's `.contain` and this arithmetic agree, which is what lets the
    /// frame be drawn over the picture without GTK reporting where it went.
    fn fit(self: *const Window, width: f64, height: f64) Box {
        const scale = @min(width / @as(f64, @floatFromInt(self.image_width)), height / @as(f64, @floatFromInt(self.image_height)));
        const drawn_w = @as(f64, @floatFromInt(self.image_width)) * scale;
        const drawn_h = @as(f64, @floatFromInt(self.image_height)) * scale;
        return .{ .x = (width - drawn_w) / 2, .y = (height - drawn_h) / 2, .width = drawn_w, .height = drawn_h };
    }
    fn rect(self: *const Window, box: Box) Box {
        return .{
            .x = box.x + @as(f64, self.left) * box.width,
            .y = box.y + @as(f64, self.top) * box.height,
            .width = @as(f64, self.frame.width * self.zoom) * box.width,
            .height = @as(f64, self.frame.height * self.zoom) * box.height,
        };
    }

    fn build(self: *Window, parent: *gtk.Window) void {
        const dialog = gtk.Dialog.new();
        self.dialog = dialog;
        const window = dialog.as(gtk.Window);
        // gtk_dialog_new hands back a floating reference; sinking it makes the
        // editor own the window outright, so destroy releases exactly one.
        _ = window.as(@import("gobject2").Object).refSink();
        window.setTitle(@import("i18n").dtr("pearl", "Crop profile picture"));
        window.setTransientFor(parent);
        window.setModal(0);
        window.setDefaultSize(640, 560);

        const content = dialog.getContentArea();
        content.setSpacing(12);
        content.as(gtk.Widget).setMarginTop(16);
        content.as(gtk.Widget).setMarginBottom(16);
        content.as(gtk.Widget).setMarginStart(16);
        content.as(gtk.Widget).setMarginEnd(16);
        content.append(w.label(@import("i18n").dtr("pearl", "Crop profile picture"), "pearl-title").as(gtk.Widget));
        content.append(w.label(@import("i18n").dtr("pearl", "Drag to move, drag a corner to resize, scroll or use − / + to zoom. The circle shows the part kept as your profile picture."), "pearl-secondary").as(gtk.Widget));

        const picture = gtk.Picture.newForPaintable(self.texture.as(gdk.Paintable));
        picture.setCanShrink(1);
        picture.setContentFit(.contain);
        picture.as(gtk.Widget).setHalign(.fill);
        picture.as(gtk.Widget).setValign(.fill);
        const stack = gtk.Overlay.new();
        stack.setChild(picture.as(gtk.Widget));
        const canvas = gtk.DrawingArea.new();
        self.canvas = canvas;
        canvas.setDrawFunc(draw, self, null);
        const drag = gtk.GestureDrag.new();
        _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *Window, dragBegin, self, .{});
        _ = gtk.GestureDrag.signals.drag_update.connect(drag, *Window, dragUpdate, self, .{});
        canvas.as(gtk.Widget).addController(drag.as(gtk.EventController));
        const wheel = gtk.EventControllerScroll.new(gtk.EventControllerScrollFlags.flags_vertical);
        _ = gtk.EventControllerScroll.signals.scroll.connect(wheel, *Window, scrolled, self, .{});
        canvas.as(gtk.Widget).addController(wheel.as(gtk.EventController));
        stack.addOverlay(canvas.as(gtk.Widget));

        // The picture's natural size is the image's, which would size the
        // dialog to the source. This viewport reports no natural size of its
        // own, so the window's default size decides and the canvas fills it.
        const viewport = gtk.ScrolledWindow.new();
        viewport.setPolicy(.never, .never);
        viewport.setOverlayScrolling(0);
        viewport.setPropagateNaturalWidth(0);
        viewport.setPropagateNaturalHeight(0);
        viewport.as(gtk.Widget).setSizeRequest(320, 240);
        viewport.as(gtk.Widget).setVexpand(1);
        viewport.as(gtk.Widget).setHexpand(1);
        viewport.setChild(stack.as(gtk.Widget));
        content.append(viewport.as(gtk.Widget));

        const footer = w.row(12);
        footer.as(gtk.Widget).setHalign(.end);
        const zoom_out = w.wrappingButton("−");
        w.name(zoom_out.as(gtk.Widget), @import("i18n").dtr("pearl", "Zoom out"));
        const zoom_in = w.wrappingButton("+");
        w.name(zoom_in.as(gtk.Widget), @import("i18n").dtr("pearl", "Zoom in"));
        const reset = w.wrappingButton(@import("i18n").dtr("pearl", "Reset"));
        const cancel = w.wrappingButton(@import("i18n").dtr("pearl", "Cancel"));
        const apply = w.wrappingButton(@import("i18n").dtr("pearl", "Use picture"));
        apply.as(gtk.Widget).addCssClass("suggested-action");
        footer.append(zoom_out.as(gtk.Widget));
        footer.append(zoom_in.as(gtk.Widget));
        footer.append(reset.as(gtk.Widget));
        footer.append(cancel.as(gtk.Widget));
        footer.append(apply.as(gtk.Widget));
        content.append(footer.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(zoom_out, *Window, zoomOutClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(zoom_in, *Window, zoomInClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(reset, *Window, resetClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(cancel, *Window, cancelled, self, .{});
        _ = gtk.Button.signals.clicked.connect(apply, *Window, applied, self, .{});
        // Escape and compositor close arrive as a response, not a button click.
        _ = gtk.Dialog.signals.response.connect(dialog, *Window, closed, self, .{});
        window.present();
    }

    fn zoomInClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
        self.zoomBy(zoom_step);
    }
    fn zoomOutClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
        self.zoomBy(1 / zoom_step);
    }
    /// Zooming keeps the centre of the frame where it is, so the subject
    /// being framed does not slide away while zooming.
    fn zoomBy(self: *Window, factor: f32) void {
        const centre_x = self.left + self.frame.width * self.zoom / 2;
        const centre_y = self.top + self.frame.height * self.zoom / 2;
        self.zoom = @min(1, @max(crop.min_zoom, self.zoom * factor));
        self.left = centre_x - self.frame.width * self.zoom / 2;
        self.top = centre_y - self.frame.height * self.zoom / 2;
        self.clamp();
        self.canvas.as(gtk.Widget).queueDraw();
    }

    fn resetClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
        self.zoom = 1;
        self.left = (1 - self.frame.width) / 2;
        self.top = (1 - self.frame.height) / 2;
        self.canvas.as(gtk.Widget).queueDraw();
    }
    fn cancelled(_: *gtk.Button, self: *Window) callconv(.c) void {
        self.destroy();
    }
    fn applied(_: *gtk.Button, self: *Window) callconv(.c) void {
        const placement = Rect{
            .x = self.left,
            .y = self.top,
            .width = self.frame.width * self.zoom,
            .height = self.frame.height * self.zoom,
        };
        // The owner copies the path into its job before destroy frees it.
        self.owner.applied(self.owner.context, self.path, placement);
        self.destroy();
    }
    fn closed(_: *gtk.Dialog, response: c_int, self: *Window) callconv(.c) void {
        if (response == @backingInt(gtk.ResponseType.delete_event)) self.destroy();
    }

    fn draw(_: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        const wide: f64 = @floatFromInt(width);
        const tall: f64 = @floatFromInt(height);
        const chosen = self.rect(self.fit(wide, tall));
        // What falls outside the frame stays visible but dimmed, so the part
        // being cropped away is still recognisable while placing it.
        cr.setSourceRgba(0, 0, 0, 0.55);
        cr.rectangle(0, 0, wide, chosen.y);
        cr.rectangle(0, chosen.y + chosen.height, wide, tall - (chosen.y + chosen.height));
        cr.rectangle(0, chosen.y, chosen.x, chosen.height);
        cr.rectangle(chosen.x + chosen.width, chosen.y, wide - (chosen.x + chosen.width), chosen.height);
        cr.fill();
        cr.setLineWidth(1);
        cr.setSourceRgba(1, 1, 1, 0.25);
        for ([_]f64{ 1.0 / 3.0, 2.0 / 3.0 }) |third| {
            cr.moveTo(chosen.x + chosen.width * third, chosen.y);
            cr.lineTo(chosen.x + chosen.width * third, chosen.y + chosen.height);
            cr.moveTo(chosen.x, chosen.y + chosen.height * third);
            cr.lineTo(chosen.x + chosen.width, chosen.y + chosen.height * third);
        }
        cr.stroke();
        // Avatars render as a circle; show the inscribed circle so the user
        // can keep the subject inside the part that stays visible.
        cr.setSourceRgba(1, 1, 1, 0.35);
        cr.arc(chosen.x + chosen.width / 2, chosen.y + chosen.height / 2, chosen.width / 2, 0, 2 * std.math.pi);
        cr.stroke();
        cr.setLineWidth(2);
        cr.setSourceRgba(1, 1, 1, 0.9);
        cr.rectangle(chosen.x, chosen.y, chosen.width, chosen.height);
        cr.stroke();
        // Corner handles: dragging one resizes the square around the opposite
        // corner.
        cr.setSourceRgba(1, 1, 1, 0.95);
        for ([_][2]f64{
            .{ chosen.x, chosen.y },
            .{ chosen.x + chosen.width, chosen.y },
            .{ chosen.x, chosen.y + chosen.height },
            .{ chosen.x + chosen.width, chosen.y + chosen.height },
        }) |corner| {
            cr.rectangle(corner[0] - 5, corner[1] - 5, 10, 10);
        }
        cr.fill();
    }

    fn dragBegin(_: *gtk.GestureDrag, x: f64, y: f64, self: *Window) callconv(.c) void {
        self.start_x = x;
        self.start_y = y;
        const widget = self.canvas.as(gtk.Widget);
        const box = self.fit(@floatFromInt(widget.getWidth()), @floatFromInt(widget.getHeight()));
        const frame = self.rect(box);
        // Near a corner the drag resizes around the opposite corner; anywhere
        // else it moves the whole frame.
        const corners = [4][2]f64{
            .{ frame.x, frame.y },
            .{ frame.x + frame.width, frame.y },
            .{ frame.x, frame.y + frame.height },
            .{ frame.x + frame.width, frame.y + frame.height },
        };
        for (corners, 0..) |corner, i| {
            if (@abs(x - corner[0]) > grab_radius or @abs(y - corner[1]) > grab_radius) continue;
            const anchor_x = if (i & 1 == 0) frame.x + frame.width else frame.x;
            const anchor_y = if (i & 2 == 0) frame.y + frame.height else frame.y;
            self.mode = .resize;
            self.anchor_x = @floatCast((anchor_x - box.x) / box.width);
            self.anchor_y = @floatCast((anchor_y - box.y) / box.height);
            self.dir_x = if (corner[0] >= anchor_x) 1 else -1;
            self.dir_y = if (corner[1] >= anchor_y) 1 else -1;
            return;
        }
        self.mode = .move;
        self.grab_x = self.left;
        self.grab_y = self.top;
    }
    fn dragUpdate(_: *gtk.GestureDrag, offset_x: f64, offset_y: f64, self: *Window) callconv(.c) void {
        const widget = self.canvas.as(gtk.Widget);
        const box = self.fit(@floatFromInt(widget.getWidth()), @floatFromInt(widget.getHeight()));
        if (box.width <= 0 or box.height <= 0) return;
        if (self.mode == .resize) {
            const px = self.start_x + offset_x;
            const py = self.start_y + offset_y;
            const ax = box.x + @as(f64, self.anchor_x) * box.width;
            const ay = box.y + @as(f64, self.anchor_y) * box.height;
            // The frame stays square, so its side follows the farther axis.
            const side = @max(@abs(px - ax), @abs(py - ay));
            var zoom: f32 = @floatCast(side / (@as(f64, self.frame.width) * box.width));
            // Shrink to fit the image rather than sliding the frame off its
            // anchored corner.
            const room_x: f32 = if (self.dir_x > 0) 1 - self.anchor_x else self.anchor_x;
            const room_y: f32 = if (self.dir_y > 0) 1 - self.anchor_y else self.anchor_y;
            zoom = @min(zoom, room_x / self.frame.width, room_y / self.frame.height, 1);
            self.zoom = @max(crop.min_zoom, zoom);
            const crop_w = self.frame.width * self.zoom;
            const crop_h = self.frame.height * self.zoom;
            self.left = if (self.dir_x > 0) self.anchor_x else self.anchor_x - crop_w;
            self.top = if (self.dir_y > 0) self.anchor_y else self.anchor_y - crop_h;
            self.clamp();
            widget.queueDraw();
            return;
        }
        self.left = self.grab_x + @as(f32, @floatCast(offset_x / box.width));
        self.top = self.grab_y + @as(f32, @floatCast(offset_y / box.height));
        self.clamp();
        widget.queueDraw();
    }
    fn scrolled(_: *gtk.EventControllerScroll, _: f64, delta_y: f64, self: *Window) callconv(.c) c_int {
        if (delta_y == 0) return 0;
        self.zoomBy(if (delta_y < 0) zoom_step else 1 / zoom_step);
        return 1;
    }

    pub fn destroy(self: *Window) void {
        const window = self.dialog.as(gtk.Window);
        window.destroy();
        window.unref();
        self.texture.unref();
        self.image.unref();
        a.free(self.path);
        const owner = self.owner;
        a.destroy(self);
        owner.closed(owner.context);
    }
};
