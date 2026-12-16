# MAP

Where things are, by symbol: grep for the name. Line numbers are left out on
purpose, because they rot on the first edit.

Keep this honest or delete it. A map that lies costs more than no map.

## Layers

Nothing is circular. `Terminal` requires `Shell`; `Shell` never requires
`Terminal` — handlers take a terminal as `self` instead.

```
main.lua                        window, toolbar, popups, usage panel
  Commands                      slash commands
    ui/Sessions                 session list, save/load/restore
      agent/Agent               the turn loop
        agent/Provider          which provider is live; the picker
          providers/Stream          one streaming request, retried, cancellable
          providers/Retry           when to come back, and how long to wait
          providers/ToolJson        decoding arguments the model wrote, encoding them back
          providers/Pkce            verifier, challenge, state
          providers/Anthropic       Messages API; one request, SSE back
          providers/AnthropicAuth   PKCE, refresh, usage
          providers/OpenAI          Responses API; translation both ways
          providers/OpenAIAuth      ChatGPT device OAuth and subscription limits
          providers/ChatCompletions chat/completions wire + translation, OpenRouter and Nvidia
          providers/OpenRouter      its body, cache breakpoints, free model list
          providers/OpenRouterAuth  PKCE (no refresh: the key is the credential)
          providers/Nvidia          NIM chat/completions; the same translation
          providers/KeyAuth         a pasted key: the auth module Gemini and NVIDIA share
          providers/NvidiaAuth      KeyAuth plus a send-rate meter
          providers/Gemini          native generateContent; thought signatures
          providers/GeminiAuth      KeyAuth, and nothing else
        agent/Tools             registry; tools/ is one file per tool
    ui/Console -> ui/Markdown -> ui/Theme
      ui/SourceDiff             a tool call's source changes, as text
    ui/Find                     search the open conversation
    ui/Settings
    fs/Terminal                 commands as DataModel operations
      fs/Shell                  command line: tokens, flags, pipes, HANDLERS
      fs/Fs                     paths, .Source, undo, mtime, globs
      studio/Props              property names + defaults (API dump)
      studio/Exec               executes Luau      (run tool only, required on first use)
      studio/Catalog            free models        (catalog tool only, required on first use)
      text/Regex                BRE/ERE engine
      text/Diff                 line alignment, hunk grouping
      text/Sed                  sed engine
      text/Awk                  awk language: lexer, parser, interpreter
      git/Git                   object ids, path mapping, working-tree walk
      vendor/LuauParser         Luau grammar; the syntax check on write
```

## Where does X happen

