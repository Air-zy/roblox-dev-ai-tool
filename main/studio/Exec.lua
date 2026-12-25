--!strict
--!optimize 2
-- Executing Luau from the plugin. Reached only through the `run` tool, no
-- shell command touches it, which is why it is not in Terminal.
--
-- Takes a terminal as its first argument for path resolution and nothing else.
local Fs = require(script.Parent.Parent:WaitForChild("fs"):WaitForChild("Fs"))
local isScript     = Fs.isScript
local getSource    = Fs.getSource
local instancePath = Fs.instancePath
local formatValue  = Fs.formatValue

local Exec = {}

-- run: execute Luau in Studio
-- `loadstring` is unavailable to plugins, and shipping one gets a plugin
-- moderated, so execution goes through the supported route: build a
-- ModuleScript, parent it, require it.
--
-- A NEW ModuleScript every call is mandatory, not tidiness. Edit-mode require
-- caches per instance, and that cache does not clear when the source changes
-- reusing one module would silently return the first run's result forever.
local ServerStorage = game:GetService("ServerStorage")
-- The Output window, as a signal. Used to catch what the chunk's own shadowed
-- print/warn cannot see, see the listener in Exec.run.
local LogService = game:GetService("LogService")

-- Arbitrary code at plugin permission level can do anything the plugin can:
-- delete the place, fire HTTP requests. Off unless the user opts in.
local runGuard: (() -> boolean)? = nil
function Exec.setRunGuard(guard: () -> boolean)
	runGuard = guard
end

-- print/warn are shadowed as locals so the chunk's own calls land in __out
-- instead of the Studio output window, where they'd be lost to the agent.
-- Keep this table in sync with nothing else, its LENGTH is the line offset
-- used to translate error line numbers back to the user's code.
--
-- EVERY ENTRY MUST BE EXACTLY ONE PHYSICAL LINE. PROLOGUE_LINES below is #PROLOGUE,
-- and a two-line entry shifts every error line number this tool ever reports
-- silently, and in the direction that makes the agent edit the wrong line. That
-- is why __fmt and reload are single long lines rather than formatted blocks.
--
-- `require` is shadowed too, but only to RECORD. It delegates straight to the
-- real one, so behaviour is unchanged; the list comes back in the result so the
-- caller can notice a run that used a stale cache entry. It observes, it does
-- not intervene, see the note on reload below for why not.
--
-- ponytail: shadowing is a LOCAL, so all of this covers the chunk's own calls
-- and nothing else. A module's own `require` calls use the real global and are
-- invisible here, which is exactly why `require` is not made to auto-reload:
-- it would fix the top level and leave nested staleness untouched, which looks
-- like freshness and is not. Ceiling: an Actor gets its own module cache and is
-- the only thing that makes nested requires genuinely fresh.
-- The module returns a function, and that is what runs the chunk: require gives a
-- module a thread of its own, which nobody else can look at or cancel.
local PROLOGUE = {
	'return function() local __out = {}',
	'local function __fmt(...) local n = select("#", ...) local p = table.create(n) for i = 1, n do p[i] = tostring((select(i, ...))) end return table.concat(p, " ") end',
	'local print = function(...) table.insert(__out, __fmt(...)) end',
	'local warn = function(...) table.insert(__out, "[warn] " .. __fmt(...)) end',
	'local __rawrequire = require',
	'local __required, __reloaded = {}, {}',
	'local require = function(m) if typeof(m) == "Instance" then table.insert(__required, m) end return __rawrequire(m) end',
	-- reload: clone, require the clone, destroy it. The cache is keyed per
	-- Instance, so a clone is a fresh key, the only way to re-run a module in
	-- edit mode. Memoised per run, so two reloads of one module in a single
	-- chunk return the same table and singletons still behave; freshness is per
	-- run, which is what a real test runner gets from a new process.
	'local function reload(m) if typeof(m) ~= "Instance" then error("reload takes a ModuleScript instance, as reload(game.ServerStorage.Tests.Foo)", 2) end if __reloaded[m] ~= nil then return __reloaded[m] end if not m.Archivable then error("cannot reload " .. m:GetFullName() .. ": Archivable is false, so it cannot be cloned", 2) end local c = m:Clone() c.Parent = m.Parent local ok, r = pcall(__rawrequire, c) c:Destroy() if not ok then error(r, 2) end __reloaded[m] = r return r end',
	-- What guardLoops puts in every loop calls this one turn in 64. Studio is frozen
	-- from one yield to the next, and a deferred function runs at the next yield, so
	-- __since is when this stretch began. Level 2 names the loop's own line, and
	-- __turns is not set back on an error, so a loop around the pcall that caught it
	-- gets it too.
	'local __turns, __since, __armed, __now, __defer = 0, os.clock(), false, os.clock, task.defer',
	'local function __tick(limit) if not __armed then __armed = true __defer(function() __armed = false __since = __now() end) end if __now() - __since > limit then error("stopped after " .. limit .. "s without a pause, which freezes everything else. do less, or task.wait() about once a second", 2) end __turns = 0 end',
	'local __clock = os.clock()',
	-- table.pack rather than `local __ok, __ret =`: a chunk ending in
	-- `return a, b` used to lose everything past the first value, silently, and
	-- a function returning `value, err` is the single most common shape in Luau
	--, so the one return worth seeing was the one that vanished. __res[1] is
	-- pcall's ok; 2..n are the returns, or the error on the failure path.
	'local __res = table.pack(pcall(function()',
}
local EPILOGUE = {
	'end))',
	'return { ok = __res[1], ret = table.move(__res, 2, __res.n, 1, { n = __res.n - 1 }), out = __out, required = __required, elapsed = os.clock() - __clock } end',
}
local PROLOGUE_LINES = #PROLOGUE

