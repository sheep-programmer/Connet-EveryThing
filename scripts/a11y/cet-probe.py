#!/usr/bin/env python3
"""A small GTK 3 application the Linux accessibility check drives through AT-SPI.

It has one button and one text entry, and it records what happens to them in the
file named by CET_PROBE_OUT, so the test can see the real effect of each action.
"""
import os

import gi

gi.require_version('Gtk', '3.0')
from gi.repository import GLib, Gtk  # noqa: E402

OUT = os.environ['CET_PROBE_OUT']
GLib.set_application_name('CET Probe')
GLib.set_prgname('cet-probe')


def record(line):
    with open(OUT, 'a', encoding='utf-8') as handle:
        handle.write(line + '\n')


window = Gtk.Window(title='CET Probe')
window.set_default_size(320, 120)
window.connect('destroy', Gtk.main_quit)
box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
box.set_margin_top(12)
box.set_margin_bottom(12)
box.set_margin_start(12)
box.set_margin_end(12)
entry = Gtk.Entry()
entry.set_text('start')
entry.connect('changed', lambda e: record('text:' + e.get_text()))
button = Gtk.Button(label='Save')
button.connect('clicked', lambda _b: record('pressed'))
box.pack_start(entry, False, False, 0)
box.pack_start(button, False, False, 0)
window.add(box)
window.show_all()
record('ready')
Gtk.main()
