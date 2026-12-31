/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop Project
 */

namespace OrbylisAgent.Chat {

// One turn of a conversation with an agent, for a program that shows the conversation itself (Orby). The agent is run
// with no tools of its own: no shell, no files, no web, none of the person's extensions. The only tools it has are
// those the calling program serves over MCP, which that program allows or asks about as it sees fit.
//
// --chat reads {"system", "prompt", "session", "tools": [command, argument…]} from standard input and writes one JSON
// object a line: {"type":"session","id"}, {"type":"text","text"}, then {"type":"done"} or {"type":"error","message"}.
// Giving the session id back continues the conversation. {"type":"retrying"} is written once when the agent keeps
// failing to reach its model; it goes on trying until it gives up with an error.
//
// Exit status: 0 answered, 3 this agent cannot be used for this here, 4 it was tried and failed.

const int UNAVAILABLE = 3;
const int FAILED = 4;
// One or two tries fail now and then; by the third something is wrong
const int TRIES_BEFORE_SAYING = 3;

static bool near (Agent agent, Choice choice) {
    return choice.kind == Choice.Kind.LOCAL && agent.local.supported;
}

static string? unavailable (Agent? agent, Choice choice) {
    if (agent == null || agent.chat == null) return "This agent cannot be chatted with from here.";
    if (!Provision.parent_permits ("agents")) return "A parent has to allow coding agents for this account.";
    if (agent.find () == null) return "%s is not installed.".printf (agent.name);
    // With a model on this computer no sign-in is used
    if (!near (agent, choice) && agent.login_kind == "command" && Provision.state (agent) == State.NOT_SIGNED_IN) {
        return "%s is not signed in.".printf (agent.name);
    }
    return null;
}

int info (string id, Agent? agent, Choice choice) {
    var why = unavailable (agent, choice);
    var b = new Json.Builder ();
    b.begin_object ();
    b.set_member_name ("id").add_string_value (id);
    b.set_member_name ("name").add_string_value (agent != null ? agent.name : id);
    b.set_member_name ("vendor").add_string_value (agent != null && agent.chat != null ? agent.chat.vendor : "");
    // Whether what is said stays on this computer
    b.set_member_name ("near").add_boolean_value (agent != null && near (agent, choice));
    b.set_member_name ("model").add_string_value (choice.to_string ());
    b.set_member_name ("available").add_boolean_value (why == null);
    b.set_member_name ("reason").add_string_value (why ?? "");
    b.end_object ();
    print ("%s\n", Json.to_string (b.get_root (), false));
    return 0;
}

private void say (string type, string? key = null, string value = "") {
    var b = new Json.Builder ();
    b.begin_object ().set_member_name ("type").add_string_value (type);
    if (key != null) b.set_member_name (key).add_string_value (value);
    b.end_object ();
    print ("%s\n", Json.to_string (b.get_root (), false));
    stdout.flush ();
}

private string quoted (string text) {
    var node = new Json.Node (Json.NodeType.VALUE);
    node.set_string (text);
    return Json.to_string (node, false);
}

private class Request : Object {
    public string system = "";
    public string prompt = "";
    public string session = "";
    public string[] tools = {};

