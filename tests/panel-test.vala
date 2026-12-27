// The indicator and its popover, fed by a stand-in notification server on a bus of the test's own. Run by
// run-digest.sh, which starts the stand-in model service and puts the settings schemas in place.
using Notifications;

[CCode (cname = "g_assert_cmpint", cheader_filename = "glib.h")]
extern void assert_cmpint64 (int64 n1, CompareOperator cmp, int64 n2);

/* ---- The services around the panel ---- */

[DBus (name = "org.freedesktop.Notifications")]
public class FakeServer : Object {
    public signal void notification_closed (uint32 id, uint32 reason);
    private uint32 last = 0;

    public uint32 notify (string app, uint32 replaces, string icon, string summary, string body, string[] actions,
                          HashTable<string, Variant> hints, int timeout) throws Error {
        return replaces != 0 ? replaces : ++last;
    }

    public void close_notification (uint32 id) throws Error {}
}

[DBus (name = "org.freedesktop.UPower")]
public class FakePower : Object {
    public bool on_battery { get; set; default = false; }
}

// Granite asks it where the person's account is, to follow the desktop's style
[DBus (name = "org.freedesktop.Accounts")]
public class FakeAccounts : Object {
    public ObjectPath find_user_by_name (string name) throws Error {
        return new ObjectPath ("/org/freedesktop/Accounts/User1000");
    }
    public ObjectPath find_user_by_id (int64 id) throws Error {
        return new ObjectPath ("/org/freedesktop/Accounts/User1000");
    }
}

string root;
TestDBus test_bus;
DBusConnection server_connection;
DBusConnection client;
FakeServer server;
SimpleActionGroup server_actions;
string[] activated;

Gtk.Application app;
Wingpanel.Indicator indicator;
Gtk.Window window;
Gtk.Widget icon;
Gtk.Widget popover;
int closes = 0;

delegate bool Condition ();

void until (Condition done, string what) {
    var deadline = get_monotonic_time () + 10 * TimeSpan.SECOND;
    while (!done ()) {
        if (get_monotonic_time () >= deadline) {
            Test.message ("timed out: %s", what);
        }
        assert_cmpint64 (get_monotonic_time (), CompareOperator.LT, deadline);
        if (!MainContext.default ().iteration (false)) {
            Thread.usleep (2000);
        }
    }
}

void pause_for (uint ms) {
    var end = get_monotonic_time () + ms * (int64) 1000;
    until (() => get_monotonic_time () >= end, "time to pass");
}

void walk (Gtk.Widget widget, Type type, GenericArray<Gtk.Widget> found) {
    if (widget.get_type ().is_a (type)) {
        found.add (widget);
    }
    for (var child = widget.get_first_child (); child != null; child = child.get_next_sibling ()) {
        walk (child, type, found);
    }
}

GenericArray<Gtk.Widget> find_all (Gtk.Widget from, Type type) {
    var found = new GenericArray<Gtk.Widget> ();
    walk (from, type, found);
    return found;
}

// The notifications on show, in order. A dismissed one stays until the list lets go of it
GenericArray<Gtk.Widget> items () {
    var found = new GenericArray<Gtk.Widget> ();
    var all_of_them = find_all (popover, typeof (ListItem)); // held while its data is walked
    foreach (unowned var item in all_of_them.data) {
        if (item.get_mapped ()) {
            found.add (item);
        }
    }
    return found;
}

bool shows (Gtk.Widget from, string text) {
    var all_of_them = find_all (from, typeof (Gtk.Label)); // held while its data is walked
    foreach (unowned var widget in all_of_them.data) {
        if (((Gtk.Label) widget).label == text && widget.get_mapped ()) {
            return true;
        }
    }
    return false;
}

ListItem? item_titled (string title) {
    var all_of_them = items (); // held while its data is walked
    foreach (unowned var item in all_of_them.data) {
        if (((ListItem) item).notification.summary == title) {
            return (ListItem) item;
        }
    }
    return null;
}

