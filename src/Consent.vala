// Asks the person whether an app may give an agent a task. The service starts this and reads its exit status:
// 0 allow this time, 10 always allow, 1 no.
// usage: orbylis-agent-consent APP-NAME AGENT-NAME VENDOR commands|read local|cloud TASK-TITLE FOLDER

int main (string[] args) {
    if (args.length != 8 || args[5] != "local" && args[5] != "cloud") return 2;
    int status = 1;
    var app = new Gtk.Application ("org.orbylis.agent.consent", ApplicationFlags.NON_UNIQUE);
    app.activate.connect (() => {
        var commands = args[4] == "commands";
        var text = "%s will work on files the app hands over, which are sent to %s.".printf (args[2], args[3]);
        if (args[5] == "local") text = "%s will work on files the app hands over, using a model on this computer.".printf (args[2]);
        if (commands) text += " It can also run programs, in a sandbox that can reach the internet but not your other files.";
        text += "\n\nTask: %s\nFolder: %s\n\n".printf (args[6], args[7]);
        text += commands ? "Always Allow is for this one task: the same instructions and folder."
                         : "Always Allow is for this app’s tasks that only read, with this agent and this kind of model.";
        var dialog = new Granite.MessageDialog.with_image_from_icon_name (
            "Allow “%s” to use your AI agent?".printf (args[1]), text, "dialog-question", Gtk.ButtonsType.NONE
        ) { modal = false };
        var no = dialog.add_button ("Don’t Allow", Gtk.ResponseType.REJECT);
        dialog.add_button ("Always Allow", Gtk.ResponseType.ACCEPT);
        var once = dialog.add_button ("Allow This Time", Gtk.ResponseType.OK);
        once.add_css_class ("suggested-action");
        dialog.response.connect ((response) => {
            if (response == Gtk.ResponseType.OK) status = 0;
            else if (response == Gtk.ResponseType.ACCEPT) status = 10;
            dialog.destroy ();
        });
        app.add_window (dialog);
        // The dialog can open while the person is typing: Return or Space must not allow anything
        dialog.set_default_response (Gtk.ResponseType.REJECT);
        no.grab_focus ();
        dialog.present ();
    });
    app.run ({ args[0] });
    return status;
}
