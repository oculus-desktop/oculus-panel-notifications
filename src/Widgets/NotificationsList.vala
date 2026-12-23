/*
* SPDX-License-Identifier: LGPL-2.1-or-later
* SPDX-FileCopyrightText: 2015-2026 elementary, Inc. (https://elementary.io)
*/

public class Notifications.NotificationsList : Granite.Bin {
    public signal void remove_notification (Notification notification);
    public signal void close_popover ();

    public const string ACTION_GROUP_PREFIX = "notifications-list";
    public const string ACTION_PREFIX = ACTION_GROUP_PREFIX + ".";

    public ListModel list_model { get; construct; }

    private Gtk.Button clear_all_btn;
    private Gtk.Button summarize_btn;
    private Gtk.Label digest_label;
    private Gtk.Revealer digest_revealer;
    private Digest digest = new Digest ();
    private unowned Marble.AiGate ai = Marble.AiGate.get_default ();
    private Gtk.Stack stack;

    public NotificationsList (ListModel list_model) {
        Object (list_model: list_model);
    }

    construct {
        var not_disturb_switch = new Granite.SwitchModelButton (_("Do Not Disturb"));

        var dnd_switch_separator = new Gtk.Separator (HORIZONTAL) {
            margin_top = 3
        };

        var clear_all_btn_separator = new Gtk.Separator (HORIZONTAL) {
            margin_bottom = 3
        };

        clear_all_btn = new Wingpanel.PopoverMenuItem () {
            action_name = Wingpanel.Indicator.MESSAGES + ".clear-all",
            text = _("Clear All Notifications")
        };

        summarize_btn = new Wingpanel.PopoverMenuItem () {
            text = _("Summarize Notifications"),
            tooltip_text = _("Asks the model on this computer for a short summary. Nothing leaves this computer.")
        };

        digest_label = new Gtk.Label ("") {
            wrap = true,
            max_width_chars = 40,
            xalign = 0,
            selectable = true,
            margin_start = 12,
            margin_end = 12,
            margin_top = 6,
            margin_bottom = 6
        };
        digest_label.add_css_class (Granite.STYLE_CLASS_SMALL_LABEL);

        digest_revealer = new Gtk.Revealer () {
            child = digest_label
        };

        var settings_btn = new Wingpanel.PopoverMenuItem () {
            text = _("Notifications Settings…")
        };

        var placeholder = new Granite.Placeholder (_("No Notifications")) {
            description = _("Bubbles will appear here when sent"),
            icon = new ThemedIcon ("notification-complete-symbolic")
        };

        var item_factory = new Gtk.SignalListItemFactory ();
        item_factory.setup.connect (setup_factory);
        item_factory.bind.connect (bind_factory);
        item_factory.unbind.connect (unbind_factory);

        var header_factory = new Gtk.SignalListItemFactory ();
        header_factory.setup.connect (setup_header_factory);
        header_factory.bind.connect (bind_header_factory);

        var list_view = new Gtk.ListView (new Gtk.NoSelection (list_model), item_factory) {
            header_factory = header_factory,
            margin_top = 3,
            margin_bottom = 3,
            single_click_activate = true
        };
        list_view.remove_css_class (Granite.STYLE_CLASS_VIEW);

        var scrolled = new Gtk.ScrolledWindow () {
            child = list_view,
            hscrollbar_policy = NEVER,
            max_content_height = 500,
            propagate_natural_height = true
        };

        stack = new Gtk.Stack ();
        stack.add_named (placeholder, "placeholder");
        stack.add_named (scrolled, "list");

        var main_box = new Gtk.Box (VERTICAL, 0) {
            width_request = 360
        };
        main_box.append (not_disturb_switch);
        main_box.append (dnd_switch_separator);
        main_box.append (digest_revealer);
        main_box.append (stack);
        main_box.append (clear_all_btn_separator);
        main_box.append (summarize_btn);
        main_box.append (clear_all_btn);
        main_box.append (settings_btn);

        child = main_box;

        insert_action_group (ACTION_GROUP_PREFIX, new NotificationsMonitor ().notifications_action_group);

        list_view.activate.connect (on_row_activated);

        list_model.items_changed.connect (on_items_changed);
        on_items_changed ();

        var settings = new GLib.Settings ("io.elementary.notifications");
        settings.bind ("do-not-disturb", not_disturb_switch, "active", DEFAULT);

        settings_btn.clicked.connect (show_settings);
        summarize_btn.clicked.connect (summarize);

        // With AI turned off there is no sign of the digest at all
        ai.bind_property ("available", summarize_btn, "visible", BindingFlags.SYNC_CREATE);
        ai.notify["available"].connect (() => {
            if (!ai.available) {
                digest.stop ();
                digest_revealer.reveal_child = false;
            }
        });
    }

