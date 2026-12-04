namespace G4 {

    // ── Lyricsfile (https://github.com/tranxuanthang/lyricsfile) ───────
    //
    // Lyricsfile 1.0 is a YAML document:
    //
    //   version: '1.0'
    //   metadata:
    //     title: 'Example Song'
    //     artist: 'Example Artist'
    //     instrumental: false
    //   lines:
    //     - text: 'Hello world'
    //       start_ms: 1200
    //       end_ms: 2800
    //       words:
    //         - text: 'Hello '
    //           start_ms: 1200
    //   plain: |
    //     Hello world
    //
    // Semitone has no YAML dependency, and pulling in libyaml would change
    // the build requirements for one format, so this file carries a small
    // reader for the subset the spec allows: block mappings and sequences,
    // plain/quoted scalars, literal and folded block scalars, integers,
    // booleans and null. Anchors, aliases and custom tags are rejected, as
    // the spec requires, and the reader is bounded in size and depth.
    //
    // Parsed lines go through the normal LRC+ pipeline, so a lyricsfile
    // behaves exactly like a TTML import: it is converted to canonical
    // LRC+ and saved as .lrcplus.

    private enum LyricsYamlKind {
        SCALAR,
        MAPPING,
        SEQUENCE
    }

    private class LyricsYamlNode : Object {
        public LyricsYamlKind kind = LyricsYamlKind.SCALAR;
        public string scalar = "";
        public string[] keys = {};
        public LyricsYamlNode[] values = {};
        public LyricsYamlNode[] items = {};

        public LyricsYamlNode? member (string key) {
            for (var i = 0; i < keys.length; i++)
                if (keys[i] == key) return values[i];
            return null;
        }
    }

    private class LyricsYamlReader : Object {
        private const int MAX_LINES = 20000;
        private const int MAX_DEPTH = 16;

        private string[] lines;
        private int pos = 0;
        private int depth = 0;
        public string error = "";

        public LyricsYamlReader (string text) {
            lines = text.split ("\n");
        }

        // ── Line helpers ──────────────────────────────────────────────

        private static bool is_blank (string line) {
            return line.strip ().length == 0;
        }

        private static bool is_comment (string line) {
            return line.strip ().has_prefix ("#");
        }

        private static bool is_item (string content) {
            return content == "-" || content.has_prefix ("- ");
        }

        private static bool is_document_marker (string content) {
            return content == "..." || content == "---";
        }

        // Leading spaces, or -1 when the indentation uses a tab (YAML does
        // not allow tabs to indent blocks).
        private static int indent_of (string line) {
            var i = 0;
            while (i < line.length) {
                if (line[i] == ' ') { i++; continue; }
                if (line[i] == '\t') return -1;
                break;
            }
            return i;
        }

        private static string spaces (int n) {
            var sb = new StringBuilder ();
            for (var i = 0; i < n; i++) sb.append_c (' ');
            return sb.str;
        }

        private void skip_noise () {
            while (pos < lines.length && (is_blank (lines[pos]) || is_comment (lines[pos])))
                pos++;
        }

        // ── Document ──────────────────────────────────────────────────

        public LyricsYamlNode? parse_document () {
            if (lines.length > MAX_LINES) {
                error = "document too large";
                return null;
            }
            skip_noise ();
            if (pos < lines.length && lines[pos].strip () == "---") pos++;
            skip_noise ();
            if (pos >= lines.length) {
                error = "empty document";
                return null;
            }
            var node = parse_node (indent_of (lines[pos]));
            if (node == null) return null;
            skip_noise ();
            if (pos < lines.length) {
                var tail = lines[pos].strip ();
                if (tail != "..." && tail != "---") {
                    error = "trailing content after document";
                    return null;
                }
            }
            return node;
        }

        private LyricsYamlNode? parse_node (int min_indent) {
            if (depth >= MAX_DEPTH) {
                error = "nesting too deep";
                return null;
            }
            skip_noise ();
            if (pos >= lines.length) return null;
            var ind = indent_of (lines[pos]);
            if (ind < 0) {
                error = "tab indentation";
                return null;
            }
            if (ind < min_indent) return null;
            var content = lines[pos].strip ();
            depth++;
            LyricsYamlNode? node;
            if (is_item (content))
                node = parse_sequence (ind);
            else
                node = parse_mapping (ind);
            depth--;
            return node;
        }

        private LyricsYamlNode? parse_mapping (int ind) {
            var node = new LyricsYamlNode ();
            node.kind = LyricsYamlKind.MAPPING;
            while (true) {
                skip_noise ();
                if (pos >= lines.length) break;
                var line = lines[pos];
                var cur = indent_of (line);
                if (cur < 0) {
                    error = "tab indentation";
                    return null;
                }
                if (cur < ind) break;
                if (cur > ind) {
                    error = "unexpected indentation";
                    return null;
                }
                var content = line.strip ();
                if (is_item (content) || is_document_marker (content)) break;
                var colon = find_key_colon (content);
                if (colon < 0) {
                    error = "expected 'key:'";
                    return null;
                }
                var key = unquote (content.substring (0, colon).strip ());
                if (key.length == 0) {
                    error = "empty key";
                    return null;
                }
                var rest = content.substring (colon + 1).strip ();
                pos++;
                LyricsYamlNode? value = null;
                if (rest.length > 0 && (rest[0] == '|' || rest[0] == '>')) {
                    value = read_block_scalar (ind, rest);
                } else if (rest.length == 0) {
                    value = parse_child_block (ind);
                } else {
                    value = parse_flow_scalar (rest, ind);
                }
                if (value == null) return null;
                if (node.member (key) != null) {
                    error = "duplicate key '%s'".printf (key);
                    return null;
                }
                node.keys += key;
                node.values += (!)value;
            }
            return node;
        }

        // Value of a `key:` with nothing after the colon. YAML allows the
        // block to be indented further than the key, and also allows a
        // sequence to sit at the key's own indentation.
        private LyricsYamlNode? parse_child_block (int ind) {
            skip_noise ();
            if (pos < lines.length) {
                var next_ind = indent_of (lines[pos]);
                if (next_ind < 0) {
                    error = "tab indentation";
                    return null;
                }
                var next_content = lines[pos].strip ();
                if (is_item (next_content) && next_ind == ind)
                    return parse_sequence (ind);
                if (next_ind > ind)
                    return parse_node (next_ind);
            }
            // Explicitly empty value: treat as null.
            return new LyricsYamlNode ();
        }

        private LyricsYamlNode? parse_sequence (int ind) {
            var node = new LyricsYamlNode ();
            node.kind = LyricsYamlKind.SEQUENCE;
            while (true) {
                skip_noise ();
                if (pos >= lines.length) break;
                var line = lines[pos];
                var cur = indent_of (line);
                if (cur < 0) {
                    error = "tab indentation";
                    return null;
                }
                if (cur < ind) break;
                if (cur > ind) {
                    error = "unexpected indentation";
                    return null;
                }
                var content = line.strip ();
                if (!is_item (content) || is_document_marker (content)) break;
                var dash = (int) line.index_of_char ('-');
                var start = dash + 1;
                while (start < line.length && line[start] == ' ') start++;
                if (start >= line.length) {
                    // "-" alone: the item is the following block.
                    pos++;
                    var child = parse_node (ind + 1);
                    if (child != null)
                        node.items += (!)child;
                    else
                        node.items += new LyricsYamlNode ();
                    continue;
                }
                var rest = line.substring (start);
                if (rest[0] == '|' || rest[0] == '>') {
                    pos++;
                    node.items += read_block_scalar (ind, rest);
                    continue;
                }
                // Re-indent the remainder so it parses as a node of its own
                // ("- text: x" becomes "  text: x" one level deeper).
                lines[pos] = spaces (start) + rest;
                var item = parse_node (start);
                if (item == null) return null;
                node.items += (!)item;
            }
            return node;
        }

        // ── Scalars ───────────────────────────────────────────────────

        // First ':' that ends a key, i.e. followed by a space or end of
        // line, and not inside quotes.
        private static int find_key_colon (string s) {
            bool in_single = false;
            bool in_double = false;
            for (var i = 0; i < s.length; i++) {
                var c = s[i];
                if (in_single) {
                    if (c == '\'') {
                        if (i + 1 < s.length && s[i + 1] == '\'') { i++; continue; }
                        in_single = false;
                    }
                    continue;
                }
                if (in_double) {
                    if (c == '\\') { i++; continue; }
                    if (c == '"') in_double = false;
                    continue;
                }
                if (c == '\'') { in_single = true; continue; }
                if (c == '"') { in_double = true; continue; }
                if (c == ':' && (i + 1 >= s.length || s[i + 1] == ' ' || s[i + 1] == '\t'))
                    return i;
            }
            return -1;
        }

        private static string strip_plain_comment (string s) {
            for (var i = 1; i < s.length; i++) {
                if (s[i] != '#') continue;
                if (s[i - 1] == ' ' || s[i - 1] == '\t')
                    return s.substring (0, i).strip ();
            }
            return s.strip ();
        }

        private static int hex_value (char c) {
            if (c >= '0' && c <= '9') return (int) c - (int) '0';
            if (c >= 'a' && c <= 'f') return (int) c - (int) 'a' + 10;
            if (c >= 'A' && c <= 'F') return (int) c - (int) 'A' + 10;
            return -1;
        }

        private static string unescape_double (string s) {
            var sb = new StringBuilder ();
            for (var i = 0; i < s.length; i++) {
                var c = s[i];
                if (c != '\\' || i + 1 >= s.length) {
                    sb.append_c (c);
                    continue;
                }
                i++;
                var e = s[i];
                switch (e) {
                    case 'n':  sb.append_c ('\n'); break;
                    case 't':  sb.append_c ('\t'); break;
                    case 'r':  sb.append_c ('\r'); break;
                    case '"':  sb.append_c ('"');  break;
                    case '\\': sb.append_c ('\\'); break;
                    case '/':  sb.append_c ('/');  break;
                    case 'u': {
                        if (i + 4 >= s.length) { sb.append_c (e); break; }
                        uint cp = 0;
                        bool ok = true;
                        for (var k = 1; k <= 4; k++) {
                            var hv = hex_value (s[i + k]);
                            if (hv < 0) { ok = false; break; }
                            cp = cp * 16 + (uint) hv;
                        }
                        if (!ok) { sb.append_c (e); break; }
                        i += 4;
                        sb.append_unichar ((unichar) cp);
                        break;
                    }
                    default: sb.append_c (e); break;
                }
            }
            return sb.str;
        }

        // The quoted token at the start of `s`, so a trailing comment after
        // it is not swallowed into the value.
        private static string? quoted_prefix (string s) {
            if (s.length < 2) return null;
            var quote = s[0];
            if (quote != '\'' && quote != '"') return null;
            for (var i = 1; i < s.length; i++) {
                if (quote == '\'' && s[i] == '\'') {
                    if (i + 1 < s.length && s[i + 1] == '\'') { i++; continue; }
                    return s.substring (0, i + 1);
                }
                if (quote == '"') {
                    if (s[i] == '\\') { i++; continue; }
                    if (s[i] == '"') return s.substring (0, i + 1);
                }
            }
            return null;
        }

        private static string unquote (string s) {
            if (s.length >= 2 && s[0] == '\'' && s[s.length - 1] == '\'')
                return s.substring (1, s.length - 2).replace ("''", "'");
            if (s.length >= 2 && s[0] == '"' && s[s.length - 1] == '"')
                return unescape_double (s.substring (1, s.length - 2));
            return s;
        }

        private LyricsYamlNode? parse_flow_scalar (string rest, int ind) {
            var node = new LyricsYamlNode ();
            node.kind = LyricsYamlKind.SCALAR;
            if (rest[0] == '&' || rest[0] == '*' || rest[0] == '!') {
                error = "anchors, aliases and tags are not supported";
                return null;
            }
            if (rest[0] == '\'' || rest[0] == '"') {
                var quoted = quoted_prefix (rest);
                if (quoted != null)
                    node.scalar = unquote ((!)quoted);
                else
                    node.scalar = unquote (rest);
                return node;
            }
            // Plain scalar: drop a trailing comment, then fold any
            // continuation lines indented past the key.
            var text = strip_plain_comment (rest);
            while (true) {
                skip_noise ();
                if (pos >= lines.length) break;
                var next_ind = indent_of (lines[pos]);
                if (next_ind <= ind) break;
                var more = strip_plain_comment (lines[pos].strip ());
                if (more.length > 0)
                    text = text.length > 0 ? text + " " + more : more;
                pos++;
            }
            node.scalar = text;
            return node;
        }

        // ── Block scalars ─────────────────────────────────────────────

        // `|` literal / `>` folded, with the usual chomping indicators.
        private LyricsYamlNode read_block_scalar (int ind, string header) {
            var node = new LyricsYamlNode ();
            node.kind = LyricsYamlKind.SCALAR;
            bool folded = header[0] == '>';
            char chomp = ' ';
            for (var i = 1; i < header.length; i++) {
                if (header[i] == '-' || header[i] == '+') chomp = header[i];
            }

            // Collect the raw lines belonging to the block.
            string[] body = {};
            int block_indent = -1;
            while (pos < lines.length) {
                var line = lines[pos];
                if (is_blank (line)) {
                    body += "";
                    pos++;
                    continue;
                }
                var cur = indent_of (line);
                if (cur < 0 || cur <= ind) break;
                if (block_indent < 0) block_indent = cur;
                if (cur < block_indent) break;
                body += line.substring (block_indent);
                pos++;
            }
            // Trailing blank lines belong to the chomping, not the content.
            var end = body.length;
            while (end > 0 && body[end - 1].strip ().length == 0) end--;

            var sb = new StringBuilder ();
            if (folded) {
                // Folding joins adjacent non-blank lines with a space and
                // turns a run of N blank lines into N newlines.
                bool pending_space = false;
                var i = 0;
                while (i < end) {
                    if (body[i].length == 0) {
                        var run = 0;
                        while (i < end && body[i].length == 0) { run++; i++; }
                        for (var k = 0; k < run; k++) sb.append_c ('\n');
                        pending_space = false;
                        continue;
                    }
                    if (pending_space) sb.append_c (' ');
                    sb.append (body[i]);
                    pending_space = true;
                    i++;
                }
            } else {
                for (var i = 0; i < end; i++) {
                    if (i > 0) sb.append_c ('\n');
                    sb.append (body[i]);
                }
            }
            if (chomp != '-' && end > 0) sb.append_c ('\n');
            if (chomp == '+') {
                for (var i = end; i < body.length; i++) sb.append_c ('\n');
            }
            node.scalar = sb.str;
            return node;
        }
    }

    // ── Reading lyricsfile documents ─────────────────────────────────

    private LyricsYamlNode? lyricsfile_read (string text) {
        var reader = new LyricsYamlReader (text);
        var doc = reader.parse_document ();
        if (doc == null) {
            if (lyrics_debug_enabled && reader.error.length > 0)
                lyrics_log ("lyricsfile: %s".printf (reader.error));
            return null;
        }
        return doc;
    }

    // Cheap structural gate used by detect_lyrics_format() before the full
    // read: a top-level `version:` plus one of the body keys.
    public bool lyricsfile_looks_like (string text) {
        bool has_version = false;
        bool has_body = false;
        foreach (var line in text.split ("\n")) {
            if (line.length == 0) continue;
            if (line[0] == ' ' || line[0] == '\t' || line[0] == '#') continue;
            var ls = line.strip ();
            if (ls.has_prefix ("version:"))
                has_version = true;
            else if (ls.has_prefix ("metadata:") || ls.has_prefix ("lines:")
                     || ls.has_prefix ("plain:"))
                has_body = true;
            if (has_version && has_body) return true;
        }
        return false;
    }

    private int64 lyricsfile_int_member (LyricsYamlNode node, string key) {
        var n = node.member (key);
        if (n == null) return -1;
        var s = ((!) n).scalar.strip ();
        if (s.length == 0) return -1;
        // The spec allows integers only; accept a plain decimal form and
        // reject anything else rather than silently truncating.
        int64 value = 0;
        bool negative = false;
        var i = 0;
        if (s[0] == '-') { negative = true; i = 1; }
        if (i >= s.length) return -1;
        for (; i < s.length; i++) {
            var c = s[i];
            if (c < '0' || c > '9') return -1;
            value = value * 10 + ((int) c - (int) '0');
            if (value > 1000000000000) return -1;
        }
        return negative ? -value : value;
    }

    private bool lyricsfile_bool_member (LyricsYamlNode node, string key) {
        var n = node.member (key);
        if (n == null) return false;
        var s = ((!) n).scalar.strip ().down ();
        return s == "true" || s == "yes" || s == "on";
    }

    private string lyricsfile_string_member (LyricsYamlNode node, string key) {
        var n = node.member (key);
        if (n == null) return "";
        return ((!) n).scalar;
    }

    // Word-level timing. The spec puts the separating whitespace inside
    // word text, while LyricWord encodes it in `word_start` (the same
    // state machine LRC+ and TTML use), so the text is trimmed here and
    // the boundary is derived from the whitespace that was removed.
    private LyricWord[] lyricsfile_words (LyricsYamlNode node, int64 line_end) {
        LyricWord[] words = {};
        bool next_starts = true;
        foreach (var item in node.items) {
            if (item.kind != LyricsYamlKind.MAPPING) continue;
            var start = lyricsfile_int_member (item, "start_ms");
            if (start < 0) continue;
            var raw = lyricsfile_string_member (item, "text");
            var trimmed = raw.strip ();
            bool leading_ws = raw.length > 0 && (raw[0] == ' ' || raw[0] == '\t');
            bool trailing_ws = raw.length > 0
                && (raw[raw.length - 1] == ' ' || raw[raw.length - 1] == '\t');
            if (trimmed.length == 0) {
                // Whitespace-only segment: it still separates words.
                if (raw.length > 0) next_starts = true;
                continue;
            }
            var end = lyricsfile_int_member (item, "end_ms");
            bool starts_word = words.length == 0 || next_starts || leading_ws;
            LyricWord w = { trimmed, start / 1000.0,
                            end >= 0 ? end / 1000.0 : -1.0, "", "", starts_word };
            words += w;
            next_starts = trailing_ws;
        }

        // A missing end_ms has no standard meaning yet (spec §4/§5); the
        // next unit's start is the least surprising display time.
        for (var i = 0; i < words.length; i++) {
            if (words[i].end_sec > words[i].start_sec) continue;
            double fallback;
            if (i + 1 < words.length)
                fallback = words[i + 1].start_sec;
            else if (line_end >= 0)
                fallback = line_end / 1000.0;
            else
                fallback = words[i].start_sec + 0.3;
            if (fallback < words[i].start_sec) fallback = words[i].start_sec;
            words[i].end_sec = fallback;
        }
        return words;
    }

    public bool lyricsfile_is_instrumental (string text) {
        var doc = lyricsfile_read (text);
        if (doc == null) return false;
        var root = (!)doc;
        if (root.kind != LyricsYamlKind.MAPPING) return false;
        var metadata = root.member ("metadata");
        if (metadata == null) return false;
        return lyricsfile_bool_member ((!)metadata, "instrumental");
    }

    public LyricsFormat lyricsfile_detect_format (string text) {
        var doc = lyricsfile_read (text);
        if (doc == null) return LyricsFormat.PLAIN;
        var root = (!)doc;
        if (root.kind != LyricsYamlKind.MAPPING) return LyricsFormat.PLAIN;
        var lines = root.member ("lines");
        if (lines == null) return LyricsFormat.LYRICSFILE_UNSYNCED;
        var ln = (!)lines;
        if (ln.kind != LyricsYamlKind.SEQUENCE || ln.items.length == 0)
            return LyricsFormat.LYRICSFILE_UNSYNCED;
        foreach (var item in ln.items) {
            if (item.kind != LyricsYamlKind.MAPPING) continue;
            var words = item.member ("words");
            if (words == null) continue;
            var wn = (!)words;
            if (wn.kind == LyricsYamlKind.SEQUENCE && wn.items.length > 0)
                return LyricsFormat.LYRICSFILE_WORD_SYNCED;
        }
        return LyricsFormat.LYRICSFILE_LINE_SYNCED;
    }

    // Unsynchronized text of a lyricsfile, for the plain-text container.
    public string lyricsfile_plain_raw (string text) {
        var doc = lyricsfile_read (text);
        if (doc == null) return text;
        var root = (!)doc;
        if (root.kind != LyricsYamlKind.MAPPING) return text;
        var plain = root.member ("plain");
        if (plain != null) {
            var p = (!)plain;
            if (p.scalar.strip ().length > 0) return p.scalar;
        }
        var sb = new StringBuilder ();
        var lines = root.member ("lines");
        if (lines != null) {
            var ln = (!)lines;
            if (ln.kind == LyricsYamlKind.SEQUENCE) {
                foreach (var item in ln.items) {
                    if (item.kind != LyricsYamlKind.MAPPING) continue;
                    var t = lyricsfile_string_member (item, "text").strip ();
                    if (t.length == 0) continue;
                    sb.append (t);
                    sb.append_c ('\n');
                }
            }
        }
        return sb.str;
    }

    public LyricLine[] parse_lyricsfile (string text) {
        LyricLine[] result = {};
        var doc = lyricsfile_read (text);
        if (doc == null) return result;
        var root = (!)doc;
        if (root.kind != LyricsYamlKind.MAPPING) return result;
        // Spec §8: an unknown version must not be read as 1.0.
        if (lyricsfile_string_member (root, "version").strip () != "1.0") return result;
        var metadata = root.member ("metadata");
        if (metadata != null && lyricsfile_bool_member ((!)metadata, "instrumental"))
            return result;

        var lines = root.member ("lines");
        if (lines != null) {
            var ln = (!)lines;
            if (ln.kind == LyricsYamlKind.SEQUENCE) {
                foreach (var item in ln.items) {
                    if (item.kind != LyricsYamlKind.MAPPING) continue;
                    var start = lyricsfile_int_member (item, "start_ms");
                    if (start < 0) continue;
                    var line_end = lyricsfile_int_member (item, "end_ms");
                    var line_text = lyricsfile_string_member (item, "text");
                    LyricWord[] words = {};
                    var words_node = item.member ("words");
                    if (words_node != null) {
                        var wn = (!)words_node;
                        if (wn.kind == LyricsYamlKind.SEQUENCE)
                            words = lyricsfile_words (wn, line_end);
                    }
                    // Words are authoritative when present: LRC+ rebuilds
                    // the line text from them on read.
                    if (words.length > 0) line_text = join_lyric_words (words);
                    LyricLine l = { start, line_text, words, "", "", "", "", "",
                                    "", "", "" };
                    result += l;
                }
            }
        }

        if (result.length == 0) {
            var plain = root.member ("plain");
            if (plain != null) {
                var p = (!)plain;
                if (p.scalar.strip ().length > 0) return parse_plain (p.scalar);
            }
        }
        return result;
    }
}
