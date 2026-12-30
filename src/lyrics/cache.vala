namespace G4 {

    private string lyrics_cache_path (string uri) {
        var cache_dir = GLib.Path.build_filename (
            GLib.Environment.get_user_cache_dir (), "semitone", "lyrics");
        DirUtils.create_with_parents (cache_dir, 0755);
        var hash = GLib.Checksum.compute_for_string (GLib.ChecksumType.MD5, uri, -1);
        return GLib.Path.build_filename (cache_dir, hash + ".json");
    }

    public void lyrics_save_cache (string uri, string raw, string provider, int64 offset, string source = "",
                                   string submitter_name = "", string submitter_key_id = "", string source_id = "") {
        if (uri.length == 0) return;
        var path = lyrics_cache_path (uri);
        var now = (int64) GLib.get_real_time () / 1000000;

        var builder = new Json.Builder ();
        builder.begin_object ();
        builder.set_member_name ("uri");
        builder.add_string_value (uri);
        builder.set_member_name ("provider");
        builder.add_string_value (provider);
        builder.set_member_name ("fetched_at");
        builder.add_int_value (now);
        builder.set_member_name ("offset_ms");
        builder.add_int_value (offset);
        builder.set_member_name ("lyrics");
        builder.add_string_value (raw);
        // Canonical LRC+ cannot represent every source detail (e.g. a
        // line-synced voice with no word timing). Keep the provider's own
        // text too so re-opening reparses the format it came from.
        if (source.length > 0) {
            builder.set_member_name ("source");
            builder.add_string_value (source);
        }
        // Submitter credit (Unison terms): persisted so the attribution
        // survives the 7-day cache and re-opening the track, not just the
        // fetch that produced it. Absent on pre-existing cache entries.
        if (submitter_name.length > 0) {
            builder.set_member_name ("submitter_name");
            builder.add_string_value (submitter_name);
        }
        if (submitter_key_id.length > 0) {
            builder.set_member_name ("submitter_key_id");
            builder.add_string_value (submitter_key_id);
        }
        if (source_id.length > 0) {
            builder.set_member_name ("source_id");
            builder.add_string_value (source_id);
        }
        builder.end_object ();

            var gen = new Json.Generator ();
            gen.root = builder.get_root () ?? new Json.Node (Json.NodeType.OBJECT);

        try {
            gen.to_file (path);
        } catch (Error e) {
            if (lyrics_debug_enabled)
                lyrics_log ("Cache save failed: %s".printf (e.message));
        }
    }

    public bool lyrics_load_cache (string uri, out string raw, out string provider, out int64 offset, out string source,
                                   out string submitter_name, out string submitter_key_id, out string source_id) {
        raw = "";
        provider = "";
        offset = 0;
        source = "";
        submitter_name = "";
        submitter_key_id = "";
        source_id = "";

        if (uri.length == 0) return false;
        var path = lyrics_cache_path (uri);

        try {
            var parser = new Json.Parser ();
            parser.load_from_file (path);
            var root_obj = parser.get_root ()?.get_object ();
            if (root_obj == null) return false;
            var obj = (!)root_obj;

            var fetched_at = obj.get_int_member ("fetched_at");
            var now = (int64) GLib.get_real_time () / 1000000;
            if (fetched_at > 0 && (now - fetched_at) > 7 * 24 * 3600) {
                // Opportunistic eviction: expired entries are ignored on
                // read but previously never deleted, accumulating forever.
                FileUtils.unlink (path);
                return false;
            }

            provider = obj.get_string_member ("provider");
            offset = obj.get_int_member ("offset_ms");
            raw = obj.get_string_member ("lyrics");
            if (obj.has_member ("source"))
                source = obj.get_string_member ("source");
            if (obj.has_member ("submitter_name"))
                submitter_name = obj.get_string_member ("submitter_name");
            if (obj.has_member ("submitter_key_id"))
                submitter_key_id = obj.get_string_member ("submitter_key_id");
            if (obj.has_member ("source_id"))
                source_id = obj.get_string_member ("source_id");

            if (raw.length == 0)
                return false;

            return true;
        } catch (Error e) {
            return false;
        }
    }

    public void lyrics_clear_cache (string uri) {
        if (uri.length == 0) return;
        var path = lyrics_cache_path (uri);
        FileUtils.unlink (path);
    }

    // ── Negative cache ────────────────────────────────────────────────
    //
    // A completed lookup that found nothing is remembered for the same
    // 7 days as a positive hit, keyed on the search identity (normalized
    // title/artist, duration, enabled providers + order) rather than the
    // URI alone: retagging the file changes the key and re-enables the
    // search automatically. Without this, every play of an unmatched
    // track re-runs the whole sequential provider chain.

    private string lyrics_miss_cache_path (string uri) {
        var cache_dir = GLib.Path.build_filename (
            GLib.Environment.get_user_cache_dir (), "semitone", "lyrics");
        DirUtils.create_with_parents (cache_dir, 0755);
        var hash = GLib.Checksum.compute_for_string (GLib.ChecksumType.MD5, uri, -1);
        return GLib.Path.build_filename (cache_dir, hash + ".miss.json");
    }

    public void lyrics_save_miss_cache (string uri, string key) {
        if (uri.length == 0 || key.length == 0) return;
        var path = lyrics_miss_cache_path (uri);
        var now = (int64) GLib.get_real_time () / 1000000;

        var builder = new Json.Builder ();
        builder.begin_object ();
        builder.set_member_name ("fetched_at");
        builder.add_int_value (now);
        builder.set_member_name ("key");
        builder.add_string_value (key);
        builder.end_object ();

        var gen = new Json.Generator ();
        gen.root = builder.get_root () ?? new Json.Node (Json.NodeType.OBJECT);
        try {
            gen.to_file (path);
        } catch (Error e) {
            if (lyrics_debug_enabled)
                lyrics_log ("Miss-cache save failed: %s".printf (e.message));
        }
    }

    public bool lyrics_miss_cache_valid (string uri, string key) {
        if (uri.length == 0 || key.length == 0) return false;
        var path = lyrics_miss_cache_path (uri);
        try {
            var parser = new Json.Parser ();
            parser.load_from_file (path);
            var root_obj = parser.get_root ()?.get_object ();
            if (root_obj == null) return false;
            var obj = (!)root_obj;

            var fetched_at = obj.get_int_member ("fetched_at");
            var now = (int64) GLib.get_real_time () / 1000000;
            if (fetched_at <= 0 || (now - fetched_at) > 7 * 24 * 3600) {
                FileUtils.unlink (path);
                return false;
            }
            string? stored_key = obj.get_string_member ("key");
            return stored_key != null && ((!)stored_key) == key;
        } catch (Error e) {
            return false;
        }
    }

    public void lyrics_clear_miss_cache (string uri) {
        if (uri.length == 0) return;
        FileUtils.unlink (lyrics_miss_cache_path (uri));
    }
}
