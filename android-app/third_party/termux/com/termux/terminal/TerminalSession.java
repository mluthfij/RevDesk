package com.termux.terminal;

/**
 * RevDesk: stand-in for Termux's TerminalSession, which runs a local process over JNI. RevDesk's
 * shell runs on the Mac (com.revdesk.client.RemoteTerminal); only TerminalSessionClient's method
 * signatures still name this type, and RevDesk passes null.
 */
public final class TerminalSession {
    private TerminalSession() {}
}
