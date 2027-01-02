namespace OrbylisAgent {

// Most agents want an http address, and the model service is on a private socket. For the length of a session this
// listens on a loopback port and passes through to the socket every connection that shows the session's key. Any
// program on this computer can connect to a loopback port, whoever runs it, so the key is not optional: there is no
// bridge without one. A connection is checked once, on its first request.
//
// The model service takes the bridge for a program of the person's own, which may say that the person agreed to send
// something away, or change what apps may send. The agent is not that, so to the model service the bridge passes one
// request to a connection, for the model APIs only, without the consent header. A proxy bridge passes everything.
public class Bridge : Object {
    const int HEAD_LIMIT = 64 * 1024;
    const uint HEAD_SECONDS = 20;

    SocketService service = new SocketService ();
    string socket_path;
    bool proxy;
    public uint port { get; private set; }
    public string key { get; private set; }

    // `proxy` is for a socket that is used through HTTPS_PROXY, whose clients send the key as Proxy-Authorization
    public Bridge (string socket_path, bool proxy = false) throws Error {
        this.socket_path = socket_path;
        this.proxy = proxy;
        key = random_key ();
        var loopback = new InetSocketAddress (new InetAddress.loopback (SocketFamily.IPV4), 0);
        SocketAddress used;
        service.add_address (loopback, SocketType.STREAM, SocketProtocol.TCP, null, out used);
        port = ((InetSocketAddress) used).port;
        service.incoming.connect (on_incoming);
        service.start ();
    }

    public string address () {
        return "http://127.0.0.1:%u".printf (port);
    }

    // The address as HTTPS_PROXY takes it, with the key
    public string proxy_address () {
        return "http://orbylis:%s@127.0.0.1:%u".printf (key, port);
    }

    static string random_key () throws Error {
        var bytes = new uint8[24];
        var source = File.new_for_path ("/dev/urandom").read ();
        size_t got;
        source.read_all (bytes, out got);
        if (got != bytes.length) throw new IOError.FAILED ("Could not make a key for the session");
        var text = new StringBuilder ();
        foreach (var b in bytes) text.append_printf ("%02x", b);
        return text.str;
    }

    bool on_incoming (SocketConnection client) {
        forward.begin (client);
        return true;
    }

    // Up to and including the blank line after the headers, and whatever came with it. Null if it never came.
    async uint8[]? read_head (SocketConnection client, uint seconds = HEAD_SECONDS) throws Error {
        var head = new ByteArray ();
        var buffer = new uint8[4096];
        var timed_out = new Cancellable ();
        var timer = seconds == 0 ? 0 : Timeout.add_seconds (seconds, () => {
            timed_out.cancel ();
            return Source.CONTINUE;
        });
        try {
            while (head.len < HEAD_LIMIT) {
                var n = yield client.input_stream.read_async (buffer, Priority.DEFAULT, timed_out);
                if (n <= 0) return null;
                head.append (buffer[0:n]);
                if (head_length (head.data) > 0) return head.data[0:head.len];
            }
            return null;
        } finally {
            if (timer != 0) Source.remove (timer);
        }
    }

    static int head_length (uint8[] data) {
        for (int i = 0; i + 3 < data.length; i++) {
            if (data[i] == '\r' && data[i + 1] == '\n' && data[i + 2] == '\r' && data[i + 3] == '\n') return i + 4;
        }
        return 0;
    }

    bool allowed (uint8[] head) {
        var text = new StringBuilder ();
        var length = head_length (head);
        for (int i = 0; i < length; i++) text.append_c ((char) head[i]);
        var lines = text.str.split ("\r\n");
        // Not the request line: a key in the address would be logged along the way
        for (int i = 1; i < lines.length; i++) {
            var colon = lines[i].index_of_char (':');
            if (colon < 0) continue;
            var name = lines[i].substring (0, colon).down ();
            var value = lines[i].substring (colon + 1).strip ();
            if (proxy) {
                if (name == "proxy-authorization" && value == "Basic " + Base64.encode (("orbylis:" + key).data)) return true;
            } else if ((name == "authorization" && value == "Bearer " + key) || (name == "x-api-key" && value == key)) {
                return true;
            }
        }
        return false;
    }

    async void refuse (SocketConnection client) throws Error {
        var status = proxy
            ? "407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"orbylis\""
            : "401 Unauthorized";
        var answer = "HTTP/1.1 %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".printf (status);
        yield client.output_stream.write_all_async (answer.data, Priority.DEFAULT, null, null);
        client.socket.shutdown (false, true);
    }

    async void forward (SocketConnection client) {
        try {
            var head = yield read_head (client);
            if (head == null || !allowed (head)) {
                if (head != null) yield refuse (client);
                yield client.close_async ();
                return;
            }
            int64 body = 0;
            var length = head_length (head);
            string? rewritten = null;
            bool expects = false;
            if (!proxy) {
                var status = rewrite (head, out rewritten, out body, out expects);
                if (status != null) {
                    yield answer (client, status);
                    yield client.close_async ();
                    return;
                }
            }
            var upstream = yield new SocketClient ().connect_async (new UnixSocketAddress (socket_path));
            if (proxy) {
                yield upstream.output_stream.write_all_async (head, Priority.DEFAULT, null, null);
                copy.begin (client.input_stream, upstream.output_stream);
            } else {
                // The service is not asked to say when to send the body, so that its first head is its answer
                if (expects) yield client.output_stream.write_all_async ("HTTP/1.1 100 Continue\r\n\r\n".data, Priority.DEFAULT, null, null);
                yield upstream.output_stream.write_all_async (rewritten.data, Priority.DEFAULT, null, null);
                var have = int64.min (head.length - length, body);
                if (have > 0) {
                    yield upstream.output_stream.write_all_async (head[length:length + (int) have], Priority.DEFAULT, null, null);
                }
                copy_body.begin (client.input_stream, upstream.output_stream, body - have);
                yield pass_answer_head (upstream, client);
            }
            yield copy (upstream.input_stream, client.output_stream);
            client.close ();
            upstream.close ();
        } catch (Error e) {
            debug ("Bridge: %s", e.message);
            try { client.close (); } catch (Error ignored) {}
        }
    }

    // The head as the model service gets it, or the status line to refuse the request with
    static string? rewrite (uint8[] head, out string? rewritten, out int64 body, out bool expects) {
        rewritten = null;
        body = 0;
        expects = false;
        var text = new StringBuilder ();
        var length = head_length (head);
        for (int i = 0; i < length - 4; i++) text.append_c ((char) head[i]);
        var lines = text.str.split ("\r\n");

        var words = lines[0].split (" ");
        if (words.length != 3) return "400 Bad Request";
        var query = words[1].index_of_char ('?');
        var path = query < 0 ? words[1] : words[1].substring (0, query);
        // Nothing that could be read as another path further on
        if (!(path.has_prefix ("/v1/") || path.has_prefix ("/api/")) || ".." in path || "%" in path || "\\" in path) {
            return "403 Forbidden";
        }

        var kept = new StringBuilder (lines[0] + "\r\n");
        for (int i = 1; i < lines.length; i++) {
            var colon = lines[i].index_of_char (':');
            // No folded lines, and no bare line end that would start another header further on
            if (colon <= 0 || lines[i][0] == ' ' || lines[i][0] == '\t' || "\n" in lines[i] || "\r" in lines[i]) {
                return "400 Bad Request";
            }
            var name = lines[i].substring (0, colon).down ();
            if (name.strip () != name) return "400 Bad Request";
            if (name == "transfer-encoding") return "411 Length Required";
            if (name == "content-length") {
                if (!int64.try_parse (lines[i].substring (colon + 1).strip (), out body) || body < 0) return "400 Bad Request";
            }
            if (name == "expect") expects = true;
            if (name == "x-orbylis-consent" || name == "connection" || name == "upgrade" || name == "expect") continue;
            kept.append (lines[i] + "\r\n");
        }
        kept.append ("Connection: close\r\n\r\n");
        rewritten = kept.str;
        return null;
    }

    // The service's answer, told to the client as the last on this connection so that it does not send another
    async void pass_answer_head (SocketConnection upstream, SocketConnection client) throws Error {
        // As long as the model takes to start
        var head = yield read_head (upstream, 0);
        if (head == null) return;
        var length = head_length (head);
        var text = new StringBuilder ();
        for (int i = 0; i < length - 4; i++) text.append_c ((char) head[i]);
        var kept = new StringBuilder ();
        foreach (var line in text.str.split ("\r\n")) {
            if (!line.down ().has_prefix ("connection:")) kept.append (line + "\r\n");
        }
        kept.append ("Connection: close\r\n\r\n");
        yield client.output_stream.write_all_async (kept.str.data, Priority.DEFAULT, null, null);
        if (head.length > length) {
            yield client.output_stream.write_all_async (head[length:head.length], Priority.DEFAULT, null, null);
        }
    }

    async void answer (SocketConnection client, string status) throws Error {
        var text = "HTTP/1.1 %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".printf (status);
        yield client.output_stream.write_all_async (text.data, Priority.DEFAULT, null, null);
        client.socket.shutdown (false, true);
    }

    // The rest of the one request's body, and nothing that comes after it
    async void copy_body (InputStream from, OutputStream to, int64 left) {
        var buffer = new uint8[65536];
        try {
            while (left > 0) {
                var n = yield from.read_async (buffer[0:(int) int64.min (left, buffer.length)]);
                if (n <= 0) return;
                yield to.write_all_async (buffer[0:n], Priority.DEFAULT, null, null);
                left -= n;
            }
        } catch (Error e) {
            debug ("Bridge body: %s", e.message);
        }
    }

    async void copy (InputStream from, OutputStream to) {
        try {
            yield to.splice_async (from, OutputStreamSpliceFlags.CLOSE_TARGET, Priority.DEFAULT);
        } catch (Error e) {
            debug ("Bridge copy: %s", e.message);
        }
    }

    public void stop () {
        service.stop ();
        service.close ();
    }
}

}
