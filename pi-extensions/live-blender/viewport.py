"""live-blender's side in Blender: captures the largest 3D view and sends the frames to the plugin.

The plugin runs this file through the Blender MCP add-on's `execute_code`, followed by one fixed
call, `start(...)`, whose arguments are numbers, a capture name and a token the plugin made: never
text a model wrote.

`start` connects to the plugin's frame listener on 127.0.0.1, sends one line
`<token> <width> <height> <transfer>`, then sends raw RGBA frames of that size, bottom row first
(ffmpeg flips and scales them), up to `fps` a second. A thread sends only the newest frame, so a
slow stream drops frames instead of holding Blender up.

The plugin pauses and resumes it with one byte on the connection: `0` while nobody watches the
stream, `1` again once someone does; it starts paused. Paused, it captures nothing and
asks for no redraw, so Blender draws only what it would without the stream; resumed, it captures
at once. Two captures:

- `viewport` (the default): reads back the picture Blender already rendered for the 3D view, with
  no second render. A `PRE_VIEW` draw handler reads the region's colour buffer, which at that
  point holds the view's previous frame, before the overlays and the view transform: the frame is
  scene-linear (`transfer` is `linear`; ffmpeg encodes it for display) and shows no overlays. A
  timer tags the view for a redraw up to `fps` times a second, so frames keep coming while
  nothing changes; a `POST_PIXEL` handler times each redraw from `PRE_VIEW` on, and the timer
  waits at least three times that between the redraws it asks for. The frame is the region's
  size; when the view changes size, the stream ends and the plugin starts it again at the new
  size.
- `offscreen`: draws the view again off screen (`GPUOffScreen.draw_view3d`, colour managed,
  overlays included) at the frame size, keeping the frame's shape when the view's changes. It
  costs a second render: in EEVEE, about 300 ms a frame on a large scene.

What capturing adds to Blender's main thread keeps to about a third of it: each read, each
redraw the timer asks for, and each off-screen render is followed by at least twice its time
without one. It stops when the plugin closes the connection (the stream ended, or the server
stopped; the timer checks the connection even while no frame is captured), or when capturing
fails, and leaves nothing behind.
"""

import select
import socket
import threading
import time

import bpy
import gpu
from mathutils import Matrix

KEY = "oppi_live_blender"


def _largest_view():
    """The window, area, 3D view space and region of the largest 3D view, or None."""
    best = None
    for window in bpy.context.window_manager.windows:
        for area in window.screen.areas:
            if area.type != "VIEW_3D":
                continue
            for region in area.regions:
                if region.type != "WINDOW" or region.width < 2 or region.height < 2:
                    continue
                if best is None or region.width * region.height > best[3].width * best[3].height:
                    best = (window, area, area.spaces.active, region)
    return best


def stop(token=None):
    """Stops the stream that `token` started (any, without one); whether one ran."""
    s = bpy.app.driver_namespace.get(KEY)
    if not s or (token is not None and s["token"] != token):
        return False
    del bpy.app.driver_namespace[KEY]
    s["stopping"] = True
    if bpy.app.timers.is_registered(s["tick"]):
        bpy.app.timers.unregister(s["tick"])
    for handler in s["handlers"]:
        bpy.types.SpaceView3D.draw_handler_remove(handler, "WINDOW")
    # Wakes the sender, and unblocks a send in progress; the sender closes the socket.
    s["ready"].set()
    try:
        s["sock"].shutdown(socket.SHUT_RDWR)
    except OSError:
        pass
    if s["offscreen"] is not None:
        s["offscreen"].free()
    return True