| Question | Answer |
|---|---|
| the system prompt is built | `providers/Anthropic.lua` `systemBlocks` — identity first, user block if non-empty, cache_control on the last. OpenRouter and Nvidia build a system message in `ChatCompletions.toMessages`; OpenAI prepends a `developer` input message in `streamMessage`, as Codex has since 2026-10 |
| the user's system prompt is stored | `Settings.lua` `Settings.system()`, default `DEFAULT_SYSTEM` (one line, edit-mode framing) |
| a request is assembled | `providers/Anthropic.lua` `streamMessage` -> `applyReasoning` -> tools+cache -> `withMessageCache`. OpenRouter and Nvidia use `ChatCompletions.toMessages` + `toTools`; OpenAI uses `toResponseInput` + `toResponseTools` |
| a response is parsed | each wire module's `onFrame`; OpenAI dispatches Responses event types, Anthropic dispatches SSE event names, and `ChatCompletions` reads chat-completion data chunks for OpenRouter and Nvidia |
| the socket, the retries, the latches | `providers/Stream.lua` `Stream.open` — `fail` is the one decision point, `processFrames` splits frames, `start` opens each attempt. There is exactly ONE copy of this; providers supply a request and read frames |
| when a failure is worth retrying | `providers/Retry.lua` — `isRetryable`, `isOverload`, `delay`, `retryAfterSeconds`. Header names stay with the provider that spells them |
| a tool call's arguments are decoded | `providers/ToolJson.lua` `ToolJson.decode` — strict first, then `escapeControlChars` for a raw newline the model owed a `\n`. Shared: the failure is the model's, not the wire's |
| effort / thinking / the output ceiling | `providers/Anthropic.lua` `applyReasoning` against `MODEL_CAPS`; the ceiling is `maxOutput` on the same table. OpenRouter sends `reasoning.effort` and NO `max_tokens` — the model's own ceiling is the right default across several hundred models. `Settings` picks a level and nothing else |
| Anthropic blocks <-> chat-completion messages | `providers/ChatCompletions.lua` `toMessages` out, `onFrame` back. The internal conversation is Anthropic-shaped; the wire converts at its own edge so Agent, Sessions and Find never learn a second shape |
| a thinking block's signature, on OpenRouter | a JSON envelope holding `reasoning_details` (or plain reasoning text). Written in `assemble` inside `ChatCompletions.stream`, read back by `reasoningFrom`. Opaque to everything else, which is what the signature contract already said |
| a thinking block's signature, on OpenAI | a JSON envelope holding the complete Responses output sequence, including encrypted reasoning and the server IDs of its paired following items; `toResponseInput` replays it verbatim for the same model and falls back to visible blocks after a model switch |
| which provider is live | `agent/Provider.lua` — `REGISTRY`, `use`, `list`. Read `Provider.wire.x` AT THE POINT OF USE: the pair is replaced on a switch, and a `local Wire = Provider.wire` would keep talking to the old one |
| the free model list | `providers/OpenRouter.lua` `refreshModels` — fetched, filtered to free AND tool-capable, cached in plugin settings for a day. The seed list in the same file is only a fallback |
| the turn loop | `Agent.lua` `runTurn` |
| Stop | `Agent.lua` `stopCurrent`, reached through `Agent.stop`. The queued continuation re-checks `cancelRequested` after its wait (`continueTurn`), and `committed` is what keeps Stop from rolling back a turn already in the history |
| a turn's result is handled | `Agent.lua` `onComplete` -> assemble -> dispatch tools -> `continueTurn` |
| the user hits enter | `main.lua` `submit` -> `Commands.handle` -> `Agent.send` |
| a tool runs | `Tools.lua` `dispatch` — never throws; returns the model result, and the source changes the call applied as a second value the console draws a diff from |
| tool definitions on the wire | `Tools.lua` `definitions` + `Agent.lua` `buildTools` |
| model / thinking / effort / search per model | `providers/Anthropic.lua` `MODEL_CAPS`; UI list `BUILTIN_MODELS`. OpenRouter has neither: no caps table, and its list is fetched |
| beta headers | `providers/Anthropic.lua` — read the comment before adding one |
| history trimming | `Agent.lua` `clearOldToolResults`, gated by `cacheIsCold` |
| one result capped / a turn's batch capped | `Agent.lua` `forModel`, `capTurn` |
| login | `providers/AnthropicAuth.lua` owns PKCE and refresh. OpenRouter owns its PKCE/key exchange. OpenAI uses Codex's ChatGPT device OAuth and refresh-token flow; it rejects API keys. NVIDIA and Gemini store a pasted project key |
| the usage rows in Settings | each `auth.fetchUsage()` returns rows ALREADY FORMATTED (`{label, value, bar?}`). Anthropic reports two rolling utilisation windows, OpenRouter reports credits and the free request cap; `main.lua` `usageRows` just draws whatever it is handed |
| a shell line runs | `Shell.lua` `Shell.run` -> `ShellRuntime.lua` `Runtime.run` -> `execute`, which hands each simple command back through `runtimeApi` to `runCommand`; entered from `Terminal:shell` |
| a line becomes an AST | `ShellSyntax.lua` `Syntax.lex`, `Syntax.parse` |
| flags parsed / refused | `Shell.lua` `partition` against `SPECS` |
| the command table | `Shell.lua` `HANDLERS` |
| loops, `if`, `case`, functions | parsed by `Syntax.parse`, run by `ShellRuntime.lua` `execute` |
| the list `/help` prints | `Shell.lua` `Shell.COMMANDS` |
| `$(...)`, `$((...))`, braces, globs | `ShellWords.lua` `Words.expand`, `Words.arithmetic` |
| heredocs / redirection | parsed by `Syntax.parse`, applied in `ShellRuntime.lua` `execute`; the file reads and writes go through `runtimeApi` |
| diff | alignment and hunk grouping in `text/Diff.lua` (`Diff.align`, `Diff.hunks`); the flags, the `@@` formatting and the handler stay in `Shell.lua` `diffOne` and `HANDLERS.diff` |
| a path becomes an instance | `Fs.lua` `Fs.resolve` — also `.luau` suffixes and root case-folding |
| an instance becomes a path | `Fs.lua` `instancePath` |
| a script is read / written | `Fs.lua` `getSource`, `Fs.writeSource` |
| undo recording | `Fs.lua` `Fs.withUndo` — every mutation goes through it |
| root/service protection | `Fs.lua` `Fs.guardProtected` |
| modification times (we keep our own) | `Fs.lua` `Fs.watch` |
| ls / cat / stat / find / grep / tree | `Terminal:ls`, `:cat`, `:stat`, `:find`, `:grep`, `:tree` |
| a walk stays off the main thread's back | `Fs.lua` `Fs.breather` — one call per node in `Terminal:find`, `:grep`, `:tree` and `ls -R` (`Shell.lua`) |
| the root listing collapses empty services | `Shell.lua` `hideEmpty`; `ls -a /` is the complete form |
| write / multiedit | `Terminal:write` / `Terminal:multiedit` |
| the syntax check on a write | `Fs.lua` `Fs.syntaxErrors`, appended by `Terminal.lua` `withSyntax`. Never rejects a write, only annotates one |
| Luau is executed | `studio/Exec.lua` `Exec.run`; `PROLOGUE`, every entry one physical line |
| the run guard (off by default) | `studio/Exec.lua` `setRunGuard`, backed by `Settings.allowRun`, held in `Terminal` until Exec loads |
| free models | `studio/Catalog.lua` `search`, `load` |
| regex compiled / matched | `text/Regex.lua` `compile`, `Program:find` |
| sed parsed / applied | `text/Sed.lua` `parseSedCommand`, `substitute` |
| awk parsed / run | `text/Awk.lua` `lex`, `parse`, `Awk.run`; records `readRecord`, fields `splitWith`, the time limit `tick`. The handler is `Shell.lua` `HANDLERS.awk`, and `exitStatus` is how it reports a status or an error beside its output |
| property names / defaults | `studio/Props.lua` `names`, `default` |
| sessions | `Sessions.lua` `save`, `load`, `restoreLast` |
| a session is bound to its provider | stamped on the index Entry in `save`, checked in `load`, filtered in `restoreLast`. Missing means Claude, so nothing written before this needs migrating. A cross-provider restore is refused: thinking signatures are only readable by the provider that issued them |
| another session is read mid-turn | `Sessions.lua` the peek branch of `load` — no `Agent.restore`, `currentId` never moves. Parked blocks in `previewHolder`, put back by `endPeek` or dropped by `dropPeek` |
| where a new console block is parented | `Console.lua` `sink` — `output` normally, a detached holder during a peek. `detach` / `reattach` / `discard`, and `onScreen` for anything the reader asked to see |
| a block gets its LayoutOrder | `Console.lua` `takeOrder` — a counter, never a child count. The holder a peek detaches holds three fewer children than the frame it came from, so counting numbered a block below ones already on screen |
| the session list is filtered | `Sessions.lua` `query`, the box above the list, applied in `draw` |
| a conversation is searched | `Find.lua` `Find.scan` — every block type, thinking and tool output included. Each hit carries the message it is in; the panel is `Find.mount` |
| clicking a result reaches the message | `Find` hands the index to `Sessions.reveal`, which grows a short replay until the message is drawn, then `Console.jumpToMessage`. Anchors are a `msg` attribute set by `Console.setMessage` and resolved at-or-below by `anchorFor` |
| a key reaches the plugin | it mostly does not — read the `UserInputService` comment in `main.lua` before adding a shortcut, it carries the doc citations and the three rounds of trying already spent. UIS is client-window-only, ContextActionService likewise, `GuiObject.InputBegan` is the only in-widget event and a focused TextBox beats it, and a focused TextBox is the normal state here. What works: Shift+Esc, read off the `cause` of `inputBox.FocusLost`, and the bindable `PluginAction` |
| an icon renders as a tofu box | the name has no ligature in `BuilderIcons-Regular.ttf`. The font has NO single-character ligatures, which is what made a plain `x` a square for as long as the settings panel has had a close button. See the ligature note in `Theme.lua` |
| a session is written to disk | the busy -> idle edge in `main.lua`, plus `onCheckpoint` — fired by `Agent.send` as the message goes in, and by `continueTurn(true)` after each batch of tool results |
| text on screen | `Console.lua` `appendLine`, `createBubble`, `appendToolCall` |
| a tool call shows what it changed | captured on the Terminal, keyed by coroutine (`beginCapture`/`endCapture`, scope opened by `Tools.dispatch`). Hooks: `:write`/`:multiedit` (which every shell write routes through), `:remove` (read before the detach), and `transfer` (after it settles, so a rollback records nothing). `mv` and `reload` record nothing — same Instance, same text — except what an `mv` displaced. Handed back as `Tools.dispatch`'s second return, drawn by `Console.appendToolCall`'s `setChanges` through `ui/SourceDiff`. NOT stored: the patch lives in the block and dies with it, and catalog inserts and `run` are outside capture |

