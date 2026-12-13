pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtQuick.Effects
import QtQml.Models
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import Quickshell.Wayland
import Quickshell.Widgets

PanelWindow {
    id: launcher

    property bool opened: false
    property string mode: "apps"
    property string directory: ""
    property int generation: 0
    readonly property bool wallpaperMode: mode === "wallpapers" || mode === "animated-wallpapers"
    readonly property bool utilityMode: ["night-light", "vpn", "emoji"].includes(mode)
    readonly property string wallpaperHelper: mode === "animated-wallpapers" ? "awpp" : "wpp"
    property var wallpapers: []
    property bool wallpaperLoading: false
    property var visibleIds: ({ apps: new Set(), tools: new Set() })
    property bool visibilityDirty: true
    property var previewStates: new Map()
    property var previewCache: new Map()
    property string errorMessage: ""
    readonly property var toolIcons: new Map([
        ["awpp", "boxicons-movie-play-filled"],
        ["sunp", "boxicons-night-light-filled"],
        ["nix-clean", "boxicons-trash-filled"],
        ["hyprpicker", "boxicons-eyedropper-filled"],
        ["bemoji", "boxicons-smile-filled"],
        ["reboot", "boxicons-rotate-cw-filled"],
        ["shutdown", "boxicons-power-filled"],
        ["nix-switch", "boxicons-swap-horizontal-filled"],
        ["nix-update", "boxicons-arrow-big-down-line-filled"],
        ["vpnp", "boxicons-shield-filled"],
        ["wpp", "boxicons-image-landscape-filled"]
    ])
    readonly property var applications: DesktopEntries.applications.values
        .filter(entry => entry && !entry.noDisplay && visibleIds[mode]?.has(entry.id + ".desktop"))
        .reduce((apps, entry) => {
            const app = {
                id: entry.id,
                action: "",
                name: entry.name,
                icon: entry.icon,
                nameKey: entry.name.toLocaleLowerCase(),
                keywords: [entry.id, entry.genericName, entry.execString, ...entry.keywords].join(" ").toLocaleLowerCase()
            };
            apps.push(app, ...(mode === "tools" ? [...entry.actions].filter(action => action).map(action => ({
                id: app.id,
                keywords: app.keywords,
                action: action.id,
                name: entry.name + " · " + action.name,
                nameKey: (entry.name + " " + action.name).toLocaleLowerCase(),
                icon: action.icon || entry.icon
            })) : []));
            return apps;
        }, [])
        .sort((a, b) => a.name.localeCompare(b.name))
    readonly property string query: search.text.trim().toLocaleLowerCase()
    readonly property var entries: wallpaperMode ? wallpapers : utilityMode ? utilities.entries : applications
    readonly property var results: {
        if (!query)
            return entries;
        const matches = [];
        for (const app of entries) {
            const rank = score(app.nameKey, query) || (app.keywords.includes(query) ? 1 : 0);
            if (rank > 0)
                matches.push({ app, score: rank });
        }
        matches.sort((a, b) => b.score - a.score || a.app.name.localeCompare(b.app.name));
        return matches.map(result => result.app);
    }

    function score(name, query) {
        const start = name.indexOf(query);
        if (start >= 0)
            return start === 0 ? 1000 : 500 / (start + 1);
        let at = 0;
        for (const character of query) {
            at = name.indexOf(character, at);
            if (at < 0)
                return 0;
            at++;
        }
        return 2;
    }

    function open(targetScreen, targetMode, targetDirectory) {
        generation++;
        previewStates = new Map();
        screen = targetScreen;
        mode = targetMode;
        directory = targetDirectory || "";
        wallpapers = [];
        wallpaperLoading = wallpaperMode;
        search.text = "";
        errorMessage = "";
        grid.currentIndex = results.length ? 0 : -1;
        grid.resetScroll();
        opened = true;
        if (wallpaperMode) {
            refresh.stop();
            loadWallpapers();
        } else if (utilityMode) {
            refresh.stop();
            utilities.open("");
        } else {
            loadApplications();
        }
        search.forceActiveFocus(Qt.ShortcutFocusReason);
    }

    function loadWallpapers() {
        if (!opened || !wallpaperMode || wallpaperListProcess.running)
            return;
        wallpaperListProcess.generation = generation;
        wallpaperListProcess.run([wallpaperHelper, "--list", directory]);
    }

    function fileUrl(path, revision) {
        return "file://" + path.split("/").map(part => encodeURIComponent(part)).join("/")
            + "?revision=" + encodeURIComponent(revision);
    }

    function loadApplications() {
        if (!visibilityDirty || visibilityProcess.running)
            return;
        visibilityDirty = false;
        visibilityProcess.running = true;
    }

    function previewKey(path, revision) {
        return JSON.stringify([mode, path, revision]);
    }

    function loadPreviews() {
        if (!opened || !wallpaperMode || grid.height <= 0)
            return;
        let end = grid.visibleEnd;
        let visiblePending = false;
        for (let index = grid.previewStart; index < grid.visibleEnd; index++) {
            const entry = results[index];
            const state = previewStates.get(entry.previewKey);
            if (!entry.preview && state !== null && !state) {
                visiblePending = true;
                break;
            }
        }
        if (!visiblePending)
            end = grid.previewEnd;
        for (let index = grid.previewStart; index < end; index++) {
            const entry = results[index];
            if (entry.preview || previewStates.has(entry.previewKey))
                continue;
            let worker = null;
            for (let slot = 0; slot < previewWorkers.count; slot++) {
                const candidate = previewWorkers.objectAt(slot);
                if (candidate && !candidate.key && !candidate.running) {
                    worker = candidate;
                    break;
                }
            }
            if (!worker)
                break;
            previewStates.set(entry.previewKey, "");
            worker.key = entry.previewKey;
            worker.revision = entry.revision;
            worker.generation = generation;
            worker.run([wallpaperHelper, "--preview", entry.path, directory]);
        }
    }

    function close() {
        if (opened)
            generation++;
        grid.stopSmoothScroll();
        opened = false;
    }

    function launch(index) {
        const app = results[index];
        if (!opened || !app || (wallpaperMode && wallpaperLoading))
            return;
        if (utilityMode) {
            utilities.activate(app);
            return;
        }
        const utilityTool = !app.action && ({ sunp: "night-light", vpnp: "vpn", bemoji: "emoji" })[app.id];
        if (mode === "tools" && utilityTool) {
            open(screen, utilityTool);
            return;
        }
        if (wallpaperMode) {
            if (wallpaperApply.running)
                return;
            wallpaperApply.run([wallpaperHelper, "--apply", app.path, directory]);
            close();
            return;
        }
        if (launchProcess.running)
            return;
        errorMessage = "";
        launchProcess.generation = generation;
        const wallpaperTool = !app.action && (app.id === "wpp" || app.id === "awpp");
        launchProcess.closeOnSuccess = !wallpaperTool;
        if (wallpaperTool)
            launchProcess.exec([app.id]);
        else if (mode === "tools" && !app.action && (app.id === "reboot" || app.id === "shutdown"))
            launchProcess.exec(["systemctl", app.id === "shutdown" ? "poweroff" : "reboot"]);
        else
            launchProcess.exec(["expressive-apps", mode, app.id + ".desktop", ...(app.action ? [app.action] : [])]);
    }

    onQueryChanged: {
        grid.currentIndex = results.length ? 0 : -1;
        grid.resetScroll();
    }
    onResultsChanged: {
        grid.currentIndex = results.length ? Math.max(0, Math.min(grid.currentIndex, results.length - 1)) : -1;
        Qt.callLater(loadPreviews);
    }
    onOpenedChanged: Qt.callLater(loadPreviews)
    Component.onCompleted: loadApplications()
    onBackingWindowVisibleChanged: if (backingWindowVisible)
        search.forceActiveFocus(Qt.ShortcutFocusReason)
    onScreenChanged: if (!screen)
        close()

    UtilityPicker {
        id: utilities
        host: launcher
        onResetSearch: {
            search.text = "";
            grid.currentIndex = 0;
            grid.resetScroll();
            search.forceActiveFocus(Qt.ShortcutFocusReason);
        }
    }

    Timer {
        id: refresh
        interval: 100
        onTriggered: launcher.loadApplications()
    }
    Connections {
        target: DesktopEntries
        function onApplicationsChanged() {
            launcher.visibilityDirty = true;
            refresh.restart();
        }
    }
    Process {
        id: visibilityProcess
        environment: Theme.externalProcessEnvironment
        command: ["expressive-apps"]
        stdout: StdioCollector { id: visibilityOutput }
        onExited: (exitCode, exitStatus) => {
            if (launcher.visibilityDirty)
                refresh.restart();
            try {
                if (exitCode !== 0 || exitStatus !== 0)
                    throw new Error("expressive-apps failed (exit code " + exitCode + ", status " + exitStatus + ")");
                const ids = JSON.parse(visibilityOutput.text);
                if (!ids || !["apps", "tools"].every(mode => Array.isArray(ids[mode]) && ids[mode].every(id => typeof id === "string")))
                    throw new Error("Invalid desktop-entry lists");
                launcher.visibleIds = { apps: new Set(ids.apps), tools: new Set(ids.tools) };
            } catch (error) {
                launcher.visibilityDirty = true;
                if (launcher.opened && !launcher.wallpaperMode && !launcher.utilityMode)
                    launcher.errorMessage = "Could not read installed applications.";
                console.warn(error);
            }
        }
    }
    component WallpaperProcess: Process {
        environment: Theme.externalProcessEnvironment
        property bool pending: false
        signal completed(int code, int status)

        function run(args) {
            pending = true;
            exec(args);
        }

        function finish(code, status) {
            if (!pending)
                return;
            pending = false;
            completed(code, status);
        }

        onExited: (code, status) => finish(code, status)
        onRunningChanged: if (!running)
            finish(-1, -1)
    }

    WallpaperProcess {
        id: wallpaperListProcess
        property int generation: -1
        stdout: StdioCollector { id: wallpaperListOutput }
        stderr: StdioCollector { id: wallpaperListErrors }
        onCompleted: (exitCode, exitStatus) => {
            if (!launcher.opened || generation !== launcher.generation) {
                Qt.callLater(launcher.loadWallpapers);
                return;
            }
            launcher.wallpaperLoading = false;
            if (exitCode !== 0 || exitStatus !== 0) {
                launcher.errorMessage = (exitCode < 0 ? "" : wallpaperListErrors.text.trim()) || "Could not read wallpapers.";
                return;
            }
            try {
                const entries = JSON.parse(wallpaperListOutput.text);
                if (!Array.isArray(entries) || !entries.every(entry => entry
                        && typeof entry.name === "string"
                        && typeof entry.path === "string" && entry.path.startsWith("/")
                        && typeof entry.preview === "string"
                        && (entry.preview.startsWith("/") || entry.preview === "")
                        && typeof entry.revision === "string"))
                    throw new Error("Invalid wallpaper list");
                launcher.wallpapers = entries.map(entry => ({
                    name: entry.name,
                    nameKey: entry.name.toLocaleLowerCase(),
                    keywords: "",
                    path: entry.path,
                    revision: entry.revision,
                    previewKey: launcher.previewKey(entry.path, entry.revision),
                    preview: entry.preview ? launcher.fileUrl(entry.preview, entry.revision)
                        : launcher.previewCache.get(launcher.previewKey(entry.path, entry.revision)) || ""
                }));
            } catch (error) {
                launcher.errorMessage = "Could not read wallpapers.";
                console.warn(error);
            }
        }
    }
    Instantiator {
        id: previewWorkers
        model: 4
        delegate: WallpaperProcess {
            property string key: ""
            property string revision: ""
            property int generation: -1
            stdout: StdioCollector { id: previewOutput }
            stderr: StdioCollector { id: previewErrors }
            onCompleted: (exitCode, exitStatus) => {
                if (launcher.opened && generation === launcher.generation) {
                    let preview = null;
                    if (exitCode === 0 && exitStatus === 0) {
                        try {
                            const result = JSON.parse(previewOutput.text);
                            if (!result || typeof result.preview !== "string" || !result.preview.startsWith("/") || result.revision !== revision)
                                throw new Error("Wallpaper preview does not match the listed revision");
                            preview = launcher.fileUrl(result.preview, revision);
                        } catch (error) {
                            console.warn(error);
                        }
                    } else {
                        console.warn((exitCode < 0 ? "" : previewErrors.text.trim()) || "Wallpaper preview unavailable: " + command[2]);
                    }
                    launcher.previewStates.set(key, preview);
                    launcher.previewCache.delete(key);
                    if (preview) {
                        launcher.previewCache.set(key, preview);
                        if (launcher.previewCache.size > 128)
                            launcher.previewCache.delete(launcher.previewCache.keys().next().value);
                    }
                    launcher.previewStatesChanged();
                }
                key = "";
                Qt.callLater(launcher.loadPreviews);
            }
        }
    }
    WallpaperProcess {
        id: wallpaperApply
        stderr: StdioCollector { id: applyErrors }
        onCompleted: (exitCode, exitStatus) => {
            if (exitCode === 0 && exitStatus === 0)
                return;
            const reason = (exitCode < 0 ? "" : applyErrors.text.trim()) || "The wallpaper could not be applied.";
            console.warn(reason);
            Quickshell.execDetached({
                command: ["notify-send", "--app-name=Wallpaper", "--urgency=critical", "--", "Wallpaper could not be applied", reason],
                environment: Theme.externalProcessEnvironment
            });
        }
    }
    Process {
        id: launchProcess
        environment: Theme.externalProcessEnvironment
        property int generation: -1
        property bool closeOnSuccess: true
        stderr: StdioCollector { id: launchErrors }
        onExited: (exitCode, exitStatus) => {
            if (!launcher.opened || generation !== launcher.generation)
                return;
            if (exitCode === 0 && exitStatus === 0) {
                if (closeOnSuccess)
                    launcher.close();
            } else {
                launcher.errorMessage = launchErrors.text.trim() || "The application could not be started.";
                console.warn(launcher.errorMessage);
            }
        }
    }

    visible: opened
    implicitWidth: Math.max(1, Math.min(wallpaperMode ? 1120 : 820, (screen ? screen.width : 1920) - 112))
    implicitHeight: Math.max(1, Math.min(wallpaperMode ? 780 : utilityMode ? 620 : 468, (screen ? screen.height : 1080) - 48))
    color: "transparent"
    exclusionMode: ExclusionMode.Ignore
    WlrLayershell.namespace: Theme.reducedMotion ? "expressive-panel-static" : "expressive-panel"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: opened ? WlrKeyboardFocus.OnDemand : WlrKeyboardFocus.None

    HyprlandFocusGrab {
        active: launcher.opened && launcher.backingWindowVisible
        windows: [launcher]
        onCleared: launcher.close()
    }

    Rectangle {
        id: iconMask
        width: 48
        height: 48
        radius: 24
        visible: false
        layer.enabled: true
    }

    Rectangle {
        anchors.fill: parent
        radius: Theme.radiusExtraLarge
        color: Theme.surfaceContainer
        clip: true
        Keys.onEscapePressed: launcher.close()

        ColumnLayout {
            anchors.fill: parent
            anchors.margins: 24
            spacing: 16

            ExpressiveButton {
                visible: launcher.mode === "vpn" && utilities.page !== ""
                text: "VPN"
                description: "Back to VPN"
                onClicked: utilities.open("")
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: 16

                TextField {
                    id: search
                    Layout.fillWidth: true
                    Layout.preferredHeight: launcher.wallpaperMode ? 48 : 56
                    leftPadding: launcher.wallpaperMode ? 18 : 24
                    rightPadding: clearSearch.visible ? (launcher.wallpaperMode ? 56 : 64) : leftPadding
                    placeholderText: launcher.utilityMode ? (launcher.mode === "emoji" ? "Search emoji to copy" : "Search " + utilities.title.toLocaleLowerCase()) : launcher.wallpaperMode ? "Search wallpapers" : launcher.mode === "tools" ? "Execute.." : "Launch.."
                    placeholderTextColor: Theme.textOnSurfaceVariant
                    color: Theme.textOnSurface
                    selectionColor: Theme.primary
                    selectedTextColor: Theme.textOnPrimary
                    font.family: Theme.fontFamily
                    font.pixelSize: launcher.wallpaperMode ? 16 : 18
                    selectByMouse: true
                    Accessible.name: placeholderText
                    background: Rectangle {
                        radius: height / 2
                        color: Theme.surfaceContainerHigh
                        border.width: search.activeFocus && [Qt.TabFocusReason, Qt.BacktabFocusReason, Qt.ShortcutFocusReason].includes(search.focusReason) ? 2 : 0
                        border.color: Theme.primary
                    }
                    onTextEdited: forceActiveFocus(Qt.OtherFocusReason)
                    onAccepted: launcher.launch(grid.currentIndex)
                    Keys.onDownPressed: {
                        if (grid.count)
                            grid.forceActiveFocus(Qt.TabFocusReason);
                    }
                    ExpressiveButton {
                        id: clearSearch
                        visible: search.text.length > 0
                        anchors.right: parent.right
                        anchors.rightMargin: launcher.wallpaperMode ? 0 : 4
                        anchors.verticalCenter: parent.verticalCenter
                        width: 48
                        height: 48
                        description: "Clear search"
                        onClicked: {
                            search.clear();
                            search.forceActiveFocus(Qt.TabFocusReason);
                        }
                        contentItem: Item {
                            BoxIcon {
                                anchors.centerIn: parent
                                name: "boxicons-x-filled"
                                tint: Theme.textOnSurfaceVariant
                            }
                        }
                    }
                }

                Text {
                    visible: launcher.wallpaperMode && !launcher.wallpaperLoading && !launcher.errorMessage
                    text: grid.count
                    color: Theme.textOnSurfaceVariant
                    font.family: Theme.fontFamily
                    font.pixelSize: 14
                    Accessible.role: Accessible.StaticText
                    Accessible.name: "Wallpaper results: " + text
                }
            }

            Text {
                Layout.fillWidth: true
                visible: text !== ""
                text: {
                    if (launcher.errorMessage)
                        return launcher.errorMessage;
                    if (launcher.utilityMode)
                        return utilities.busy ? "Working…" : utilities.status || launcher.results.length + " entries";
                    return launcher.wallpaperMode && wallpaperApply.running ? "Applying wallpaper…" : "";
                }
                color: launcher.errorMessage ? Theme.error : Theme.textOnSurfaceVariant
                font.family: Theme.fontFamily
                font.pixelSize: 14
                wrapMode: Text.Wrap
                textFormat: Text.PlainText
                Accessible.role: Accessible.StaticText
            }

            GridView {
                id: grid
                Layout.fillWidth: true
                Layout.fillHeight: true
                readonly property int columns: Math.max(1, Math.floor(width / (launcher.wallpaperMode ? 300 : launcher.utilityMode && launcher.mode !== "emoji" ? 220 : 116)))
                cellWidth: width / columns
                cellHeight: launcher.wallpaperMode ? (cellWidth - 8) * 9 / 16 + 8 : 116
                readonly property int previewStart: Math.max(0, Math.floor((contentY - originY) / cellHeight)) * columns
                readonly property int visibleEnd: Math.min(count, Math.max(0, Math.ceil((contentY - originY + height) / cellHeight)) * columns)
                readonly property int previewEnd: Math.min(count, visibleEnd + columns)
                property real scrollTargetY: 0
                function stopSmoothScroll() {
                    wheelScroll.stop();
                    scrollTargetY = contentY;
                }
                function resetScroll() {
                    wheelScroll.stop();
                    positionViewAtBeginning();
                    scrollTargetY = contentY;
                }
                onVisibleEndChanged: Qt.callLater(launcher.loadPreviews)
                onPreviewStartChanged: Qt.callLater(launcher.loadPreviews)
                onPreviewEndChanged: Qt.callLater(launcher.loadPreviews)
                onDraggingChanged: if (dragging)
                    stopSmoothScroll()
                onCurrentIndexChanged: if (wheelScroll.running && activeFocus)
                    stopSmoothScroll()
                onContentHeightChanged: {
                    const maxY = originY + Math.max(0, contentHeight - height);
                    if (scrollTargetY > maxY)
                        stopSmoothScroll();
                }
                model: launcher.results
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                keyNavigationEnabled: true
                activeFocusOnTab: true
                highlightMoveDuration: 0
                ScrollBar.vertical: ScrollBar {
                    onPressedChanged: if (pressed)
                        grid.stopSmoothScroll()
                }
                NumberAnimation {
                    id: wheelScroll
                    target: grid
                    property: "contentY"
                    duration: Theme.reducedMotion ? 0 : 180
                    easing.type: Easing.OutCubic
                }
                WheelHandler {
                    target: null
                    blocking: true
                    orientation: Qt.Vertical
                    onWheel: event => {
                        const minY = grid.originY;
                        const maxY = minY + Math.max(0, grid.contentHeight - grid.height);
                        if (maxY <= minY) {
                            event.accepted = false;
                            return;
                        }
                        const step = launcher.wallpaperMode ? Math.round(grid.cellHeight * 0.55) : 72;
                        const delta = event.angleDelta.y !== 0 ? (event.angleDelta.y / 120) * step : event.pixelDelta.y;
                        if (delta === 0) {
                            event.accepted = false;
                            return;
                        }
                        const baseY = wheelScroll.running ? grid.scrollTargetY : grid.contentY;
                        const nextY = Math.max(minY, Math.min(maxY, baseY - delta));
                        grid.scrollTargetY = nextY;
                        if (Theme.reducedMotion) {
                            wheelScroll.stop();
                            grid.contentY = nextY;
                        } else if (nextY === grid.contentY) {
                            wheelScroll.stop();
                        } else {
                            wheelScroll.stop();
                            wheelScroll.from = grid.contentY;
                            wheelScroll.to = nextY;
                            wheelScroll.start();
                        }
                        event.accepted = true;
                    }
                }
                Keys.priority: Keys.AfterItem
                Keys.forwardTo: [search]
                Keys.onReturnPressed: launcher.launch(currentIndex)
                Keys.onEnterPressed: launcher.launch(currentIndex)
                Keys.onEscapePressed: launcher.close()

                delegate: ExpressiveButton {
                    id: tile
                    required property var modelData
                    required property int index
                    readonly property var previewState: launcher.previewStates.get(modelData.previewKey)
                    readonly property string toolIcon: launcher.mode === "tools" && !modelData.action ? launcher.toolIcons.get(modelData.id) ?? "" : ""
                    width: grid.cellWidth - 8
                    height: grid.cellHeight - 8
                    checked: GridView.isCurrentItem
                    activeFocusOnTab: false
                    enabled: launcher.utilityMode ? !utilities.busy : !launcher.wallpaperMode || !wallpaperApply.running
                    description: (launcher.mode === "emoji" ? "Copy emoji " : launcher.wallpaperMode ? "Apply wallpaper " : "Open ") + modelData.name
                        + (launcher.wallpaperMode && (previewState === null || wallpaperFrame.item?.failed) ? ". Preview unavailable" : "")
                    onClicked: {
                        grid.currentIndex = index;
                        launcher.launch(index);
                    }
                    background: Rectangle {
                        visible: !launcher.wallpaperMode
                        radius: tile.down ? Theme.radiusSmall : tile.checked ? Theme.radiusLarge : Theme.radiusMedium
                        color: tile.checked ? Theme.secondaryContainer : tile.hovered ? Theme.surfaceContainerHighest : Theme.surfaceContainerHigh
                        border.width: tile.visualFocus || (grid.activeFocus && tile.checked) ? 2 : 0
                        border.color: Theme.primary
                        Behavior on radius { enabled: !Theme.reducedMotion; SpringAnimation { spring: 4; damping: 0.8; epsilon: 0.05 } }
                        Behavior on color { enabled: !Theme.morphing; ColorAnimation { duration: Theme.motionDuration } }
                    }
                    contentItem: Column {
                        spacing: 8
                        topPadding: launcher.wallpaperMode ? 0 : (height - artwork.height - spacing - caption.height) / 2
                        Item {
                            id: artwork
                            width: parent.width
                            height: launcher.wallpaperMode ? tile.height : 48
                            Loader {
                                id: wallpaperFrame
                                anchors.fill: parent
                                active: launcher.wallpaperMode
                                sourceComponent: ClippingRectangle {
                                    readonly property bool failed: wallpaperPreview.status === Image.Error
                                    radius: Theme.radiusMedium
                                    color: Theme.surfaceContainerHighest
                                    contentUnderBorder: true
                                    border.width: tile.checked ? (grid.activeFocus ? 3 : 2) : tile.hovered ? 1 : 0
                                    border.color: tile.checked ? Theme.primary : Theme.outline
                                    Image {
                                        id: wallpaperPreview
                                        anchors.fill: parent
                                        Binding {
                                            target: wallpaperPreview
                                            property: "source"
                                            value: launcher.wallpaperMode && tile.index >= grid.previewStart && tile.index < grid.visibleEnd
                                                && tile.previewState !== null ? tile.modelData.preview || tile.previewState || "" : ""
                                            when: launcher.opened
                                            restoreMode: Binding.RestoreNone
                                        }
                                        sourceSize: Qt.size(640, 360)
                                        fillMode: Image.PreserveAspectCrop
                                        asynchronous: true
                                        cache: true
                                        autoTransform: true
                                        onStatusChanged: {
                                            if (status === Image.Error && launcher.opened && launcher.wallpaperMode) {
                                                launcher.previewCache.delete(tile.modelData.previewKey);
                                                launcher.previewStates.set(tile.modelData.previewKey, null);
                                                launcher.previewStatesChanged();
                                            }
                                        }
                                    }
                                    Text {
                                        anchors.centerIn: parent
                                        visible: wallpaperPreview.status !== Image.Ready
                                        text: tile.previewState === null || wallpaperPreview.status === Image.Error ? "Preview unavailable" : "Loading preview…"
                                        color: Theme.textOnSurfaceVariant
                                        font.family: Theme.fontFamily
                                        font.pixelSize: 14
                                    }
                                }
                            }
                            Loader {
                                anchors.centerIn: parent
                                active: !launcher.wallpaperMode
                                sourceComponent: tile.modelData.glyph ? glyphArtwork
                                    : launcher.mode !== "tools" ? iconArtwork
                                    : tile.toolIcon ? builtInToolArtwork : themedToolArtwork
                            }
                            Component {
                                id: builtInToolArtwork
                                BoxIcon {
                                    width: Math.min(36, artwork.width, artwork.height)
                                    height: width
                                    name: tile.toolIcon
                                    tint: tile.checked ? Theme.textOnSecondaryContainer : Theme.primary
                                }
                            }
                            Component {
                                id: themedToolArtwork
                                Item {
                                    width: Math.min(32, artwork.width, artwork.height)
                                    height: width
                                    Image {
                                        id: toolImage
                                        anchors.fill: parent
                                        source: tile.modelData.icon ? Quickshell.iconPath(tile.modelData.icon, true) : ""
                                        sourceSize: Qt.size(Math.max(1, width), Math.max(1, height))
                                        fillMode: Image.PreserveAspectFit
                                        asynchronous: true
                                    }
                                    BoxIcon {
                                        anchors.centerIn: parent
                                        width: Math.min(28, parent.width)
                                        height: width
                                        visible: toolImage.status !== Image.Ready
                                        name: visible ? "boxicons-layers-filled" : ""
                                        tint: tile.checked ? Theme.textOnSecondaryContainer : Theme.primary
                                    }
                                }
                            }
                            Component {
                                id: iconArtwork
                                Item {
                                    width: 48
                                    height: 48
                                    Rectangle {
                                        anchors.fill: parent
                                        radius: 24
                                        color: Theme.surfaceContainerHighest
                                    }
                                    Item {
                                        anchors.fill: parent
                                        visible: appIcon.status === Image.Ready
                                        layer.enabled: true
                                        layer.effect: MultiEffect {
                                            colorization: 1
                                            colorizationColor: tile.checked ? Theme.textOnSecondaryContainer : Theme.primary
                                            maskEnabled: true
                                            maskSource: iconMask
                                            maskThresholdMin: 0.5
                                            maskSpreadAtMin: 1
                                        }
                                        Image {
                                            id: appIcon
                                            anchors.centerIn: parent
                                            width: 56
                                            height: 56
                                            source: tile.modelData.icon ? Quickshell.iconPath(tile.modelData.icon, true) : ""
                                            sourceSize: Qt.size(56, 56)
                                            fillMode: Image.PreserveAspectCrop
                                            asynchronous: true
                                        }
                                    }
                                    BoxIcon {
                                        anchors.centerIn: parent
                                        width: 40
                                        height: 40
                                        visible: appIcon.status !== Image.Ready
                                        name: "boxicons-layers-filled"
                                        tint: tile.checked ? Theme.textOnSecondaryContainer : Theme.primary
                                    }
                                }
                            }
                            Component {
                                id: glyphArtwork
                                Text {
                                    text: tile.modelData.glyph || ""
                                    font.pixelSize: 36
                                }
                            }
                        }
                        Text {
                            id: caption
                            visible: !launcher.wallpaperMode
                            width: parent.width
                            text: launcher.utilityMode ? tile.modelData.name : captionMetrics.shortened
                            color: tile.checked ? Theme.textOnSecondaryContainer : Theme.textOnSurface
                            font.family: Theme.fontFamily
                            font.styleName: tile.checked ? "Bold Rounded" : "Rounded"
                            font.pixelSize: 13
                            horizontalAlignment: Text.AlignHCenter
                            wrapMode: launcher.utilityMode ? Text.Wrap : Text.NoWrap
                            maximumLineCount: launcher.utilityMode ? 2 : 1
                            elide: launcher.utilityMode ? Text.ElideRight : Text.ElideNone
                            textFormat: Text.PlainText

                            TextMetrics {
                                id: captionMetrics
                                readonly property string sourceText: caption.visible && !launcher.utilityMode ? tile.modelData.name : ""
                                readonly property real availableWidth: caption.width
                                property string shortened: ""
                                font: caption.font
                                elide: Text.ElideRight

                                function updateCaption() {
                                    text = sourceText;
                                    if (advanceWidth <= availableWidth) {
                                        shortened = sourceText;
                                        return;
                                    }
                                    for (let budget = availableWidth; budget > 0;) {
                                        text = sourceText;
                                        elideWidth = budget;
                                        const candidate = elidedText;
                                        text = candidate === sourceText ? candidate : candidate.replace(/[.…]+([\u200e\u200f\u202a-\u202e\u2066-\u2069]*)$/, "..$1");
                                        const overflow = advanceWidth - availableWidth;
                                        if (overflow <= 0) {
                                            shortened = text;
                                            return;
                                        }
                                        budget -= Math.max(1, overflow);
                                    }
                                    shortened = "";
                                }

                                onSourceTextChanged: updateCaption()
                                onAvailableWidthChanged: updateCaption()
                                onFontChanged: updateCaption()
                            }
                        }
                    }
                }
                Text {
                    anchors.centerIn: parent
                    visible: grid.count === 0
                    text: launcher.utilityMode ? (launcher.errorMessage ? "Entries unavailable" : utilities.status.startsWith("Loading") ? utilities.status : launcher.query ? "No matching entries" : "No entries available") : launcher.wallpaperMode ? (launcher.wallpaperLoading ? "Loading wallpapers…" : launcher.errorMessage ? "Wallpapers could not be loaded" : launcher.query ? "No matching wallpapers" : "No wallpapers in this directory") : visibilityProcess.running ? "Loading…" : launcher.query ? "No matching entries" : "No entries available"
                    color: Theme.textOnSurfaceVariant
                    font.family: Theme.fontFamily
                    font.pixelSize: 18
                    width: parent.width
                    horizontalAlignment: Text.AlignHCenter
                    wrapMode: Text.Wrap
                }
            }

            RowLayout {
                visible: launcher.wallpaperMode
                Layout.fillWidth: true
                spacing: 16

                Text {
                    Layout.fillWidth: true
                    Layout.minimumWidth: 0
                    text: launcher.wallpaperMode ? launcher.results[grid.currentIndex]?.name ?? "" : ""
                    color: Theme.textOnSurface
                    font.family: Theme.fontFamily
                    font.pixelSize: 14
                    elide: Text.ElideLeft
                    textFormat: Text.PlainText
                }
                Text {
                    text: grid.count > 0 && !wallpaperApply.running ? "Enter Apply · Esc Close" : "Esc Close"
                    color: Theme.textOnSurfaceVariant
                    font.family: Theme.fontFamily
                    font.pixelSize: 14
                    Accessible.name: grid.count > 0 && !wallpaperApply.running ? "Press Enter to apply or Escape to close" : "Press Escape to close"
                }
            }
        }
    }
}
