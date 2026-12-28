package com.termux.terminal;

/**
 * TabMon: stand-in for Termux's TerminalSession, which runs a local process over JNI. TabMon's
 * shell runs on the Mac (com.tabmon.client.RemoteTerminal); only TerminalSessionClient's method
 * signatures still name this type, and TabMon passes null.
 */
public final class TerminalSession {
    private TerminalSession() {}
}