## Per file

| File | Owns |
|---|---|
| `fs/Shell.lua` | The command line. The biggest thing here we actually wrote — see below. |
| `agent/Agent.lua` | Turn loop, conversation state, trimming, stop. |
| `ui/Console.lua` | Bubbles, thinking drawers, tool-call blocks, the detached sink. |
| `text/Regex.lua` | BRE/ERE engine. Requires nothing. |
| `vendor/LuauParser.lua` | VENDORED, do not edit. Luau's own Parser.cpp ported to Luau. Two patched require lines, see the header. `LuauSyntax` and `LuauConfusables` sit beside it. |
| `main.lua` | Widget, toolbar, popups, shell mode on the input row. Owns `plugin`, hands it to Provider / Sessions / Settings / Git — the only five that touch it. |
| `fs/Terminal.lua` | Commands as tree operations. No parsing. |
| `fs/Fs.lua` | Paths, `.Source`, undo, mtime, globs, mode bits. |
| `agent/providers/OpenAI.lua` | Responses API, and the translation both ways. |
| `agent/providers/ChatCompletions.lua` | The chat/completions wire and translation, shared by OpenRouter and Nvidia. |
| `agent/providers/OpenRouter.lua` | Its request body, cache breakpoints and free model list. |
| `agent/providers/Nvidia.lua` | NIM chat/completions. Two reasoning switches, one per model. |
| `agent/providers/Gemini.lua` | Native generateContent. Carries thought signatures across turns. |
| `agent/providers/Anthropic.lua` | One request. Knows nothing about turns. |
| `agent/providers/Stream.lua` | The socket, the retries, the latches. One copy. |
| `ui/Sessions.lua` | Session list, filter, peek and persistence. |
| `ui/Settings.lua` | Preferences + panel. |
| `studio/Exec.lua` | Luau execution. Tool-only. |
| `agent/providers/AnthropicAuth.lua` | PKCE login, refresh, usage rows. |
| `agent/providers/OpenAIAuth.lua` | ChatGPT device OAuth, refresh and Codex subscription-limit rows. |
| `agent/providers/OpenRouterAuth.lua` | PKCE login, or a pasted key. Credits. |
| `agent/providers/KeyAuth.lua` | The pasted-key auth module, shared by Gemini and NVIDIA. |
| `agent/providers/NvidiaAuth.lua` | KeyAuth, and a rolling send-rate meter. |
| `agent/providers/GeminiAuth.lua` | KeyAuth. No flow to speak of. |
| `agent/providers/Retry.lua` | What is worth retrying, and how long to wait. |
| `agent/providers/ToolJson.lua` | Decoding arguments the model wrote, and encoding them back. |
| `agent/providers/Pkce.lua` | verifier / challenge / state. |
| `studio/Catalog.lua` | Free model search / insert. Tool-only. |
| `ui/Find.lua` | Conversation search + the find panel. |
| `ui/SourceDiff.lua` | A tool call's source changes as text: counts, the header line, the capped patch body. Pure — no GUI, so the CLI regressions cover it. |
| `ui/Markdown.lua` | Markdown to labels. |
| `text/Diff.lua` | Line alignment (LCS over the differing middle) and hunk grouping. Pure text; requires nothing. |
| `text/Sed.lua` | sed engine. Pure text. |
| `text/Awk.lua` | awk: lexer, parser, tree-walking interpreter, printf. Requires only Regex; file I/O comes in as callbacks. |
| `main/Commands.lua` | Slash commands, and `runShell`, shared by `/sh` and shell mode. |
| `studio/Props.lua` | API dump. The only network I/O in fs. |
| `git/Git.lua` | Object ids, the path mapping, the index, the tree payload, the remote-tree filters clone reads. No I/O — the requests live in Shell beside curl's. |
| `agent/Tools.lua` | Registry + dispatch. |
| `ui/Theme.lua` | Colours and `make`. |
| `agent/Provider.lua` | The active provider, the registry, and the switch. |
| `agent/tools/*.lua` | One per tool. |