Gtk.Button? button_labelled (Gtk.Widget from, string label) {
    var all_of_them = find_all (from, typeof (Gtk.Button)); // held while its data is walked
    foreach (unowned var widget in all_of_them.data) {
        if (((Gtk.Button) widget).label == label) {
            return (Gtk.Button) widget;
        }
    }
    return null;
}

Gtk.Button? button_with_icon (Gtk.Widget from, string name) {
    var all_of_them = find_all (from, typeof (Gtk.Button)); // held while its data is walked
    foreach (unowned var widget in all_of_them.data) {
        if (((Gtk.Button) widget).icon_name == name) {
            return (Gtk.Button) widget;
        }
    }
    return null;
}

Wingpanel.PopoverMenuItem menu_item (string text) {
    var found = find_all (popover, typeof (Wingpanel.PopoverMenuItem));
    for (var i = 0; i < found.length; i++) {
        if (shows (found[i], text)) {
            return (Wingpanel.PopoverMenuItem) found[i];
        }
    }
    assert_not_reached ();
}

string state () {
    return ((NotificationsIndicator.Symbol) icon).state;
}

/* ---- Sending, as an application does ---- */

uint32 post_notification (string app_id, string title, string body = "", string[] actions = {},
             HashTable<string, Variant>? extra = null, uint32 replaces = 0, string app_name = "Test") {
    var hints = new VariantBuilder (new VariantType ("a{sv}"));
    if (app_id != "") {
        hints.add ("{sv}", "desktop-entry", new Variant.string (app_id));
    }
    if (extra != null) {
        extra.foreach ((key, value) => hints.add ("{sv}", key, value));
    }
    uint32 id = 0;
    var done = false;
    client.call.begin (
        "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "Notify",
        new Variant ("(susss^asa{sv}i)", app_name, replaces, "", title, body, actions, hints, -1),
        null, DBusCallFlags.NONE, -1, null, (object, result) => {
            try {
                client.call.end (result).get ("(u)", out id);
            } catch (Error e) {
                assert_no_error (e);
            }
            done = true;
        });
    until (() => done, "the server");
    return id;
}

string session_text () {
    string text;
    try {
        FileUtils.get_contents (Path.build_filename (Environment.get_user_cache_dir (), ".notifications.session"), out text);
    } catch (FileError e) {
        return "";
    }
    return text;
}

Variant setting (string key) {
    return new Settings ("io.elementary.panel.notifications").get_value (key);
}

/* ---- The panel ---- */

void build_panel () {
    if (indicator != null) {
        return;
    }
    indicator = get_indicator (Module.open (null, ModuleFlags.LAZY), Wingpanel.ServerType.SESSION);
    indicator.close.connect (() => closes++);
    icon = indicator.get_display_widget ();
    popover = indicator.get_widget ();
    var box = new Gtk.Box (VERTICAL, 0);
    box.append (icon);
    box.append (popover);
    window = new Gtk.Window () { child = box, application = app, default_height = 900 };
    window.present ();
    pause_for (500); // the monitor becomes one, and the model service says AI is on
}

void set_up (void* fixture) {
    build_panel ();
    activated = {};
    closes = 0;
}

void tear_down (void* fixture) {
    popover.activate_action (Wingpanel.Indicator.MESSAGES + ".clear-all", null);
    foreach (unowned var key in new string[] { "summaries", "headers" }) {
        new Settings ("io.elementary.panel.notifications").reset (key);
    }
    new Settings ("io.elementary.notifications").reset ("do-not-disturb");
    until (() => items ().length == 0, "an empty list");
}

void test_empty (void* fixture) {
    assert_null (get_indicator (Module.open (null, ModuleFlags.LAZY), Wingpanel.ServerType.GREETER));
    assert_cmpstr (indicator.code_name, CompareOperator.EQ, Wingpanel.Indicator.MESSAGES);
    assert_true (indicator.get_display_widget () == icon);
    assert_true (indicator.get_widget () == popover);
    assert_true (shows (popover, "No Notifications"));
}

