# A plain GTK 4 test window, titled by the first argument. Unlike the Qt
# client, GTK does not redraw a window on a desktop that is not shown.
import sys

import gi

gi.require_version("Gtk", "4.0")
from gi.repository import Gtk  # noqa: E402


def activate(app):
    window = Gtk.ApplicationWindow(application=app, title=sys.argv[1])
    window.set_default_size(640, 480)
    window.present()


app = Gtk.Application(application_id="org.example.pi3d.gtk", flags=0)
app.connect("activate", activate)
app.run([])
