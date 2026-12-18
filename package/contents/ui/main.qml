// Entry point of the KWin script: connects KWin to the workspace logic.
import QtQuick
import QtQml.Models
import org.kde.kwin
import "../code/outputs.mjs" as Outputs
import "../code/snapshot.mjs" as Snapshot
import "../code/workspaces.mjs" as Workspaces

Item {
    id: root

    // The script only makes sense with "Switch desktop independently for each
    // screen"; without it, it must not touch anything.
    readonly property bool active: Options.perOutputVirtualDesktops

    // The binding of `active` changes once while the script is created, before
    // Component.onCompleted; only later changes are real.
    property bool started: false

    readonly property int workspaceCount: 10

    // Where workspaces live, see workspaces.mjs.
    property var workspaceModel: Workspaces.emptyModel()

    // Above zero while the script itself changes KWin's state.
    property int applying: 0

    // While monitors come and go, KWin's state is in between; the script
    // waits until it has settled (spec 6.7).
    property bool settling: false

    // The outputs the model was last brought in line with, as in a snapshot.
    property var knownOutputs: []

    // Output name -> desktop id it was switched to by something else, e.g. a
    // pager (spec 5.7); followed at the next reconcile.
    property var pendingSwitches: ({})

    // The latest focusOutput action, held back until the windows sent to its
    // output along with it have arrived; {output, warp, windows} or null.
    // KWin moves a window that has to change size only once its app has
    // redrawn it.
    property var pendingFocus: null

    // Windows the last reconcile sent to another output and that have not
    // arrived yet; {window, output, since}.
    property var transit: []

    // The workspace shown on another output than its own so that its windows
    // in transit get redrawn, see revealStuck(); {output, shown, restore,
    // previous, active, windows: [{window, output, desktop}]} or null.
    property var reveal: null

    // Windows that did not arrive while revealed, and when to try again;
    // {window, attempts, retryAt}.
    property var stuck: []

    // A question to the screen locker is under way, see checkLocked().
    property bool lockCheck: false

    // Windows in transit were last found behind the lock screen.
    property bool waitingForUnlock: false

    // How long a window gets to arrive before its workspace is revealed.
    readonly property int transitGraceMs: 250

    // Read on every use: KWin does not reload a script when its config
    // changes, but picks up new values whenever it re-reads its config.
    function config(key, defaultValue) {
        return KWin.readConfig(key, defaultValue);
    }

    function debug(message) {
        if (config("Debug", false)) {
            console.info("plasma-i3-desktops: " + message);
        }
    }

    function reportActivation() {
        if (active) {
            debug("active");
            const desktops = Workspace.desktops.length;
            if (desktops < workspaceCount) {
                console.warn("plasma-i3-desktops: only " + desktops + " virtual desktops; configure " + workspaceCount + " to use all workspace shortcuts");
            }
        } else {
            console.warn("plasma-i3-desktops: inactive, enable \"Switch desktop independently for each screen\" in System Settings");
        }
    }

    function takeSnapshot() {
        return Snapshot.snapshot(Workspace);
    }

    // Builds the model from KWin's state, as at startup (spec 5.1).
    function rebuild() {
        endReveal();
        if (!active) {
            return;
        }
        const snapshot = takeSnapshot();
        const result = Workspaces.rebuild(snapshot);
        workspaceModel = result.model;
        knownOutputs = snapshot.outputs;
        apply(result.actions);
        debug("rebuilt: " + describeLocations());
    }

    function outputsChanging() {
        if (!active) {
            return;
        }
        if (!settling) {
            debug("outputs changing");
        }
        endReveal();
        settling = true;
        settleTimer.interval = config("HotplugDebounceMs", 750);
        settleTimer.restart();
    }

    function outputsSettled() {
        settling = false;
        if (!active) {
            return;
        }
        const snapshot = takeSnapshot();
        const renamed = Outputs.keyChanges(knownOutputs, snapshot.outputs);
        if (Object.keys(renamed).length) {
            workspaceModel = Workspaces.rekey(workspaceModel, renamed);
            debug("outputs renamed: " + JSON.stringify(renamed));
        }
        const knownKeys = knownOutputs.map(output => renamed[output.key] ?? output.key);
        const keys = snapshot.outputs.map(output => output.key);
        const unchanged = keys.length === knownKeys.length && keys.every(key => knownKeys.includes(key));
        debug("outputs settled: " + (unchanged ? "unchanged" : keys.join(", ")));
        knownOutputs = snapshot.outputs;
        if (!unchanged) {
            const result = Workspaces.outputsChanged(workspaceModel, snapshot, knownKeys);
            workspaceModel = result.model;
            apply(result.actions);
            debug("workspaces now: " + describeLocations());
        }
        reconcile();
    }

    // Brings the model and KWin back in line after something else changed
    // KWin's state (spec §4). Deferred, so a burst of changes is handled once.
    function scheduleReconcile() {
        if (active && applying === 0 && !settling && !reveal) {
            Qt.callLater(root.reconcile);
        }
    }

    function reconcile() {
        if (!active || settling || reveal) {
            return;
        }
        followPendingSwitches();
        const before = describeLocations();
        const result = Workspaces.reconcile(workspaceModel, takeSnapshot());
        workspaceModel = result.model;
        trackTransit(apply(result.actions));
        const after = describeLocations();
        if (after !== before) {
            debug("workspaces now: " + after);
        }
    }

    function followPendingSwitches() {
        const pending = pendingSwitches;
        pendingSwitches = {};
        for (const output of Object.keys(pending)) {
            const actions = Workspaces.followSwitch(workspaceModel, takeSnapshot(), output, pending[output]);
            if (actions.length) {
                debug("following a switch made elsewhere on " + output);
                apply(actions);
            }
        }
    }

    // Spec 5.2, `Meta+N`.
    function switchToWorkspace(number) {
        if (!active) {
            return;
        }
        if (settling) {
            debug("outputs are settling, ignoring switch to workspace " + number);
            return;
        }
        endReveal();
        reconcile();
        const actions = Workspaces.switchTo(workspaceModel, takeSnapshot(), number);
        debug("switch to workspace " + number + (actions.length ? "" : ": nothing to do"));
        apply(actions);
        reconcile();
    }

    // Spec 5.3, `Meta+Ctrl+arrow`.
    function moveWorkspace(direction) {
        if (!active) {
            return;
        }
        if (settling) {
            debug("outputs are settling, ignoring move workspace " + direction);
            return;
        }
        endReveal();
        reconcile();
        const result = Workspaces.moveWorkspace(workspaceModel, takeSnapshot(), direction);
        debug("move workspace " + direction + (result.actions.length ? "" : ": nothing to do"));
        workspaceModel = result.model;
        apply(result.actions);
        reconcile();
    }

    // Window signals the model depends on; KWin drops the connections when
    // the window goes away.
    function watch(window) {
        window.desktopsChanged.connect(scheduleReconcile);
        window.outputChanged.connect(scheduleReconcile);
    }

    // Returns {window, output} for each window sent to another output.
    function apply(actions) {
        const sent = [];
        applying++;
        try {
            actions.forEach(action => applyAction(action, sent));
        } finally {
            applying--;
        }
        return sent;
    }

    // A reconcile sends every window that is away from its workspace, so
    // what it sent is all that is in transit.
    function trackTransit(sent) {
        const now = Date.now();
        transit = sent.filter(entry => !hasArrived(entry.window, entry.output)).map(entry => {
            const known = transit.find(other => other.window === entry.window && other.output === entry.output);
            return known || {
                window: entry.window,
                output: entry.output,
                since: now
            };
        });
        stuck = stuck.filter(entry => transit.some(other => other.window === entry.window));
        if (transit.length && !transitTimer.running) {
            transitTimer.interval = transitGraceMs;
            transitTimer.start();
        }
    }

    // Whether showing the window's desktop on its output would make it
    // visible.
    function isHidden(window) {
        const shown = window.output ? Workspace.currentDesktopForScreen(window.output) : null;
        return shown && !window.minimized && window.desktops.length === 1 && window.desktops[0].id !== shown.id;
    }

    // KWin moves a window that has to change size only once its app has
    // redrawn it, and some apps, e.g. GTK ones, do not redraw a window on a
    // desktop that is not shown: it would never arrive. Its workspace is
    // therefore shown on the output the window is still on until it has left.
    // One workspace is revealed at a time; the reconcile that follows sends
    // the rest again.
    //
    // Behind the lock screen no window is redrawn at all, so nothing is
    // revealed before the screen is known to be unlocked.
    function revealStuck(unlocked) {
        if (!active || settling || reveal) {
            return;
        }
        const now = Date.now();
        const waiting = transit.filter(entry => !hasArrived(entry.window, entry.output) && isHidden(entry.window));
        const dueAt = entry => {
            const failed = stuck.find(other => other.window === entry.window);
            return Math.max(entry.since + transitGraceMs, failed ? failed.retryAt : 0);
        };
        const due = waiting.filter(entry => dueAt(entry) <= now);
        if (!due.length) {
            if (waiting.length) {
                transitTimer.interval = Math.max(Math.min.apply(null, waiting.map(dueAt)) - now, 1);
                transitTimer.restart();
            }
            return;
        }
        if (!unlocked) {
            checkLocked();
            return;
        }
        const source = due[0].window.output;
        const desktop = due[0].window.desktops[0];
        const key = Outputs.outputKey(source, Array.from(Workspace.screens));
        reveal = {
            output: source.name,
            shown: desktop.id,
            restore: Workspace.currentDesktopForScreen(source).id,
            previous: workspaceModel.previous[key],
            active: Workspace.activeWindow,
            windows: due.filter(entry => entry.window.output === source && entry.window.desktops[0].id === desktop.id).map(entry => ({
                        window: entry.window,
                        output: entry.output,
                        desktop: desktop.id
                    }))
        };
        debug("showing workspace " + desktop.x11DesktopNumber + " on " + source.name + " until its windows have moved away");
        applying++;
        try {
            Workspace.setCurrentDesktopForScreen(desktop, source);
        } finally {
            applying--;
        }
        revealTimer.restart();
    }

    // Asks the screen locker, then reveals or looks again in a second. A
    // session without a locker counts as unlocked.
    function checkLocked() {
        if (lockCheck) {
            return;
        }
        lockCheck = true;
        const call = screenLockedCall.createObject(root);
        const answer = locked => {
            call.destroy();
            lockCheck = false;
            if (!locked) {
                waitingForUnlock = false;
                revealStuck(true);
                return;
            }
            if (!waitingForUnlock) {
                debug("the screen is locked, windows in transit wait for the unlock");
            }
            waitingForUnlock = true;
            transitTimer.interval = 1000;
            transitTimer.restart();
        };
        call.finished.connect(values => answer(values[0] === true));
        call.failed.connect(() => answer(false));
        call.call();
    }

    function revealProgress() {
        if (reveal && reveal.windows.every(entry => hasArrived(entry.window, entry.output))) {
            endReveal();
            reconcile();
        }
    }

    // Puts back what the revealing output showed, with its 6.2 history and
    // the active window. KWin replaces the desktop of a window arriving on an
    // output not showing it, so the desktop is set again. Windows that did
    // not arrive are tried again later, after ever longer breaks.
    function endReveal() {
        if (!reveal) {
            return;
        }
        const ended = reveal;
        reveal = null;
        revealTimer.stop();
        const now = Date.now();
        const output = outputNamed(ended.output);
        const restore = desktopWithId(ended.restore);
        applying++;
        try {
            ended.windows.forEach(entry => {
                if (!entry.window || entry.window.deleted) {
                    return;
                }
                if (hasArrived(entry.window, entry.output)) {
                    const desktop = desktopWithId(entry.desktop);
                    if (desktop) {
                        entry.window.desktops = [desktop];
                    }
                    return;
                }
                const failed = stuck.find(other => other.window === entry.window);
                const attempts = failed ? failed.attempts + 1 : 1;
                stuck = stuck.filter(other => other.window !== entry.window).concat([
                    {
                        window: entry.window,
                        attempts: attempts,
                        retryAt: now + Math.min(5000 * Math.pow(2, attempts - 1), 60000)
                    }
                ]);
                debug("window " + entry.window.internalId + " did not move to " + entry.output + " in time");
            });
            if (output && restore && Workspace.currentDesktopForScreen(output).id === ended.shown) {
                debug("showing workspace " + restore.x11DesktopNumber + " on " + ended.output + " again");
                Workspace.setCurrentDesktopForScreen(restore, output);
                const previous = Object.assign({}, workspaceModel.previous);
                const key = Outputs.outputKey(output, Array.from(Workspace.screens));
                if (ended.previous) {
                    previous[key] = ended.previous;
                } else {
                    delete previous[key];
                }
                workspaceModel = Object.assign({}, workspaceModel, {
                    previous: previous
                });
            }
            if (ended.active && !ended.active.deleted && Workspace.activeWindow !== ended.active) {
                Workspace.activeWindow = ended.active;
            }
        } finally {
            applying--;
        }
        if (!transitTimer.running) {
            transitTimer.interval = transitGraceMs;
            transitTimer.start();
        }
    }

    function applyAction(action, sent) {
        if (action.type === "show") {
            const desktop = desktopWithId(action.desktop);
            debug("showing workspace " + desktop.x11DesktopNumber + " on " + action.output);
            Workspace.setCurrentDesktopForScreen(desktop, outputNamed(action.output));
        } else if (action.type === "adopt") {
            const desktop = desktopWithId(action.desktop);
            debug("moving window " + action.window + " to workspace " + desktop.x11DesktopNumber);
            windowWithId(action.window).desktops = [desktop];
        } else if (action.type === "sendToOutput") {
            debug("moving window " + action.window + " to " + action.output);
            const window = windowWithId(action.window);
            Workspace.sendClientToScreen(window, outputNamed(action.output));
            sent.push({
                window: window,
                output: action.output
            });
        } else if (action.type === "focusOutput") {
            pendingFocus = {
                output: action.output,
                warp: action.warp,
                windows: sent.filter(entry => entry.output === action.output).map(entry => entry.window)
            };
            arrivalTimer.restart();
            focusWhenArrived();
        } else if (action.type === "warn") {
            console.warn("plasma-i3-desktops: " + action.text);
        }
    }

    // "Switch to Screen" only picks windows already on the output, and the
    // pointer goes to where the focused window is now.
    function focusWhenArrived() {
        if (pendingFocus && pendingFocus.windows.every(window => hasArrived(window, pendingFocus.output))) {
            focusPending(pendingFocus.warp);
        }
    }

    // A window closed on its way does not hold the focus back.
    function hasArrived(window, outputName) {
        return !window || window.deleted || !window.output || window.output.name === outputName;
    }

    function focusPending(warp) {
        const output = pendingFocus.output;
        pendingFocus = null;
        arrivalTimer.stop();
        focusOutput(output, warp);
    }

    // Scripts cannot focus an output or move the pointer, but KWin's own
    // shortcuts can (spec 6.1). "Switch to Screen" focuses the output's most
    // recently used window of what it shows, or its desktop.
    function focusOutput(name, warp) {
        const index = Array.from(Workspace.screenOrder).findIndex(output => output.name === name);
        if (index < 0 || index > 7) {
            debug("cannot focus " + name + ", KWin only switches to screens 0 to 7");
            return;
        }
        debug("focusing " + name + " and moving the pointer to its " + warp);
        invokeKWinShortcut("Switch to Screen " + index);
        invokeKWinShortcut(warp === "window" ? "MoveMouseToFocus" : "MoveMouseToCenter");
    }

    // Asynchronous; KWin handles calls in the order they were made.
    function invokeKWinShortcut(shortcut) {
        const call = kwinShortcutCall.createObject(root, {
            arguments: [shortcut]
        });
        call.finished.connect(() => call.destroy());
        call.failed.connect(() => {
            console.warn("plasma-i3-desktops: invoking " + shortcut + " failed");
            call.destroy();
        });
        call.call();
    }

    function desktopWithId(id) {
        return Array.from(Workspace.desktops).find(desktop => desktop.id === id);
    }

    function outputNamed(name) {
        return Array.from(Workspace.screens).find(output => output.name === name);
    }

    function windowWithId(id) {
        return Array.from(Workspace.stackingOrder).find(window => String(window.internalId) === id);
    }

    function describeLocations() {
        return Array.from(Workspace.desktops).filter(desktop => workspaceModel.location[desktop.id]).map(desktop => desktop.x11DesktopNumber + " on " + workspaceModel.location[desktop.id]).join(", ");
    }

    function dumpState() {
        const state = Snapshot.snapshot(Workspace, {
            includeTitles: config("Debug", false)
        });
        console.info("PLASMA_I3_DESKTOPS_STATE " + JSON.stringify(Object.assign({
            active: active,
            model: workspaceModel
        }, state)));
    }

    onActiveChanged: {
        if (started) {
            reportActivation();
            workspaceModel = Workspaces.emptyModel();
            rebuild();
        }
    }
    Component.onCompleted: {
        reportActivation();
        Array.from(Workspace.stackingOrder).forEach(watch);
        rebuild();
        started = true;
    }

    Connections {
        target: Workspace

        // Desktop ids survive, but numbering and outputs may have changed.
        function onDesktopsChanged() {
            Qt.callLater(root.rebuild);
        }

        function onScreensChanged() {
            root.outputsChanging();
        }

        function onWindowAdded(window) {
            root.watch(window);
            root.scheduleReconcile();
        }

        function onWindowRemoved() {
            root.scheduleReconcile();
        }

        // Every switch, the script's own too, is remembered for spec 6.2.
        function onCurrentDesktopChanged(previous, current, output) {
            if (!root.active) {
                return;
            }
            const key = Outputs.outputKey(output, Array.from(Workspace.screens));
            root.workspaceModel = Workspaces.recordSwitch(root.workspaceModel, key, previous ? previous.id : null);
            if (root.applying === 0 && !root.settling) {
                root.pendingSwitches[output.name] = current.id;
            }
            root.scheduleReconcile();
        }
    }

    Timer {
        id: settleTimer

        onTriggered: root.outputsSettled()
    }

    // An app that does not redraw its window in time keeps it where it was;
    // the focus moves anyway, with the pointer to the output's centre.
    Timer {
        id: arrivalTimer

        interval: 1000
        onTriggered: {
            root.debug("windows did not arrive on " + root.pendingFocus.output + " in time");
            root.focusPending("centre");
        }
    }

    Timer {
        id: transitTimer

        onTriggered: root.revealStuck()
    }

    // An app that does not redraw its window even when it is shown.
    Timer {
        id: revealTimer

        interval: 1000
        onTriggered: {
            root.endReveal();
            root.reconcile();
        }
    }

    Instantiator {
        model: root.reveal ? root.reveal.windows : []

        delegate: Connections {
            required property var modelData

            // Deferred, since ending the reveal destroys this object.
            function onOutputChanged() {
                Qt.callLater(root.revealProgress);
            }

            target: modelData.window
        }
    }

    // Watches the windows pendingFocus waits for. Unlike connect(), these
    // connections go away with the script.
    Instantiator {
        model: root.pendingFocus ? root.pendingFocus.windows : []

        delegate: Connections {
            required property var modelData

            // Deferred, since focusing destroys this object.
            function onOutputChanged() {
                Qt.callLater(root.focusWhenArrived);
            }

            target: modelData
        }
    }

    Component {
        id: screenLockedCall

        DBusCall {
            service: "org.freedesktop.ScreenSaver"
            path: "/ScreenSaver"
            dbusInterface: "org.freedesktop.ScreenSaver"
            method: "GetActive"
        }
    }

    Component {
        id: kwinShortcutCall

        DBusCall {
            service: "org.kde.kglobalaccel"
            path: "/component/kwin"
            dbusInterface: "org.kde.kglobalaccel.Component"
            method: "invokeShortcut"
        }
    }

    Instantiator {
        model: root.workspaceCount

        delegate: ShortcutHandler {
            required property int index
            readonly property int number: index + 1

            name: "plasma-i3-desktops: Switch to workspace " + number
            text: "i3 Desktops: Switch to workspace " + number
            sequence: "Meta+" + number % 10
            onActivated: root.switchToWorkspace(number)
        }
    }

    Instantiator {
        model: [
            {
                direction: "left",
                key: "Left",
                where: "on the left"
            },
            {
                direction: "right",
                key: "Right",
                where: "on the right"
            },
            {
                direction: "up",
                key: "Up",
                where: "above"
            },
            {
                direction: "down",
                key: "Down",
                where: "below"
            }
        ]

        delegate: ShortcutHandler {
            required property var modelData

            name: "plasma-i3-desktops: Move workspace to the monitor " + modelData.where
            text: "i3 Desktops: Move workspace to the monitor " + modelData.where
            sequence: "Meta+Ctrl+" + modelData.key
            onActivated: root.moveWorkspace(modelData.direction)
        }
    }

    // For bug reports and the e2e tests; has no default key.
    ShortcutHandler {
        name: "plasma-i3-desktops: Dump state"
        text: "i3 Desktops: Dump state to the journal (debug)"
        sequence: ""
        onActivated: root.dumpState()
    }
}