void test_received (void* fixture) {
    var id = post_notification ("mail", "Invoice due", "Pay by Friday.\n  Thanks & <regards>", { "default", "", "reply", "Reply", "x", " " });
    Test.expect_message ("com.oculusdesktop.panel.notifications", LogLevelFlags.LEVEL_WARNING, "*sent without label*");
    until (() => items ().length == 1, "the notification");
    Test.assert_expected_messages ();
    var item = item_titled ("Invoice due");
    assert_cmpuint (item.notification.server_id, CompareOperator.EQ, id);
    assert_true (shows (item, "Invoice due"));
    // Markup from the sender is shown as text, but for the few tags allowed; later lines are joined up
    assert_true (shows (item, "Pay by Friday.\nThanks &amp; &lt;regards>"));
    assert_nonnull (button_labelled (item, "Reply"));
    assert_true (shows (popover, "Mail"));
    assert_cmpstr (state (), CompareOperator.EQ, NotificationsIndicator.SymbolState.ACTIVE);
    assert_true ("1 notification" in icon.tooltip_markup);
    assert_true ("Super + M" in icon.tooltip_markup);
    assert_true (setting ("headers").lookup_value ("mail.desktop", VariantType.BOOLEAN) != null);
    until (() => "Summary=Invoice due" in session_text (), "the saved list");

    post_notification ("chat", "Dana");
    until (() => items ().length == 2, "the second");
    // Without a body the app's name heads it and the title is the text
    assert_true (shows (item_titled ("Dana"), "Chat"));
    assert_true (shows (item_titled ("Dana"), "Dana"));
    assert_true ("2 notifications from 2 apps" in icon.tooltip_markup);
    // The app heard from last is first
    assert_cmpstr (((ListItem) items ()[0]).notification.summary, CompareOperator.EQ, "Dana");
}

void test_not_kept (void* fixture) {
    var hints = new HashTable<string, Variant> (str_hash, str_equal);
    hints["transient"] = true;
    post_notification ("mail", "Passing", "", {}, hints);
    hints = new HashTable<string, Variant> (str_hash, str_equal);
    hints["x-canonical-private-synchronous"] = "volume";
    post_notification ("mail", "Volume", "", {}, hints);
    post_notification ("", "Network", "", {}, null, 0, "NetworkManager");
    new Settings.with_path ("io.elementary.notifications.applications",
                            "/io/elementary/notifications/applications/chat/").set_boolean ("remember", false);
    post_notification ("chat", "Forgotten");
    post_notification ("mail", "Kept");
    until (() => item_titled ("Kept") != null, "the one to keep");
    pause_for (200);
    assert_cmpuint (items ().length, CompareOperator.EQ, 1);
    new Settings.with_path ("io.elementary.notifications.applications",
                            "/io/elementary/notifications/applications/chat/").reset ("remember");
}

void test_closed_by_the_server (void* fixture) {
    var first = post_notification ("mail", "First");
    post_notification ("chat", "Second");
    until (() => items ().length == 2, "both");
    // Replacing one leaves one
    post_notification ("mail", "First again", "", {}, null, first);
    until (() => item_titled ("First again") != null && item_titled ("First") == null, "the replacement");

    server.notification_closed (first, 1);
    until (() => item_titled ("First again") == null, "the closed one to go");
    assert_cmpuint (items ().length, CompareOperator.EQ, 1);
    assert_false ("First again" in setting ("headers").print (false));
    assert_true (setting ("headers").lookup_value ("mail.desktop", VariantType.BOOLEAN) == null);
}

void test_dismissed (void* fixture) {
    var id = post_notification ("mail", "Unwanted");
    until (() => items ().length == 1, "it");
    button_with_icon (item_titled ("Unwanted"), "window-close-symbolic").clicked ();
    until (() => items ().length == 0, "it to go");
    until (() => activated.length == 1, "the server to be told");
    assert_cmpstr (activated[0], CompareOperator.EQ, "close [uint32 %u]".printf (id));
}