-- How long a chunk may compute without yielding, see guardLoops, and how long
-- it may take in all when it does pause between pieces of work.
local SPIN_TIMEOUT = 30
local WORK_TIMEOUT = 120

-- How long a chunk may stay suspended before the run is abandoned. This is a
-- budget for YIELDING, not for work, see the poll loop. Generous enough for
-- a probe that legitimately waits on something, short enough that a wait which
-- is never going to end does not cost the turn. Not a constant: selfTest drops
-- it to prove the deadline fires without spending this long to do it.
local RUN_TIMEOUT = 10

-- When each module was FIRST required this session, which is when its cache
-- entry was populated, and the only timestamp worth comparing an edit against.
-- Deliberately never refreshed on a later require: refreshing it would move the
-- mark past every edit and the staleness check below could never fire.
--
-- Weak-keyed, so a Destroy()d module drops out with no bookkeeping, the same
-- shape as the mtime journal in Fs.
local requiredAt: { [Instance]: number } = (setmetatable({}, { __mode = "k" }) :: any)

-- Shallow, bounded rendering: a returned table is usually the interesting part,
-- but a deep dump of the DataModel would flood the context.
local MAX_VALUE_CHARS = 500

local function describe(value: any, depth: number?): string
	if typeof(value) ~= "table" then
		local s = formatValue(value)
		if #s > MAX_VALUE_CHARS then
			return s:sub(1, MAX_VALUE_CHARS)
				.. string.format(" ... [%d more]", #s - MAX_VALUE_CHARS)
		end
		return s
	end
	if (depth or 0) > 0 then
		return "<table>"
	end
	local parts: { string } = {}
	local count = 0
	for k, v in pairs(value) do
		count += 1
		if count > 10 then
			table.insert(parts, "…")
			break
		end
		table.insert(parts, string.format("%s = %s", tostring(k), describe(v, (depth or 0) + 1)))
	end
	return "{ " .. table.concat(parts, ", ") .. " }"
end

local LOOPS = { StatWhile = true, StatFor = true, StatForIn = true, StatRepeat = true }

-- Puts a check at the start of every loop's body, on the line it is already on.
-- Nothing outside can stop a chunk that never yields: a search an agent wrote,
-- meant to take 25 seconds, held Studio for seven minutes, Stop button included.
-- ScriptContext:SetTimeout is documented as that limit, and in edit mode it did
-- not stop a loop in a required module (tried with 1s against a 3.5s loop).
--
-- Only this chunk's loops, not those of a module it requires: that would take a
-- changed copy of the module. Source that does not parse is left for the
-- compiler to complain about.
local function guardLoops(code: string): string
	local root = Fs.syntaxTree(code)
	if not root then return code end
	local marks: { [number]: { number } } = {}
	local seen: { [any]: boolean } = {}
	local function visit(node: any)
		if type(node) ~= "table" or seen[node] then return end
		seen[node] = true
		if LOOPS[node.kind] then
			local at = if node.kind == "StatRepeat"
				then node.location.begin
				else node.doLocation.end_
			local line = at.x + 1 -- 0-based, both
			marks[line] = marks[line] or {}
			table.insert(marks[line], at.y + (node.kind == "StatRepeat" and #"repeat" or 0))
		end
		for _, child in pairs(node) do visit(child) end
	end
	visit(root)
	local lines = code:split("\n")
	for line, columns in pairs(marks) do
		table.sort(columns, function(a, b) return a > b end)
		for _, column in ipairs(columns) do
			lines[line] = lines[line]:sub(1, column)
				.. string.format(" __turns += 1 if __turns > 63 then __tick(%g) end ", SPIN_TIMEOUT)
				.. lines[line]:sub(column + 1)
		end
	end
	return table.concat(lines, "\n")
end

-- `code` is one-shot; `path` reads the code out of a script instead, so a probe
-- can be written once and re-run after an edit rather than resent whole. Exactly
-- Runs a string. INTERNAL: the tool only reaches Exec.run below, which reads the
-- source out of a file first. Kept separate so the self-tests can drive the
-- executor without writing a fixture to the DataModel for every case.
local function runSource(self: any, code: string?, home: Instance?): (string?, string?)
	if not code or code:match("^%s*$") then
		return nil, "nothing to run"
	end
	if not runGuard or not runGuard() then
		return nil, "code execution is disabled — enable it in Settings > Run code"
	end

	local source = table.concat(PROLOGUE, "\n") .. "\n" .. guardLoops(code) .. "\n" .. table.concat(EPILOGUE, "\n")

	local module = Instance.new("ModuleScript")
	module.Name = "AgentRun_" .. tostring(os.clock()):gsub("%.", "")
	module.Source = source
	-- Parented BESIDE the file it came from, not in ServerStorage. The chunk's
	-- `script` is this generated module, so `script.Parent` and every sibling
	-- lookup hanging off it only mean what the file meant if this sits where the
	-- file sits. Parked in ServerStorage, a Tool's LocalScript doing
	-- `script.Parent:WaitForChild("ThrowBanana")` resolved script.Parent to
	-- ServerStorage and waited on a child that could never arrive.
	--
	-- Falls back when there is nowhere to sit: a target at the DataModel root has
	-- no parent, and Parent = nil puts the module outside the tree where require
	-- cannot reach it at all.
	local placed = home ~= nil and pcall(function()
		module.Parent = home
	end)
	if not placed then
		module.Parent = ServerStorage
	end

	-- Everything the chunk itself prints is captured by PROLOGUE, which shadows
	-- print and warn as locals. That shadowing stops at the chunk's own scope
	-- a REQUIRED module has its own, so its print goes to the Output window, and
	-- an error inside a task the chunk spawns escapes the pcall below entirely.
	-- Both used to vanish, and `run` reported success on top of them.
	--
	-- Listening to LogService for the length of the call catches exactly those.
	-- The two channels cannot overlap: anything reaching LogService here is by
	-- construction something the chunk could not capture, because what it can
	-- capture never gets there.
	local escaped: { string } = {}
	local listener: RBXScriptConnection? = nil
	pcall(function()
		listener = LogService.MessageOut:Connect(function(message: string, messageType: EnumItem)
			-- Read by name rather than compared against Enum.MessageType members,
			-- so a misremembered member name cannot silently mis-tag every line.
			local kind = messageType and messageType.Name or ""
			local prefix = ""
			if kind == "MessageError" then
				prefix = "[error] "
			elseif kind == "MessageWarning" then
				prefix = "[warn] "
			end
			escaped[#escaped + 1] = prefix .. tostring(message)
		end)
	end)

	-- Two different hangs used to be treated as one, and only one of them is
	-- actually unfixable here.
	--
	-- A chunk that YIELDS and is never resumed — `WaitForChild` on a child that
	-- will not arrive, `:Wait()` on an event that will not fire — is not burning
	-- CPU. It is suspended, Studio is responsive, and the scheduler simply has no
	-- reason to come back to it. Requiring it on this thread propagated that
	-- suspension straight up through Exec.run into tool dispatch, so the agent's
	-- turn hung forever on a script that was merely waiting. Running it on its own
	-- thread means the wait is the chunk's problem and not ours: we poll for
	-- completion and give up on a deadline.
	--
	-- A chunk that spins — `while true do end` — never yields, so the loop below
	-- never gets a turn. guardLoops stops that one from the inside.
	--
	-- ponytail: a timed-out thread is cancelled below on a best effort, which
	-- measured here collects every park shape a chunk can reach. A module that
	-- spins while it is required is still collected by nothing.
	local result
	local ranOk: boolean, requireErr: any = false, nil
	local finished = false
	local thread = coroutine.create(function()
		ranOk, requireErr = pcall(function()
			result = (require(module) :: any)()
		end)
		finished = true
	end)
	-- Errors on this thread are already inside the pcall above; a failure to
	-- resume at all is not, and would otherwise be swallowed into a timeout.
	local resumed, resumeErr = coroutine.resume(thread)
	if not resumed then
		ranOk, requireErr, finished = false, resumeErr, true
	end
	-- Waiting is being parked in something that may never come back. task.wait does
	-- by itself, and a module being required may be at work between pauses of its
	-- own, until the engine warns that it is not.
	local function parked(): boolean
		local at = debug.info(thread, 0, "n")
		if at == "wait" then return false end
		return at ~= "require" or table.concat(escaped):find("Infinite yield possible", 1, true) ~= nil
	end
	local waited, started = 0, os.clock()
	while not finished and waited < RUN_TIMEOUT and os.clock() - started < WORK_TIMEOUT do
		local passed = task.wait()
		waited = if parked() then waited + passed else 0
	end

	-- One frame before disconnecting, and it is not politeness, without it this
	-- whole listener captures NOTHING in the common case.
	--
	-- Template places are created with Workspace.SignalBehavior = Deferred, where
	-- a handler does not run when the event fires: it is queued and resumed at
	-- the next resumption point. Disconnect is documented to "drop all pending
	-- event handler invocations". A chunk that never yields therefore reaches the
	-- Disconnect below inside the same resumption cycle that queued every
	-- MessageOut, and all of it is thrown away, while a chunk that DOES yield
	-- crosses a resumption point mid-run and keeps some, which is why this fails
	-- intermittently rather than obviously. task.wait is itself a resumption
	-- point, so one is enough to flush the queue.
	--   create.roblox.com/docs/scripting/events/deferred
	--
	-- Yielding here is safe for the same reason writeSource's is: tool dispatch
	-- runs from onComplete at message_stop, after the stream has delivered
	-- everything.
	pcall(task.wait)
	-- ponytail: the listener comes down as soon as require returns, so output
	-- from a task the chunk spawned that errors LATER is still lost. Catching
	-- that needs a session-long buffer read on the next turn, see FuturePlans.
	if listener then
		local connection = listener :: RBXScriptConnection
		pcall(function()
			connection:Disconnect()
		end)
	end

	-- Destroy in every path, including a syntax error inside require.
	--
	-- Destroying the module does NOT stop a chunk that is still going: a required
	-- module's body runs on the requiring thread, so once the closure is running
	-- the instance is a dead handle and freeing it changes nothing. Killing the
	-- thread is a separate act, below.
	pcall(function()
		module:Destroy()
	end)

	-- Read here rather than at the deadline: the task.wait above gives the chunk
	-- one more frame, and a chunk that finishes in it has a result that calling
	-- this a timeout would throw away.
	local timedOut = not finished

	-- Cancel rather than abandon. A thread suspended on a WaitForChild that will
	-- never resolve otherwise stays parked for the session holding the chunk's
	-- upvalues, and every timed-out run leaves another one. cancel is the
	-- documented lever and was enough on its own here; close is the fallback for a
	-- refusal, checked by status because a refusal can return without erroring.
	if timedOut then
		pcall(task.cancel, thread)
		if coroutine.status(thread) ~= "dead" then
			pcall(coroutine.close, thread)
		end
	end

	-- Uncapped on purpose. Agent's forModel already caps every tool result against
	-- the same character budget a file read gets, and a second, much harsher line
	-- cap here only meant a print-heavy run came back cut at 40 lines with no way
	-- to ask for the rest — a run cannot be re-run narrowed the way `sed -n` can.
	local function appendSection(lines: { string }, heading: string, from: { string })
		if #from == 0 then
			return
		end
		table.insert(lines, heading)
		table.move(from, 1, #from, #lines + 1, lines)
	end

	-- Deliberately "during this call" and not "by your code": a playtest or
	-- another plugin printing at the same moment lands here too, and the heading
	-- must not claim an origin it cannot check.
	local function appendEscaped(lines: { string })
		appendSection(lines, "--- also printed during this call ---", escaped)
	end

	-- Before the ranOk check: on this path the chunk never returned, so ranOk is
	-- still its initial false and requireErr is nil, which would otherwise be
	-- reported as the error "nil".
	--
	-- The message names the cause rather than the symptom. "timed out" alone sends
	-- the agent looking for a slow loop, when what actually happened is a wait on
	-- something that edit mode is never going to provide: a LocalScript's
	-- LocalPlayer, a RemoteEvent's reply, an instance streamed in at runtime.
	if timedOut then
		local failure = if waited < RUN_TIMEOUT
			then { string.format("gave up after %gs in all — do less in one run", WORK_TIMEOUT) }
			else {
				string.format("gave up after %gs — suspended on a wait, not looping", RUN_TIMEOUT),
				"nothing runs here: LocalPlayer is nil, no events fire. WaitForChild(name, 1) returns nil instead of hanging",
			}
		appendEscaped(failure)
		return nil, table.concat(failure, "\n")
	end

	if not ranOk then
		-- A compile error never reaches the pcall inside the chunk, so it lands
		-- here with a line number counted from the top of the generated file.
		local message = tostring(requireErr):gsub(":(%d+):", function(digits)
			return ":" .. tostring((tonumber(digits) :: number) - PROLOGUE_LINES) .. ":"
		end)
		-- Carried on the failure path too: when a require blows up, what the
		-- module managed to print on the way down is usually the reason.
		local failure = { message }
		appendEscaped(failure)
		return nil, table.concat(failure, "\n")
	end

	if type(result) ~= "table" then
		return nil, "harness returned an unexpected value — did the code redefine `return`?"
	end

	-- Which of the modules this chunk required were served from a cache entry
	-- that predates an edit. Edit-mode require never re-runs a module, so those
	-- calls returned the OLD code and the run's result is about code that is no
	-- longer there, the silent wrong answer this whole thing exists to name.
	--
	-- Mark the first require of each module as we go: that is when the entry was
	-- populated. Anything already marked keeps its original mark.
	local stale: { string } = {}
	local now = os.time()
	for _, inst in ipairs(result.required or {}) do
		if typeof(inst) == "Instance" then
			local first = requiredAt[inst]
			if not first then
				requiredAt[inst] = now
			else
				local edited = Fs.mtime(inst)
				if edited and edited > first then
					stale[#stale + 1] = instancePath(inst)
				end
			end
		end
	end

	local lines: { string } = {}
	table.insert(lines, string.format("ran in %.2f ms", (result.elapsed or 0) * 1000))

	appendSection(lines, "--- output ---", result.out or {})
	appendEscaped(lines)

	-- ret is packed, so `return a, b` shows both and `return nil, "why"` shows
	-- the reason rather than just the nil. n is carried explicitly because a
	-- trailing nil is a real return value and # would not see it.
	local returned = result.ret or { n = 0 }
	if result.ok then
		if returned.n > 0 then
			local parts: { string } = {}
			for i = 1, returned.n do
				parts[i] = describe(returned[i])
			end
			table.insert(lines, "--- returned ---")
			table.insert(lines, table.concat(parts, ", "))
		end
	else
		local message = tostring(returned[1]):gsub(":(%d+):", function(digits)
			return ":" .. tostring((tonumber(digits) :: number) - PROLOGUE_LINES) .. ":"
		end)
		table.insert(lines, "--- error ---")
		table.insert(lines, message)
	end

	-- Last, so it reads as a caveat on everything above it rather than as part of
	-- the result. Absent entirely when nothing is stale.
	if #stale > 0 then
		-- Said ONCE, above the list, and without the engine lesson. This used to
		-- repeat a 45-word explanation of the module cache per stale entry, so
		-- three stale modules paid for it three times. What the caller needs is
		-- which paths are stale and what to call; WHY the cache behaves that way
		-- changes nothing it would do differently.
		table.insert(lines, "--- stale ---")
		table.insert(lines, "edited since this session first loaded them, so the run above used " ..
			"the old copy. the `reload` tool replaces them with fresh ones, for every later " ..
			"run too; `reload(<path>)` inside the chunk does one, for this run only:")
		for _, path in ipairs(stale) do
			table.insert(lines, "  " .. path)
		end
	end

	return table.concat(lines, "\n"), nil
end


-- Run a script by path. The ONLY way in from the tool.
--
-- There used to be a `code` parameter beside this one, and it was removed
-- because the model would not stop rebuilding this function inside it: read
-- `.Source`, loadstring it, pcall it, print the result. That hand-rolled version
-- is not merely wasteful, it is wrong. `.Source` is not the editor buffer, so a
-- file with unsaved edits gets tested in its old form and reports a pass. The
-- fix is not a better description, it is not offering the worse mechanism.
--
-- The source is inlined after the PROLOGUE, which is the point rather than an
-- accident: the file's own print/warn land in __out, an error on file line N
-- reports line N, and the require cache is never touched so there is no clone
-- and nothing to go stale. What it costs is `script`, which refers to the
-- generated module and not to the file, unavoidable either way since edit-mode
-- require cannot run a module twice without cloning it. The target's parent goes
-- through so that at least `script.Parent` is the file's own parent rather than
-- wherever the generated module happened to be parked; see runSource.
function Exec.run(self: any, path: string?): (string?, string?)
	if not path or path == "" then
		return nil, "run needs a path to a script. Write one to /ServerStorage/tmp first"
	end
	local target, resolveErr = self:resolve(path)
	if not target then return nil, resolveErr end
	if not isScript(target) then
		return nil, "not a script: " .. instancePath(target)
	end
	local source = getSource(target)
	if not source or source:match("^%s*$") then
		return nil, "empty script: " .. instancePath(target)
	end
	return runSource(self, source, target.Parent)
end

function Exec.selfTest(probeTerm: any): (boolean, string?)
	-- The line-offset invariant, and the cheapest check in this file. Every
	-- PROLOGUE entry is one physical line because PROLOGUE_LINES is #PROLOGUE and
	-- nothing else, a two-line entry shifts every error line number `run` ever
	-- reports, silently, and in the direction that sends the agent to edit the
	-- wrong line. Checked without executing anything, so it runs on every start.
	for index, entry in ipairs(PROLOGUE) do
		if entry:find("\n") then
			return false, string.format(
				"PROLOGUE entry %d spans more than one line, which breaks every reported error line",
				index)
		end
	end
	if PROLOGUE_LINES ~= #PROLOGUE then
		return false, "PROLOGUE_LINES no longer matches #PROLOGUE"
	end

	-- Everything past here needs code execution, which the user can switch off
	-- and which is deliberately NOT enabled to run it: that switch exists because `run`
	-- executes arbitrary Luau at plugin permission level, and a self-test that
	-- flips it on is a hole in the one guard the user actually opted into. So
	-- these are skipped when it is off rather than forced.
	--
	-- reload, end to end, in ONE chunk: require a module, change its source,
	-- require it again (edit-mode caches per instance, so this is still the OLD
	-- value: that IS the bug), then reload it and get the new one. "1/1/2" is the
	-- cache being real and reload defeating it, in a single assertion.
	if runGuard and runGuard() then
		local probe = Instance.new("ModuleScript")
		probe.Name = "AgentReloadProbe"
		probe.Source = "return 1"
		probe.Parent = ServerStorage
		local out, runErr = runSource(probeTerm, string.format([[
local m = game:GetService("ServerStorage"):FindFirstChild(%q)
local a = require(m)
m.Source = "return 2"
local b = require(m)
local c = reload(m)
return tostring(a) .. "/" .. tostring(b) .. "/" .. tostring(c)
]], probe.Name))
		probe:Destroy()
		if not out then
			return false, "reload probe failed to run: " .. tostring(runErr)
		end
		if not out:find("1/1/2", 1, true) then
			return false, "reload did not defeat the require cache — wanted 1/1/2 in:\n" .. out
		end

		-- run BY PATH, and the property that makes it worth having: the file's
		-- source is inlined where `code` would go, so an error on file line 2
		-- must still report line 2. If the PROLOGUE offset ever stops matching,
		-- this is where it shows up as a number rather than as the agent
		-- editing the wrong line.
		local byPath = Instance.new("ModuleScript")
		byPath.Name = "AgentRunPathProbe"
		-- Not a bare number: "ran in 0.07 ms" heads every result, so `find("7")`
		-- would pass whether or not the print ever landed.
		byPath.Source = "print(\"probe-printed\")\nerror(\"boom\")"
		byPath.Parent = ServerStorage
		local term = probeTerm
		local pathOut, pathErr = Exec.run(term, "/ServerStorage/" .. byPath.Name)
		local noPath = Exec.run(term, nil)
		byPath:Destroy()
		if not pathOut then
			return false, "run by path failed: " .. tostring(pathErr)
		end
		if not pathOut:find("probe-printed", 1, true) then
			return false, "run by path did not capture the file's own print:\n" .. pathOut
		end
		if not pathOut:find(":2: boom", 1, true) then
			return false, "run by path mis-mapped the error line — wanted :2: in:\n" .. pathOut
		end
		if noPath then
			return false, "run accepted a missing path"
		end

		-- Every value, not just the first. The nil in the middle is the point:
		-- `return nil, "why"` is the commonest shape in Luau and used to come
		-- back as nothing at all.
		local multi = runSource(term, "return 1, nil, \"three\"")
		if not multi or not multi:find("1, nil, three", 1, true) then
			return false, "run dropped values past the first:\n" .. tostring(multi)
		end

		-- A chunk that yields and comes back must still be read normally: the
		-- poll loop is the whole path here, and getting it wrong reports a
		-- perfectly good run as a timeout.
		local yielded = runSource(term, "task.wait(0.1)\nprint(\"after-yield\")\nreturn \"resumed\"")
		if not yielded or not yielded:find("after-yield", 1, true) or not yielded:find("resumed", 1, true) then
			return false, "a chunk that yielded and finished was not read back:\n" .. tostring(yielded)
		end

		-- And the deadline itself. Borrows RUN_TIMEOUT down rather than waiting
		-- the real one out, restored in both exits so a failure here does not
		-- leave every later run on a fractional budget.
		local saved = RUN_TIMEOUT
		RUN_TIMEOUT = 0.5
		-- An event that never fires, not WaitForChild. Both park the chunk forever, which
		-- is all this checks, but WaitForChild also makes the ENGINE print
		-- "Infinite yield possible" into the output five seconds later, long
		-- after the run was given up on: a warning about a probe, in the log the
		-- agent reads, every time the self-check runs.
		local hung, hungErr = runSource(term, "Instance.new(\"BindableEvent\").Event:Wait()")
		-- One that pauses is not waiting, however long it goes on, and nor is one
		-- whose module does. What ends those is the time for the whole run.
		local slow = Instance.new("ModuleScript")
		slow.Name = "AgentSlowProbe"
		slow.Source = "for _ = 1, 7 do task.wait(0.1) end return \"slow\""
		slow.Parent = ServerStorage
		local pausing, pausingErr = runSource(term, "for _ = 1, 7 do task.wait(0.1) end\nreturn require(game.ServerStorage.AgentSlowProbe)")
		slow:Destroy()
		local savedWork = WORK_TIMEOUT
		WORK_TIMEOUT = 0.3
		local endless, endlessErr = runSource(term, "while true do task.wait() end")
		RUN_TIMEOUT, WORK_TIMEOUT = saved, savedWork
		if not pausing or not pausing:find("slow", 1, true) then
			return false, "a chunk that pauses was taken for one that waits:\n" .. tostring(pausing or pausingErr)
		end
		if endless or not tostring(endlessErr):find("0.3s in all", 1, true) then
			return false, "an endless loop that pauses was not ended:\n" .. tostring(endless or endlessErr)
		end
		if hung then
			return false, "a chunk waiting on a child that never arrives returned success:\n" .. hung
		end
		if not tostring(hungErr):find("gave up", 1, true) then
			return false, "an endless wait did not report as timed out:\n" .. tostring(hungErr)
		end

		-- A chunk that never yields is stopped, on the line of its loop and with what
		-- it had printed. The loop has an end of its own, for when this is broken. One
		-- that pauses has a new budget after each, and no loop loses its meaning.
		local savedSpin = SPIN_TIMEOUT
		SPIN_TIMEOUT = 0.2
		local spun = runSource(term, "print(\"before\")\nlocal t = os.clock()\nwhile os.clock() - t < 2 do pcall(function() for _ = 1, 9 do end end) end")
		local paused = runSource(term, "local n = 0\nfor i = 1, 4 do\nlocal t = os.clock()\nrepeat local now = os.clock() until now - t > 0.1\nn += i task.wait() end\nfor _, v in { 1, 2 } do if v == 1 then continue end n += v end\nreturn \"n is \" .. n")
		SPIN_TIMEOUT = savedSpin
		if not spun or not spun:find("before", 1, true) or not spun:find(":3: stopped after 0.2s", 1, true) then
			return false, "a chunk that never yields was not stopped:\n" .. tostring(spun)
		end
		if not paused or not paused:find("n is 12", 1, true) then
			return false, "a chunk that pauses was not left alone:\n" .. tostring(paused)
		end

		-- script.Parent is the file's parent, not wherever the generated module
		-- was parked. This is the bug that started all of it: a sibling lookup
		-- that found ServerStorage and waited forever.
		local sibling = Instance.new("Folder")
		sibling.Name = "AgentSiblingProbe"
		sibling.Parent = ServerStorage
		local reader = Instance.new("ModuleScript")
		reader.Name = "AgentSiblingReader"
		reader.Source = "return script.Parent.Name"
		reader.Parent = sibling
		local sibOut, sibErr = Exec.run(term, "/ServerStorage/AgentSiblingProbe/AgentSiblingReader")
		sibling:Destroy()
		if not sibOut then
			return false, "sibling probe failed to run: " .. tostring(sibErr)
		end
		if not sibOut:find("AgentSiblingProbe", 1, true) then
			return false, "script.Parent was not the file's parent:\n" .. sibOut
		end
	end

	return true
end

return Exec