## Inside Shell.lua

In file order:

1. header, requires, aliases
2. `partition`, `SPECS` and the shared helpers
3. `HANDLERS` and their private helpers
4. `materialize` (pull and clone share it) and `HANDLERS.git`
5. `Shell.COMMANDS`, `runCommand`
6. `runtimeApi`, `Shell.run`
7. `Shell.selfTest`

The language itself (lexing, parsing, expansion, execution) is in `ShellSyntax`,
`ShellWords` and `ShellRuntime`; `HANDLERS` does not split (below).

## Conventions

- Every mutation goes through `Fs.withUndo`. Bypassing it is data loss.
- `selfTest` is a convention, not a framework: `Pkce`, `Regex`, `Awk`, `Props`,
  `Markdown`, `Sessions`, `Find`, `Console`, `Shell`, `Agent`, `Exec`, `Catalog`,
  `Git` and `Terminal` export one, and `/selftest` in `Commands` runs them — on
  demand, not at startup, where ~1800 lines of them ran on the frame the widget
  opened. A module that gains logic gains a selfTest, and `Terminal.selfTest`
  chains the fs-side ones.
- Scripts render as `name.luau`. `Fs.displayName` adds it, `Fs.resolve` strips
  it, name matching tries both.
- `Exec`'s PROLOGUE entries are each one physical line — its length is the
  offset that translates error line numbers back to the caller's code.
