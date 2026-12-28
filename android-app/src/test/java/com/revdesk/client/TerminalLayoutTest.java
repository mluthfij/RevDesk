package com.revdesk.client;

import java.util.Arrays;
import java.util.List;

/** Windows and split panes of the Terminal page, without views. */
public final class TerminalLayoutTest {
    public static void main(String[] args) {
        TerminalLayout layout = new TerminalLayout();
        int one = layout.addWindow();
        check(one == 1 && layout.windowCount() == 1 && layout.paneCount() == 1 && layout.activePane() == 1,
                "a first window with one pane");

        // Split right, then split the new pane down: 1 | (2 / 3).
        int two = layout.split(one, true);
        check(two == 2 && layout.activePane() == 2, "the new pane is active");
        TerminalLayout.Node root = layout.window(0).root;
        check(!root.isPane() && root.sideBySide && root.first.pane == 1 && root.second.pane == 2, "1 | 2");
        int three = layout.split(two, false);
        check(panes(layout, 0).equals(Arrays.asList(1, 2, 3)), "left to right, top to bottom: " + panes(layout, 0));
        TerminalLayout.Node right = layout.window(0).root.second;
        check(!right.sideBySide && right.first.pane == 2 && right.second.pane == 3 && right.parent == root, "2 / 3 on the right");

        // Moving between panes wraps around.
        check(layout.neighbour(1) == 1 && layout.neighbour(-1) == 2, "next and previous pane from 3");
        layout.activate(1);
        check(layout.neighbour(-1) == 3, "previous from the first wraps to the last");

        // A divider the user dragged keeps its place when a pane elsewhere goes.
        root.ratio = 0.3f;
        layout.activate(three);
        layout.remove(three);
        check(panes(layout, 0).equals(Arrays.asList(1, 2)) && layout.window(0).root == root && root.ratio == 0.3f,
                "removing 3 gives its space to 2; the outer split stays");
        check(layout.activePane() == 2, "the pane beside the removed one becomes active");
        layout.activate(1);
        layout.remove(2);
        check(layout.window(0).root.isPane() && layout.window(0).root.parent == null && layout.activePane() == 1,
                "the last split collapses to its remaining pane");

        // An inactive pane going leaves the active one alone.
        int four = layout.split(1, false);
        layout.activate(1);
        layout.remove(four);
        check(layout.activePane() == 1, "removing another pane keeps the active one");

        // Windows: a new one becomes active, panes are numbered on.
        int five = layout.addWindow();
        check(five == 5 && layout.windowCount() == 2 && layout.activeWindow() == 1 && layout.activePane() == 5,
                "a second window");
        int six = layout.split(five, true);
        check(layout.windowOf(six) == 1 && layout.windowOf(1) == 0 && layout.paneCount() == 3, "three panes in two windows");
        layout.activate(1);
        check(layout.activeWindow() == 0, "activating a pane shows its window");
        int seven = layout.addWindow();
        check(layout.windowCount() == 3 && layout.activeWindow() == 2, "a third window");

        // Closing windows: the one sliding into the closed one's place becomes active, or the one before.
        layout.activateWindow(1);
        layout.remove(five);
        layout.remove(six);
        check(layout.windowCount() == 2 && layout.activeWindow() == 1 && layout.activePane() == seven,
                "closing the middle window activates the next");
        layout.remove(seven);
        check(layout.windowCount() == 1 && layout.activeWindow() == 0 && layout.activePane() == 1,
                "closing the last window activates the one before");
        layout.activateWindow(5);
        check(layout.activeWindow() == 0, "no such window: nothing changes");
        layout.remove(1);
        check(layout.windowCount() == 0 && layout.activePane() == 0, "every pane closed: no window left");
        check(layout.addWindow() == 8, "pane numbers are never reused");

        // Tab titles.
        check(TerminalLayout.tabTitle("fm@Upi:~/Documents").equals("~/Documents"), "folder of an oh-my-zsh title");
        check(TerminalLayout.tabTitle("vim notes.txt").equals("vim notes.txt"), "a running command as it is");
        check(TerminalLayout.tabTitle("  ").isEmpty() && TerminalLayout.tabTitle(null).isEmpty(), "no title");
        check(TerminalLayout.tabTitle("fm@Upi:~/My Folder").equals("~/My Folder"), "a folder with a space");
        check(TerminalLayout.tabTitle("ssh fm@server").equals("ssh fm@server"), "not a prompt title");

        boolean threw = false;
        try {
            layout.split(99, true);
        } catch (IllegalArgumentException e) {
            threw = true;
        }
        check(threw, "an unknown pane is an error");
        System.out.println("TerminalLayoutTest OK");
    }

    private static List<Integer> panes(TerminalLayout layout, int window) {
        return layout.panes(window);
    }

    private static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }
}