    private void summarize () {
        if (digest.busy) {
            digest.stop ();
            return;
        }

        digest_label.label = _("Reading your notifications…");
        digest_revealer.reveal_child = true;
        summarize_btn.sensitive = false;
        var first = true;
        digest.summarize.begin (list_model, (piece) => {
            if (first) {
                digest_label.label = "";
                first = false;
            }
            digest_label.label += piece;
        }, (obj, res) => {
            try {
                digest.summarize.end (res);
            } catch (IOError.CANCELLED e) {
                digest_revealer.reveal_child = false;
            } catch (Marble.ModelsError.NO_MODEL e) {
                digest_label.label = _("There is no model on this computer yet. Install one in Settings, AI.");
            } catch (Error e) {
                digest_label.label = _("The model service is not running. Open Settings, AI to check it.");
            }
            summarize_btn.sensitive = list_model.get_n_items () > 0;
        });
    }

    private void setup_factory (Object item) {
        var notification_entry = new ListItem ();
        notification_entry.remove.connect ((notification) => remove_notification (notification));

        ((Gtk.ListItem) item).child = notification_entry;
    }

    private void bind_factory (Object item) {
        var list_item = (Gtk.ListItem) item;

        var notification_entry = (ListItem) list_item.child;
        notification_entry.bind ((Notification) list_item.item);
    }

    private void unbind_factory (Object item) {
        var list_item = (Gtk.ListItem) item;

        var notification_entry = (ListItem) list_item.child;
        notification_entry.unbind ();
    }

    private void setup_header_factory (Object item) {
        ((Gtk.ListHeader) item).child = new ListHeader ();
    }

    private void bind_header_factory (Object item) {
        var list_item = (Gtk.ListHeader) item;
        var notification = (Notification) list_item.item;

        var app_entry = (ListHeader) list_item.child;
        app_entry.app_name = notification.app_name;
        app_entry.app_id = notification.desktop_id;
    }

    private void show_settings () {
        close_popover ();

        var uri_launcher = new Gtk.UriLauncher (Granite.SettingsUri.NOTIFICATIONS);
        uri_launcher.launch.begin ((Gtk.Window) get_root (), null, (obj, res) => {
            try {
                uri_launcher.launch.end (res);
            } catch (Error e) {
                warning ("Failed to open notifications settings: %s", e.message);
            }
        });
    }

    private void on_items_changed () {
        summarize_btn.sensitive = list_model.get_n_items () > 0 && !digest.busy;
        if (list_model.get_n_items () == 0) {
            digest_revealer.reveal_child = false;
            stack.visible_child_name = "placeholder";
        } else {
            stack.visible_child_name = "list";
        }

        clear_all_btn.sensitive = list_model.get_n_items () > 0;
    }

    private void on_row_activated (uint pos) {
        var notification = (Notification) list_model.get_item (pos);
        if (notification.default_action != null) {
            activate_action (
                ACTION_PREFIX + notification.default_action,
                null
            );
            close_popover ();
        } else {
            try {
                var context = get_display ().get_app_launch_context ();
                notification.launch (context);
                close_popover ();
            } catch (Error e) {
                warning ("Unable to launch app: %s", e.message);
            }
        }
    }
}
