package com.vedantdadhich.btether;

/**
 * Process-wide status snapshot shared between the service/transport/NLS and SetupActivity.
 * Everything here is advisory UI state; real state lives in the BtetherService instance.
 */
public final class AppState {
    private AppState() {}

    public static volatile boolean serviceRunning = false;
    public static volatile String coreState = "stopped";
    public static volatile int coreVersion = -1;

    public static volatile boolean listening = false;
    public static volatile int port = Transport.PORT;
    public static volatile String listenError = "";

    public static volatile boolean peerConnected = false;
    public static volatile String peerAddress = "";
    public static volatile String peerFingerprint = "";

    public static volatile boolean nlsConnected = false;
    public static volatile boolean ringing = false;
    public static volatile String lastBattery = "";
    public static volatile String lastError = "";

    static void resetForServiceStart() {
        serviceRunning = true;
        coreState = "starting";
        coreVersion = -1;
        listening = false;
        port = Transport.PORT;
        listenError = "";
        peerConnected = false;
        peerAddress = "";
        peerFingerprint = "";
        ringing = false;
        lastBattery = "";
        lastError = "";
    }

    static void resetStopped() {
        serviceRunning = false;
        coreState = "stopped";
        coreVersion = -1;
        listening = false;
        listenError = "";
        peerConnected = false;
        peerAddress = "";
        peerFingerprint = "";
        ringing = false;
    }
}
