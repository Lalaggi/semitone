namespace G4 {

    public double lyrics_score_candidate (LyricLine[] lines, LyricsFormat format, int provider_index, string provider_name) {
        double quality_score = 0.0;
        switch (format) {
            case LyricsFormat.TTML_WORD_SYNCED:
            case LyricsFormat.LYRICSFILE_WORD_SYNCED:
            case LyricsFormat.LRC_PLUS:
            case LyricsFormat.EXTENDED_LRC:
                quality_score = 50.0;
                break;
            case LyricsFormat.TTML_LINE_SYNCED:
            case LyricsFormat.LYRICSFILE_LINE_SYNCED:
            case LyricsFormat.LRC:
                quality_score = 30.0;
                break;
            case LyricsFormat.PLAIN:
            case LyricsFormat.TTML_UNSYNCED:
            case LyricsFormat.LYRICSFILE_UNSYNCED:
                quality_score = 10.0;
                break;
        }

        int non_empty = 0;
        foreach (var l in lines)
            if (l.text.strip ().length > 0) non_empty++;
        double completion = lines.length > 0 ? (double) non_empty / lines.length : 0.0;
        double completion_score = completion * 20.0;

        bool synced = format != LyricsFormat.PLAIN
            && format != LyricsFormat.TTML_UNSYNCED
            && format != LyricsFormat.LYRICSFILE_UNSYNCED;
        double synced_pref = 0.0;
        // Null-safe so unit tests (no default application) can exercise
        // candidate scoring/building; absent an app, prefer-synced
        // defaults to true, matching the schema default.
        var app = GLib.Application.get_default () as Application;
        bool prefer_synced = app == null || ((!)app).settings.get_boolean ("lyrics-prefer-synced");
        if (prefer_synced)
            synced_pref = synced ? 6.0 : -6.0;

        double order_score = GLib.Math.fmax (0.0, (10.0 - provider_index) * 1.5);

        // Provider trust bonuses, tuned from actual usage: BetterLyrics
        // and Unison are the most reliable in practice, while LRC.red
        // and LRCLIB are demoted (often poorly synced despite word-tier
        // formats). Providers not listed here get no trust adjustment.
        double trust_bonus = 0.0;
        if (provider_name == "Local")
            trust_bonus = 999.0;
        else if (provider_name == "BetterLyrics")
            trust_bonus = 6.0;
        else if (provider_name == "Unison")
            trust_bonus = 4.0;
        else if (provider_name == "Lyrically" || provider_name == "ReccoBeats")
            trust_bonus = 3.0;
        else if (provider_name == "NetEase" || provider_name == "KuGou"
                 || provider_name == "Apple Music - LyricsPlus"
                 || provider_name == "Deezer - LyricsPlus")
            trust_bonus = 2.0;
        else if (provider_name == "QQ - LyricsPlus")
            trust_bonus = 1.0;
        else if (provider_name == "LRC.red")
            trust_bonus = -2.0;
        else if (provider_name == "LRCLib")
            trust_bonus = -3.0;

        return quality_score + completion_score + synced_pref + order_score + trust_bonus;
    }

    public class LyricsEngine : Object {
        private const int PROVIDER_TIMEOUT_MS = 5000;
        public signal void candidate_available (LyricsCandidate candidate);

        // Outcome of the most recent load_lyrics call, for the sheet's
        // negative-cache decision: a miss may only be cached when at
        // least one provider was actually tried and none failed with a
        // transport error (network down, mirror 5xx/timeout). Clean
        // no-match responses (including 404s) do not count as failures.
        public bool last_load_had_failure { get; private set; }
        public bool last_load_tried_any { get; private set; }

        public async LyricsCandidate? load_lyrics (Music music, Settings settings, GLib.Cancellable? cancellable = null) {
            // All selection state lives in per-call locals (heap-allocated by
            // Vala across yields) so overlapping load_lyrics calls — e.g. the
            // sheet cancels the old load and starts a new one before the old
            // coroutine has unwound — can never observe or mutate each
            // other's timeout flag or accumulated best candidate.
            bool timeout_triggered = false;
            LyricsCandidate? best_candidate = null;
            double best_candidate_score = 0.0;
            last_load_had_failure = false;
            last_load_tried_any = false;
            var http_errors_at_start = lyrics_http_error_count;

            var order_str = settings.get_string ("lyrics-provider-order");
            if (order_str == "")
                order_str = DEFAULT_PROVIDER_ORDER;

            // Parse the saved order: keep only known, non-duplicated ids.
            // Unknown ids (providers removed since the order was saved)
            // are dropped here so they neither fetch nor break the
            // enabled-gate lookup below.
            string[] provider_order = { };
            foreach (var id in order_str.split (",")) {
                var pid = id.strip ();
                if (pid == "") continue;
                bool known = false;
                bool already = false;
                foreach (var known_id in provider_order)
                    if (known_id == pid) { already = true; break; }
                if (already) continue;
                foreach (var p in LYRICS_PROVIDERS)
                    if (p.id == pid) { known = true; break; }
                if (known) provider_order += pid;
            }

            // Append any provider not yet in the saved order (forward compat,
            // so newly added providers are still queried for existing users)
            foreach (var p in LYRICS_PROVIDERS) {
                bool found = false;
                foreach (var id in provider_order)
                    if (id == p.id) { found = true; break; }
                if (!found) provider_order += p.id;
            }

            var app = GLib.Application.get_default () as Application;
            var duration = app != null ? ((!)app).player.duration : Gst.CLOCK_TIME_NONE;
            var duration_ms = duration != Gst.CLOCK_TIME_NONE ? (int) (GstPlayer.to_second (duration) * 1000) : 0;

            var timeout_id = Timeout.add (PROVIDER_TIMEOUT_MS, () => {
                if (timeout_triggered) return GLib.Source.REMOVE;
                timeout_triggered = true;
                // A cancelled (superseded) load must never emit: the
                // sheet connects a fresh handler per load on this shared
                // signal, and a stale timeout emission would be applied
                // to the new song by the new load's handler.
                if (cancellable != null && ((!)cancellable).is_cancelled ())
                    return GLib.Source.REMOVE;

                lyrics_log ("=== TIMEOUT (%dms) ===".printf (PROVIDER_TIMEOUT_MS));
                if (best_candidate != null) {
                    var b = (!)best_candidate;
                    lyrics_log ("Winner: %s (%.1f)".printf (b.provider, b.score));
                    candidate_available (b);
                }
                return GLib.Source.REMOVE;
            });

            bool auto_select = settings.get_boolean ("lyrics-auto-select");

            for (int pi = 0; pi < provider_order.length; pi++) {
                if (cancellable != null && ((!)cancellable).is_cancelled ()) break;
                var pid = provider_order[pi].strip ();

                // Resolve the display name for logs (falls back to the id)
                var display = pid;
                foreach (var p in LYRICS_PROVIDERS)
                    if (p.id == pid) { display = p.display_name; break; }

                // The enabled gate lives here, not in each provider, so a
                // disabled provider is skipped and logged exactly once.
                if (display != pid && !settings.get_boolean ("lyrics-%s-enabled".printf (pid))) {
                    lyrics_log ("%s: disable".printf (display));
                    continue;
                }

                last_load_tried_any = true;
                try {
                    var candidate = yield lyrics_fetch_provider (pid, music, duration_ms, settings, pi, cancellable);
                    if (cancellable != null && ((!)cancellable).is_cancelled ()) break;
                    if (candidate != null) {
                        var c = (!)candidate;
                        if (!auto_select) {
                            if (!timeout_triggered)
                                Source.remove (timeout_id);
                            if (lyrics_http_error_count != http_errors_at_start)
                                last_load_had_failure = true;
                            return c;
                        }
                        lyrics_log ("%s: Score=%.1f | Synced=%s | Source=%s".printf (
                            c.provider, c.score,
                            lyrics_format_synced (c.format),
                            lyrics_format_source (c.format)));
                        // Keep the strictly-best candidate; once the timeout
                        // has fired, emit every improvement so late (better)
                        // results still reach the UI.
                        if (best_candidate == null || c.score > best_candidate_score) {
                            best_candidate = c;
                            best_candidate_score = c.score;
                            if (timeout_triggered)
                                candidate_available (c);
                        }
                    } else {
                        lyrics_log ("%s: no match".printf (display));
                    }
                } catch (Error e) {
                    last_load_had_failure = true;
                    lyrics_log ("%s: error: %s".printf (display, e.message));
                }
            }

            if (!timeout_triggered)
                Source.remove (timeout_id);

            if (lyrics_http_error_count != http_errors_at_start)
                last_load_had_failure = true;

            return best_candidate;
        }
    }
}