void test_opened (void* fixture) {
    var id = post_notification ("mail", "Open me", "body", { "default", "", "reply", "Reply" });
    until (() => items ().length == 1, "it");
    button_labelled (item_titled ("Open me"), "Reply").clicked ();
    until (() => "%u.reply".printf (id) in activated, "the reply action");

    var list = (Gtk.ListView) find_all (popover, typeof (Gtk.ListView))[0];
    list.activate (0);
    until (() => "%u.default".printf (id) in activated, "the default action");
    assert_cmpint (closes, CompareOperator.EQ, 1);

    // One the server has let go of opens its app instead
    post_notification ("mail", "Old", "body");
    until (() => items ().length == 2, "another");
    item_titled ("Old").notification.server_id = 0;
    until (() => items ().length == 1, "the stale one to go");
    post_notification ("mail", "Launch", "body");
    until (() => items ().length == 2, "a third");
    list.activate (0);
    until (() => FileUtils.test (Path.build_filename (root, "launched"), FileTest.EXISTS), "the app");
    assert_cmpint (closes, CompareOperator.EQ, 2);
}

void test_clearing (void* fixture) {
    post_notification ("mail", "One");
    post_notification ("mail", "Two");
    post_notification ("chat", "Three");
    until (() => items ().length == 3, "all three");

    // The broom beside the app's name
    var headers = find_all (popover, typeof (ListHeader));
    Gtk.Widget? mail = null;
    foreach (unowned var header in headers.data) {
        if (((ListHeader) header).app_id == "mail.desktop" && header.get_mapped ()) {
            mail = header;
        }
    }
    assert_nonnull (mail);
    var broom = (Gtk.Button) find_all (mail, typeof (Gtk.Button))[1];
    assert_cmpstr (broom.tooltip_text, CompareOperator.EQ, "Clear all Mail notifications");
    broom.clicked ();
    until (() => items ().length == 1, "mail to go");
    assert_nonnull (item_titled ("Three"));
    assert_true (setting ("headers").lookup_value ("mail.desktop", VariantType.BOOLEAN) == null);

    menu_item ("Clear All Notifications").clicked ();
    until (() => items ().length == 0, "the rest to go");
    assert_cmpint (closes, CompareOperator.EQ, 1);
    assert_true (shows (popover, "No Notifications"));
    assert_false (menu_item ("Clear All Notifications").sensitive);
    assert_cmpstr (session_text (), CompareOperator.EQ, "");
    assert_cmpstr (state (), CompareOperator.EQ, NotificationsIndicator.SymbolState.NORMAL);
    assert_true ("No notifications" in icon.tooltip_markup);
}

void test_collapsing (void* fixture) {
    post_notification ("mail", "Hidden soon");
    until (() => items ().length == 1, "it");
    var header = find_all (popover, typeof (ListHeader))[0];
    var expander = (Gtk.ToggleButton) find_all (header, typeof (Gtk.ToggleButton))[0];
    var item = items ()[0];
    var revealer = (Gtk.Revealer) item.get_first_child ();
    assert_true (revealer.reveal_child);

    expander.active = false;
    until (() => !revealer.reveal_child, "it to hide");
    assert_false (setting ("headers").lookup_value ("mail.desktop", VariantType.BOOLEAN).get_boolean ());
    expander.active = true;
    until (() => revealer.reveal_child, "it to show");
}

