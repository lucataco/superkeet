# Actions Mode

Actions Mode turns a spoken command into tool actions instead of text. You speak
a task, Superkeet opens apps/URLs natively or plans broader tasks with an
on-device model and local MCP tools. Calls are approved by you or run
automatically according to your approval policy; destructive tools still
require approval.

Actions Mode is **off by default** and completely separate from dictation. A
normal recording still goes straight to the clipboard.

## Requirements

| Requirement | Why |
|---|---|
| macOS 26 | Provides the on-device Foundation Models framework |
| Apple Intelligence enabled | Supplies the on-device language model that plans tool calls |
| MCP servers for additional capabilities | Provide tools beyond the built-in app/URL opening tools |

Actions Mode is offered on its own onboarding step on macOS 26 and can be turned
on later from Settings > Actions. If Apple
Intelligence is turned off, that tab explains how to enable it; on macOS
versions that cannot run it, the tab is hidden and the rest of the app works
normally.

## Show Me

Focus the window you want help with. Use the Actions shortcut and say
**“Show me where to export”**, **“Where is the Share button?”** or
**“Point to Print.”** For a keyboard-only request, choose **Show Me…** in
the menu bar or expand the Actions pill and choose **Show Me…**. This ends
voice capture. Type a label such as **Export** or a location question and
press Return. Superkeet remembers the focused window before the text field
takes keyboard focus. The default **Find** mode only locates controls.
Choose **Action** to review a change or **Visible text** to scan one window.

- A blue outline follows the matching control. Orange means it is disabled.
  The outline lets clicks pass through to the app. Say **“the second one”**
  or choose a number in the Superkeet card to highlight a match. This only
  selects the control. Up to six matches are shown. For more, try a longer label.
- If a command is inside a closed menu and the app exposes it, Superkeet can
  outline the menu heading and show a path such as **File › Export…**.
  The menu stays closed.
- The highlight clears when you change apps or focused windows, start another
  command, dismiss the result or press Escape. One match stays visible for
  15 seconds. The choice card allows 30 seconds. Escape also stops listening.
- **Find** stays local. Superkeet uses macOS Accessibility to read
  control labels and positions. It does not capture screenshots, read field
  values, invoke the planner, run MCP tools or fall back to web search.
  Enable **System Settings → Privacy & Security → Accessibility → Superkeet**
  if prompted. Custom-drawn controls, very large trees and apps that omit
  accessible labels or geometry may have no usable match.
- Ask about one control at a time. A request starting with “Show me where”
  is handled as a single question, even when more commands follow it.
  “Show me Calendar” still opens an installed app after the transcript is final.

### Guide and correct

Once you have a highlight, speak another command or choose **Type a follow-up…**
in the card and press Return. This field accepts the follow-ups below and
numbered choices. For a new task, use the Actions shortcut or keep speaking
in a listening session.

- **“The other one”** or **Other match** switches between two results after
  you pick one. With more possibilities, “the other one” brings back the
  numbered choices. Changing the selection cancels a pending click approval.
- **“Click it”** or **Review click…** asks for one-time approval, even with
  **Just Do It** enabled. Disabled controls and closed menu hints are for
  guidance only. Before sending a single Accessibility press, Superkeet
  rechecks the app, focused window, original control, label, position,
  enabled state and intervening input. If the highlight expires or changes,
  ask again. Superkeet never clicks coordinates or retries the press. A
  successful press means the app accepted the request. Check the result in
  the app. The press audit entry omits the control label.
- **“Wait”** or **“hold on”** cancels pending work, clears the queue and
  forgets the previous target. A listening session stays open for your next
  direction. Nothing resumes automatically. **“Stop”** or **“stop all”**
  also ends listening. An action already sent to an app can still take effect.
- **“Actually use Safari”** cancels pending work and queued commands. If a
  single URL or web search you requested is awaiting approval, naming a
  recognized browser redirects it through the usual approval policy. The
  old approval no longer works. Otherwise Superkeet opens the named app.
  Use an installed name or known alias. Uncertain matches stop the correction.

These phrases work as standalone commands. For example, “type wait” still
types the word. When live transcripts are available, a current stop or wait
phrase can cancel work after 300 ms of silence, even during approval. Presses
and replacements wait for the final command.

### Native window actions

Focus the intended window, then say one of the following commands. To use
the keyboard, choose **Show Me… → Action**, type the command and choose
**Review…**. Each request uses macOS Accessibility and works without an MCP
server. Use one command at a time and name the control as it appears in the app.

| Request | What happens after approval |
|---|---|
| “Focus the Name field” | Moves keyboard focus to the named text field and checks that it received focus. |
| “Fill the Name field with Ada Lovelace” | Replaces the entire field with the reviewed text and checks the result. |
| “Click the Save button” | Sends one Accessibility press to the matching button. |
| “Open the File menu” | Presses the File heading in the menu bar. |
| “Choose Export from the File menu” | Presses the Export item directly under File. Use the menu heading and item name together. |
| “Scroll down” or “Scroll up” | Moves a writable vertical scrollbar by 15% of its range, then checks the position. |
| “Scroll to the top” or “Scroll to the bottom” | Goes to the corresponding end of the scroll area. |

If several controls match, pick a number before approving. A new selection
invalidates the previous approval. If the app, window, control or position
changes during review, ask again. Each action requires one-time review,
including under **Just Do It**. The app can accept a button or menu press
without completing the operation. Check the resulting dialog or document.
Superkeet never retries a write when the outcome is uncertain.

**Fill** accepts one line of up to 500 characters. Everything after “with”
is field content, including punctuation and words such as “then open”.
Use quotes around the value to separate it from sentence punctuation.
Superkeet reads the selected field locally to detect intervening changes
and check the result. It sends no Return key or submit command. The app may
react to a value change on its own. Secure fields are excluded. An unlabeled
text area can be addressed as “Document”. Review the highlight carefully
because filling a document replaces its contents.

These commands require exact accessible labels, enabled controls and
support for the requested Accessibility action. Nested menu items and
custom scroll views without a writable vertical scrollbar may be unavailable.
A failed lookup stops locally. It never triggers a coordinate click or a
web search. Other requests, such as browser-tab actions and compound tasks,
can still use the configured planner and tools.

### Find text on a custom canvas

Choose **Show Me… → Visible text**, enter the words to locate and select
**Scan window**. This is an explicit, one-time screen capture. macOS may
ask for Screen Recording access. Superkeet uses ScreenCaptureKit for the
focused window and Apple Vision for local text recognition. It requires
one matching window from the same app. It discards the image after the
lookup and sends no pixels or recognized text to a model or tool server.

These highlights mark text in a snapshot. They can become stale when a
canvas redraws. They cannot be pressed through Superkeet. Scan again after
a change. **Find** and **Action** never turn on image capture automatically.

### Check the result on a Mac

The [local window fixture](../Tests/Fixtures/window-actions.html) contains
sample data, a scrollable list, a canvas and live counters. Open it in a
browser tab. No server or network connection is needed. Use a disposable
TextEdit document for the document check.

| Check | Expected result |
|---|---|
| In a blank TextEdit window, focus the Document field and fill Document with Draft | The document contains only “Draft”. If the text area has a label, use that label. |
| In the fixture, focus the City field | The report shows `focus` as `city`. |
| Fill Name with Ada, choose the second match, then say “the other one” before approval | The first value changes to Ada after the new approval. The second stays unchanged. |
| Scroll to the bottom, choosing the Sample list if asked | The report shows `scrollPercent` near 100. |
| Click the Save button once | `saves` increases by one and `submits` stays zero. |
| Scan for “Aurora” in Visible text, then say “click it” | Only the drawn word is highlighted. No press is offered. |

The automated tests use simulated Accessibility elements. Run
`SUPERKEET_RENDER_HUD=1 swift test --filter 'WindowActionTests|ShowMeControllerTests.testRenderGuidance'`
to include the off-screen HUD and Vision checks. They do not capture the desktop.

## How it works

```text
Run an Action hotkey (default ⌥⇧Space)
    └── Speech → Parakeet (local, unchanged)
            └── AgentSessionController
                    ├── ActionSteering     → local corrections and interruptions
                    ├── ShowMeController   → read-only lookup and separately approved window actions
                    ├── NativeActionExecutor → simple app/URL opens via NSWorkspace
                    ├── Intent router      → reads loosely worded clauses (optional)
                    ├── MCPClientManager   → local MCP server processes (stdio)
                    ├── On-device model    → plans tool calls
                    ├── ActionApprovalController → confirmations required by policy
                    └── ActionAuditStore   → local, redacted log
```

