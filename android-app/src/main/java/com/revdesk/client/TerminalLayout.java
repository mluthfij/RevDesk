package com.revdesk.client;

import java.util.ArrayList;
import java.util.List;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The Terminal page's windows and their split panes, as a model without views (TerminalWorkspace
 * draws it). A window is a tree, as in iTerm2: a pane, or a split of two subtrees side by side or one
 * above the other. Panes are numbered from 1 and never reused. Plain Java, so the JVM tests cover it.
 */
final class TerminalLayout {
    /** A pane ({@code pane > 0}) or a split of two nodes ({@code pane == 0}). */
    static final class Node {
        final int pane;
        /** Split: first | second side by side (true), or first above second (false). */
        boolean sideBySide;
        /** Split: the first node's share of the space. */
        float ratio = 0.5f;
        Node first;
        Node second;
        Node parent;

        Node(int pane) {
            this.pane = pane;
        }

        boolean isPane() {
            return pane != 0;
        }
    }

    static final class Window {
        Node root;
        int activePane;
    }

    /** "user@host:folder", as oh-my-zsh titles the window: a tab shows only the folder. */
    private static final Pattern PROMPT_TITLE = Pattern.compile("^[^@\\s]+@[^:\\s]+:(.+)$");

    private final List<Window> windows = new ArrayList<>();
    private int activeWindow;
    private int nextPane = 1;

    int windowCount() {
        return windows.size();
    }

    Window window(int index) {
        return windows.get(index);
    }

    int activeWindow() {
        return activeWindow;
    }

    /** The active window's active pane; 0 when there is no window. */
    int activePane() {
        return windows.isEmpty() ? 0 : windows.get(activeWindow).activePane;
    }

    int paneCount() {
        int n = 0;
        for (Window w : windows) n += count(w.root);
        return n;
    }

    /** A new window with one pane, made active. Returns the pane. */
    int addWindow() {
        Window w = new Window();
        w.root = new Node(nextPane++);
        w.activePane = w.root.pane;
        windows.add(w);
        activeWindow = windows.size() - 1;
        return w.activePane;
    }

    /** Splits a pane in two; the new pane (returned) takes the right or lower half and becomes active. */
    int split(int pane, boolean sideBySide) {
        Window w = windows.get(windowOf(pane));
        Node leaf = find(w.root, pane);
        Node split = new Node(0);
        split.sideBySide = sideBySide;
        Node added = new Node(nextPane++);
        replace(w, leaf, split);
        split.first = leaf;
        split.second = added;
        leaf.parent = split;
        added.parent = split;
        w.activePane = added.pane;
        activeWindow = windows.indexOf(w);
        return added.pane;
    }

    /**
     * Removes a pane: the other half of its split takes the space, and the pane beside it becomes the
     * window's active pane. A window left without panes goes; the one that slides into its place (or
     * the one before it, if it was the last) becomes active.
     */
    void remove(int pane) {
        int index = windowOf(pane);
        Window w = windows.get(index);
        Node leaf = find(w.root, pane);
        if (leaf == w.root) {
            windows.remove(index);
            if (index < activeWindow || activeWindow >= windows.size()) activeWindow = Math.max(0, activeWindow - 1);
            return;
        }
        Node split = leaf.parent;
        boolean wasFirst = split.first == leaf;
        Node sibling = wasFirst ? split.second : split.first;
        replace(w, split, sibling);
        if (w.activePane == pane) w.activePane = wasFirst ? firstPane(sibling) : lastPane(sibling);
    }

    /** Makes a pane, and its window, active. */
    void activate(int pane) {
        int index = windowOf(pane);
        activeWindow = index;
        windows.get(index).activePane = pane;
    }

    void activateWindow(int index) {
        if (index >= 0 && index < windows.size()) activeWindow = index;
    }

    /** The pane {@code delta} steps from the active one in its window (left to right, top to bottom), wrapping around. */
    int neighbour(int delta) {
        List<Integer> order = panes(activeWindow);
        int at = order.indexOf(activePane());
        int n = order.size();
        return order.get(((at + delta) % n + n) % n);
    }

    /** A window's panes, left to right and top to bottom. */
    List<Integer> panes(int window) {
        List<Integer> out = new ArrayList<>();
        collect(windows.get(window).root, out);
        return out;
    }

    /** The index of the window holding a pane. */
    int windowOf(int pane) {
        for (int i = 0; i < windows.size(); i++) {
            if (find(windows.get(i).root, pane) != null) return i;
        }
        throw new IllegalArgumentException("no pane " + pane);
    }

    /** What a tab shows for a shell's title: the folder of "user@host:folder", or the title as it is. */
    static String tabTitle(String title) {
        if (title == null) return "";
        String t = title.trim();
        Matcher m = PROMPT_TITLE.matcher(t);
        return m.matches() ? m.group(1) : t;
    }

    // ---- tree helpers ----

    private static int count(Node n) {
        return n.isPane() ? 1 : count(n.first) + count(n.second);
    }

    private static void collect(Node n, List<Integer> out) {
        if (n.isPane()) {
            out.add(n.pane);
        } else {
            collect(n.first, out);
            collect(n.second, out);
        }
    }

    private static Node find(Node n, int pane) {
        if (n.isPane()) return n.pane == pane ? n : null;
        Node hit = find(n.first, pane);
        return hit != null ? hit : find(n.second, pane);
    }

    private static int firstPane(Node n) {
        return n.isPane() ? n.pane : firstPane(n.first);
    }

    private static int lastPane(Node n) {
        return n.isPane() ? n.pane : lastPane(n.second);
    }

    /** Puts {@code replacement} where {@code old} was in the window's tree. */
    private static void replace(Window w, Node old, Node replacement) {
        Node parent = old.parent;
        replacement.parent = parent;
        if (parent == null) {
            w.root = replacement;
        } else if (parent.first == old) {
            parent.first = replacement;
        } else {
            parent.second = replacement;
        }
    }
}
