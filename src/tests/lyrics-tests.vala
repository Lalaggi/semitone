namespace G4 {

    // Unit tests for the lyrics core (parser, providers' pure helpers,
    // cache). Modeled on Metrolist's targeted tests: the fragile spots
    // (enhanced-LRC prefix timing, candidate selection, parser budgets)
    // rather than breadth. Run with `meson test -C build`.

    private bool test_approx (double a, double b) {
        return (a - b).abs () < 0.001;
    }

    private void test_detect_formats () {
        assert_true (detect_lyrics_format ("just some words\nmore words") == LyricsFormat.PLAIN);
        assert_true (detect_lyrics_format ("[00:01.00]hello\n[00:02.00]world") == LyricsFormat.LRC);
        assert_true (detect_lyrics_format ("[00:01.00]<00:01.00>Hello <00:01.50>world<00:02.00>") == LyricsFormat.EXTENDED_LRC);

        var ttml = "<tt xmlns=\"http://www.w3.org/ns/ttml\"><body><div>"
            + "<p begin=\"00:01.000\" end=\"00:03.000\">"
            + "<span begin=\"00:01.000\" end=\"00:02.000\">Hello</span> "
            + "<span begin=\"00:02.000\" end=\"00:03.000\">world</span>"
            + "</p></div></body></tt>";
        assert_true (detect_lyrics_format (ttml) == LyricsFormat.TTML_WORD_SYNCED);
    }

    private void test_parse_lrc () {
        var lines = parse_lrc ("[00:01.00]hello\n[00:02.50]world\n");
        assert_cmpint (lines.length, CompareOperator.EQ, 2);
        assert_cmpint ((int) lines[0].time_ms, CompareOperator.EQ, 1000);
        assert_cmpstr (lines[0].text, CompareOperator.EQ, "hello");
        assert_cmpint ((int) lines[1].time_ms, CompareOperator.EQ, 2500);
        assert_cmpstr (lines[1].text, CompareOperator.EQ, "world");
    }

    // Mirrors Metrolist's EnhancedLrcPrefixTest: text before the first
    // word marker belongs to the first word and starts at the line's
    // timestamp, not at the first marker.
    private void test_elrc_prefix_timing () {
        var lines = parse ("[00:01.00]First <00:01.50>word<00:02.00>", LyricsFormat.EXTENDED_LRC);
        assert_cmpint (lines.length, CompareOperator.EQ, 1);
        assert_cmpstr (lines[0].text, CompareOperator.EQ, "First word");
        assert_cmpint (lines[0].words.length, CompareOperator.EQ, 2);
        assert_cmpstr (lines[0].words[0].text, CompareOperator.EQ, "First");
        assert_true (test_approx (lines[0].words[0].start_sec, 1.0));
        assert_cmpstr (lines[0].words[1].text, CompareOperator.EQ, "word");
        assert_true (test_approx (lines[0].words[1].start_sec, 1.5));
        assert_true (test_approx (lines[0].words[1].end_sec, 2.0));
    }

    private void test_bracket_background_split () {
        var lines = parse_lrc ("[00:01.00]Lead (echo echo)\n");
        assert_true (lines.length >= 2);
        assert_cmpstr (lines[0].text, CompareOperator.EQ, "Lead");
        bool has_bg = false;
        foreach (var line in lines)
            if (line.voice_role == "bg")
                has_bg = true;
        assert_true (has_bg);
    }

    private void test_all_zero_timestamps_demote_to_plain () {
        LyricsFormat format;
        var content = lyrics_normalize_content ("[00:00.00]One\n[00:00.00]Two", out format);
        assert_true (format == LyricsFormat.PLAIN);
        assert_true (content.contains ("One"));
        assert_true (content.contains ("Two"));
        assert_true (!content.contains ("[00:00.00]"));
    }

    private void test_instrumental_placeholder () {
        var lines = parse_lrc ("[00:01.58]纯音乐，请欣赏\n");
        assert_true (lyrics_lines_are_instrumental_only (lines));

        var normal = parse_lrc ("[00:01.00]actual sung words\n");
        assert_true (!lyrics_lines_are_instrumental_only (normal));
    }

    private void test_ttml_word_parse_and_lrcplus_roundtrip () {
        var ttml = "<tt xmlns=\"http://www.w3.org/ns/ttml\"><body><div>"
            + "<p begin=\"00:01.000\" end=\"00:03.000\">"
            + "<span begin=\"00:01.000\" end=\"00:02.000\">Hello</span> "
            + "<span begin=\"00:02.000\" end=\"00:03.000\">world</span>"
            + "</p></div></body></tt>";
        var lines = parse_ttml (ttml);
        assert_cmpint (lines.length, CompareOperator.EQ, 1);
        assert_cmpstr (lines[0].text, CompareOperator.EQ, "Hello world");
        assert_cmpint (lines[0].words.length, CompareOperator.EQ, 2);
        assert_true (test_approx (lines[0].words[1].start_sec, 2.0));

        var serialized = serialize_to_lrc_plus (lines);
        assert_true (detect_lyrics_format (serialized) == LyricsFormat.LRC_PLUS);
        var reparsed = parse (serialized, LyricsFormat.LRC_PLUS);
        assert_cmpint (reparsed.length, CompareOperator.EQ, 1);
        assert_cmpstr (reparsed[0].text, CompareOperator.EQ, "Hello world");
        assert_cmpint (reparsed[0].words.length, CompareOperator.EQ, 2);
    }

    private void test_metadata_match_score () {
        // Title mismatch is a hard reject.
        assert_true (test_approx (
            lyrics_metadata_match_score ("Other", "Song", "Artist", "Artist", 180000, 180000), -1.0));
        // Exact normalized title (90) + artist (60) + duration <= 2 s (30).
        assert_true (test_approx (
            lyrics_metadata_match_score ("Song", "Song", "Artist", "Artist", 180000, 179000), 180.0));
        // Remix penalty when the target is not a remix.
        assert_true (test_approx (
            lyrics_metadata_match_score ("Song (Remix)", "Song", "Artist", "Artist", 180000, 180000), 140.0));
    }

    // Mirrors Metrolist's LrcLibLyricsProviderTest selection cases.
    private void test_lrclib_pick_best () {
        var json = """[
            {"id":1,"trackName":"Another track","artistName":"Artist","duration":180,"instrumental":false,"plainLyrics":"Wrong"},
            {"id":2,"trackName":"Track","artistName":"Artist","albumName":"Live","duration":260,"instrumental":false,"plainLyrics":"Wrong version"},
            {"id":3,"trackName":"Track","artistName":"Artist","albumName":"Album","duration":180,"instrumental":false,"plainLyrics":"Correct"}
        ]""";
        var parser = new Json.Parser ();
        parser.load_from_data (json);
        var arr_node = parser.get_root ();
        assert_true (arr_node != null);
        var arr = ((!)arr_node).get_array ();
        assert_true (arr != null);
        var a = (!)arr;

        // Correct album + duration wins over the first result.
        assert_cmpint (lrclib_pick_best (a, "Track", "Artist", "Album", 180000),
                       CompareOperator.EQ, 2);
        // Unknown title matches nothing.
        assert_cmpint (lrclib_pick_best (a, "Missing", "Artist", "", 180000),
                       CompareOperator.EQ, -1);
        // No known duration: album bonus still picks the right hit.
        assert_cmpint (lrclib_pick_best (a, "Track", "Artist", "Album", 0),
                       CompareOperator.EQ, 2);
        // Every hit more than 10 s from the played duration: hard reject.
        assert_cmpint (lrclib_pick_best (a, "Track", "Artist", "", 999000),
                       CompareOperator.EQ, -1);
    }

    private void test_netease_pick_best () {
        // Shape verified against the live NetEase search API: first hit
        // is a shorter edit, the remaster matches the played duration.
        var json = """{"result":{"songs":[
            {"id":111,"name":"Hey Jude","artists":[{"name":"The Beatles"}],"duration":238740},
            {"id":222,"name":"Hey Jude (Remastered)","artists":[{"name":"The Beatles"}],"duration":431333}
        ]}}""";
        var parser = new Json.Parser ();
        parser.load_from_data (json);
        var root_node = parser.get_root ();
        assert_true (root_node != null);
        var root_obj = ((!)root_node).get_object ();
        assert_true (root_obj != null);
        var result_obj = ((!)root_obj).get_object_member ("result");
        assert_true (result_obj != null);
        var songs = ((!)result_obj).get_array_member ("songs");
        assert_true (songs != null);
        var s = (!)songs;

        assert_cmpint ((int) netease_pick_best (s, "Hey Jude", "The Beatles", 426000),
                       CompareOperator.EQ, 222);
        assert_cmpint ((int) netease_pick_best (s, "Missing", "The Beatles", 426000),
                       CompareOperator.EQ, 0);
    }

    private void test_cache_roundtrip () {
        var uri = "file:///tmp/semitone-test-song.flac";
        lyrics_save_cache (uri, "[00:01.00]hi", "LRCLib", 120, "[00:01.00]hi", "submitter", "key1", "src1");

        string raw, provider, source, sub_name, sub_key, source_id;
        int64 offset;
        assert_true (lyrics_load_cache (uri, out raw, out provider, out offset,
                                        out source, out sub_name, out sub_key, out source_id));
        assert_cmpstr (provider, CompareOperator.EQ, "LRCLib");
        assert_cmpint ((int) offset, CompareOperator.EQ, 120);
        assert_cmpstr (sub_name, CompareOperator.EQ, "submitter");
        assert_cmpstr (source_id, CompareOperator.EQ, "src1");

        lyrics_clear_cache (uri);
        assert_true (!lyrics_load_cache (uri, out raw, out provider, out offset,
                                         out source, out sub_name, out sub_key, out source_id));
    }

    private void test_miss_cache_roundtrip () {
        var uri = "file:///tmp/semitone-test-miss.flac";
        lyrics_save_miss_cache (uri, "song|artist|180000|order");
        assert_true (lyrics_miss_cache_valid (uri, "song|artist|180000|order"));
        // A different search identity (retag / provider toggle) misses.
        assert_true (!lyrics_miss_cache_valid (uri, "song|artist|181000|order"));

        lyrics_clear_miss_cache (uri);
        assert_true (!lyrics_miss_cache_valid (uri, "song|artist|180000|order"));
    }

    private void test_parser_budgets () {
        // Oversize document rejected before parsing.
        var huge = new StringBuilder ();
        while (huge.len <= LYRICS_MAX_DOCUMENT_BYTES)
            huge.append ("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        assert_true (lyrics_build_candidate (huge.str, "Test", 0) == null);

        // ENTITY declarations rejected (entity-expansion hardening).
        var evil_ttml = "<?xml version=\"1.0\"?>"
            + "<!DOCTYPE tt [<!ENTITY x \"boom\">]>"
            + "<tt><body><div><p begin=\"00:01.000\">&x;</p></div></body></tt>";
        assert_cmpint (parse_ttml (evil_ttml).length, CompareOperator.EQ, 0);

        // Line-count budget. Distinct timestamps/text so duplicate-line
        // merging cannot collapse the document below the cap first.
        var many = new StringBuilder ();
        for (var i = 0; i < LYRICS_MAX_LINES + 100; i++)
            many.append ("[%02d:%02d.00]line %d\n".printf (i / 60, i % 60, i));
        assert_true (lyrics_build_candidate (many.str, "Test", 0) == null);
    }

    int main (string[] args) {
        // Redirect the cache before anything reads get_user_cache_dir():
        // GLib caches the directory after first use.
        string tmp;
        try {
            tmp = DirUtils.make_tmp ("semitone-lyrics-tests-XXXXXX");
        } catch (Error e) {
            tmp = "/tmp/semitone-lyrics-tests";
        }
        Environment.set_variable ("XDG_CACHE_HOME", tmp, true);

        Test.init (ref args);
        Test.add_func ("/lyrics/detect-formats", test_detect_formats);
        Test.add_func ("/lyrics/parse-lrc", test_parse_lrc);
        Test.add_func ("/lyrics/elrc-prefix-timing", test_elrc_prefix_timing);
        Test.add_func ("/lyrics/bracket-background-split", test_bracket_background_split);
        Test.add_func ("/lyrics/all-zero-demotion", test_all_zero_timestamps_demote_to_plain);
        Test.add_func ("/lyrics/instrumental-placeholder", test_instrumental_placeholder);
        Test.add_func ("/lyrics/ttml-roundtrip", test_ttml_word_parse_and_lrcplus_roundtrip);
        Test.add_func ("/lyrics/metadata-match-score", test_metadata_match_score);
        Test.add_func ("/lyrics/lrclib-pick-best", test_lrclib_pick_best);
        Test.add_func ("/lyrics/netease-pick-best", test_netease_pick_best);
        Test.add_func ("/lyrics/cache-roundtrip", test_cache_roundtrip);
        Test.add_func ("/lyrics/miss-cache-roundtrip", test_miss_cache_roundtrip);
        Test.add_func ("/lyrics/parser-budgets", test_parser_budgets);
        return Test.run ();
    }
}
