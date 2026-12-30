namespace G4 {

    // Minimal stand-ins so the lyrics subset compiles without the full
    // application and GStreamer player. Never instantiated by the tests:
    // lyrics_score_candidate is null-safe when no default application
    // exists, and load_lyrics (the only consumer of `player`) is not
    // exercised here — both exist only to satisfy the compiler.
    public class Application : GLib.Application {
        public Settings settings;
        public GstPlayer player;

        public Application () {
            Object (application_id: "org.test.SemitoneLyricsTests",
                    flags: GLib.ApplicationFlags.FLAGS_NONE);
            settings = new Settings ("org.test.SemitoneLyricsTests");
            player = new GstPlayer ();
        }
    }

    public class GstPlayer : Object {
        public Gst.ClockTime duration { get; set; }

        public static double to_second (Gst.ClockTime time) {
            return (double) time / Gst.SECOND;
        }
    }
}