void test_do_not_disturb (void* fixture) {
    var settings = new Settings ("io.elementary.notifications");
    assert_true ("Middle-click to enable Do Not Disturb" in icon.tooltip_markup
                 || state () == NotificationsIndicator.SymbolState.NORMAL);
    var controllers = icon.observe_controllers ();
    var clicked = false;
    for (uint i = 0; i < controllers.get_n_items (); i++) {
        var click = controllers.get_item (i) as Gtk.GestureClick;
        if (click != null && click.button == Gdk.BUTTON_MIDDLE) {
            click.pressed (1, 0, 0);
            clicked = true;
        }
    }
    assert_true (clicked);
    assert_true (settings.get_boolean ("do-not-disturb"));
    until (() => state () == NotificationsIndicator.SymbolState.DISABLED, "the slash");
    assert_true ("Middle-click to disable Do Not Disturb" in icon.tooltip_markup);
    settings.set_boolean ("do-not-disturb", false);
    until (() => state () == NotificationsIndicator.SymbolState.NORMAL, "the bell");

    var symbol = (NotificationsIndicator.Symbol) icon;
    Test.expect_message ("com.oculusdesktop.panel.notifications", LogLevelFlags.LEVEL_WARNING, "*undefined state*");
    symbol.state = "no such state";
    Test.assert_expected_messages ();
    Test.expect_message ("com.oculusdesktop.panel.notifications", LogLevelFlags.LEVEL_WARNING, "*undefined state*");
    symbol.state_index = 99;
    Test.assert_expected_messages ();
    assert_cmpstr (symbol.state, CompareOperator.EQ, NotificationsIndicator.SymbolState.NORMAL);
    assert_cmpint (symbol.pixel_size, CompareOperator.EQ, 24);
}

void test_summary (void* fixture) {
    var id = post_notification ("mail", "Invoice due", "Pay by Friday", { "default", "" });
    until (() => items ().length == 1, "it");
    var summary = find_all (popover, typeof (SummaryView))[0];
    assert_false (summary.visible);

    new Settings ("io.elementary.panel.notifications").set_boolean ("summaries", true);
    indicator.opened ();
    until (() => summary.visible && shows (summary, "The rest can wait."), "the summary");
    assert_nonnull (button_with_icon (summary, "go-next-symbolic"));
    assert_true (shows (summary, "Invoice due"));
    assert_true (shows (summary, "The rest can wait."));
    button_with_icon (summary, "go-next-symbolic").clicked ();
    until (() => "%u.default".printf (id) in activated, "the notification to open");
    indicator.closed ();

    new Settings ("io.elementary.panel.notifications").set_boolean ("summaries", false);
    until (() => !summary.visible, "no summary");
}

/* An application that keeps sending has its oldest dropped, from the list and from the file */
void test_capped (void* fixture) {
    for (var i = 0; i < Indicator.MAX_PER_APP + 3; i++) {
        post_notification ("mail", "Message %d;".printf (i));
    }
    post_notification ("chat", "Another app's");

    until (() => "Summary=Another app's" in session_text (), "the saved list");
    var saved = session_text ();
    assert_false ("Summary=Message 2\\;" in saved || "Summary=Message 2;" in saved);
    assert_true ("Summary=Message 3" in saved);
    assert_cmpint (saved.split ("AppName=Mail").length - 1, CompareOperator.EQ, Indicator.MAX_PER_APP);
}

/* A photograph sent along is stored no larger than it can be of use */
void test_large_image (void* fixture) {
    var pixels = new uint8[800 * 400 * 3];
    var hints = new HashTable<string, Variant> (str_hash, str_equal);
    hints["image-data"] = new Variant.tuple ({
        new Variant.int32 (800), new Variant.int32 (400), new Variant.int32 (800 * 3), new Variant.boolean (false),
        new Variant.int32 (8), new Variant.int32 (3),
        new Variant.from_bytes (new VariantType ("ay"), new Bytes (pixels), true)
    });
    post_notification ("mail", "Holiday", "", {}, hints);
    until (() => item_titled ("Holiday") != null, "it");

    int width, height;
    assert_nonnull (Gdk.Pixbuf.get_file_info (item_titled ("Holiday").notification.image_path, out width, out height));
    assert_cmpint (width, CompareOperator.EQ, 512);
    assert_cmpint (height, CompareOperator.EQ, 256);
}

