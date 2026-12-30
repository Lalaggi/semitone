namespace G4 {

    // Hard bounds for every lyrics request: a per-request timeout (the
    // engine's 5 s deadline only emits best-so-far, it cannot cancel a
    // hung fetch, so without this one slow provider stalls the whole
    // sequential chain) and a response-size cap (the read loop below
    // otherwise buffers unbounded hostile/mirrored responses).
    private const int LYRICS_HTTP_TIMEOUT_SEC = 10;
    private const int LYRICS_HTTP_MAX_RESPONSE_BYTES = 8 * 1024 * 1024;

    // Count of requests that failed with an IO/transport error (as opposed
    // to a clean HTTP response like 404). The engine snapshots this around
    // a load so the sheet can tell "searched everywhere, no match" (safe
    // to negative-cache) from "the network/mirror was down" (must retry
    // next play) — the same failure distinction Metrolist's repository
    // makes before writing a miss entry.
    public static int lyrics_http_error_count = 0;

    // Cancellable async sleep for Retry-After backoff.
    private async void lyrics_http_delay (int ms, GLib.Cancellable? cancellable) {
        if (ms <= 0) return;
        if (cancellable != null && ((!)cancellable).is_cancelled ()) return;
        var source = new TimeoutSource (ms);
        ulong cancel_id = 0;
        source.set_callback (() => {
            if (cancel_id != 0 && cancellable != null)
                ((!)cancellable).disconnect (cancel_id);
            lyrics_http_delay.callback ();
            return Source.REMOVE;
        });
        source.attach (null);
        if (cancellable != null) {
            cancel_id = ((!)cancellable).cancelled.connect (() => {
                source.destroy ();
                lyrics_http_delay.callback ();
            });
        }
        yield;
    }

    private Soup.Session? _lyrics_http_session = null;

    private Soup.Session lyrics_http_session () {
        if (_lyrics_http_session == null) {
            var session = new Soup.Session ();
            session.timeout = LYRICS_HTTP_TIMEOUT_SEC;
            _lyrics_http_session = session;
        }
        return (!)_lyrics_http_session;
    }

    // Single HTTP GET implementation. All the public getters below delegate
    // to this. `headers` may be null; `require_200` short-circuits on any
    // other status. Callers who must read error bodies (JSON APIs that
    // return details as non-200) pass require_200=false.
    //
    // On 503 the request is retried up to twice, honoring Retry-After
    // (delta-seconds form, capped at 5 s) with a 500 ms<<attempt backoff
    // floor and a 5 s total wait budget — mirrors Metrolist's
    // readLyricsText. HTTP-date Retry-After values fall back to the
    // backoff floor. Giving up returns null like any other failure.
    private async string? lyrics_http_request (string url, string[,]? headers,
            bool require_200, GLib.Cancellable? cancellable) {
        int waited_ms = 0;
        for (int attempt = 0; attempt < 3; attempt++) {
            try {
                var msg = new Soup.Message ("GET", url);
                if (headers != null) {
                    for (var i = 0; i < headers.length[0]; i++)
                        msg.request_headers.append (headers[i, 0], headers[i, 1]);
                    // Don't stack a generic "Semitone/1.0" on top of a
                    // per-provider identifying User-Agent (e.g. lrc.red's).
                    bool has_ua = false;
                    for (var i = 0; i < headers.length[0]; i++)
                        if (headers[i, 0] == "User-Agent") { has_ua = true; break; }
                    if (!has_ua)
                        msg.request_headers.append ("User-Agent", "Semitone/1.0");
                } else {
                    msg.request_headers.append ("User-Agent", "Semitone/1.0");
                }
                var stream = yield lyrics_http_session ().send_async (msg, GLib.Priority.DEFAULT, cancellable);
                if (cancellable != null && ((!)cancellable).is_cancelled ()) return null;

                if (msg.status_code == 503 && attempt < 2) {
                    int requested_ms = 0;
                    bool give_up = false;
                    string? retry_after = msg.response_headers.get_one ("Retry-After");
                    if (retry_after != null) {
                        var ra = ((!)retry_after).strip ();
                        bool all_digits = ra.length > 0;
                        for (var i = 0; i < ra.length && all_digits; i++)
                            if (!ra[i].isdigit ()) all_digits = false;
                        if (all_digits) {
                            var secs = int.parse (ra);
                            if (secs < 0 || secs > 5)
                                give_up = true;
                            else
                                requested_ms = secs * 1000;
                        }
                    }
                    int wait_ms = int.max (500 << attempt, requested_ms);
                    if (give_up || wait_ms > 5000 - waited_ms) return null;
                    yield lyrics_http_delay (wait_ms, cancellable);
                    waited_ms += wait_ms;
                    if (cancellable != null && ((!)cancellable).is_cancelled ()) return null;
                    continue;
                }

                if (require_200 && msg.status_code != 200) return null;
                var dis = new DataInputStream (stream);
                var sb = new StringBuilder ();
                string? line = null;
                do {
                    line = yield dis.read_line_async (GLib.Priority.DEFAULT, cancellable);
                    if (line != null) {
                        sb.append ((!)line);
                        sb.append_c ('\n');
                        if (sb.len > LYRICS_HTTP_MAX_RESPONSE_BYTES) {
                            if (lyrics_debug_enabled)
                                lyrics_log ("HTTP response from %s exceeds %d bytes, dropping".printf (url, LYRICS_HTTP_MAX_RESPONSE_BYTES));
                            return null;
                        }
                    }
                } while (line != null);
                return sb.str;
            } catch (Error e) {
                lyrics_http_error_count++;
                return null;
            }
        }
        return null;
    }

    public async string? lyrics_http_get (string url, GLib.Cancellable? cancellable = null) {
        return yield lyrics_http_request (url, null, true, cancellable);
    }

    public async string? lyrics_http_get_with_headers (string url, string[,] headers, GLib.Cancellable? cancellable = null) {
        return yield lyrics_http_request (url, headers, true, cancellable);
    }

    public async string? lyrics_http_get_with_headers_allow_4xx (string url, string[,] headers, GLib.Cancellable? cancellable = null) {
        return yield lyrics_http_request (url, headers, false, cancellable);
    }

    public string? read_api_key_file (string filename) {
        var path = Path.build_filename (
            Environment.get_home_dir (), ".config", "semitone", filename);
        string? contents = null;
        try {
            FileUtils.get_contents (path, out contents);
            return ((!)contents).strip ();
        } catch (Error e) {
            return null;
        }
    }

    public async string? lyrics_http_post (string url, string content_type, string body,
            string[,]? headers = null, GLib.Cancellable? cancellable = null,
            out uint status_code) {
        status_code = 0;
        try {
            var msg = new Soup.Message ("POST", url);
            if (headers != null) {
                for (var i = 0; i < headers.length[0]; i++)
                    msg.request_headers.append (headers[i, 0], headers[i, 1]);
            }
            msg.set_request_body_from_bytes (content_type,
                // string.data includes the trailing NUL — slice it off
                new Bytes (body.data[0:body.length]));
            var resp = yield lyrics_http_session ().send_and_read_async (
                msg, GLib.Priority.DEFAULT, cancellable);
            status_code = msg.status_code;
            if (resp.get_data ().length > LYRICS_HTTP_MAX_RESPONSE_BYTES) {
                if (lyrics_debug_enabled)
                    lyrics_log ("HTTP response from %s exceeds %d bytes, dropping".printf (url, LYRICS_HTTP_MAX_RESPONSE_BYTES));
                return null;
            }
            // NUL-terminate a copy: raw get_data() is not a C string
            var raw = resp.get_data ();
            var buf = new uint8[raw.length + 1];
            Memory.copy (buf, raw, raw.length);
            buf[raw.length] = 0;
            return (string) buf;
        } catch (Error e) {
            lyrics_http_error_count++;
            GLib.message ("[http] POST %s failed: %s".printf (url, e.message));
            return null;
        }
    }

    public async string? lyrics_http_post_form (string url, HashTable<string, string> fields,
            GLib.Cancellable? cancellable = null, out uint status_code) {
        var sb = new StringBuilder ();
        bool first = true;
        foreach (var key in fields.get_keys ()) {
            if (!first) sb.append_c ('&');
            first = false;
            sb.append (Uri.escape_string (key, null, true));
            sb.append_c ('=');
            sb.append (Uri.escape_string (fields[key], null, true));
        }
        return yield lyrics_http_post (url, "application/x-www-form-urlencoded",
            sb.str, { { "User-Agent", "Semitone/1.0" } }, cancellable, out status_code);
    }
}
