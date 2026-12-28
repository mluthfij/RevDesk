# Termux terminal emulator (vendored)

These files come from [termux/termux-app](https://github.com/termux/termux-app), tag **v0.118.3**:

- `terminal-emulator/src/main/java/com/termux/terminal/`: everything except `JNI.java`,
  `ByteQueue.java` and `TerminalSession.java` (local-process code RevDesk does not use)
- `terminal-view/src/main/java/com/termux/view/TerminalRenderer.java`

The terminal-emulator and terminal-view libraries are licensed under the
[Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0), as termux-app's `LICENSE.md` states.
They derive from jackpal's Android-Terminal-Emulator.

RevDesk's changes:
- `TerminalSession.java` is replaced by an empty stand-in, since the shell runs on the Mac.

Every other vendored file is unmodified. `build.sh` compiles them without the app's `-Xlint -Werror`.