/* A row used again keeps nothing of the notification it showed before */
void test_row_reused (void* fixture) {
    var first = new Notifications.Notification ("a", "Mail", "mail-unread", "First", "body", "", { "reply", "Reply" },
                                  "mail.desktop", 1, 0, ":1.1", false);
    var second = new Notifications.Notification ("b", "Mail", "mail-unread", "Second", "body", "", {},
                                   "mail.desktop", 1, 0, ":1.1", false);
    var headers = new HashTable<string, bool> (str_hash, str_equal);
    headers["mail.desktop"] = true; // its group is open
    new Settings ("io.elementary.panel.notifications").set_value ("headers", headers);
    var item = new ListItem ();
    var removed = 0;
    item.remove.connect (() => removed++);
    var frame = new Gtk.Window () { child = item, application = app };
    item.bind (first);
    frame.present ();
    var revealer = (Gtk.Revealer) item.get_first_child ();
    until (() => revealer.child_revealed, "it to open");
    assert_nonnull (button_labelled (item, "Reply"));
    // Being dismissed, the row is taken for another one before it has slid away
    button_with_icon (item, "window-close-symbolic").clicked ();
    item.unbind ();
    item.bind (second);
    assert_null (button_labelled (item, "Reply"));

    // Sliding shut, as when its app's group is collapsed, dismisses nothing now
    until (() => revealer.child_revealed, "it to open again");
    revealer.reveal_child = false;
    until (() => !revealer.child_revealed, "it to close");
    assert_cmpint (removed, CompareOperator.EQ, 0);
    item.unbind ();
    frame.destroy ();
}

// A panel that starts with a saved list shows it: in a process of its own, as a panel is made once
void test_restored () {
    if (!Test.subprocess ()) {
        Test.trap_subprocess (null, 60 * TimeSpan.SECOND, TestSubprocessFlags.DEFAULT);
        Test.trap_assert_passed ();
        return;
    }
    try {
        FileUtils.set_contents (Path.build_filename (Environment.get_user_cache_dir (), ".notifications.session"),
            "[1.2]\nUnixTime=1\nAppIcon=mail-unread\nAppName=Mail\nBody=b\nImage=\nDesktopID=mail.desktop\nSender=:1.1\n"
            + "Summary=From before\nActions=default;;\nReplacesID=0\nHasTempFile=false\n");
    } catch (FileError e) {
        assert_no_error (e);
    }
    build_panel ();
    until (() => item_titled ("From before") != null, "the saved one");
    assert_cmpuint (item_titled ("From before").notification.server_id, CompareOperator.EQ, 0);
}

/* ---- Set up once ---- */

void desktop_file (string name, string title) {
    var folder = Path.build_filename (root, "data", "applications");
    DirUtils.create_with_parents (folder, 0700);
    try {
        FileUtils.set_contents (Path.build_filename (folder, name + ".desktop"),
            "[Desktop Entry]\nType=Application\nName=%s\nIcon=mail-unread\nExec=touch %s/launched\n".printf (title, root));
    } catch (FileError e) {
        assert_no_error (e);
    }
}

DBusConnection connect_to_bus () throws Error {
    var connection = new DBusConnection.for_address_sync (test_bus.get_bus_address (),
        DBusConnectionFlags.AUTHENTICATION_CLIENT | DBusConnectionFlags.MESSAGE_BUS_CONNECTION);
    connection.exit_on_close = false;
    return connection;
}

// Asked with blocking calls, so it answers from a thread of its own
void serve_accounts () {
    var context = new MainContext ();
    var ready = 0;
    new Thread<void> ("accounts", () => {
        context.push_thread_default ();
        try {
            var connection = connect_to_bus ();
            connection.register_object ("/org/freedesktop/Accounts", new FakeAccounts ());
            connection.call_sync ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
                new Variant ("(su)", "org.freedesktop.Accounts", 0), null, DBusCallFlags.NONE, -1);
            AtomicInt.set (ref ready, 1);
            new MainLoop (context).run ();
        } catch (Error e) {
            assert_no_error (e);
        }
    });
    while (AtomicInt.get (ref ready) == 0) {
        Thread.usleep (1000);
    }
}

void add (TestSuite suite, string name, TestFixtureFunc body) {
    suite.add (new TestCase (name, set_up, body, tear_down));
}

