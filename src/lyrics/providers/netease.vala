namespace G4 {

    // Rank all NetEase hits instead of taking #0 blind (same hazard as
    // LRCLib): NetEase puts its own relevance first, which is frequently
    // a different master/version of the song. Returns the winning song
    // id, or 0 when nothing clears the > 0 threshold. Pure (Json.Array
    // in, id out) for tests.
    internal int64 netease_pick_best (Json.Array songs, string title, string artist, int duration_ms) {
        int64 best_id = 0;
        double best_score = 0.0;
        songs.foreach_element ((a, i, node) => {
            var song = node.get_object ();
            if (song == null) return;
            var s = (!)song;
            var name = unison_get_string_member (s, "name");
            // Artists arrive as a[{name}] list; join for matching.
            string artist_names = "";
            var artists = s.has_member ("artists") ? s.get_array_member ("artists") : null;
            if (artists != null) {
                ((!)artists).foreach_element ((aa, ai, anode) => {
                    var artist_obj = anode.get_object ();
                    if (artist_obj == null) return;
                    var an = unison_get_string_member ((!)artist_obj, "name");
                    if (an.length > 0) {
                        if (artist_names.length > 0)
                            artist_names += " ";
                        artist_names += an;
                    }
                });
            }
            var result_duration_ms = (int) json_get_double_member (s, "duration", -1.0);
            var score = lyrics_metadata_match_score (name, title, artist_names, artist,
                                                     result_duration_ms, duration_ms);
            if (score < 0) {
                if (lyrics_debug_enabled)
                    lyrics_log ("NetEase: skipping '%s' by '%s'".printf (name, artist_names));
                return;
            }
            if (score > best_score) {
                best_score = score;
                best_id = s.has_member ("id") ? s.get_int_member ("id") : 0;
            }
        });
        return best_id;
    }

    public async LyricsCandidate? provider_fetch_netease (Music music, int duration_ms, Settings settings, int index, GLib.Cancellable? cancellable = null) {

        var search_url = "https://music.163.com/api/search/get?s=%s+%s&type=1&limit=10".printf (
            Uri.escape_string (music.title, null, false),
            Uri.escape_string (music.artist, null, false));
        string[,] headers = {
            { "User-Agent", "Mozilla/5.0" },
            { "Referer", "https://music.163.com" }
        };
        var search_body = yield lyrics_http_get_with_headers (search_url, headers, cancellable);
        if (search_body == null) return null;
        try {
            var parser = new Json.Parser ();
            parser.load_from_data ((!)search_body);
            var root = parser.get_root ()?.get_object ();
            if (root == null) return null;
            var result = ((!)root).get_object_member ("result");
            if (result == null) return null;
            var songs = ((!)result).get_array_member ("songs");
            if (songs == null) return null;
            if (((!)songs).get_length () == 0) return null;

            var best_id = netease_pick_best ((!)songs, music.title, music.artist, duration_ms);
            if (best_id == 0) return null;

            var lyric_url = "https://music.163.com/api/song/lyric?id=%lld&lv=1".printf (best_id);
            var lyric_body = yield lyrics_http_get_with_headers (lyric_url, headers, cancellable);
            if (lyric_body == null) return null;
            var parser2 = new Json.Parser ();
            parser2.load_from_data ((!)lyric_body);
            var lroot = parser2.get_root ()?.get_object ();
            if (lroot == null) return null;
            var lrc = ((!)lroot).get_object_member ("lrc");
            if (lrc == null) return null;
            var lyric = ((!)lrc).get_string_member ("lyric");
            if (lyric.strip ().length == 0) return null;
            return lyrics_build_candidate (lyric, "NetEase", index);
        } catch (Error e) {
            lyrics_log ("NetEase error: %s".printf (e.message));
            return null;
        }
    }
}