    public static Request read () throws Error {
        var input = new StringBuilder ();
        string? line;
        while ((line = stdin.read_line ()) != null) input.append (line).append_c ('\n');
        var o = Ask.parse_object (input.str);
        var r = new Request ();
        r.system = o.get_string_member_with_default ("system", "");
        r.prompt = o.get_string_member_with_default ("prompt", "");
        r.session = o.get_string_member_with_default ("session", "");
        if (o.has_member ("tools")) {
            foreach (var part in o.get_array_member ("tools").get_elements ()) r.tools += part.get_string ();
        }
        // It goes on a command line: nothing but what an agent's session ids look like
        if (r.session != "" && !Regex.match_simple ("^[A-Za-z0-9][A-Za-z0-9-]{0,127}$", r.session)) {
            throw new IOError.INVALID_ARGUMENT ("Not a session id.");
        }
        if (r.prompt == "") throw new IOError.INVALID_ARGUMENT ("There is nothing to ask.");
        return r;
    }
}

// The agent's command line after its binary and model arguments
private string[] command (ChatSetup setup, Request request) {
    var mcp_command = request.tools.length > 0 ? request.tools[0] : "false";
    var arguments = new Json.Array ();
    for (var i = 1; i < request.tools.length; i++) arguments.add_string_element (request.tools[i]);
    var server = new Json.Object ();
    server.set_string_member ("command", mcp_command);
    server.set_array_member ("args", arguments);
    var servers = new Json.Object ();
    servers.set_object_member ("orby", server);
    var config = new Json.Object ();
    config.set_object_member ("mcpServers", servers);
    var list = new Json.Node (Json.NodeType.ARRAY);
    list.set_array (arguments);

    string[] template = {};
    foreach (var a in setup.args) template += a;
    if (request.session != "") foreach (var a in setup.resume) template += a;
    foreach (var a in setup.tail) template += a;

    string[] argv = {};
    foreach (var a in template) {
        var filled = a.replace ("{session}", request.session)
            .replace ("{mcp_config}", Ask.object_text (config))
            .replace ("{mcp_command_json}", quoted (mcp_command))
            .replace ("{mcp_args_json}", Json.to_string (list, false));
        // The instructions last: what is in them is never read as a placeholder
        if ("{system_json}" in filled) argv += filled.replace ("{system_json}", quoted (request.system));
        else argv += filled.replace ("{system}", request.system);
    }
    return argv;
}

// What the agent says while it works, in the two forms there are
private class Reader : Object {
    public string parse;
    public bool finished = false;
    public string failure = "";
    private bool wrote = false;
    // Set when a new piece of answer starts after an earlier one: they are paragraphs
    private bool paragraph = false;

    private bool told_retrying = false;

    private void retrying (int64 attempt) {
        if (told_retrying || attempt < TRIES_BEFORE_SAYING) return;
        told_retrying = true;
        say ("retrying");
    }

    private void text (string piece) {
        if (piece == "") return;
        say ("text", "text", (paragraph && wrote ? "\n\n" : "") + piece);
        paragraph = false;
        wrote = true;
    }

    private static Json.Object? member (Json.Object o, string name) {
        var node = o.has_member (name) ? o.get_member (name) : null;
        return node != null && node.get_node_type () == Json.NodeType.OBJECT ? node.get_object () : null;
    }

    public void line (string line) {
        Json.Object o;
        try {
            o = Ask.parse_object (line);
        } catch (Error e) {
            return;
        }
        var type = o.get_string_member_with_default ("type", "");
        if (parse == "claude") claude (type, o);
        else codex (type, o);
    }

    private void claude (string type, Json.Object o) {
        switch (type) {
            case "system":
                var subtype = o.get_string_member_with_default ("subtype", "");
                if (subtype == "init") say ("session", "id", o.get_string_member_with_default ("session_id", ""));
                else if (subtype == "api_retry") retrying (o.get_int_member_with_default ("attempt", 0));
                break;
            case "stream_event":
                var event = member (o, "event");
                if (event == null) break;
                var kind = event.get_string_member_with_default ("type", "");
                if (kind == "content_block_start") paragraph = true;
                var delta = member (event, "delta");
                if (kind == "content_block_delta" && delta != null) {
                    text (delta.get_string_member_with_default ("text", ""));
                }
                break;
            case "result":
                var result = o.get_string_member_with_default ("result", "");
                if (o.get_boolean_member_with_default ("is_error", false)) {
                    failure = result != "" ? result : o.get_string_member_with_default ("subtype", "");
                } else {
                    finished = true;
                    // A version that sends no pieces still has the whole answer here
                    if (!wrote) text (result);
                }
                break;
        }
    }