int main (string[] args) {
    // Everything of the test's own, under the folder run-digest.sh made
    root = Environment.get_variable ("FAKE_STATE");
    Environment.set_variable ("HOME", root, true);
    Environment.set_variable ("XDG_DATA_HOME", Path.build_filename (root, "data"), true);
    Environment.set_variable ("XDG_CONFIG_HOME", Path.build_filename (root, "config"), true);
    Environment.set_variable ("GIO_USE_VFS", "local", true);
    Environment.set_variable ("GDK_DEBUG", "no-portals", true);
    // Whether AI is on is asked of the stand-in model service, not of this account's setting or a parent's rule
    Environment.set_variable ("OCULUS_MODELS_SOCKET",
                              Path.build_filename (root, "oculus-models", "api.sock"), true);
    desktop_file ("mail", "Mail");
    desktop_file ("chat", "Chat");
    desktop_file ("gala-other", "Other");

    Test.init (ref args);
    // GTK and Granite warn about the display and the desktop they find, which is not the panel's doing
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);

    // Starting a test bus forgets the display
    var x11 = Environment.get_variable ("DISPLAY");
    var wayland = Environment.get_variable ("WAYLAND_DISPLAY");
    test_bus = new TestDBus (TestDBusFlags.NONE);
    test_bus.up ();
    if (x11 != null) {
        Environment.set_variable ("DISPLAY", x11, true);
    }
    if (wayland != null) {
        Environment.set_variable ("WAYLAND_DISPLAY", wayland, true);
    }
    Environment.set_variable ("DBUS_SYSTEM_BUS_ADDRESS", test_bus.get_bus_address (), true);

    if (!Gtk.init_check ()) {
        test_bus.stop ();
        return 77;
    }

    try {
        server_connection = connect_to_bus ();
        client = connect_to_bus ();
        server = new FakeServer ();
        server_connection.register_object ("/org/freedesktop/Notifications", server);
        server_connection.register_object ("/org/freedesktop/UPower", new FakePower ());
        server_actions = new SimpleActionGroup ();
        // The server's actions: "close", and each notification's own, named by its id
        var close = new SimpleAction ("close", new VariantType ("au"));
        close.activate.connect ((parameter) => activated += "close %s".printf (parameter.print (true).replace ("@au ", "")));
        server_actions.add_action (close);
        for (var id = 1; id <= 60; id++) {
            foreach (unowned var name in new string[] { "default", "reply" }) {
                var action = new SimpleAction ("%d.%s".printf (id, name), null);
                action.activate.connect (() => activated += action.name);
                server_actions.add_action (action);
            }
        }
        server_connection.export_action_group ("/org/freedesktop/Notifications", server_actions);
        foreach (unowned var name in new string[] { "org.freedesktop.Notifications", "org.freedesktop.UPower" }) {
            server_connection.call_sync ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                "RequestName", new Variant ("(su)", name, 0), null, DBusCallFlags.NONE, -1);
        }

        app = new Gtk.Application ("com.oculusdesktop.NotificationsPanelTest", ApplicationFlags.NON_UNIQUE);
        app.register ();
        Application.set_default (app);
        Bus.get_sync (BusType.SESSION).exit_on_close = false;
    } catch (Error e) {
        assert_no_error (e);
    }
    serve_accounts ();
    Granite.init ();

    var suite = new TestSuite ("panel");
    add (suite, "empty", test_empty);
    add (suite, "received", test_received);
    add (suite, "not-kept", test_not_kept);
    add (suite, "closed-by-the-server", test_closed_by_the_server);
    add (suite, "dismissed", test_dismissed);
    add (suite, "opened", test_opened);
    add (suite, "clearing", test_clearing);
    add (suite, "collapsing", test_collapsing);
    add (suite, "do-not-disturb", test_do_not_disturb);
    add (suite, "summary", test_summary);
    add (suite, "capped", test_capped);
    add (suite, "large-image", test_large_image);
    add (suite, "row-reused", test_row_reused);
    TestSuite.get_root ().add_suite ((owned) suite);
    Test.add_func ("/panel-restored", test_restored);
    var status = Test.run ();
    if (window != null) {
        window.destroy ();
    }
    test_bus.stop ();
    return status;
}
