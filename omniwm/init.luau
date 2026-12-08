--!strict
-- Reference: https://omniwm.app/config/init-luau/
-- Debug: log stream --predicate 'subsystem == "com.barut.OmniWM" AND category == "config"'

local wm = omniwm

local ZEN = "app.zen-browser.zen"
local GHOSTTY = "com.mitchellh.ghostty"

local WINDOW_READS: { ConfigRead } = { "windows", "details", "marks", "monitors", "frames" }

local function detached(command: string, ...: string): { string }
    return { "/bin/sh", "-c", command .. ' "$@" </dev/null >/dev/null 2>&1 &', "sh", ... }
end

local function rank(w: ConfigWindowRow): number
    return w.focusRank or math.huge
end

-- An app's windows, most recently used first: those in a scratchpad, or those not.
local function appWindows(ctx: ConfigLookups, bundleId: string, inScratchpad: boolean): { ConfigWindowRow }
    local rows = {}
    for _, w in ctx.windows or {} do
        if w.bundleId == bundleId and (w.scratchpad == true) == inScratchpad then
            table.insert(rows, w)
        end
    end
    table.sort(rows, function(a, b) return rank(a) < rank(b) end)
    return rows
end

---------------------------------------------------------------------------
-- Launch-or-focus: jump to an app's most recent window (switching workspace
-- if needed); again while it's focused cycles through the app's windows.
-- Windows parked in a scratchpad are skipped.
---------------------------------------------------------------------------
local function focusApp(chord: string, bundleId: string)
    wm.keymap.set(chord, function(ctx: ConfigContext)
        local rows = appWindows(ctx, bundleId, false)
        if #rows == 0 then
            wm.openApp(bundleId)
        elseif rows[1].id ~= ctx.windowId then
            wm.dispatch("window", "focus", rows[1].id)
        elseif #rows > 1 then
            wm.dispatch("window", "focus", rows[#rows].id)
        end
    end, { reads = { "windows", "details" } })
end

---------------------------------------------------------------------------
-- New window on the current workspace. Activating an app that already has
-- windows makes OmniWM follow focus to that window's workspace, so the new
-- window opens there; when it shows up, pull it (and focus) back.
---------------------------------------------------------------------------
local newWindowFor: { [string]: { workspace: string, at: number } } = {}

local function newWindowHere(chord: string, bundleId: string, argv: { string })
    wm.keymap.set(chord, function(ctx: ConfigContext)
        if ctx.workspace then
            newWindowFor[bundleId] = { workspace = ctx.workspace, at = os.time() }
        end
        wm.launch(argv)
    end)
end

wm.on("window.open", function(e: ConfigWindowEdge)
    local pending = e.bundleId and newWindowFor[e.bundleId]
    if not pending or not e.bundleId then return end
    newWindowFor[e.bundleId] = nil
    if os.time() - pending.at > 10 then return end
    if e.workspaceName ~= pending.workspace then
        wm.dispatch("window", "move-to-workspace", e.id, pending.workspace)
    end
    wm.dispatch("workspace", "focus-name", pending.workspace)
    wm.dispatch("window", "focus", e.id)
end, { filter = { bundleId = { ZEN, GHOSTTY } } })

---------------------------------------------------------------------------
-- Quick-check apps: the app's window lives in a numbered scratchpad and
-- toggles as a centered floating overlay on whatever workspace you're on.
-- Right Command + Return promotes it into the layout (its key then just
-- focuses it), and puts it back.
---------------------------------------------------------------------------

-- The overlay frame: a fixed share of the current display's tiling area, centered.
local function overlayFrame(ctx: ConfigLookups): ConfigFloatingFrame?
    for _, m in ctx.monitors or {} do
        local area = m.workingFrame or m.visibleFrame
        if m.current and area then
            local w, h = math.floor(area.width * 0.6), math.floor(area.height * 0.75)
            return {
                x = area.x + math.floor((area.width - w) / 2),
                y = area.y + math.floor((area.height - h) / 2),
                width = w,
                height = h,
            }
        end
    end
    return nil
end

-- Center floating window `id` on this display.
local function center(ctx: ConfigLookups, id: string)
    local frame = overlayFrame(ctx)
    if frame then
        wm.dispatch("window", "set-floating-frame", id, frame)
    end
end

-- Run `fn` when focus next lands on a window (it's dropped if that takes
-- over 2 seconds). OmniWM changes focus asynchronously, and some steps
-- below go wrong if they come before it has finished.
local onNextFocus: { run: (ctx: ConfigLookups) -> (), at: number }? = nil

local function afterFocusChange(fn: (ctx: ConfigLookups) -> ())
    onNextFocus = { run = fn, at = os.clock() }
end

wm.on("window.active", function(e: ConfigWindowEvent)
    local pending = onNextFocus
    onNextFocus = nil
    if pending and os.clock() - pending.at < 2 then
        pending.run(e)
    end
end, { reads = { "windows", "details", "monitors" } })

-- Hide every shown slot but `slot` (OmniWM's toggle can't switch from one
-- slot to another), then run `andThen`. `focused` and `workspace` are the
-- focused window and the current workspace. Hiding the overlay that has
-- focus makes OmniWM hand focus to another window, and a slot shown before
-- that lands is hidden again, so then `andThen` waits for it.
local function hideOtherSlots(ctx: ConfigLookups, slot: number, focused: string?, workspace: string?,
                              andThen: (ctx: ConfigLookups) -> ())
    local hidden: { [number]: boolean } = {}
    local hidesFocus = false
    for _, w in ctx.windows or {} do
        local other = w.scratchpadSlot
        if w.scratchpad and w.visible and other and other ~= slot then
            if not hidden[other] then
                hidden[other] = true
                wm.dispatch(wm.cmd.scratchpad("toggle", other))
            end
            hidesFocus = hidesFocus or w.id == focused
        end
    end
    -- Focus moves only if there's a window here to take it.
    local handoff = false
    if hidesFocus then
        for _, w in ctx.windows or {} do
            handoff = handoff or (not w.scratchpad and w.workspace == workspace)
        end
    end
    if handoff then
        afterFocusChange(andThen)
    else
        andThen(ctx)
    end
end

-- Show slot `slot`, which holds window `id`, centered on this display. Center
-- it first: OmniWM shows it where it was last placed, and moving it while it
-- is being shown can stop the slot from showing.
local function showSlot(ctx: ConfigContext, slot: number, id: string)
    hideOtherSlots(ctx, slot, ctx.windowId, ctx.workspace, function(now: ConfigLookups)
        center(now, id)
        wm.dispatch(wm.cmd.scratchpad("toggle", slot))
    end)
end

-- Show window `w`, not in slot `slot` yet, like the slot's overlay: floating,
-- centered and focused, on `workspace` if given. It joins the slot when you
-- hide it. (Putting it in the slot now would park it off-screen, and OmniWM
-- shows a parked window where it was parked from, and undoes a show that
-- comes before the park has finished, with no event to say when it has.)
local function showAsOverlay(ctx: ConfigLookups, slot: number, w: ConfigWindowRow,
                             focused: string?, workspace: string?)
    if workspace and w.workspace ~= workspace then
        wm.dispatch("window", "move-to-workspace", w.id, workspace)
    end
    -- Focus, float, center: in this order, or the frame doesn't stick.
    wm.dispatch("window", "focus", w.id)
    if not w.floating then
        -- A window taken out of a slot keeps a "tile" override, which one
        -- toggle only clears.
        if w.manualOverride == "force-tile" then
            wm.dispatch("window", "toggle-floating", w.id)
        end
        wm.dispatch("window", "toggle-floating", w.id)
    end
    center(ctx, w.id)
    -- Hide any other overlay once `w` has focus: hiding one in this callback
    -- undoes the frame, and then focus isn't handed off.
    local function hideOthers(now: ConfigLookups)
        hideOtherSlots(now, slot, w.id, workspace, function() end)
    end
    if w.id == focused then
        hideOthers(ctx)
    else
        afterFocusChange(hideOthers)
    end
end

-- Apps opened from their peek key, waiting for their first window.
local peekOpening: { [string]: number } = {}
local peekSlot: { [string]: number } = {}
local peekRule: { [string]: boolean } = {}

local function peek(chord: string, slot: number, bundleId: string, opts: { rule: boolean }?)
    peekSlot[bundleId] = slot
    -- New windows join the slot by themselves. Mail is left out: its compose
    -- windows would join too; its main window joins on first use instead.
    peekRule[bundleId] = not opts or opts.rule ~= false
    if peekRule[bundleId] then
        wm.rule { bundleId = bundleId, axSubrole = "AXStandardWindow", scratchpad = slot }
    end

    wm.keymap.set(chord, function(ctx: ConfigContext)
        local inSlot: ConfigWindowRow? = nil
        for _, w in appWindows(ctx, bundleId, true) do
            if w.scratchpadSlot == slot then
                inSlot = w
                break
            end
        end

        if inSlot then
            -- Hidden: show it. Shown: bring it forward, or hide it if it's in front.
            if not inSlot.visible then
                showSlot(ctx, slot, inSlot.id)
            elseif inSlot.id ~= ctx.windowId then
                wm.dispatch("window", "focus", inSlot.id)
            else
                wm.dispatch(wm.cmd.scratchpad("toggle", slot))
            end
            return
        end

        -- Promoted into the layout: focus it.
        for _, mark in ctx.marks or {} do
            if mark.name == "peek-" .. slot then
                wm.dispatch("mark", "focus", mark.name)
                return
            end
        end

        -- Not in the slot yet (Mail, or opened before this file loaded): show
        -- the app's most recent window as the overlay; once it's in front,
        -- hiding it puts it in the slot. No window: open the app.
        local w = appWindows(ctx, bundleId, false)[1]
        if not w then
            peekOpening[bundleId] = os.time()
            wm.openApp(bundleId)
        elseif w.id == ctx.windowId and w.floating and w.workspace == ctx.workspace then
            wm.dispatch("window", "assign-to-scratchpad", w.id, slot)
        else
            showAsOverlay(ctx, slot, w, ctx.windowId, ctx.workspace)
        end
    end, { reads = WINDOW_READS })
end

-- An app opened from its peek key. With a rule, the rule adds the window to
-- the slot just after this event and shows it there, since it arrives focused
-- (adding it here too would take it back out): center it now, so it shows
-- centered. Without one (Mail), show it as the overlay.
wm.on("window.open", function(e: ConfigWindowEdge)
    local bundleId = e.bundleId
    local since = bundleId and peekOpening[bundleId]
    if not since or not bundleId then return end
    peekOpening[bundleId] = nil
    if os.time() - since > 15 then return end
    for _, w in e.windows or {} do
        if w.id == e.id then
            if peekRule[bundleId] then
                center(e, e.id)
            else
                showAsOverlay(e, peekSlot[bundleId], w, nil, nil)
            end
        end
    end
end, { reads = WINDOW_READS })

peek("Right Command+M", 1, "com.apple.MobileSMS")
peek("Right Command+C", 2, "com.hnc.Discord")
peek("Right Command+D", 3, "com.culturedcode.ThingsMac")
peek("Right Command+E", 4, "com.apple.mail", { rule = false })
peek("Right Command+Shift+D", 5, "com.apple.iCal")

-- Promote the focused quick-check window into the layout, or put it back.
wm.keymap.set("Right Command+Return", function(ctx: ConfigContext)
    local id = ctx.windowId
    if not id then return end
    for _, w in ctx.windows or {} do
        if w.id == id and w.scratchpad and w.scratchpadSlot then
            -- The mark lets its peek key find it while tiled, and us send it back.
            wm.dispatch("mark", "set", "peek-" .. w.scratchpadSlot)
            wm.dispatch("window", "assign-to-scratchpad", id, w.scratchpadSlot) -- releases it
            wm.dispatch("window", "focus", id)
            return
        end
    end
    -- A promoted window: put it back in its slot (hidden; its key shows it).
    for _, mark in ctx.marks or {} do
        local slot = tonumber(string.match(mark.name, "^peek%-(%d+)$"))
        if mark.id == id and slot then
            wm.dispatch("mark", "remove", mark.name)
            wm.dispatch("window", "assign-to-scratchpad", id, slot)
            return
        end
    end
end, { reads = WINDOW_READS })

---------------------------------------------------------------------------
-- Apps
---------------------------------------------------------------------------
focusApp("Right Command+B", ZEN)
newWindowHere("Right Command+Shift+B", ZEN,
    detached('"/Applications/Zen Browser.app/Contents/MacOS/zen"', "--new-window"))
focusApp("Right Command+T", GHOSTTY)
newWindowHere("Right Command+Shift+T", GHOSTTY, { "/usr/bin/osascript",
    "-e", 'tell application "Ghostty"',
    "-e", "if it is not running then",
    "-e", "launch",
    "-e", "else",
    "-e", "new window",
    "-e", "end if",
    "-e", "end tell" })
focusApp("Right Command+K", "net.ankiweb.launcher")
focusApp("Right Command+Shift+M", "com.apple.Music")
focusApp("Right Command+L", "com.anthropic.claudefordesktop")

---------------------------------------------------------------------------
-- Claude Code agents as normal tiled Ghostty windows (see scripts/agent).
---------------------------------------------------------------------------
local AGENT = '"$HOME/.config/omniwm/scripts/agent"'
wm.keymap.set("Right Command+A", wm.act.launch(detached(AGENT)))
wm.keymap.set("Right Command+Shift+A", wm.act.launch(detached(AGENT, "new")))
wm.keymap.set("Right Command+S", wm.act.launch(detached(AGENT, "shot")))
wm.keymap.set("Right Command+Shift+S", wm.act.launch(detached(AGENT, "shot-new")))
