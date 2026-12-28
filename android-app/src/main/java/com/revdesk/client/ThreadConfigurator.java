package com.revdesk.client;

/**
 * Hook run first thing on every worker thread, so the Android layer can raise thread priorities
 * (android.os.Process) while the networking classes stay plain Java and testable on a desktop JVM.
 */
public interface ThreadConfigurator {
    String CONTROL = "control";
    String CONTROL_WRITER = "control-writer";
    String VIDEO_RECEIVER = "video-receiver";

    ThreadConfigurator NONE = new ThreadConfigurator() {
        @Override
        public void configure(String role) {}
    };

    void configure(String role);
}
