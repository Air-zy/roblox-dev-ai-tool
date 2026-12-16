we are working with roblox... so language is luau

never make unnecessary changes.
do not do anything from scratch.

for this harness.. THE AGENT SHOULD NOT NEED TO KNOW that its working on roblox.. for good quality or tool use... but it can...
this harness should be general/good like that yk? to not confuse the agent with unnecessary clobbering of its context window and rules...
anything that goes against this should be adressed.

REFER TO https://create.roblox.com/docs/llms.txt for complex roblox stuff

### for GUIs
- for roblox font text icons refer to https://github.com/VoxLenox/RobloxBuilderIconList/blob/main/index.html
- refer to roblox docs when dealing with complex UI classes

### references
- Claude Code's behaviour — check before copying or claiming it, and cite a
  version, not a source path: npm has shipped a native binary since 2.1.113, so
  there is no readable source after 2.1.112.
  - changelog: https://raw.githubusercontent.com/anthropics/claude-code/main/CHANGELOG.md
  - docs, every page also served as `.md`: https://code.claude.com/docs/llms.txt
  - wire details of one build (secondary, dated):
    https://github.com/router-for-me/CLIProxyAPI (`internal/runtime/executor/claude_*`),
    https://github.com/wtfwhs/tengu-decoded
  - the v2.1.88 sourcemap leak, history only:
    https://github.com/davccavalcante/claude-code-leaked
- Codex: https://github.com/openai/codex, `codex-rs/` at a release tag (last
  audited `rust-v0.178.0`, 2026-12-15, see CODEX_FIDELITY.md). `curl` the raw
  files.
- Fine-grained tool streaming, incl. tool JSON truncated by `max_tokens`:
  https://docs.claude.com/en/docs/agents-and-tools/tool-use/fine-grained-tool-streaming
  NOT a beta any more — the `fine-grained-tool-streaming-2025-05-14` header does
  nothing and has been removed. The switch is `eager_input_streaming` on the
  tool definition and it IS set, on every tool, in `agent/Tools.lua`. On Roblox
  it is load-bearing, not a latency tweak: buffered parameters send nothing
  while a long `write` generates, and WebStreamClient closes a stream that goes
  quiet with `HttpError: InactivityTimeout`.
- Messages API: https://platform.claude.com/docs/en/api/messages