    private void codex (string type, Json.Object o) {
        switch (type) {
            case "thread.started":
                say ("session", "id", o.get_string_member_with_default ("thread_id", ""));
                break;
            case "item.completed":
                var item = member (o, "item");
                if (item != null && item.get_string_member_with_default ("type", "") == "agent_message") {
                    paragraph = true;
                    text (item.get_string_member_with_default ("text", ""));
                }
                break;
            case "error":
                // "Reconnecting... 3/5 (why)"
                var words = o.get_string_member_with_default ("message", "");
                if (words.has_prefix ("Reconnecting... ")) retrying (int64.parse (words.substring (16)));
                break;
            case "turn.completed":
                finished = true;
                break;
            case "turn.failed":
                var error = member (o, "error");
                failure = error != null ? error.get_string_member_with_default ("message", "") : "";
                if (failure == "") failure = "The turn failed.";
                break;
        }
    }
}

private async int converse (Subprocess child, string input, Reader reader) {
    try {
        var stdin_pipe = child.get_stdin_pipe ();
        yield stdin_pipe.write_all_async (input.data, Priority.DEFAULT, null, null);
        yield stdin_pipe.close_async ();
        var output = new DataInputStream (child.get_stdout_pipe ());
        string? line;
        while ((line = yield output.read_line_utf8_async ()) != null) reader.line (line);
        yield child.wait_async ();
    } catch (Error e) {
        reader.failure = e.message;
    }
    if (reader.finished && reader.failure == "") return 0;
    return FAILED;
}

int run (Agent? agent, Choice choice) {
    var why = unavailable (agent, choice);
    if (why != null) {
        say ("error", "message", why);
        return UNAVAILABLE;
    }
    Request request;
    try {
        request = Request.read ();
    } catch (Error e) {
        say ("error", "message", e.message);
        return 2;
    }

    // An empty folder of its own: nothing there to read, and no project instructions. Under the home on purpose, where
    // a mise shim finds the tool.
    var work = Path.build_filename (Environment.get_user_cache_dir (), "orbylis-agent", "chat");
    DirUtils.create_with_parents (work, 0700);

    var launcher = new SubprocessLauncher (SubprocessFlags.STDIN_PIPE | SubprocessFlags.STDOUT_PIPE);
    launcher.set_cwd (work);
    launcher.setenv ("PATH", Provision.prepared_path (agent), true);
    foreach (var key in agent.chat.env.get_keys ()) launcher.setenv (key, agent.chat.env.lookup (key), true);

    string[] argv = { agent.find () };
    Bridge? bridge = null;
    LocalSession? local = null;
    try {
        if (near (agent, choice)) {
            Models.wake ();
            var model = Models.pick (choice.id);
            if (model == null) {
                say ("error", "message", "No model that can use tools is installed, or the chosen one is not.");
                return UNAVAILABLE;
            }
            bridge = new Bridge (Models.socket_path ());
            local = LocalSession.build (agent, "http://127.0.0.1:%u".printf (bridge.port), model);
            foreach (var key in local.env.get_keys ()) launcher.setenv (key, local.env.lookup (key), true);
            foreach (var a in local.args) argv += a;
        } else if (choice.kind == Choice.Kind.CLOUD && agent.models != null) {
            foreach (var a in ModelCatalog.cloud_args (agent, choice.id)) argv += a;
            foreach (var key in agent.models.env.get_keys ()) {
                launcher.setenv (key, agent.models.env.lookup (key).replace ("{model}", choice.id), true);
            }
        }
        foreach (var a in command (agent.chat, request)) argv += a;

        var child = spawn_argv (launcher, argv);
        // Stopping this stops the agent
        Unix.signal_add (Posix.Signal.TERM, () => {
            child.send_signal (Posix.Signal.TERM);
            return Source.CONTINUE;
        });
        Unix.signal_add (Posix.Signal.INT, () => {
            child.send_signal (Posix.Signal.TERM);
            return Source.CONTINUE;
        });
        var reader = new Reader () { parse = agent.chat.parse };
        var loop = new MainLoop ();
        var status = FAILED;
        converse.begin (child, request.prompt, reader, (o, res) => {
            status = converse.end (res);
            loop.quit ();
        });
        loop.run ();
        if (status == 0) say ("done");
        else say ("error", "message", reader.failure != "" ? reader.failure : "%s stopped without an answer.".printf (agent.name));
        return status;
    } catch (Error e) {
        say ("error", "message", e.message);
        return FAILED;
    } finally {
        if (bridge != null) bridge.stop ();
        if (local != null) local.cleanup ();
    }
}

}