- A tool description is paid on every request. Explanations belong in error
  messages, which cost nothing until a call needs them.

## Remaining

Refactor steps not yet done.

| # | Step |
|---|---|
| 2 | move `onComplete` block assembly + `clearOldToolResults` from Agent into the provider. Still open, and now clearly worth it: `Agent.lua` (`assemble`) still walks Anthropic block types by name, which is why OpenRouter has to speak that shape |
| 3 | neutral tool schema in `Tools.lua`; provider maps to `input_schema`. Half-done by accident — OpenRouter and OpenAI already map it, so `Tools.definitions` is the only thing still emitting Anthropic's spelling |
| 6 | extract `Argv` from Shell into `text/`. `Diff` is DONE: `text/Diff.lua` owns the aligner and hunk grouping; Shell keeps -w/-b/-i and the unified formatting, which are `diff` options rather than properties of an alignment |
| 8 | rename `Terminal:run` -> `Terminal:exec` (`Shell.run` already means a command line) |

Done since this list was written: **4** (`Settings` no longer reaches into
`wire` for anything but `DEFAULT_MODEL` and `acceptsModelId`, both of which are
provider API rather than internals) and **5** (sessions carry their provider and
refuse a cross-provider restore).

`HANDLERS` does not split: its commands share a dozen file-local helpers, so
grouping them means threading a context table through every signature or copying
helpers — the failure already paid for twice with `classFor` and `ensureScript`.