1. Press the **Run an Action** shortcut (⌥⇧Space) once to start listening. The
   HUD pill reads **Go ahead, I’m listening.** Speak a command; when you pause
   for about a second it runs, and the microphone reopens for the next one. Press
   the shortcut again (or Escape) to stop listening; the microphone is off
   whenever the pill is gone. This is the **listening session** (Settings ▸
   Actions ▸ *Keep listening between commands*, on by default). With it off, the
   shortcut records one take: press to start, press again to run. **Hold to Run
   an Action** (⌃⇧Space) always records one take while held.
2. The HUD displays live words while you speak, and native clauses run as soon
   as the next clause begins (see “Native clauses while speaking”). After you
   pause or stop, Superkeet uses Parakeet's final transcript, applies your
   phrase replacements, drops filler (“Great. Okay, thanks.” runs nothing), and
   recognises what already ran. Simple app/URL/typing commands run directly;
   broader requests use the on-device planner.
3. Each tool call is classified as read-only, mutating, or destructive. The
   default policy runs read-only tools and built-in app/URL opens automatically;
   other state-changing calls ask in the floating HUD. Multi-step commands show
   a **plan card** when a predictable step needs approval (see “Approving a whole
   plan” below). The HUD then shows one line per action and, when a planned step
   answers in words, that answer.
4. Approved or auto-approved calls run through the native executor or MCP
   server. Planned tool results are truncated and fed back to the model until
   the task is done.
5. Press plain **Escape** once to stop an action and clear its waiting commands.
   During Actions Mode, the event also reaches the focused app, so its normal
   Escape behavior still applies. Modifier combinations and autorepeat do not
   cancel a later action. Escape remains a consumed shortcut when only a speech
   recording is active.

### Built-in app and URL opening

These literal commands use native macOS APIs without a shell server, MCP
connection, or planner call:

- `open discord`
- `let's open Helium browser` (lead-ins such as “let's”, “please”, “can you”,
  “I want to” are ignored; “pull up”, “fire up” and “start” also open)
- `switch to Notes` (opening a running app brings it forward and restores
  minimized windows)
- `open Helium and go to youtube.com`
- `go to youtube.com in Helium`
- `open youtube.com` (uses the default browser)
- `search for Morgan Freeman` / `google Morgan Freeman` / `look up …` (opens a
  web search in the default browser, the browser you name with a trailing “in
  Chrome”, or the browser an earlier step opened)

Superkeet resolves registered bundle identifiers for known names/aliases, then
matches installed app names case-insensitively in `/Applications`,
`~/Applications`, and `/System/Applications` (including Utilities). Trailing
“app”/“browser” and punctuation are ignored for app-name matching; aliases such
as “Chrome” resolve to Google Chrome, and everyday names (“the camera” for Photo
Booth, “email” for Mail, “settings” for System Settings, “calc”) are aliases too.

Lookups go through the memoized inventory scan; a fresh directory scan per open
used to cost 0.8 s, most visibly on every miss. A name of more than six words is
refused before the disk is touched, since it is the rest of the sentence, not an
app. When nothing matches exactly, the command that runs after the transcript
accepts a sound-alike within three edits and the same Soundex key (“the crown”
opens Google Chrome, “nodes” opens Notes); partial names (“Heli”) do not
qualify, and nothing launched while the user is still speaking ever rides on a
guess. Spoken addresses are joined before URL detection: “X dot com” is `x.com`
and “youtube dot com slash trending” is `youtube.com/trending`, but only real
endings join, so “polka dot dress” stays words.

The built-in `open_app {name}` and `open_url {url, browser?}` tools **run without
an approval prompt under the default “Only Ask Before Changes” policy**. “Ask
Before Every Tool” still asks for these calls. Their risk remains “changes
state”, and automatically approved opens are logged as
`succeeded (auto-approved)`. They share MCP calls' approval routing, timeout, step budget,
and audit log; this exemption applies only to these two built-in tools.

Compound requests such as `open Helium and summarize the page` run the open natively
and use the planner for the remaining task, with the compact built-in tools
available first. `open Chrome and search for Morgan Freeman` needs no planner at
all: both steps are native. Open targets are resolved, including sound-alikes,
before launching. Without a current app, an unknown name stops the command
locally. Say “search for” to search the web or name a website explicitly.
For example,
`open the Hacker News website` is one native URL open. If a current or carried
app exists, an unresolved target such as `open Saved Messages` goes straight to
the planner with that app as context. An explicit `website`, `site`, or `page`
suffix still selects the web. Leading `new`, `my`, and `that` are ignored when
resolving app names, and `open up Helium and go to youtube.com` uses the same
native route as `open Helium and go to youtube.com`.
Denial, cancellation, timeout, and launch failure
stop the command rather than retrying an open operation.

`open_app` waits up to four seconds for the app to finish launching and show an
ordinary window, then reports `Opened Notes (pid 1234, com.apple.Notes). Its
window is on screen.` (or `No window has appeared yet.`). An app that is already
running is unhidden, its minimized windows are restored through Accessibility,
and it is activated, so “open Chrome” always ends with Chrome in front. Apps
launched early while you were speaking are not waited on; a later step that acts
inside the app waits for its window first, while a URL or search step does not. The pid and bundle
identifier let later steps target the app without a discovery round-trip, and
the planner learns whether there is anything to observe yet. Apps that
legitimately open without a window are reported, not failed.

Every request can run with the built-in tools when no MCP server is enabled or
no MCP tools are available: “I need the calculator” is planned with `open_app`
on offer instead of stopping at a setup error. When the planner answers such a
request in words without using a tool, the result shows its answer followed by a
hint about native window actions and MCP servers. It lists no action because
none ran. Only a request scoped to the
active browser tab still stops with **“No MCP servers are enabled”**, since it
cannot start without its server.

### Built-in keyboard shortcuts

The third built-in tool, `press_shortcut {app, keys}`, presses a key chord such
as `["cmd", "n"]` in a running app: Superkeet activates the app, waits until
macOS reports it frontmost (up to 1.5 s), and only then posts the key events —
the same path automatic paste uses for ⌘V. Nothing is sent if the app is not
running or does not come to the front, and the key table is fixed (letters,
digits, return, tab, space, delete, escape, arrows, F-keys, with cmd/shift/
option/control). ⌘N and ⌘T only create something new, so like app/URL opens
they run without asking under the default policy. Every other chord requires
approval under the default policy, with an intent such as `Press ⌘S in Notes`.
Return shortcuts require confirmation even under Just Do It, except for the
Photo Booth shutter recipe.

Before sending ⌘N, Superkeet subscribes to Accessibility notifications for
the target app. It checks immediately after the shortcut and again on a
notification. A timer covers apps that omit notifications. A new window or
a change of editor or caret in the same window must appear within one second
before another edit can run. A notification alone cannot authorize typing.
Superkeet also listens for app activation when bringing an app forward.

Common verbs never reach the model. `NativeAppRecipe` maps them straight to
the standard shortcut for the app the step refers to:

| Spoken step | Shortcut |
|---|---|
| create / make / start / compose / write / add / open a new ‹thing› | ⌘N (⌘T for a new tab) |
| save (it / the document) | ⌘S |
| close (it / the window / the tab) | ⌘W |
| undo / redo | ⌘Z / ⇧⌘Z |
| select all | ⌘A |
| quit (‹app›) | ⌘Q |

A trailing “in ‹app›” names the target; otherwise the step goes to the app the
command most recently opened. A named app must be installed and running, and a
step with no target app is left to the planner. The planner can also call
`press_shortcut` itself for phrasings the table does not know; in a live check
with Notes already open, the on-device model answered “create a new note” with
exactly one ⌘N in Notes.

### Built-in typing

The fourth built-in tool, `type_text {app, text}`, types dictated words into a
running app at its insertion point with synthetic Unicode key events (the same
path automatic paste uses). Superkeet checks the frontmost process, focused
window, editable control and user input between chunks of up to 20 UTF-16
units. It sends newlines as text in multiline fields. It checks the selection
after each chunk without reading the document. If focus changes, the user
takes over or the caret fails to advance as expected, typing stops. Some text
may already have landed. Check the field before continuing. Under the default
policy this runs without asking when the
user just dictated the words and named the app. `NativeTypeRecipe` maps the
common phrasings straight to it, so “make the title say hello” never reaches
the model:

| Spoken step | Typed |
|---|---|
| type / write / enter / put / insert ‹text› | ‹text› |
| make the title (heading, note, it) say ‹text› | ‹text› |
| set the title (heading, name) to ‹text› | ‹text› |
| name it / title it / call it ‹text› | ‹text› |