def _even(n):
    return max(2, n // 2 * 2)


def start(port, token, fps, width, capture):
    stop()
    view = _largest_view()
    if view is None:
        raise RuntimeError("Blender shows no 3D viewport")
    region = view[3]
    if capture == "viewport":
        w, h, transfer = _even(region.width), _even(region.height), "linear"
    else:
        w = _even(min(width, region.width))
        h = _even(round(w * region.height / region.width))
        transfer = "display"

    sock = socket.create_connection(("127.0.0.1", port), timeout=10)
    sock.sendall(f"{token} {w} {h} {transfer}\n".encode("ascii"))
    s = {
        "token": token,
        "sock": sock,
        "offscreen": gpu.types.GPUOffScreen(w, h) if capture == "offscreen" else None,
        "handlers": [],
        "region": region,
        "due": 0.0,
        # When the region's redraw reached `PRE_VIEW`, and how long its last redraw took from there.
        "pre": None,
        "draw_cost": 0.0,
        "frame": None,
        "ready": threading.Event(),
        "stopping": False,
        "paused": True,
    }

    def send():
        try:
            while True:
                s["ready"].wait()
                s["ready"].clear()
                if s["stopping"]:
                    return
                sock.sendall(s["frame"])
        except OSError:
            # The plugin closed the stream, or it stalled for the socket's timeout.
            s["stopping"] = True
        finally:
            sock.close()

    def pace(started):
        # Capturing keeps to a third of Blender's time, so the agent's commands and the UI keep up.
        return max(1 / fps, 3 * (time.perf_counter() - started))

    def read_viewport():
        """`PRE_VIEW` draw handler: the region's colour buffer holds its previous frame."""
        try:
            if s["stopping"] or s["paused"] or bpy.context.region != s["region"]:
                return
        except ReferenceError:
            return  # Another file was opened: the timer finds the new view.
        started = time.perf_counter()
        s["pre"] = started
        try:
            if started < s["due"]:
                return
            framebuffer = gpu.state.active_framebuffer_get()
            s["frame"] = framebuffer.read_color(0, 0, w, h, 4, 0, "UBYTE")
            s["ready"].set()
            # The next read: one frame on, on the schedule rather than from now, so reads at the
            # view's own redraws average `fps`; never sooner than the third-of-the-time cap.
            cost = time.perf_counter() - started
            due = s["due"] + 1 / fps
            if due < started:  # Fell behind (Blender was busy): start the schedule again.
                due = started + 0.5 / fps
            s["due"] = max(due, started + 3 * cost)
        except Exception as error:  # noqa: BLE001 - any failure ends the stream, never Blender's work
            print(f"live-blender: stopped: {error}")
            s["stopping"] = True

    def time_redraw():
        """`POST_PIXEL` draw handler: how long the region's redraw took since `PRE_VIEW`."""
        try:
            if s["pre"] is None or bpy.context.region != s["region"]:
                return
        except ReferenceError:
            return
        s["draw_cost"] = time.perf_counter() - s["pre"]
        s["pre"] = None

    def closed():
        """Reads the plugin's pause and resume bytes; whether it closed the connection."""
        try:
            while select.select([sock], [], [], 0)[0]:
                control = sock.recv(64)
                if not control:
                    return True
                paused = control[-1:] == b"0"
                if s["paused"] and not paused:
                    s["due"] = 0.0  # Capture at the first redraw.
                s["paused"] = paused
            return False
        except (OSError, ValueError):
            return True

    def draw_offscreen(window, space, region):
        rv3d = space.region_3d
        # Keep the frame's shape: scale x by the region's aspect over the frame's.
        k = (region.width / region.height) / (w / h)
        projection = Matrix.Diagonal((k, 1.0, 1.0, 1.0)) @ rv3d.window_matrix
        s["offscreen"].draw_view3d(
            window.scene,
            window.view_layer,
            space,
            region,
            rv3d.view_matrix,
            projection,
            do_color_management=True,
        )
        with s["offscreen"].bind():
            framebuffer = gpu.state.active_framebuffer_get()
            s["frame"] = framebuffer.read_color(0, 0, w, h, 4, 0, "UBYTE")
        s["ready"].set()

    def tick():
        # Noticed here too, for while no frame is captured (no 3D view, or a minimized window).
        if s["stopping"] or closed():
            stop(token)
            return None
        if s["paused"]:
            return 1 / fps
        started = time.perf_counter()
        try:
            view = _largest_view()
            if view is None:
                return 1 / fps
            window, area, space, region = view
            if not s["handlers"]:
                draw_offscreen(window, space, region)
                return pace(started)
            # The frame is the region's size: a new size is a new stream, which the plugin starts.
            if (_even(region.width), _even(region.height)) != (w, h):
                stop(token)
                return None
            s["region"] = region
            area.tag_redraw()
        except Exception as error:  # noqa: BLE001 - any failure ends the stream, never Blender's work
            print(f"live-blender: stopped: {error}")
            stop(token)
            return None
        # The redraws asked for keep to a third of Blender's time, as the reads do.
        return max(1 / fps, 3 * s["draw_cost"])

    s["tick"] = tick
    bpy.app.driver_namespace[KEY] = s
    if capture == "viewport":
        s["handlers"] = [
            bpy.types.SpaceView3D.draw_handler_add(read_viewport, (), "WINDOW", "PRE_VIEW"),
            bpy.types.SpaceView3D.draw_handler_add(time_redraw, (), "WINDOW", "POST_PIXEL"),
        ]
    threading.Thread(target=send, name="live-blender", daemon=True).start()
    # Persistent: it keeps capturing when the agent opens another file.
    bpy.app.timers.register(tick, first_interval=0, persistent=True)
    return {"width": w, "height": h, "capture": capture}
