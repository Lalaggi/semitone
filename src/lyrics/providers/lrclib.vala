namespace G4 {

    // Pick the best LRCLib search result instead of blindly taking #0:
    // LRCLib ranks by its own relevance, which often puts a popular
    // same-title track by another artist (or a different master) first.
    // Scores every hit with lyrics_metadata_match_score (plus an album
    // bonus) and returns the winning index, or -1 when nothing clears
    // the > 0 threshold. Kept pure (Json.Array in, index out) for tests.
    internal int lrclib_pick_best (Json.Array arr, string title, string artist, string album, int duration_ms) {
        int best_index = -1;
        double best_score = 0.0;
        arr.foreach_element ((a, i, node) => {
            var entry = node.get_object ();
            if (entry == null) return;
            var e = (!)entry;
            var result_title = unison_get_string_member (e, "trackName");
            var result_artist = unison_get_string_member (e, "artistName");
            var result_duration_ms = (int) (json_get_double_member (e, "duration", -1.0) * 1000.0);
            // Hard filters mirroring Metrolist's LrcLib provider: a hit
            // more than 10 s off the played duration is a different
            // master/version whose timing cannot match, and a hit with
            // no lyric text (or flagged instrumental — ReccoBeats owns
            // instrumental detection here) can never become a candidate.
            bool result_instrumental = false;
            try {
                if (e.has_member ("instrumental"))
                    result_instrumental = e.get_boolean_member ("instrumental");
            } catch {}
            if (result_instrumental) return;
            if (duration_ms > 0 && result_duration_ms > 0
                && (result_duration_ms - duration_ms).abs () > 10000)
                return;
            if (unison_get_string_member (e, "syncedLyrics").strip ().length == 0
                && unison_get_string_member (e, "plainLyrics").strip ().length == 0
                && unison_get_string_member (e, "lyricsfile").strip ().length == 0)
                return;
            var score = lyrics_metadata_match_score (result_title, title, result_artist, artist,
                                                     result_duration_ms, duration_ms);
            if (score < 0) {
                if (lyrics_debug_enabled)
                    lyrics_log ("LRCLib: skipping '%s' by '%s'".printf (result_title, result_artist));
                return;
            }
            var result_album = unison_get_string_member (e, "albumName");
            if (result_album.length > 0 && album.length > 0
                && unison_text_matches (result_album, album))
                score += 20.0;
            if (score > best_score) {
                best_score = score;
                best_index = (int) i;
            }
        });
        return best_index;
    }

    public async LyricsCandidate? provider_fetch_lrclib (Music music, int duration_ms, Settings settings, int index, GLib.Cancellable? cancellable = null) {

        var url = "https://lrclib.net/api/search?track_name=%s&artist_name=%s&album_name=%s".printf (
            Uri.escape_string (music.title, null, false),
            Uri.escape_string (music.artist, null, false),
            Uri.escape_string (music.album, null, false));
        var body = yield lyrics_http_get (url, cancellable);
        if (body == null) return null;
        try {
            var parser = new Json.Parser ();
            parser.load_from_data ((!)body);
            var root_arr = parser.get_root ()?.get_array ();
            if (root_arr == null) return null;
            var arr = (!)root_arr;
            if (arr.get_length () < 1) return null;
            var pick = lrclib_pick_best (arr, music.title, music.artist, music.album, duration_ms);
            if (pick < 0) return null;
            var picked_node = arr.get_element (pick);
            var picked_obj = picked_node.get_object ();
            if (picked_obj == null) return null;
            var obj = (!)picked_obj;
            if (!obj.has_member ("trackName")) return null;
            bool instrumental = false;
            try {
                if (obj.has_member ("instrumental"))
                    instrumental = obj.get_boolean_member ("instrumental");
            } catch {}
            string synced_val = "";
            string plain_val = "";
            string lyricsfile_val = "";
            string? raw_synced = obj.get_string_member ("syncedLyrics");
            if (raw_synced != null) synced_val = (!)raw_synced;
            string? raw_plain = obj.get_string_member ("plainLyrics");
            if (raw_plain != null) plain_val = (!)raw_plain;
            // Lyricsfile is the richest form LRCLIB serves: it carries
            // line timing plus optional word timing, so it wins whenever
            // it is present.
            string? raw_lyricsfile = obj.get_string_member ("lyricsfile");
            if (raw_lyricsfile != null) lyricsfile_val = (!)raw_lyricsfile;
            return lyrics_build_lrclib_candidate (lyricsfile_val, synced_val, plain_val, instrumental, index);
        } catch (Error e) {
            return null;
        }
    }

    private LyricsCandidate? lyrics_build_lrclib_candidate (string lyricsfile, string synced, string plain, bool instrumental, int index) {
        if (instrumental) {
            return lyrics_make_instrumental_candidate ("LRCLib", index);
        }
        if (lyricsfile.strip ().length > 0) {
            // lyrics_build_candidate detects the format, converts to the
            // canonical LRC+ representation and scores it like any other
            // source, so word-synced lyricsfiles rank above plain LRC.
            var from_file = lyrics_build_candidate (lyricsfile, "LRCLib", index);
            if (from_file != null) return from_file;
        }
        if (synced.length > 0) {
            var parsed = parse_lrc (synced);
            if (parsed.length > 0) {
                if (lyrics_lines_are_instrumental_only (parsed)) {
                    return lyrics_make_instrumental_candidate ("LRCLib", index);
                }
                var score = lyrics_score_candidate (parsed, LyricsFormat.LRC, index, "LRCLib");
                LyricsCandidate c = { synced, "LRCLib", parsed, true, score, LyricsFormat.LRC, "", "", "", "" };
                return c;
            }
        }
        if (plain.length > 0) {
            var parsed = parse_plain (plain);
            if (parsed.length > 0) {
                if (lyrics_lines_are_instrumental_only (parsed)) {
                    return lyrics_make_instrumental_candidate ("LRCLib", index);
                }
                var score = lyrics_score_candidate (parsed, LyricsFormat.PLAIN, index, "LRCLib");
                LyricsCandidate c = { plain, "LRCLib", parsed, false, score, LyricsFormat.PLAIN, "", "", "", "" };
                return c;
            }
        }
        return null;
    }
}