Surrounding quotes and a sentence-final period are removed; other punctuation
is kept. A trailing “in Notes” names the target app; when the trailing name is
not a running app (“into Body”, “in Paris”) it is part of the text and the
current app takes the full phrase. With nothing opened by the command yet, the
frontmost app is the target. “write a new note” is ⌘N, never typed text.

## Multi-step commands

`CommandDecomposer` splits a command at `and then`, `then`, semicolons and
newlines, and at `and`, a comma, or a sentence end (`.`, `?`, `!` followed by a
space) **when a new instruction follows** (a known verb such as open, search,
click, type, create, save, or a web address) **or when only filler follows**.
Parakeet punctuates, so “Open Discord. Open Notes.” is two steps, while
`search for Dr. Smith`, `youtube.com` and `3.5` stay whole. `search for Morgan
Freeman and Tom Hanks` and `type milk, eggs and bread into Body` therefore stay
one step, quoted text is never split, and each part is classified on its own.

Three kinds of clause carry no instruction and are dropped rather than sent to
the planner (`CommandLeadIn`): acknowledgements (“Great. Great. Okay, let's move
on.”, “Cool. Awesome. Thank you.”), bare connectors (“and once you're there”),
and short context phrases that open with a preposition and contain no
instruction verb (“inside this new note”, “in the Notes app”). An utterance made
only of such words is ignored entirely with the outcome **Nothing to do**.
Trailing politeness (“for me”, “please”, “thanks”, “ah”) is stripped from app
names and search queries but never from text to be typed, and connectors
(“and”, “also”, “then”, “next”, “once you're there”) count as lead-ins, so “And
once you're there, can you create a new note?” is exactly “create a new note”.
“Google search X”, “search up X” and “search Google for X” are searches for X.
Active-tab requests are never split. A single-step command behaves exactly as before.

Each step is then carried out in order, trying the cheapest route first:

1. **Already done.** If an app launched while the user was speaking
   (Early actions) and the step just names that app, it is skipped.
2. **Native open.** `open ‹app›` / `go to ‹url›` run through the built-in tools.
   A URL step with no browser uses the browser an earlier step opened.
3. **Shortcut recipe.** See the table above.
4. **Intent router.** The router chosen in Settings ▸ Actions reads ambiguous
   requests that might match a built-in action. Standalone native window
   commands are handled before this step. Other clicks, scrolling, screen
   inspection, active-tab commands, playback and direct factual questions
   skip this model call and go to the planner. Standalone follow-ups and
   interruptions are handled locally before routing.
5. **Planner.** Everything else goes to the on-device model in a **fresh
   session per step**, with `ActionPlanContext` appended to its instructions:
   the full command, which step this is, what earlier steps did, and which apps
   are already open (“Notes is already open (pid 1234; its window is on screen).
   Do not open it again; act inside it.”). Per-step sessions keep each prompt
   small, and the model's `open_app` call for an app that is already open is
   satisfied from the run instead of relaunching.

The recognised single open `open ‹browser› and go to ‹url›` still runs as one
native step before any decomposition, so the browser and URL are never split.
A step that fails (denial, timeout, launch error) stops the command; earlier
effects stand and the HUD keeps a line for each action that ran, with the failed
one in orange beside its reason.

### Loosely worded commands

The native routes match phrasings. “Open Notes” is one; “I need the calculator”,
“jump back over to TextEdit” and “start a fresh document” are not, and used to
reach the planner, which took 1.5 to 3 s and picked a wrong tool for two of six
such commands in a live check. **Settings ▸ Actions ▸ Understand loosely worded
commands** puts a router in front of the planner:

| Choice | What reads the clause | Measured on an M2 Pro |
|---|---|---|
| **On-Device Model** (default) | Apple Intelligence, one constrained generation, no tool loop | about 0.9 s a clause |
| **Local Decision Model (Ollama)** | A decision model such as `clef-flash` served by Ollama on `127.0.0.1` (`POST /v1/systemone`) | about 1.0 s, up to 2.4 s when it also finds the argument; the model takes 12 GB or more of memory |
| **Off** | Nothing; the planner takes the clause | |

A router only says what kind of request a clause is (`RoutedIntent.Kind`: open
an app, open a website, search, new item, new tab, type text, save, close, undo,
redo, select all, quit, something else, or nothing) and which words it is about.
`RoutedIntentResolver` turns that into a built-in action and decides whether to
trust it:

- **Typed text, a search and a site must be words the speaker said**, in order.
  The router preserves the speaker’s spelling. A model-selected web destination
  follows the planner’s approval rules. A model
  that offers to type “New Document” for “start a fresh document” is ignored.
- **The words the request is about never start where the request starts.** A
  small model sometimes returns the whole sentence; “Summarize this page” is not
  a web search for itself.
- **An app name need not be spoken** (“check my email” is Mail), because opening
  an installed app already runs without asking. It must be installed.
- A shortcut kind goes to the current app and keeps its usual approval: ⌘N and
  ⌘T run, ⌘S, ⌘W, ⌘Z, ⌘A and ⌘Q ask under the default policy.
- A clause read as nothing is dropped (**Nothing to do.**). Anything unresolved
  goes to the planner as before.

With Early actions and the on-device router enabled, Superkeet can begin
classifying an unresolved single clause during a pause of at least 300 ms
once recognition has caught up. Classification alone can never dispatch a
tool. A transcript revision cancels the prediction. The final command checks
the clause, router, foreground process, app name and user input before reusing
the reading. Ollama only receives final clauses. The recording endpoint and
the rules for early edits stay the same.

“Put hello world in there” uses the current field. To include “in there” as
part of the text, quote the whole phrase. “Title this one grocery list” types
“grocery list”. “Get out of Notes” uses the usual quit approval policy when
the name matches a running app exactly.

The 71-command fixture in `Tests/Fixtures/paraphrases/commands.json` covers 23
documented and 48 conversational requests. A local run scored 56/71 with
native routing alone and 71/71 with the on-device router, which was asked
17 times. These are regression cases, including phrases used to refine the
routes. A correct handoff to the planner counts as a routing success.
The test never acts on the desktop. Reproduce it with
`SUPERKEET_FM_LIVE_TESTS=1 swift test --filter testOnDeviceRouterOnParaphrases`.
Reports land in `.build/paraphrase-coverage/`.

### Approving a whole plan

Choose an approval policy in **Settings ▸ Actions ▸ Safety ▸ Approval**:

- **Only Ask Before Changes** (default) runs read-only tools, the built-in
  `open_app` tool, explicit URLs, dictated typing and ⌘N / ⌘T automatically. Other
  mutating and destructive tools require approval.
- **Ask Before Every Tool** requires approval for every tool call, including
  read-only tools and the built-in opening tools.
- **Just Do It (YOLO)** runs routine changes automatically. Destructive tools,
  unidentified clicks, sensitive controls and Return outside the Photo Booth
  recipe require review.

The picker sits directly under the Actions Mode toggle in Settings ▸ Actions and
on the Actions step of onboarding. The menu-bar **Auto-Approve Actions** item
turns “Just Do It” on. Turning it off restores whichever asking policy was active
before (“Only Ask Before Changes” or “Ask Before Every Tool”), falling back to
“Only Ask Before Changes” when the policy was chosen in Settings. State-changing
calls that skip approval are logged as `succeeded (auto-approved)`; read-only calls that
skip approval retain the plain `succeeded` outcome.

Before a multi-step command runs, Superkeet simulates it — the same
routing that will execute it, with opens assumed to succeed so later steps know
which app they act in — and shows one **plan card** if a predictable native step
requires approval. Under the default policy, “open Notes and create a new note”
runs without a card (⌘N is exempt, like the open); “open Notes and save it” asks
because of ⌘S:

```text
Approve this plan?          “open the notes app and save it”
  1. Already open: Notes (opened while you were speaking)
  2. Press ⌘S in Notes                                   Changes state
                              [Deny]      [Step by Step]  [Approve All]
```

- **Approve All** (Return) grants exactly the shown native steps — tool plus
  arguments — for this command. Different calls that come up later follow the
  selected policy. Steps marked *Planned* use the on-device model; their tool
  calls were not shown, so each goes through the policy individually.
- **Step by Step** runs the plan using the selected approval policy for each
  call instead of pre-approving the native steps. Read-only calls and exempt
  opens still run automatically under the default policy.
- **Deny** (Escape) stops the command: “The plan was not approved, so no further
  steps ran.” An app that opened while you were speaking stays open.

An open-only plan skips the card under the default policy. A predictable
step that requires approval under the chosen policy triggers a plan card.
A plan made only of model-driven steps
runs straight away, since the card could not pre-approve anything; its later
tool calls still follow the policy. Single-step commands never show a plan
card. Plan decisions are written to the action log as
`plan approved`, `plan step by step`, or `plan denied` with the step summaries.

### Approve similar

**Approve Similar** is limited to scrolling on the same target for the
current command. Approving a click, shortcut or text edit grants no access
to other controls or arguments. A destructive hint takes precedence over a
read-only hint, including for clicks. Named destructive, payment, sending
and permission tools also require review under **Just Do It**. The approval card
shows the control label when available. Unidentified clicks and clicks with
sensitive labels such as “Delete” require review even under automatic approval.
Labels and tool names are heuristics and cannot predict every side effect.

### Chaining commands

Inside a listening session no key is needed: each pause hands the utterance to
the runner and the microphone reopens as soon as the engine is idle again, so
the next command can be spoken while the previous one still runs. New tasks
queue in arrival order. Corrections and interruptions take priority over
the queue (see [Guide and correct](#guide-and-correct)). `ListeningSessionController`
owns the session, and `TakeEndpoint` decides when a pause ends a take. The engine
sends a `tick` event about every 0.5 s of audio, carrying `trailing_silence_ms`,
the silence its voice-activity detector measured at the end of the audio so far.
From parakeet-cli 0.1.13 it also sends one as soon as a pause is 128 ms old and
then every 64 ms of that pause, so a threshold is noticed within 64 ms of being
crossed instead of up to 0.5 s later.
Once the take has words, the first tick that reports at least
`ListeningSessionPolicy.endpointSilence` (0.9 s) ends it. The pauses between the
sentences of one command (742 ms in a recorded three-step command) stay inside
one take, and only ticks for the take being recorded count.

A take that gets no tick, from an engine that predates them, keeps the older
rule. It ends when the ending of the interim text has not changed for
`ListeningSessionPolicy.fallbackEndpointTimeout` (1 s of wall time). The engine
emits a partial every 0.5 s of speech, and on a long take it keeps re-decoding
words already heard, so only an ending of the transcript not yet seen in the take
counts as new speech. Recognition lags the audio, so this rule can split one
command at a natural pause. A take that is receiving ticks never uses the timer.
If its ticks stop for `ListeningSessionPolicy.tickStallTimeout` (1.5 s, three
missed ticks), as when the engine's silence detector fails mid-take, the take
returns to this timer for the rest of the take.

The engine returning to idle reopens the microphone. The `stop` that ends each
utterance asks the engine to keep the microphone warm (`"keep_warm": true`, parakeet-cli 0.1.10+), so
words spoken while the take finishes become the start of the next one instead
of being lost; closing the session releases the microphone; two failed takes in a row, the engine stopping,
Escape, or the shortcut end the session. One start sound plays when the session
opens and one stop sound when it closes; nothing plays per utterance, and the
recording overlay stays hidden because the HUD pill is the indicator.

The app a command ended up acting in carries over to the next utterance of the
same session (`AgentSessionController.carriedApp`), so “type hello” spoken on
its own after “open Notes” types into Notes natively, and a clause that names no
app starts from it while the user is still speaking. A named app in the next
utterance replaces it, an app that has since quit is ignored, and the carried
app is forgotten when the session ends.

With the session setting off, press **⌥⇧Space** while a command is planning,
running, or waiting for approval to record the next command; press it again to
finish that recording. Completed
commands queue in arrival order, with up to **three waiting commands** in
addition to the active one. If the queue is full, the newest command is dropped
and the activity log notes which command was skipped.

The next command starts immediately when the current one finishes or fails.
Each command has a separate approval scope, cache, step budget and
deadline. A command that has already started executing while you speak
keeps the same budget and deadline at handoff. Idle listening has no deadline.

**Stop All**, **Escape** and disabling Actions end listening, discard the
pending command recording, dismiss approvals, cancel active work and clear
the queue and carried target. An action already sent to an app can still
take effect. The listening shortcut can still finish a pending utterance.

### The checklist

The HUD lists **one line per action you asked for**, in the order you said them,
and nothing else. A line is plain language. It never shows a process id, a
bundle identifier, a step number, a tool name, or an error code.

| Mark | Meaning |
|---|---|
| Spinner | Running |
| Grey ✓ | Done |
| Orange ! with a one-line reason under the title | Failed. The reason is the first sentence of the failure message |
| Orange hand with “Not approved” | You declined it |

Colour is reserved for the last two. The header follows the same rule: the
accent waveform while listening, a spinner while working, a grey ✓ when done,
and the orange triangle when the command failed (**One step didn’t work** when a
step broke, **Couldn’t finish** otherwise).

How the lines are made:

- **Work that ran while you were speaking** is listed once, when it finishes:
  **Opened TextEdit**, then **New document** for the ⌘N pressed at “create a new
  document”. When the final transcript arrives, the clause that names the same
  action adds no second line, whether it matches the early launch or an early
  step. An early failure stops dependent work and appears as a failure.
- **Steps Superkeet carries out itself** read in the past tense once they worked
  (**Opened TextEdit**, **New document**, **Save in Notes**, **Typed “hello”**,
  **Searched for “cats” in Safari**). The launched app's real name replaces the
  spoken one. While running, or if the step fails, the line reads as the command
  (**Open Helium**, **Type “hello”**).
- **Planned steps** get one line per clause, titled with the clause in sentence
  case after lead-ins are dropped (“can you create a new document” becomes
  **Create a new document**), with a spinner while the on-device model works. The
  model's tool calls are not listed. A reply without any tool results is shown
  without a completion check. Further changes wait for a new command.
  A failed read can recover with a successful read. A failed change stops the
  command. A denied tool gives **Not approved**.
- Long runs fold older lines into “… n earlier”.

The result card shows the lines and nothing more when they already say what
happened. It adds text above them in two cases: the planner's own answer to a
planned step (“I couldn't find any active title that says hello.”), and a
failure no line explains, such as **No MCP servers are enabled** with its
Settings hint. A raw tool message like `Opened TextEdit (pid 4039, …)` is never
shown. The action log keeps command and clause identifiers and outcomes.

In code, `ActionChecklist` records `ActionLine` values as the command runs
(`AgentSessionController` begins a line for each clause that does work and
completes it), and `ActionHUDBody` draws them from plain values so the card can
be rendered without any singleton. Running
`SUPERKEET_RENDER_HUD=1 swift test --filter ActionHUDRenderTests` writes the
listening, finished, and failed cards to `.build/hud-renders/`.

The HUD is a non-activating panel: it only takes keyboard focus while a plan
card or approval is showing (so Return and Escape work), and hands focus back
to the app you were working in as soon as you answer.

If a planned step's transcript overflows the model's context **after** tools
have run, the step is not lost: `ActionProgressSummary` condenses the calls
made so far (tool, clipped arguments, clipped result, outcome) and the planner
continues once in a fresh session that is told not to repeat them. Overflow
before any tool ran still retries with a smaller tool set, as before.

### The compact pill

By default the Actions HUD is a single dark pill centred under the camera notch
(under the menu bar on displays without one). The left glyph moves while you
speak; the line shows “Go ahead, I’m listening…” when idle and the latest words
as you speak, pinned to the end of the sentence with older words fading off the
left edge. When an action completes the pill shows a check and its name
(“Opened TextEdit”) for about 1.2 s; while a step runs it shows a spinner and
the step. A failure during a listening session shows one orange line with the
reason and clears itself after about 4 s, or as soon as you start speaking
again. When the planner answers in words, the pill shows the first sentence for
about 5 s, without a check. Approval requests and plan cards always open the
full card, which takes keyboard focus, and the pill returns once you answer.
Click the pill or “…” to open the card with the transcript and checklist, and
the ⌃ button to go back. The stop square stops the command, listening and queued work. Turn off **Settings ▸ Actions ▸ Compact pill
under the notch** to always use the card. Render the pill states with
`SUPERKEET_RENDER_HUD=1 swift test --filter ActionPillRenderTests` (writes
`.build/hud-renders/pill-*.png`). The rest of this section describes the card.

### Live transcript in the HUD

During a listening session one pill stays up from the first press to the last:
**Listening** with **Go ahead, I’m listening.** while idle, the live words while
you speak, the early launch and any clause that ran early beneath them as the
same lines the result card uses (**Opened Notes**, **New note**), the working and result
cards while a command runs, and back to the prompt. Its subtitle shows the
shortcut that stops the session and how many commands have run. A **Stop**
button does the same as Escape.

The **Listening…** card shows the words as they are recognised, up to three
lines, with a blinking **▍** cursor while recording. It starts with
**Say a command…** until the first words arrive. After you stop recording, the title
becomes **Transcribing…** and the last live text stays visible until the final
transcript arrives. An early app launch appears as a one-line **Open Notes**
with a spinner, then **Opened Notes** with a grey ✓, beneath the words.

If an approval, plan, working, or outcome card is already showing, a compact
**Listening: …** footer displays the next command being heard. Live text works
with Early actions turned off, using either Parakeet's interim text or the
Apple speech fallback. When no action is running, the menu bar also shows
**Listening…** with a blue waveform icon.

Listening does not take keyboard focus and never auto-hides. A completed
command's result normally hides after eight seconds; this drops to two seconds
while another command is listening or queued. If listening is active, only the
completed-result card is dismissed, revealing the live transcript underneath.
Partial-text updates do not restart that timer. Failure cards stay until
dismissed or replaced by the next command.

### Compact observations

Structured screen results are encoded and processed off the main thread.
One decoded snapshot supplies both the control handles and the ranked text.
A newer observation from the same server, a change of focus, user input or
a mutation invalidates an outstanding snapshot.

To time binding and projection, run
`SUPERKEET_ACTION_BENCHMARKS=1 swift test -c release --filter testObservationLatency`.
The test reports median and p90 across 25 samples per size after three warmups.
It repeats rows of a recorded Notes fixture to exercise larger trees. Capture,
transport, speech recognition and the visible effect are outside this test.
The live parity procedure is in [the measurement plan](plans/actions-live-parity.md).

Computer-use observations are far too large for the model: a real
`get_window_state` for Notes is 185 KB of JSON (363 elements, ~100 menu items,
the whole note body). Truncating that to 800 characters used to discard every
useful control. Instead, `ObservationProjection` renders the structured result
as ranked lines such as `[184] Button “New Note”` and `[290] MenuItem File ▸
“New Note”`: labeled, actionable elements only, ordered by how many of the
step's words they match, menu items shown only when they match, internal
identifiers dropped, and text bodies reported as `(7897 characters)` rather
than quoted. `list_windows` and `list_apps` are condensed the same way.
Superkeet also asks these observations for the element tree only
(`include_screenshot: false`) unless the model explicitly asked for a
screenshot, since it cannot see images.

Command Mode uses **vocabulary corrections and phrase replacements only**, so a rule such as
`categolabs → catacolabs` can correct a spoken domain. Its app-scoped rules use the
app active when recording started. Filler removal and dictation's spoken-editing
commands do not alter command arguments. An incomplete/partial command shows a
retry error and never enters the clipboard/paste path.

### Live command recognition

Historically Parakeet returned text only after a recording stopped, so nothing
could react while you were still speaking. The live HUD and Early actions
use interim text, which Superkeet takes from one of two recognisers behind the
`PartialTranscriptSource` seam, chosen per recording by `PreferredPartialSource`:

1. **The Parakeet engine itself** (`DaemonPartialSource`), when the running
   daemon speaks protocol 2 (parakeet-cli 0.1.7+). A Command Mode recording
   sends `{"command":"start", …, "partials":true}` and the daemon streams
   `{"type":"partial","text":…,"sequence":n,"truncated":…}` events roughly
   every 0.5 s of captured audio (v0.1.9; 0.75 s in v0.1.7–0.1.8), each with the
`audio_ms` it covers. One model produces both the interim and the
   final text; there is no second microphone consumer, no second speech model,
   and it works on every macOS version Superkeet supports. Command Mode requests
   partials whenever Actions Mode is enabled and an interim source is available,
   even with Early actions off. Ordinary dictation does not request them.
2. **Apple's on-device `SpeechAnalyzer`** (`SpeechAnalyzerPartialSource`, macOS
   26) as the fallback while the daemon is not running yet or is a protocol-1
   engine. `MicrophoneTapHub` owns one `AVAudioEngine` input tap that the
   overlay meter and this recogniser share. Volatile results with the fast
   preset recognise an app name about one second into the sentence; installed
   app names are supplied as contextual strings; speech assets are reserved per
   app and a download is only offered, never started automatically.

Both deliver cumulative `PartialTranscript` values (running text, a final flag,
a sequence number) to `SpeculativeLaunchCoordinator`. It publishes the live text
for the HUD and passes it to the detector only while Early actions is
enabled. The final transcript always comes from Parakeet's `complete` event.
Settings ▸ Actions ▸ Early actions shows which recogniser the next recording
would use.

Interim text from the engine is advisory: it is decoded from audio no committed
segment owns yet, with 0.3 s of silence appended so the decoder finishes the
last word instead of inventing a tail. A partial's final word may change in the
next one; the detector's ambiguity rule (wait while another installed name
extends the spoken one) exists for exactly this. Superkeet accepts daemon protocols
1 and 2 and ignores event types it does not know, so engine and app releases
need not be lock-stepped.

#### Deciding what may run early

`SpeculativeIntentDetector` reads the running text and decides, at most once per
recording, that an app should open or come forward before the sentence ends.
It is plain string handling over the installed-app inventory, so every rule
below is covered by scripted tests, including the recogniser's recorded output
for “open the notes app and create a new note”.

- Lead-in words (“hey”, “please”, “um”, “can you”, “let's”, “I want to”, “go
  ahead and”, “superkeet”, …) are skipped by `CommandLeadIn`, the same list the
  intent extractor uses, so the launch and the command agree on where the verb
  starts. The clause must then start with `open`/`open up`/`launch`/`pull up`/
  `fire up`/`start`/`show me` (a launch) or `switch to`/`switch over to`/
  `activate`/`bring up`/`go to` (an activation).
- The app reference runs from the verb to the first clause boundary (`and`,
  `and then`, `then`, `to`, `so`, a comma/semicolon/colon, or a sentence-ending
  period) and resolves through the same `AppResolver` as `open_app`, so “the
  Notes app” and aliases such as “Chrome” work. Conjunctions inside names
  (“Android Studio”) are not boundaries.
- A launch commits when any of these holds: a boundary followed the name; the
  name resolved to an installed app **and** no other installed name extends the
  spoken one (“Safari” waits while “Safari Technology Preview” is installed,
  “Note” waits while “Notes” is); or the recogniser finalized the text. The
  first unambiguous sighting is trusted (`stabilityThreshold` defaults to 1); a
  higher threshold demands that many consecutive partials name the same app.
- An activation additionally requires the app to be running. Switching to a
  stopped app is left to the real command.
- Nothing commits when the clause contains a web address (that is a URL open),
  when the command carries an active/current-tab scope, or when the name does
  not resolve to an installed app. While speaking, a name resolves exactly, or
  to the one installed app spelled almost the same when the name is long enough
  (one edit from 6 letters, two from 10, with no other app nearly as close):
  “the phone booth” opens Photo Booth, but a short misheard name such as
  “nodes” does nothing until the final transcript.
- The decision is never undone. If later text names a different app, or the
  finalized text no longer names the committed one, `disagreement` is recorded
  so the result can say the app was opened early.

Installed-app lookups come from `InstalledAppInventory`, which scans the
application directories once on a background task (hundreds of milliseconds)
and answers later lookups from memory. Until the first scan finishes, nothing
resolves and nothing speculative runs.

#### Instant app launch

**Settings ▸ Actions ▸ Early actions** controls launches, navigation and
early edits. The main switch and both sub-options default to on. Each dispatch
rechecks the settings and approval policy. Ask Before Every Tool prevents
all early effects.

1. `ParakeetService.startRecording` calls `begin(sessionID:)` when Command Mode
   is armed. The coordinator starts the interim-text source and creates a
   detector for that session, publishing live text whether or not instant
   launches are enabled.
2. When the detector commits, the app opens through `NativeActionExecutor`
   directly — **without the approval HUD**. This bypass is limited to opening or
   activating an installed app that the user just named. The regular `open_app`
   tool keeps its “changes state” risk and follows the selected policy, including
   its no-prompt exemption under the default policy. The HUD shows “Open
   Notes” with a spinner, then “Opened Notes” with a grey ✓, beneath the live
   words while the recording overlay stays up.
3. Every early launch is written to the action log with outcome `speculative`
   (or `failed`), the reason the detector committed, and the partial's sequence
   number. Speech text is not logged.
4. When the final transcript arrives, `take(sessionID:)` stops listening and
   hands the launch to `AgentSessionController`, which waits for macOS to
   report the launch, adds “Opened Notes while you were speaking” to the
   activity log, and skips the corresponding clause. A later request for the
   same app checks whether it is still in front before reusing the launch.
5. Cancelling or failing the recording calls `end(sessionID:)`: listening stops
   and nothing is handed over. Outstanding tasks are cancelled. A launch
   already sent to macOS might still complete.

Measured with the recorded recogniser output for “open the notes app and create
a new note” (2.23 s of speech), Notes launches about 1.14 s in with the default
of trusting the first unambiguous partial, or about 2.07 s in when two
consecutive partials are required (`SpeculativeLaunchCoordinator(stabilityThreshold:)`). A later
clause's open is held to the same count, and once the step detector has run the leading clause
the launch detector does not launch it again.
The early launch does not wait for the app's window, so the command starts the
moment the transcript lands.

If the final transcript names a different app than the one launched, the
launched app stays open, the command opens the app it actually asked for, and
the activity log notes the disagreement.

#### Native clauses while speaking

The launch is only the first clause. `SpeculativeStepDetector` reads the same
interim text and runs every later clause that `NativeClauseRouter` can carry out
natively (an app or URL open, a web search, a ⌘N-style shortcut recipe, or a
`type_text` recipe) as soon as the **next clause has begun**, that is, once a
separator and a new instruction follow it, or the text ends in “and” / “then”.
Steps run strictly in order after the launch; a step inside a freshly launched
app waits for its window first.

**The last clause** is still being spoken. `TrailingPolicy` decides when it may
run, as one function of the clause's kind and what the engine has reported so far:

| Last clause | Runs early when |
|---|---|
| An app open | The first partial that names it. The app resolves exactly or by the unique near match, and no longer installed name could still be coming (“Safari” waits while “Safari Technology Preview” is installed) |
| A URL that is not a search | The latest partial ends the sentence. Before that, “in Safari” could still follow and open the page a second time, so it waits for `SpeculativeStepDetector.trailingHold` with no newer partial. A growing ending (`x.co` may become `x.com`) settles like a shortcut |
| A shortcut recipe (⌘N, ⌘T, Photo Booth's shutter), a growing URL | The latest partial ends the sentence (`.`, `?` or `!`) and the engine's latest tick for this take reports at least 300 ms of trailing silence. Failing that, the same action on two partials in a row, or unchanged for `SpeculativeStepDetector.trailingHold` (0.7 s) with no newer partial |
| A web search | The same, once the recogniser has punctuated the end of the sentence |
| Typing | The latest partial ends the sentence and the latest tick reports at least 300 ms of silence. Nothing else releases it, so half-heard words are never typed |

With parakeet-cli 0.1.13 a tick also carries `decoded_ms`, how much of the audio
the newest finished interim decode had heard. A pause is reported the moment it
happens, which can be before the words that ended in it are decoded, so a tick
releases the waiting clause only when the text is current
(`EngineTick.textIsCurrent`: `decoded_ms` within 64 ms of where the silence
began). Otherwise the clause runs on the partial that hears the rest, or on a
later tick when that decode changed nothing. A partial that arrives late from a
slow decode, and stops before the silence began, cannot borrow the silence
either. Replaying a three-sentence command at 12 start offsets, with a decode
counted as taking 150 ms, the last step is released 306 to 336 ms after the last
word, against 294 to 708 ms (median 469) with 0.1.12, and the take ends 936 to
966 ms after it, against 900 to 1378 ms. An engine that sends no `decoded_ms` is
trusted as before.

The engine sends a partial only when the text changes, so after a sentence ends
no partial may arrive for a while. The tick (about every 0.5 s, with
`trailing_silence_ms` from the engine's voice-activity detector) is what says the
speaker has stopped. `SpeculativeLaunchCoordinator` hears ticks for the active
session only, and the detector checks the waiting clause on every tick. An
engine that sends no ticks gets the confirmation and hold rules for shortcuts
and searches and never types early. So “open the Notes app and create a new
note?” presses ⌘N the moment the punctuated partial arrives after a tick with
300 ms of silence, and “let's make the title say hello.” types “hello” on the
first tick with 300 ms of silence, with no final transcript. In the recorded demo
that tick lands 0.5 s after “hello.” ends, where the old rule waited for the end of the take.

A clause that needs the planner stops early execution at that point, since every
later step would change the frontmost app or its contents under it. The stop is
re-evaluated on every partial, so when the recogniser corrects a garbled word the
detector carries on. Clauses that already ran are re-checked against each new
partial; if a finished clause now means something else, positions can no longer
be trusted and early execution stops for the rest of the take.

Routing reads through conversational phrasing and recogniser glitches. A clause
is tried as spoken, then without lead-ins (“can you create a new note”), then
from a mid-clause request (“umce right there can you create a new note”), and,
for opens only, without a glued-on reaction (“open up x.com Nice”). The splitter
likewise starts a new clause at a request that follows a few context or garbled
words (“… and inside this new note let's make the title say hello”).

The two optional switches let you keep app launches while deferring web
navigation or edits until the final transcript. Shortcuts outside the early
allowlist wait even in Just Do It mode. Each early step shares the command
identifier, step limit and deadline with the final transcript.

For “open the Notes app and create a new note and make the title say hello and
open Safari”, Notes launches at “and”, ⌘N is pressed when “and make” arrives,
“hello” is typed when “and open” arrives, and Safari opens as soon as the partial
names it. When the final transcript lands, `SpeculativeHandoff` carries the launch
and the steps to `AgentSessionController`, which waits for them, logs what ran
(“Pressed ⌘N in Notes while you were speaking”), shows one line for each, and
marks the matching clauses as already done instead of repeating them: matched by the action the final
clause maps to, then by its words, then, for steps inside an app, by position
and tool, because repeating a shortcut or typed text would do it twice. A step
that fails early stops the command and is never retried automatically.

Typing is the one step whose words can still change after it ran, since the
speaker may add to the sentence. `EarlyTypingReconciliation` compares what was
typed with what the final transcript's clause types, and text that was typed is
never deleted or typed twice:

| The final clause types | The command does |
|---|---|
| The same text, ignoring case | Nothing. It is already done |
| The early text followed by more (“hello”, then “hello world”) | Types only the extension, “ world” |
| Anything else, including a shorter text or another app | Types nothing more and retitles the early line, “Typed “hello” early, not “help”” |

## Configuring MCP servers

Servers are configured in **Settings ▸ Actions**. The on-disk file is
Claude/Cursor compatible:

```json
{
  "mcpServers": {
    "chrome-devtools": {
      "command": "npx",
      "args": ["-y", "chrome-devtools-mcp@latest", "--autoConnect"]
    }
  }
}
```

Stored at `~/Library/Application Support/Superkeet/mcp-servers.json` with
restricted permissions.

Only **enabled** servers contribute tools to a plan. Enabled servers are
connected when the app launches, when Actions Mode is switched on, and when a
server's toggle is switched on, so a cold `npx` start is not on the first
command's critical path. **Test** and **Reconnect** can establish diagnostic
connections, but a connected server with its toggle off is excluded. If a request needs planning and no MCP servers are enabled, the planner
runs with the built-in tools alone, and a request it answers without acting ends
with a hint to turn a server on (see “Built-in app and URL opening”). Only an
active-tab request stops with **“No MCP servers are enabled”**.

Servers connect concurrently. A command joins a handshake already in progress
and waits up to 1.5 seconds for discovery. A slow connection can finish in the
background for the next command. A ready desktop server that supports the
requested screen operation can satisfy discovery immediately. Active-tab
requests require exactly one enabled Chrome DevTools provider. Failed
connections wait ten seconds before an automatic retry. **Reconnect** or
**Test** retries immediately. Tool listing has its own ten-second timeout.

### Result reuse and live observations

Within one command, an identical tool call (same tool, same arguments) reuses
its earlier result instead of running again. Two rules keep that cache honest:

- Read-only tools that describe live state — Cua Driver's `list_apps`,
  `list_windows`, `get_window_state`, `get_accessibility_tree`, `verify_state`,
  `get_browser_state`, Chrome DevTools' `list_pages`, `take_snapshot`,
  `evaluate_script`, and any read-only tool named `list_*`, `get_*`, `take_*`,
  `verify_*`, or containing `snapshot`/`screenshot` — always run fresh, because
  apps, windows, and pages change between calls without any Superkeet action.
- Every successful state-changing tool drops all cached read-only results, so an
  observation taken before a click is never served after it. Mutation results
  stay cached within the current step. A later step can repeat a requested
  change. Element handles are scoped to the server, session, process, window
  and snapshot. A change, reconnect or user takeover invalidates stale targets.

### Planner tool selection

The planner ranks the complete enabled inventory by intent before applying the
40-tool cap and context budget. App opening favors `launch_app`, window
activation, and app discovery; URL tasks favor navigation/page tools; clicks and
screen-reading favor accessibility observations. Common description words such
as “open”, “and”, “the”, and “com” do not inflate relevance. Equal scores use
stable tie-breaks, and round-robin ordering keeps enabled servers represented.

For clicks, scrolling and screen reads, the planner narrows a recognized
desktop inventory to relevant tools. Direct fact questions such as “What time
is it in Tokyo?” only get read-only tools. Without a usable source, Superkeet
reports that it could not verify the answer.

The planner stops building bridges after 40 usable tools. Bounded caches keep
immutable parameter schemas and measured token counts across requests. Each
command binds its own connection and execution callback. Overlapping tool
names get distinct model names. Parameter descriptions retain up to 90
characters and tool summaries up to 140. On macOS 26.4 and later, one token
measurement suffices when all candidates fit. On overflow a binary search
finds the longest ranked prefix that fits. Older systems estimate the cost
from the projected schema and clipped descriptions.
Nullable type arrays preserve the underlying scalar/object/array type; 26.4+
also represents explicit null, while 26.0–26.3 generate the permitted non-null
type without dropping required fields.

### Default servers

Superkeet seeds two servers the first time it runs (both **disabled** until you
enable them, so nothing launches unexpectedly):

| Server | Command | Purpose |
|---|---|---|
| `chrome-devtools` | `npx -y chrome-devtools-mcp@latest --autoConnect` | Attach to a running Chrome profile and inspect its existing tabs |
| `cua-driver` | `cua-driver mcp` | Background computer use from [Cua Driver](https://cua.ai/docs/cua-driver): drives native apps and browsers without stealing focus |

If you remove one, use **Add Default Servers** in Settings ▸ Actions to restore
it. Enabling a server makes Superkeet launch and connect to it whenever an action
runs. The default Chrome DevTools configuration connects to Chrome after the
setup below. Cua Driver needs Screen Recording and Accessibility access, so
enable each server when you need it.

#### Active Chrome tab setup

1. Install Node.js LTS/npm and use **Chrome 144 or newer**.
2. Start Chrome and open `chrome://inspect/#remote-debugging`. Enable remote
   debugging using that page's toggle. This is a one-time Chrome setup step.
3. In **Settings ▸ Actions**, enable **chrome-devtools**. Use **Reconnect** after
   editing its configuration. When Chrome asks to allow the incoming debugging
   connection, choose **Allow**. The dialog may appear on the first browser tool
   call; **Test** alone checks the MCP handshake, not page access.
4. Focus the target tab's page content before issuing an active-tab command.

`--autoConnect` requires Chrome to be running. With multiple active profiles,
Chrome determines the default profile used by the connection; the server sees
that profile's open windows/tabs. Make sure the desired tab and its logged-in
Cloudflare session are in the connected profile. See Chrome DevTools MCP's
[running-Chrome setup guide](https://github.com/ChromeDevTools/chrome-devtools-mcp/blob/main/docs/advanced-usage.md#automatically-connecting-to-a-running-chrome-instance).

On configuration load, Superkeet appends `--autoConnect` to an existing
`chrome-devtools` entry only when it still has the original `npx` command and
exact arguments `["-y", "chrome-devtools-mcp@latest"]`, an empty environment,
and no extra custom entry fields. The migration preserves its enabled flag and
the other JSON entries/fields. Custom commands, pinned versions, profiles,
endpoints, environment settings (including Keychain values), and renamed entries
are excluded. For a custom entry, add `--autoConnect` explicitly when choosing
the running-profile connection mode. A failed migration reports a settings error
and retains the loaded configuration and original file.

#### Active-tab commands and Cloudflare DNS

Examples:

- `In the current Chrome tab, go to youtube.com`
- `Find the DNS records in the active tab`
- `In the active Chrome tab, open Cloudflare DNS for catacolabs.com`

The explicit active/current-tab qualifier is recognized before the native open
fast path. It produces a `navigate` or `find` intent scoped to an existing Chrome
tab. Those requests use one Chrome DevTools server, prioritizing `list_pages`,
focus inspection, `navigate_page`, `take_snapshot`, and `click`. Native open
tools, `new_page`, and Cua routes are withheld for this scope. An explicitly named
non-Chrome tab, missing Chrome tools, or multiple eligible Chrome connections
produces a setup error instead of substituting another browser.

The planner is told to get page IDs from `list_pages`. MCP's **[selected]** marker
describes its tool context and may initially be the first page; it is not proof
of the user's active tab. With multiple pages, the guidance requires focus
evidence (`document.hasFocus()` through `evaluate_script`) before choosing a
page. If the available results cannot identify it unambiguously, the planner is
instructed to explain the limitation and stop. Subsequent calls retain the
observed `pageId` (or use `select_page` without bringing a tab to the front on
older selected-page-only servers). Page lists and snapshots bypass the result
cache so later observations reflect navigation and page changes.

For Cloudflare DNS navigation, the planner receives this dashboard template:

```text
https://dash.cloudflare.com/?to=/:account/<zone>/dns/records
```

For the example zone, that is
`https://dash.cloudflare.com/?to=/:account/catacolabs.com/dns/records`. The zone
must come from the command or verified tool output; unclear/misheard domains
require clarification or a phrase replacement rather than a guessed spelling.
Cloudflare may require login or account/zone selection. Its official
[DNS Records guide](https://developers.cloudflare.com/dns/manage-dns-records/how-to/create-dns-records/)
also supplies the generic `:account/:zone` dashboard selector link.

The deep-link plus `navigate_page` route avoids searching for dashboard controls
in a long accessibility snapshot. Free-form Cloudflare UI interaction still has
the on-device model's 4,096-token context and 800-character tool-result/snapshot
limit. Successful navigation alone is not evidence that records were read or
changed.

#### Cua Driver notes

- Install or update with the official installer, which places the binary in
  `~/.local/bin` (already on Superkeet's search path):

  ```bash
  /bin/bash -c "$(curl -fsSL https://cua.ai/driver/install.sh)"
  cua-driver update --apply   # later upgrades
  ```

- Version 0.28.2 (September 2026) exposes 56 tools, every one annotated with
  `readOnlyHint` / `destructiveHint`, so Superkeet's approval classification
  uses the server's own hints rather than the name fallback. Observation tools
  such as `list_apps`, `list_windows`, `get_window_state`, and `verify_state`
  run automatically under the default policy; `click`, `type_text`,
  `press_key`, `kill_app`, and the browser tools ask first.
- macOS attributes its permission prompts to the **CuaDriver** app rather than
  to Superkeet. Grant Accessibility and Screen Recording with
  `cua-driver permissions grant` once, or approve the prompts on first use.
- Tool definitions are large (about 96,000 characters in total), so only the
  task-relevant subset fits the 4,096-token planning context. Superkeet's
  relevance ranking handles this.
- `get_window_state` returns a screenshot alongside the element tree by default.
  The on-device planner is text-only, so ask for the tree only when you can
  (`include_screenshot: false`), or prefer `list_windows` and `verify_state`.
- **Superkeet fills in the handles.** The 3B on-device model invented every
  `session`, `element_token`, `snapshot_id`, `pid` and `window_id` it was asked
  for. Session labels, tokens, and snapshot ids are removed from the tool schemas
  the model sees (`ObservationHandles.hidden`), and `ObservationBinding` remembers handles from the
  latest `get_window_state`, `list_windows` and `list_apps` results: the model
  names a control by `element_index` and Superkeet adds the matching token,
  snapshot id, pid and window id before the call leaves the app. A pid the model
  omits comes from the app the step is acting in, then from the latest
  observation, then from the frontmost window; an element always keeps the pid
  of the window it was observed in. Invented tokens, snapshot ids and session
  labels are dropped, so the server fails closed instead of acting on a guess.
  `get_window_state` requires a `window_id`; when a call needs one Superkeet has
  not seen for that app, or the model supplies an id absent from the app's
  `list_windows` / `get_window_state` observations, Superkeet runs `list_windows` for the pid itself
  and charges the lookup to the command. The same per-command session label
  travels with the observation and the lookup. Only a read can retry after a
  session ends. Starting the session and retrying each consume another step.
- Housekeeping tools (`check_permissions`, `check_for_update`,
  `get_cursor_position`, recording, session, cursor-theme, config and
  `kill_app`) are withheld from every plan (`ActionToolFilter.housekeepingNames`);
  offering them only invited the model to call them mid-command.
- Cua Driver annotates `click`, `type_text`, `press_key` and similar
  interactions as destructive. Superkeet classifies them as **changes state**
  (`MCPToolRiskClassifier.interactionNames`): the default policy still asks, but
  Just Do It runs them without a card. `kill_app` and real deletions stay
  destructive.

Notes:

- Servers are **user-installed**. Superkeet launches the command you provide as
  a local child process and talks to it over standard input/output.
- Superkeet resolves the login shell `PATH` (so `npx`/`uvx` installed via
  Homebrew work from the GUI app). You can always use an absolute command path.
- Environment variables can be set per server in the edit sheet, one `KEY=VALUE`
  per line.

## Permissions

- Superkeet already needs **Microphone** and **Accessibility**.
- macOS ties the Accessibility grant to the app's code signature. `install.sh`
  therefore signs local installs with the first “Apple Development” or
  “Developer ID Application” identity in the keychain, so the grant survives
  reinstalls; an ad-hoc signature (`CODESIGN_IDENTITY=-`) changes with every
  build and makes macOS ask again each time.
- Some MCP servers request their own macOS permissions on first use, such as
  **Screen Recording** (screenshot/automation servers) or **Accessibility**
  (computer-use servers). macOS attributes these to the server process, so you
  may see a separate prompt.

## Safety model

| Control | Default |
|---|---|
| Approval | **Only Ask Before Changes** allows reads, opening apps, explicit URLs, dictated typing, ⌘N and ⌘T automatically |
| Ask Before Every Tool | Optional; confirms every tool call, including read-only tools and built-in app/URL opens |
| Just Do It (YOLO) | Runs routine changes automatically. Destructive tools, unidentified clicks and sensitive controls still require approval |
| Plan card | Shown only when a predictable native step requires approval; **Approve All** pre-approves the exact native steps shown, **Step by Step** applies the selected policy per call, **Deny** stops that command |
| Approve similar | Scrolling on the same target, limited to the current command |
| Early actions | On by default. Web navigation and editing have separate switches. Ask Before Every Tool disables early dispatch |
| Keyboard shortcuts | Only a fixed key table is allowed. The target app must be frontmost |
| Typing | Up to 4,000 characters in a focused, non-secure text control. Caret movement is checked after every chunk |
| Listening session | Only while the pill is up. One press opens it, the shortcut or Escape closes it, two failed takes or a stopped engine close it, and the microphone is never open outside it |
| Interaction tools | A destructive hint always requires approval. Ordinary UI interactions count as changes even if a server calls them read-only |
| Loosely worded commands | A router reads clauses the native routes left (on-device model by default; Off and a local Ollama decision model in Settings). Its reading runs only as a built-in action whose typed text, search or site the speaker said; everything else goes to the planner |
| Planner sampling | Greedy, so the same sentence plans the same way every time. The planner and the router are loaded when a command starts being spoken |
| Latency | The log records elapsed time when a timeline is active. Calls through the tool router also record duration |
| Concurrent approvals | FIFO queue; each request receives its own approve/deny decision |
| Command queue | Up to three waiting commands, run in arrival order as the active command finishes; **Escape** stops the run and clears the queue |
| Risk source | MCP tool annotations (`readOnlyHint`, `destructiveHint`), with a conservative name fallback for observation tools (`list_apps`, `get_app_state`, `list_pages`, `take_snapshot`, …) |
| Step budget | 12 tool calls per command |
| Per-tool timeout | 120 seconds |
| Command deadline | 180 seconds from the first early action or the start of final execution, including time spent waiting for approval |
| Tool result size | 800 characters fed back to the planner; projected observations read complete structured results up to 1 MB |
| Tool count | Up to 40 tools per plan, further limited to what fits the model context |
| Argument size | Up to 64 KB per call |
| URL arguments | Bare domains (for example `youtube.com`) are upgraded to `https://` before a tool runs |
| Browser choice | Naming a browser other than Chrome withholds the Chrome DevTools tools so the named browser is used |
| Audit log | On (`action-audit.log`), metadata only |

Destructive hints take priority. An observation-style name with no behavior
hints defaults to read-only. Explicit mutating hints override that fallback.
Review the full arguments behind **Details** before approving a change.

Concurrent tool calls wait in the approval queue instead of being automatically
denied. Cancelling a waiting call removes just that request; cancelling the
action session dismisses and denies all outstanding approvals (including an
open plan card) and forgets the command's grants. HUD responses are bound to
the displayed request so a stale click cannot approve the next one.

### Cancellation and session ownership

Each action run owns its step budget, result cache, and in-flight preparation/tool
tasks. Ending the run invalidates its callbacks and cancels its outstanding
approval/tool work. A cancelled or completed planner cannot overwrite a
replacement run's HUD, progress, result, runtime issue, or task handle, and its
late tool callbacks are rejected before dispatch. A queued command starts only
after that cleanup, with fresh per-command state. Automatic handoff preserves
the previous runtime error; dismissing the outcome or manually starting a new
command while idle clears that run's own error while preserving unrelated
speech-engine errors.

Cancellation is recognized through nested Foundation Models `ToolCallError` and
`NSError` underlying-error wrappers. It is reported as a cancelled action rather
than a runtime failure; cancelled tool calls are recorded with a `cancelled`
audit outcome. Explicit approval denial remains a separate `denied` outcome.
Already-dispatched effects are not rolled back or automatically retried.

Cancelling a recording no longer restarts the speech engine. The engine's
`cancel` reply always reports `transcribing` because it flips the session phase
before its worker drains the audio, so Superkeet now probes `status` for up to
1.5 s (`EngineCancelPolicy`) and restarts only if the engine never returns to
idle.

Reconnect and disconnection invalidate older MCP connection attempts. A late
inventory or process exit can only affect the connection that produced it.
Cancelling a command ends its wait for discovery. Other callers can still
use the shared connection when it finishes starting.

## Privacy

- Planning runs **entirely on-device** through Apple Intelligence. Prompts and
  tool results are not sent to a cloud model.
- New entries in `~/Library/Application Support/Superkeet/action-audit.log`
  keep tool and server names, command and clause identifiers, outcome, timing
  and limited metadata such as native app name, plan size or text length.
  Typed text, URLs, queries, plan summaries, tool output and errors are omitted.
  Existing entries remain until cleared or rotated. The HUD can still show
  the command, typed text and answer.

## Known limitations

- **Image access.** The planner receives text and element trees. The optional
  **Visible text** lookup runs separately and can only highlight text.
- **Context window.** The on-device model has a small context (4,096 tokens on
  macOS 26.0; 8,192 was measured on a later system). Superkeet measures the real
  cost of each tool definition and only keeps the task-relevant subset that
  fits, round-robining across enabled servers so each one is represented. Tool
  results are trimmed to 800 characters for the model (observations are
  projected rather than cut, see above), multi-step commands run one fresh
  session per step, and an overflow after tools have run continues once from a
  condensed record. An overflow before any tool ran retries with a smaller tool
  set. If it still cannot fit, it explains the overflow and suggests a narrower
  request or fewer enabled servers.
- **The router can misread a new phrase.** The resolver checks the words used
  for typing, searches and websites. A wrong action can still use those words
  or trigger a shortcut. For example, a request misread as “new item” can
  press ⌘N. The phrase fixture measures routing on known examples only.
- **macOS 26 only.** Actions Mode is unavailable on earlier macOS versions.
- **User-installed tooling.** Superkeet does not bundle Node, Python, or MCP
  servers.
- **Not sandboxed.** The app spawns local processes, so Actions Mode is not
  compatible with a Mac App Store sandbox.

## Troubleshooting

| Symptom | Check |
|---|---|
| “Could not find 'npx'” | Install Node (or use an absolute command path) |
| Chrome connection cannot attach | Start Chrome 144+, enable `chrome://inspect/#remote-debugging`, and allow the incoming connection |
| Active-tab request needs Chrome DevTools | Enable one Chrome DevTools server connected to the intended Chrome profile |
| The planner cannot identify the active tab | Focus the tab's page content; check that it belongs to the connected Chrome profile |
| Server stays “Not connected” | Run **Test** in Settings ▸ Actions and read the error excerpt |
| “Could not find 'cua-driver'” | Run the Cua Driver installer above, or set the command to `~/.local/bin/cua-driver` |
| Action says it needs macOS 26 | Update macOS and enable Apple Intelligence |
| “No MCP tools are available” | Add and enable a server, then **Reconnect All** |
| A result ends with “Try a window action…” | Name the field, button or menu in a standalone request, or enable an MCP server for the task |
| A loosely worded command is slow or asks for approval | Settings ▸ Actions ▸ Understand loosely worded commands is Off, or its model is unavailable, so the planner took it |
| Tool call is denied | Approve the HUD, or change the approval policy |
