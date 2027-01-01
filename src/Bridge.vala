namespace OrbylisAgent {

// Most agents want an http address, and the model service is on a private socket. For the length of a session this
// listens on a loopback port and passes through to the socket every connection that shows the session's key. Any
// program on this computer can connect to a loopback port, whoever runs it, so the key is not optional: there is no
// bridge without one. A connection is checked once, on its first request.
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
    async uint8[]? read_head (SocketConnection client) throws Error {
        var head = new ByteArray ();
        var buffer = new uint8[4096];
        var timed_out = new Cancellable ();
        var timer = Timeout.add_seconds (HEAD_SECONDS, () => {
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
            Source.remove (timer);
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
            var upstream = yield new SocketClient ().connect_async (new UnixSocketAddress (socket_path));
            yield upstream.output_stream.write_all_async (head, Priority.DEFAULT, null, null);
            copy.begin (client.input_stream, upstream.output_stream);
            yield copy (upstream.input_stream, client.output_stream);
            client.close ();
            upstream.close ();
        } catch (Error e) {
            debug ("Bridge: %s", e.message);
            try { client.close (); } catch (Error ignored) {}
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
