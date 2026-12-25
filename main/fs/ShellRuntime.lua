--!optimize 2
-- Statement/pipeline/loop execution extracted from Shell. The command handlers
-- still own DataModel operations; this module owns shell state and byte streams.
local Syntax = require(script.Parent:WaitForChild("ShellSyntax"))
local Words = require(script.Parent:WaitForChild("ShellWords"))
local Builtins = require(script.Parent:WaitForChild("ShellBuiltins"))
local Runtime = {}

Runtime.COMMANDS = { ":", "true", "false", "printf", "read", "export", "unset", "local", "return", "break", "continue", "exit", "set", "shift", "eval",
	"declare", "typeset", "readonly", "shopt", "type", "let", "mapfile", "readarray", "xargs", "tee", "bash", "sh",
	"source", ".", "trap", "env", "timeout", "getopts", "sleep" }
-- Output is an ordered list of { fd, text } chunks rather than one stdout string
-- and one stderr string. Two strings cannot record that `echo a; cat missing;
-- echo b` wrote a, then the error, then b: replaying them stream by stream put
-- every diagnostic after every line of data, so the error appeared to come from
-- the last command rather than the middle one. Both streams reach the same
-- console, so the console needs the interleave and a pipe still takes fd 1 only.
local function result(out: string?, code: number?, err: string?): any
	local parts = {}
	if out ~= nil and out ~= "" then parts[#parts + 1] = { fd = 1, text = out } end
	if err ~= nil and err ~= "" then parts[#parts + 1] = { fd = 2, text = err } end
	return { parts = parts, code = code or 0 }
end

-- One stream read back out of an interleaved result.
local function text(r: any, fd: number): string
	local pieces = {}
	for _, part in ipairs(r.parts) do
		if part.fd == fd then pieces[#pieces + 1] = part.text end
	end
	return table.concat(pieces)
end
local function errorResult(err: any): any return result("", 2, "bash: " .. tostring(err) .. "\n") end
-- set's options, by letter and by name. -E is accepted and ignored: it extends
-- the ERR trap, and there are no traps.
local OPTIONS = { e = "errexit", u = "nounset", errexit = "errexit", nounset = "nounset", pipefail = "pipefail" }
-- shopt's, which last a line as well.
local SHOPTS = { dotglob = true, extglob = true, globstar = true, nullglob = true }
local SIGNALS = {}
for word in ("HUP INT QUIT ILL TRAP ABRT BUS FPE KILL USR1 SEGV USR2 PIPE ALRM TERM CHLD CONT STOP TSTP TTIN TTOU WINCH 1 2 3 6 9 13 14 15"):gmatch("%S+") do SIGNALS[word] = true end
-- What `sleep` may take of one line, in seconds, and what it has taken.
local MAX_SLEEP, slept = 120, 0
local KEYWORDS = {}
Runtime.KEYWORDS = KEYWORDS
for word in ("if then elif else fi for while until do done case esac in function time { } ! [[ ]]"):gmatch("%S+") do KEYWORDS[word] = true end
-- What bash runs from a file, for `type -t`. Everything else here is built in there too.
local FILES = {}
for word in ("awk basename bash cat chmod cmp column comm cp curl cut date diff dirname du egrep env fgrep file find git grep head ln ls md5sum mkdir mktemp mv nl paste readlink realpath rev rm rmdir sed seq sh sha1sum sha256sum shuf sort stat tac tail tee timeout touch tr tree uniq wc wget which whoami xargs"):gmatch("%S+") do FILES[word] = true end
-- [[ ]]'s operators, by how their right side is read.
local MATCHING = { ["="] = true, ["=="] = true, ["!="] = true }
local ARITHMETIC = { ["-eq"] = true, ["-ne"] = true, ["-lt"] = true, ["-le"] = true, ["-gt"] = true, ["-ge"] = true }
-- What only means something to the shell it is typed in, so xargs cannot start it.
local INTERNAL = { cd = true, read = true, export = true, unset = true, ["local"] = true, ["return"] = true,
	["break"] = true, ["continue"] = true, exit = true, set = true, shift = true, eval = true, command = true,
	source = true, ["."] = true, trap = true,
	declare = true, typeset = true, readonly = true, shopt = true, type = true, let = true, mapfile = true, readarray = true }
local function validName(name: string): boolean return name:match("^[%a_][%w_]*$") ~= nil end

-- POSIX special builtins. A prefix assignment in front of one PERSISTS after the
-- command, where in front of an ordinary command it is restored. The generic
-- restore ran for these too, so `C=temp export C=operand` put `outer` back --
-- undoing the operand that export itself had just written.
local SPECIAL = { [":"] = true, ["export"] = true, ["unset"] = true, ["local"] = true,
	["return"] = true, ["break"] = true, ["continue"] = true, ["exit"] = true }

-- A subshell and a pipeline stage each run in their own shell, so `exit`,
-- `return`, `break` and `continue` end THAT shell and go no further. Leaking the
-- flow outward made `( exit 5 ); echo after` swallow the rest of the line, which
-- is the one shape used to end a script early without ending the caller.
local function contained(r: any): any
	r.flow, r.levels = nil, nil
	return r
end
local function emit(parts: { any }, fd: number, value: string, budget: any)
	if value == "" then return end
	budget.bytes += #value
	if budget.bytes > budget.limit then error(string.format("shell output exceeds %d bytes", budget.limit), 0) end
	parts[#parts + 1] = { fd = fd, text = value }
end

-- Copy a result's chunks onto a buffer in the order they were written. `only`
-- keeps a single stream, which is what a non-final pipeline stage needs.
local function absorb(parts: { any }, r: any, budget: any, only: number?)
	for _, part in ipairs(r.parts) do
		if only == nil or part.fd == only then emit(parts, part.fd, part.text, budget) end
	end
end

-- PWD and OLDPWD are ordinary exported variables that `cd` maintains, as they
-- are in bash: `PWD=/fake` changes what `$PWD` reads without moving the shell,
-- and the next cd puts the real path back. Nothing outside the shell moves the
-- cwd, so the seed here cannot go stale.
local VERSION = { "3", "0", "1", "release", "x86_64-pc-linux-gnu" } -- after element 0, the 5
local function initialState(terminal: any): any
	return { vars = { HOME = "/", PWD = terminal:pwd(), BASH_VERSION = "5.3.0(1)-release", BASH_VERSINFO = "5", OPTIND = "1" },
		exported = { HOME = true, PWD = true },
		-- kinds: "map" and "integer", from declare -A and -i. fixed: readonly. fresh: what
		-- this line has declared.
		arrays = { BASH_VERSINFO = table.clone(VERSION) }, kinds = {}, fixed = {}, fresh = {},
		functions = {}, args = {}, status = 0, locals = {}, options = {} }
end

-- The whole array at once, from a table counted from 0.
local function setArray(state: any, name: string, values: { [any]: string })
	state.vars[name], values[0] = values[0], nil
	state.arrays[name] = values
end

-- A variable as `declare -p` and `set` show one.
local function described(state: any, name: string): string
	if not state.arrays[name] then return name .. "=" .. Builtins.quote(state.vars[name] or "") end
	local out = {}
	local indices, values = Words.elements(state, name)
	for at, index in ipairs(indices) do
		out[at] = "[" .. (tostring(index):find("^[%w_]+$") and index or Builtins.quote(index)) .. "]=\"" .. values[at]:gsub('[\\"$`]', "\\%0") .. '"'
	end
	return name .. "=(" .. table.concat(out, " ") .. ")"
end

local function fork(terminal: any): any
	local child = setmetatable(table.clone(terminal), getmetatable(terminal))
	local old = terminal.shellState
	child.shellState = {
		vars = table.clone(old.vars), arrays = table.clone(old.arrays), kinds = table.clone(old.kinds),
		fixed = table.clone(old.fixed), fresh = table.clone(old.fresh), exported = table.clone(old.exported), functions = table.clone(old.functions),
		args = table.clone(old.args), status = old.status, locals = {}, options = table.clone(old.options),
		name = old.name, sourcing = old.sourcing,
	}
	-- Function context crosses a fork: `local` and `return` are still valid in a
	-- subshell, a pipeline stage or a substitution written inside a function.
	-- Each scope's SAVE slots are copied, never shared, so a value the fork
	-- shadows cannot be restored over the parent's on the way out.
	for index, scope in ipairs(old.locals) do child.shellState.locals[index] = table.clone(scope) end
	return child
end

local function readLine(input: any, raw: boolean, delimiter: string): (string, boolean, { [number]: boolean })
	local out, escaped = {}, {}
	while input.at <= #input.text do
		local c = input.text:sub(input.at, input.at); input.at += 1
		if c == delimiter then return table.concat(out), true, escaped end
		if c == "\\" and not raw and input.at <= #input.text then
			c = input.text:sub(input.at, input.at); input.at += 1
			if c ~= "\n" then out[#out + 1] = c; escaped[#out] = true end
		else out[#out + 1] = c end
	end
	return table.concat(out), false, escaped
end

-- Does this node's STDOUT end up in a file? The output caps here exist to keep a
-- command from evicting the context window, and a file is not the context
-- window: see runList. `2>` is the wrong stream, `<` and `<<` are the wrong
-- direction, and `>&1` duplicates a descriptor rather than opening anything.
local function writesFile(node: any): boolean
	for _, redir in ipairs(node.redirects) do
		local op = redir.op
		if op:sub(1, 1) ~= "2" and op:find(">", 1, true) and not op:find("<", 1, true)
			and not op:find(">&", 1, true) then
			return true
		end
	end
	return false
end

-- `guarded` carries the caller's guard into a subshell or pipeline stage: inside
-- `( ... ) || x`, set -e is off all the way down.
local function execute(ast: any, terminal: any, api: any, budget: any, input: any, depth: number, guarded: boolean): any
	if depth > 32 then return errorResult("shell call depth exceeds 32") end
	local state = terminal.shellState
	local runList, runNode, dispatch
	local loopDepth, evals = 0, 0
	-- Above zero while something is testing the status, where set -e must not act.
	local guard = guarded and 1 or 0
	local function tick()
		budget.steps -= 1
		if budget.steps < 0 then error("shell execution budget exceeded (10000 steps); shorten the loop", 0) end
		api.breathe()
	end
	local context = {
		vars = state.vars, arrays = state.arrays, kinds = state.kinds, args = state.args, status = function() return state.status end,
		list = function(path, inside) return api.list(terminal, path, inside) end,
		exists = function(path) return terminal:resolve(path) ~= nil end,
	}
	context.diagnostics = {}
	context.capture = function(source, toFile)
		local child = fork(terminal)
		child.toFile = true
		if not toFile then child.shellState.options.errexit = nil end -- $( ) only, outside POSIX mode
		local captured = execute(Syntax.parse(source), child, api, budget, { text = "", at = 1 }, depth + 1, guard > 0)
		context.captureStatus = captured.code
		-- Only stdout is substituted; a diagnostic is never interpolated as a
		-- filename or an argument. It used to ABORT the line instead, which threw
		-- away everything the line had already printed:
		--     printf 'BEFORE\n'; X="$(cat missing)"; printf 'SURVIVED\n'
		-- printed neither BEFORE nor SURVIVED. That made `X=$(cmd)` unsafe for any
		-- command that might warn, and the loss was silent. The text is queued for
		-- the enclosing command's stderr instead, where bash puts it.
		local diagnostics = text(captured, 2)
		if diagnostics ~= "" then context.diagnostics[#context.diagnostics + 1] = diagnostics end
		return text(captured, 1)
	end
	-- <(cmd): the output as a file, under the name bash gives it, until the end of
	-- the statement that asked. A new table each time, so a fork's stay its own.
	context.file = function(source)
		local status = context.captureStatus
		local body = context.capture(source, true)
		context.captureStatus = status
		local files, fd = table.clone(terminal.files or {}), 63
		while files["/dev/fd/" .. fd] do fd -= 1 end
		local path = "/dev/fd/" .. fd
		files[path] = api.file(path, body)
		terminal.files = files
		return path
	end
	local function attempt(raw: string, mode: string?): { string }
		context.args, context.nounset, context.options = state.args, state.options.nounset, state.options
		context.name = state.name
		local ok, words = pcall(Words.expand, raw, context, mode)
		if ok then return words end
		if type(words) ~= "table" then error(words, 0) end
		context.fatal = words.fatal
		return {}
	end
	-- Every caller checks context.fatal next and returns fatal(). A throw would
	-- take the output the line has already printed down with it.
	local function expand(raw: string, mode: string?): { string }
		local ok, words = pcall(attempt, raw, mode)
		if ok then return words end
		context.fatal = tostring(words)
		return {}
	end
	local function fatal(): any
		local r = result("", 1, "bash: " .. context.fatal .. "\n")
		context.fatal, r.flow = nil, "exit"
		return r
	end
	-- What an expression in (( )), let or a for (( )) comes to. Nil when it cannot be
	-- worked out, with the reason on stderr, or when the caller has to stop.
	local function compute(source: string, label: string): number?
		local ok, words = pcall(attempt, "$((" .. source .. "))", "assignment")
		if ok then return not context.fatal and tonumber(words[1]) or nil end
		context.diagnostics[#context.diagnostics + 1] = "bash: " .. label .. ": " .. tostring(words) .. "\n"
		return nil
	end
	local function subscript(source: string): number
		return tonumber(expand("$((" .. source .. "))", "assignment")[1]) or 0
	end
	-- What is between the brackets of name[...]: a map's key as text, or an index.
	local function place(name: string, source: string): any
		if state.kinds[name] == "map" then return table.concat(expand(source, "assignment")) end
		return subscript(source)
	end
	-- A value as `name` holds it: worked out first when declare -i says so.
	local function valued(name: string, value: string): string
		return state.kinds[name] == "integer" and tostring(subscript(value)) or value
	end
	-- Runs something that can end the shell, for the caller to check context.fatal.
	local function store(name: string, index: any, value: string?)
		local ok, err = pcall(Words.store, state, name, index, value)
		if not ok then context.fatal = type(err) == "table" and err.fatal or tostring(err) end
	end
	-- The elements of name=( ... ), or of name+=( ... ), which go after what is there.
	local function elements(name: string, items: { any }, append: boolean?, map: boolean): { [any]: string }
		local values, at, loose = {}, 0, {}
		if append then
			values = table.clone(state.arrays[name] or {})
			if not map then
				values[0] = state.vars[name]
				local indices = Words.elements(state, name)
				at = (indices[#indices] or -1) + 1
			end
		end
		for _, item in ipairs(items) do
			local key, value = item.raw:match("^(%b[])=(.*)$")
			if key then
				key = key:sub(2, -2)
				local index = map and table.concat(expand(key, "assignment")) or subscript(key)
				values[index] = table.concat(expand(value, "assignment"))
				if not map then at = index + 1 end
			else
				for _, word in ipairs(expand(item.raw)) do
					if map then loose[#loose + 1] = word else values[at] = word; at += 1 end
				end
			end
			if context.fatal then break end
		end
		-- A map takes `key value key value` too.
		for index = 1, #loose, 2 do values[loose[index]] = loose[index + 1] or "" end
		return values
	end
	local builtin
	function builtin(argv: { string }, stream: any): any?
		local cmd = argv[1]
		if cmd == "true" or cmd == ":" then return result() end
		if cmd == "false" then return result("", 1) end
		if cmd == "printf" then
			local name, args = nil, argv
			if argv[2] == "-v" then
				name = argv[3]
				if not name or not validName(name) then return errorResult("printf -v requires a variable name") end
				args = { "printf" }; table.move(argv, 4, #argv, 2, args)
			end
			local out, err, code = Builtins.printf(args)
			if name then state.vars[name] = out; out = "" end
			return result(out, code or (err and 1 or 0), err and err .. "\n" or nil)
		end
		if cmd == "read" then
			local at, raw, delimiter, array = 2, false, "\n", nil
			while argv[at] and argv[at]:sub(1, 1) == "-" do
				local letters = argv[at]:sub(2); at += 1
				if letters == "-" then break end
				while letters ~= "" do
					local letter = letters:sub(1, 1); letters = letters:sub(2)
					if letter == "r" then raw = true
					elseif letter == "d" or letter == "p" or letter == "a" then
						-- -p's prompt is for a terminal, and there is never one.
						local value = letters
						if value == "" then value = argv[at]; at += 1 end
						if not value then return errorResult("read: -" .. letter .. " requires an argument") end
						if letter == "d" then delimiter = value == "" and "\0" or value:sub(1, 1) end
						if letter == "a" then array = value end
						letters = ""
					else return errorResult("read: unsupported option -" .. letter) end
				end
			end
			local names = {}; table.move(argv, at, #argv, 1, names)
			for _, name in ipairs(names) do if not validName(name) then return errorResult("read: invalid variable " .. name) end end
			local line, terminated, escaped = readLine(stream, raw, delimiter)
			if array and not validName(array) then return errorResult("read: invalid variable " .. array) end
			if #names == 0 and not array then state.vars.REPLY = line
			else
				local ifs = state.vars.IFS
				if ifs == nil then ifs = " \t\n" end
				local position = 1
				local function separator(position)
					return position <= #line and not escaped[position] and ifs:find(line:sub(position, position), 1, true)
				end
				local function whitespace(position)
					return separator(position) and line:sub(position, position):find("[ \t\n]")
				end
				if array then
					local values, count = {}, 0
					while whitespace(position) do position += 1 end
					while position <= #line do
						local start = position
						while position <= #line and not separator(position) do position += 1 end
						values[count] = line:sub(start, position - 1); count += 1
						while whitespace(position) do position += 1 end
						if separator(position) then position += 1 end
						while whitespace(position) do position += 1 end
					end
					setArray(state, array, values)
					return result("", terminated and 0 or 1)
				end
				for index, name in ipairs(names) do
					while whitespace(position) do position += 1 end
					local start = position
					if index == #names then
						local finish = #line
						while finish >= start and whitespace(finish) do finish -= 1 end
						-- A single remaining field loses its delimiter. With multiple
						-- fields, read assigns the unsplit remainder to the last name.
						local fieldEnd = start
						while fieldEnd <= finish and not separator(fieldEnd) do fieldEnd += 1 end
						local nextField = fieldEnd
						while whitespace(nextField) do nextField += 1 end
						if separator(nextField) then nextField += 1 end
						while whitespace(nextField) do nextField += 1 end
						if nextField > finish then finish = fieldEnd - 1 end
						state.vars[name] = line:sub(start, finish)
					else
						while position <= #line and not separator(position) do position += 1 end
						state.vars[name] = line:sub(start, position - 1)
						while whitespace(position) do position += 1 end
						if separator(position) then position += 1 end
					end
				end
			end
			return result("", terminated and 0 or 1)
		end
		if cmd == "mapfile" or cmd == "readarray" then
			local at, trim, delimiter, limit, skip = 2, false, "\n", 0, 0
			while argv[at] and argv[at]:find("^%-.") do
				local letters = argv[at]:sub(2); at += 1
				if letters == "-" then break end
				while letters ~= "" do
					local letter = letters:sub(1, 1); letters = letters:sub(2)
					if letter == "t" then trim = true; continue end
					if not letter:find("[dns]") then return errorResult(cmd .. ": unsupported option -" .. letter .. " — it takes -t, -d, -n and -s") end
					local value = letters
					if value == "" then value = argv[at]; at += 1 end
					letters = ""
					if not value or letter ~= "d" and not value:find("^%d+$") then return errorResult(cmd .. ": -" .. letter .. " requires " .. (letter == "d" and "an argument" or "a number")) end
					if letter == "d" then delimiter = value == "" and "\0" or value:sub(1, 1)
					elseif letter == "n" then limit = tonumber(value) :: number else skip = tonumber(value) :: number end
				end
			end
			local name = argv[at] or "MAPFILE"
			if not validName(name) then return errorResult(cmd .. ": invalid variable " .. name) end
			local values, count = {}, 0
			while stream.at <= #stream.text and (limit == 0 or count < limit) do
				local finish = stream.text:find(delimiter, stream.at, true)
				local line = stream.text:sub(stream.at, (finish or #stream.text + 1) - (trim and 1 or 0))
				stream.at = (finish or #stream.text) + 1
				if skip > 0 then skip -= 1 else values[count] = line; count += 1 end
			end
			setArray(state, name, values)
			return result()
		end
		if cmd == "let" then
			if #argv < 2 then return errorResult("let: expression expected") end
			local value = nil
			for at = 2, #argv do
				local ok, answer = pcall(Words.arithmetic, argv[at], state, 0, state.options.nounset)
				if not ok then
					if type(answer) == "table" then context.fatal = answer.fatal; return fatal() end
					return result("", 1, "bash: let: " .. tostring(answer) .. "\n")
				end
				value = answer
			end
			return result("", value == 0 and 1 or 0)
		end
		if Syntax.DECLARES[cmd] then
			local letters, at = {}, 2
			while argv[at] and argv[at]:find("^[-+].") do
				local word = argv[at]; at += 1
				if word == "--" then break end
				for letter in word:sub(2):gmatch(".") do
					if word:sub(1, 1) == "+" or not ("aAgiprx"):find(letter, 1, true) then
						-- Ends the line: what follows would run on a variable of another kind.
						local r = errorResult(cmd .. ": " .. word:sub(1, 1) .. letter
							.. " is not supported, so nothing after it ran; -a, -A, -g, -i, -p, -r and -x are")
						r.flow = "exit"; return r
					end
					letters[letter] = true
				end
			end
			if cmd == "local" and #state.locals == 0 then return errorResult("local: only valid in a function") end
			if #argv < at then
				local lines = {}
				for name in pairs(cmd == "local" and state.locals[#state.locals] or cmd == "readonly" and state.fixed
					or (cmd == "export" or letters.x) and state.exported or state.vars) do
					lines[#lines + 1] = cmd .. " " .. described(state, name)
				end
				table.sort(lines); return result(#lines > 0 and table.concat(lines, "\n") .. "\n" or "")
			end
			if letters.p then
				local lines, r = {}, result()
				for index = at, #argv do
					local name = argv[index]
					if state.vars[name] == nil and not state.arrays[name] then
						emit(r.parts, 2, "bash: " .. cmd .. ": " .. name .. ": not found\n", budget); r.code = 1; continue
					end
					local kind = state.kinds[name] == "map" and "A" or state.arrays[name] and "a" or state.kinds[name] and "i"
						or state.exported[name] and "x" or "-"
					lines[#lines + 1] = "declare -" .. kind .. " " .. (state.arrays[name] and described(state, name)
						or name .. '="' .. state.vars[name]:gsub('[\\"$`]', "\\%0") .. '"')
				end
				if #lines > 0 then emit(r.parts, 1, table.concat(lines, "\n") .. "\n", budget) end
				return r
			end
			-- In a function declare is local too; anywhere else it only sets what it is given.
			local scope = (cmd == "local" or cmd ~= "export" and cmd ~= "readonly" and not letters.g)
				and state.locals[#state.locals] or nil
			for index = at, #argv do
				local name, value = argv[index]:match("^([%a_][%w_]*)=(.*)$")
				name = name or argv[index]
				if not validName(name) then return errorResult(cmd .. ": invalid variable " .. name) end
				if state.fixed[name] then return result("", 1, "bash: " .. cmd .. ": " .. name .. ": readonly variable\n") end
				if scope then
					if scope[name] == nil then
						scope[name] = { state.vars[name], state.exported[name], state.arrays[name], state.kinds[name], state.fixed[name] }
					end
					-- `local X` DECLARES X unset for the function, it does not leave the
					-- caller's value showing. Without this `local count` read the outer
					-- count and a function that meant to start from nothing did not.
					state.vars[name], state.arrays[name], state.kinds[name] = nil, nil, nil
				elseif (letters.A or letters.a) and not state.fresh[name] then
					-- Variables outlive a line here and a script does not expect that: the
					-- counts of its last run are not where `declare -A counts` starts.
					state.vars[name], state.arrays[name], state.kinds[name] = nil, nil, nil
				end
				state.fresh[name] = true
				if letters.A or letters.a then
					local kind = letters.A and "map" or nil
					if state.arrays[name] and state.kinds[name] ~= kind then
						return result("", 1, "bash: " .. cmd .. ": " .. name .. ": cannot convert one kind of array to the other\n")
					end
					state.kinds[name], state.arrays[name] = kind, state.arrays[name] or {}
				elseif letters.i then state.kinds[name] = "integer" end
				if value ~= nil then
					value = valued(name, value)
					if context.fatal then return fatal() end
					state.vars[name] = value
				end
				if cmd == "export" or letters.x then state.exported[name] = true end
				if cmd == "readonly" or letters.r then state.fixed[name] = true end
			end
			return result()
		end
		if cmd == "shopt" then
			local set, quiet, at = nil, false, 2
			while argv[at] and argv[at]:find("^%-.") do
				for letter in argv[at]:sub(2):gmatch(".") do
					if letter == "s" or letter == "u" then set = letter == "s" elseif letter == "q" then quiet = true
					else return errorResult("shopt: unsupported option -" .. letter) end
				end
				at += 1
			end
			local names, lines, code = {}, {}, 0
			table.move(argv, at, #argv, 1, names)
			if #names == 0 then for name in pairs(SHOPTS) do names[#names + 1] = name end; table.sort(names) end
			for _, name in ipairs(names) do
				if not SHOPTS[name] then
					local r = errorResult("shopt: " .. name .. " is not supported, so nothing after it ran; dotglob, extglob, globstar and nullglob are")
					r.flow = "exit"; return r
				end
				if set ~= nil and #argv >= at then state.options[name] = set or nil
				else
					if not state.options[name] then code = 1 end
					if not quiet then lines[#lines + 1] = string.format("%-20s\t%s\n", name, state.options[name] and "on" or "off") end
				end
			end
			return result(table.concat(lines), #argv >= at and code or 0)
		end
		if cmd == "type" then
			local word, at = false, 2
			while argv[at] and argv[at]:find("^%-.") do
				for letter in argv[at]:sub(2):gmatch(".") do
					if letter == "t" then word = true
					elseif not letter:find("[apPf]") then return errorResult("type: unsupported option -" .. letter) end
				end
				at += 1
			end
			local r = result()
			for index = at, #argv do
				local name = argv[index]
				local kind = KEYWORDS[name] and "keyword" or state.functions[name] and "function" or nil
				if not kind and api.command(terminal, { "command", "-v", name }, nil, stream).code == 0 then
					kind = FILES[name] and "file" or "builtin"
				end
				if not kind then
					r.code = 1
					if not word then emit(r.parts, 2, "bash: type: " .. name .. ": not found\n", budget) end
				elseif word then emit(r.parts, 1, kind .. "\n", budget)
				else
					emit(r.parts, 1, name .. " is a " .. (kind == "keyword" and "shell keyword" or kind == "function" and kind or "shell builtin") .. "\n", budget)
				end
			end
			return r
		end
		if cmd == "set" then
			if #argv == 1 then
				local lines = {}
				for name in pairs(state.vars) do lines[#lines + 1] = described(state, name) end
				for name in pairs(state.arrays) do if state.vars[name] == nil then lines[#lines + 1] = described(state, name) end end
				table.sort(lines); return result(table.concat(lines, "\n") .. "\n")
			end
			local at = 2
			while argv[at] and argv[at] ~= "--" and argv[at]:match("^[-+].") do
				local sign, letters = argv[at]:sub(1, 1), argv[at]:sub(2); at += 1
				for letter in letters:gmatch(".") do
					local name = letter
					if letter == "o" then name = argv[at] or ""; at += 1 end
					if letter == "E" then continue end
					if not OPTIONS[name] or (letter == "o" and #name == 1) then
						-- Ends the line, where bash would carry on: a script that asked
						-- for a safety net must not run on without one.
						local r = errorResult("set: " .. sign .. letter .. (letter == "o" and " " .. name or "")
							.. " is not supported, so nothing after it ran; -e, -u and -o pipefail are")
						r.flow = "exit"; return r
					end
					state.options[OPTIONS[name]] = sign == "-" or nil
				end
			end
			if argv[at] then
				if argv[at] == "--" then at += 1 end
				state.args = {}; table.move(argv, at, #argv, 1, state.args)
			end
			return result()
		end
		if cmd == "shift" then
			local at = argv[2] == "--" and 3 or 2
			local count = tonumber(argv[at] or "1")
			if #argv > at or not count or count % 1 ~= 0 then
				return errorResult("shift: " .. (#argv > at and "too many arguments" or argv[at] .. ": numeric argument required"))
			end
			if count < 0 then return result("", 1, "bash: shift: " .. count .. ": shift count out of range\n") end
			-- More than there are shifts nothing, and only the status says so.
			if count > #state.args then return result("", 1) end
			state.args = table.move(state.args, count + 1, #state.args, 1, {})
			return result()
		end
		-- In this scope, not a child's: its assignments, its `return` and its `break`
		-- belong to the line that called it.
		if cmd == "eval" then
			local at = argv[2] == "--" and 3 or 2
			if at == 2 and argv[2] and argv[2]:find("^%-.") then return errorResult("eval: " .. argv[2] .. ": invalid option") end
			local ok, list = pcall(Syntax.parse, table.concat(argv, " ", at))
			if not ok then return errorResult("eval: " .. tostring(list)) end
			if #list == 0 then return result() end
			if evals >= 32 then return errorResult("eval depth exceeds 32") end
			evals += 1
			local answer = runList(list, stream)
			evals -= 1
			return answer
		end
		if cmd == "source" or cmd == "." then
			local path = argv[2]
			if not path then return errorResult(cmd .. ": filename argument required") end
			local body, err = api.read(terminal, path)
			if not body then return result("", 1, "bash: " .. path .. ": " .. tostring(err) .. "\n") end
			local ok, list = pcall(Syntax.parse, body)
			if not ok then return errorResult(path .. ": " .. tostring(list)) end
			if evals >= 32 then return errorResult(cmd .. " depth exceeds 32") end
			-- Arguments of its own only when it is given some.
			local args = state.args
			if argv[3] then state.args = table.move(argv, 3, #argv, 1, {}) end
			evals += 1; state.sourcing = (state.sourcing or 0) + 1
			local answer = #list == 0 and result() or runList(list, stream)
			evals -= 1; state.sourcing -= 1
			if argv[3] then state.args = args end
			if answer.flow == "return" then answer.flow = nil end
			return answer
		end
		if cmd == "getopts" then
			local letters, name = argv[2], argv[3]
			if not name then return result("", 2, "getopts: usage: getopts optstring name [arg ...]\n") end
			for _, target in ipairs({ name, "OPTIND", "OPTARG" }) do
				if not validName(target) or state.fixed[target] then return errorResult("getopts: cannot assign to " .. target) end
			end
			local words = argv[4] and table.move(argv, 4, #argv, 1, {}) or state.args
			local index = tonumber(state.vars.OPTIND) or 1
			local word = words[index]
			-- Where it is inside `-abc`, which OPTIND alone cannot say.
			local spot = state.getopts
			local at = spot and spot.index == index and spot.word == word and spot.at or 2
			state.vars.OPTARG = nil
			if not word or at == 2 and (not word:find("^%-.") or word == "--") then
				state.vars.OPTIND = tostring(word == "--" and index + 1 or index)
				state.vars[name], state.getopts = "?", nil
				return result("", 1)
			end
			local letter, silent, err = word:sub(at, at), letters:sub(1, 1) == ":", ""
			local known = letter ~= ":" and letters:find(letter, 1, true)
			local found, last = letter, at >= #word
			if not known then
				found = "?"
				if silent then state.vars.OPTARG = letter else err = "bash: illegal option -- " .. letter .. "\n" end
			elseif letters:sub(known + 1, known + 1) == ":" then
				if not last then state.vars.OPTARG = word:sub(at + 1); last = true
				elseif words[index + 1] then index += 1; state.vars.OPTARG = words[index]
				elseif silent then found = ":"; state.vars.OPTARG = letter
				else found = "?"; err = "bash: option requires an argument -- " .. letter .. "\n" end
			end
			if last then index += 1 end
			state.getopts = not last and { index = index, word = word, at = at + 1 } or nil
			state.vars.OPTIND, state.vars[name] = tostring(index), found
			return result("", 0, err)
		end
		-- The shell runs nothing in the background, but what a script left running
		-- goes on. A line may wait for MAX_SLEEP in all, so a loop that polls ends.
		if cmd == "sleep" then
			if not argv[2] then return errorResult("sleep: missing operand") end
			local seconds = 0
			for at = 2, #argv do
				local number, unit = argv[at]:match("^(%d*%.?%d+)([smhd]?)$")
				if not number then return errorResult("sleep: invalid time interval '" .. argv[at] .. "'") end
				seconds += tonumber(number) :: number * (({ m = 60, h = 3600, d = 86400 } :: any)[unit] or 1)
			end
			local allowed = math.min(seconds, MAX_SLEEP - slept)
			slept += allowed
			-- Not from inside a gsub, which cannot be left: $(sleep 1) in some words.
			if allowed > 0 and coroutine.isyieldable() and task then task.wait(allowed) end
			if allowed < seconds then
				local r = errorResult("sleep: a line may wait for " .. MAX_SLEEP .. "s in all, so nothing after it ran")
				r.flow = "exit"; return r
			end
			return result()
		end
		if cmd == "trap" then
			local at = argv[2] == "--" and 3 or 2
			if not argv[at] or argv[at] == "-p" then
				return result(state.trap and "trap -- '" .. state.trap:gsub("'", "'\\''") .. "' EXIT\n" or "")
			end
			local action, names = argv[at], table.move(argv, at + 1, #argv, 1, {})
			if #names == 0 then action, names = "-", { action } end
			for _, name in ipairs(names) do
				local signal = name:upper():gsub("^SIG", "")
				if signal == "EXIT" or signal == "0" then state.trap = action ~= "-" and action or nil
				elseif signal == "ERR" or signal == "DEBUG" or signal == "RETURN" then
					return result("", 1, "bash: trap: " .. signal .. " is not supported here, only EXIT\n")
				elseif not SIGNALS[signal] then
					return result("", 1, "bash: trap: " .. name .. ": invalid signal specification\n")
				end -- Nothing here sends a signal, so what one would do never happens.
			end
			return result()
		end
		if cmd == "env" or cmd == "timeout" then
			local at, child = 2, fork(terminal)
			local inner = child.shellState
			if cmd == "timeout" then
				while argv[at] and argv[at]:find("^%-.") do
					if argv[at] == "-k" or argv[at] == "-s" then at += 1 end
					at += 1
				end
				local limit = argv[at] or ""
				if not limit:find("^%d*%.?%d+[smhd]?$") then return result("", 125, "timeout: invalid time interval '" .. limit .. "'\n") end
				at += 1
				-- Everything here has a limit already, and nothing can stop a command from outside.
				if not argv[at] then return result("", 125, "timeout: requires a command to run\n") end
			else
				local function drop(name: string)
					inner.vars[name], inner.arrays[name], inner.exported[name] = nil, nil, nil
				end
				while argv[at] do
					local word = argv[at]
					local name, value = word:match("^([%a_][%w_]*)=(.*)$")
					if name then drop(name); inner.vars[name], inner.exported[name] = value, true
					elseif word == "-i" or word == "-" then for exported in pairs(inner.exported) do drop(exported) end
					elseif word == "-u" then at += 1; drop(argv[at] or "")
					elseif word:find("^%-") then return result("", 125, "env: unsupported option " .. word .. " — env takes -i and -u\n")
					else break end
					at += 1
				end
				if not argv[at] then
					local rows = {}
					for name in pairs(inner.exported) do
						if inner.vars[name] then rows[#rows + 1] = name .. "=" .. inner.vars[name] .. "\n" end
					end
					table.sort(rows)
					return result(table.concat(rows))
				end
			end
			if INTERNAL[argv[at]] then
				return result("", 127, cmd .. ": " .. argv[at] .. " is part of the shell, not a command to run — use `sh -c`\n")
			end
			inner.functions = {}
			local words = {}
			for index = at, #argv do words[#words + 1] = Builtins.quote(argv[index]) end
			return contained(execute(Syntax.parse(table.concat(words, " ")), child, api, budget, stream, depth + 1, guard > 0))
		end
		if cmd == "tee" then
			local append, at = false, 2
			while argv[at] and argv[at]:find("^%-.") do
				local word = argv[at]; at += 1
				if word == "--" then break end
				if word == "-a" or word == "--append" then append = true
				else return errorResult("tee: unsupported option " .. word .. " — tee takes -a") end
			end
			if not stream.connected then return errorResult("tee: requires piped input") end
			local input = stream.text:sub(stream.at); stream.at = #stream.text + 1
			local r = result(input)
			r.preserveNewline = stream.preserveNewline == true
			for index = at, #argv do
				local path = argv[index]
				if path == "/dev/null" then continue end
				if path == "/dev/stdout" or path == "/dev/stderr" then
					emit(r.parts, path == "/dev/stdout" and 1 or 2, input, budget)
					continue
				end
				local err, note = api.write(terminal, path, input, append)
				if err then r.code = 1; emit(r.parts, 2, "tee: " .. err .. "\n", budget)
				elseif note then emit(r.parts, 2, note .. "\n", budget) end
			end
			return r
		end
		-- A shell of its own: it gets the exported variables and none of the
		-- functions or options, and nothing it does to either comes back.
		if cmd == "bash" or cmd == "sh" then
			local options, at, inline = {}, 2, false
			while argv[at] and argv[at]:find("^%-.") do
				local letters = argv[at]:sub(2); at += 1
				if letters == "-" then break end
				for letter in letters:gmatch(".") do
					local name = letter
					if letter == "o" then name = argv[at] or ""; at += 1 end
					if letter == "c" then inline = true
					elseif OPTIONS[name] then options[OPTIONS[name]] = true
					elseif letter ~= "l" and letter ~= "i" then
						return errorResult(cmd .. ": unsupported option -" .. letter .. (letter == "o" and " " .. name or "")
							.. " — " .. cmd .. " takes -c, -e, -u and -o pipefail")
					end
				end
			end
			local source, name, input = argv[at], cmd, stream
			if inline then
				if not source then return errorResult(cmd .. ": -c requires the commands to run") end
				at += 1; name = argv[at] or name
			elseif source then
				local body, err = api.read(terminal, source)
				if not body then return result("", 127, cmd .. ": " .. tostring(err) .. "\n") end
				source, name = body, source
			elseif stream.connected then
				source = stream.text:sub(stream.at); stream.at = #stream.text + 1
				input = { text = "", at = 1, connected = true }
			else return errorResult(cmd .. ": there is no interactive shell to open — use `" .. cmd .. " -c 'commands'`") end
			local ok, list = pcall(Syntax.parse, source)
			if not ok then return errorResult(cmd .. ": " .. tostring(list)) end
			local child = fork(terminal)
			local inner = child.shellState
			for variable in pairs(inner.vars) do
				if not inner.exported[variable] or inner.arrays[variable] then inner.vars[variable] = nil end
			end
			inner.arrays, inner.kinds, inner.fixed, inner.fresh = {}, {}, {}, {}
			inner.functions, inner.locals, inner.options, inner.sourcing = {}, {}, options, nil
			inner.vars.BASH_VERSION = "5.3.0(1)-release"
			inner.vars.BASH_VERSINFO, inner.arrays.BASH_VERSINFO = "5", table.clone(VERSION)
			if source and not inline and name ~= cmd then inner.vars.BASH_SOURCE, inner.arrays.BASH_SOURCE = name, {} end
			inner.name, inner.args = name, table.move(argv, at + 1, #argv, 1, {})
			return contained(execute(list, child, api, budget, input, depth + 1, false))
		end
		if cmd == "xargs" then
			local options, command = Builtins.xargsOptions(argv)
			if not options then return result("", 1, "xargs: " .. command .. "\n") end
			local input, err
			if options.a then
				input, err = api.read(terminal, options.a)
				if not input then return result("", 1, "xargs: " .. tostring(err) .. "\n") end
			elseif stream.connected then input = stream.text:sub(stream.at); stream.at = #stream.text + 1
			else return errorResult("xargs: requires piped input") end
			local groups, splitErr = Builtins.xargsGroups(input, options)
			if not groups then return result("", 1, "xargs: " .. tostring(splitErr) .. "\n") end
			local r, prose = result(), nil
			for _, items in ipairs(groups) do
				tick()
				local words = table.clone(command)
				if options.I then
					for index, word in ipairs(words) do words[index] = table.concat(word:split(options.I), items[1]) end
				else table.move(items, 1, #items, #words + 1, words) end
				if options.t then emit(r.parts, 2, table.concat(words, " ") .. "\n", budget) end
				if INTERNAL[words[1]] then
					emit(r.parts, 2, "xargs: " .. words[1] .. " is part of the shell, not a command to run — use `sh -c`\n", budget)
					r.code = 127; break
				end
				-- The items were the input, so what it runs has none left to read.
				local source = options.a and stream or { text = "", at = 1, connected = true }
				local answer = builtin(words, source) or dispatch(words, source)
				absorb(r.parts, answer, budget)
				prose = answer.prose or prose
				if answer.code == 126 or answer.code == 127 then r.code = answer.code; break end
				if answer.code == 255 then
					emit(r.parts, 2, "xargs: " .. words[1] .. ": exited with status 255; aborting\n", budget)
					r.code = 124; break
				end
				if answer.code ~= 0 then r.code = 123 end
			end
			if #r.parts == 0 then r.prose = prose end
			return r
		end
		if cmd == "unset" then
			local start, functions = 2, false
			if argv[start] == "-f" then functions = true; start += 1 elseif argv[start] == "-v" or argv[start] == "--" then start += 1 end
			for at = start, #argv do
				local name, key = argv[at], nil
				if not functions then
					name, key = argv[at]:match("^([%a_][%w_]*)(%b[])$")
					name = name or argv[at]
				end
				if not validName(name) then return errorResult("unset: invalid name " .. name) end
				if functions then state.functions[name] = nil
				elseif state.fixed[name] then return result("", 1, "bash: unset: " .. name .. ": cannot unset: readonly variable\n")
				elseif key and key ~= "[@]" and key ~= "[*]" then
					local index = Words.index(state, name, place(name, key:sub(2, -2)))
					if context.fatal then return fatal() end
					if not index then return result("", 1, "bash: unset: " .. key .. ": bad array subscript\n") end
					if Words.element(state, name, index) ~= nil then Words.store(state, name, index, nil) end
				else state.vars[name], state.exported[name], state.arrays[name], state.kinds[name] = nil, nil, nil, nil end
			end
			return result()
		end
		if cmd == "return" or cmd == "exit" then
			if cmd == "return" and #state.locals == 0 and (state.sourcing or 0) == 0 then
				return errorResult("return: only valid in a function or a sourced script")
			end
			local code = argv[2] and tonumber(argv[2]) or state.status
			if #argv > 2 or not code or code % 1 ~= 0 then return errorResult(cmd .. ": requires an integer status") end
			local r = result("", code % 256); r.flow = cmd; return r
		end
		if cmd == "break" or cmd == "continue" then
			local levels = argv[2] and tonumber(argv[2]) or 1
			if loopDepth == 0 then return errorResult(cmd .. ": only valid in a loop") end
			if #argv > 2 or not levels or levels < 1 or levels % 1 ~= 0 then return errorResult(cmd .. ": requires a positive loop count") end
			local r = result(); r.flow, r.levels = cmd, math.min(levels, loopDepth); return r
		end
		return nil
	end

	-- One of the command table's own, with whatever of the stream it asks for.
	function dispatch(argv: { string }, stream: any): any
	local stdin = stream.connected and stream.text:sub(stream.at) or nil
	local files = terminal.files
	for _, name in ipairs({ "-", "/dev/stdin" }) do
		if stdin and table.find(argv, name, 2) then
			terminal.files = table.clone(terminal.files or {})
			terminal.files[name] = api.file(name, stdin)
		end
	end
	-- Set by whatever reads it. Going by the command's name instead ended
	-- `while read f; do grep x "$f"; done` after one file.
	terminal.stdinRead = false
	local answer = api.command(terminal, argv, stdin, stream)
	terminal.files = files
	if terminal.stdinRead then stream.at = #stream.text + 1 end
	-- ponytail: a handler returns its whole stdout and its whole stderr, so
	-- ONE command's two streams still concatenate rather than interleave.
	-- Ceiling: per-command ordering. Upgrade path is handlers writing chunks.
	local converted = result(answer.out, answer.code, answer.err)
	converted.prose, converted.preserveNewline = answer.prose, answer.preserveNewline
	return converted
	end

	local function simple(node: any, stream: any): any
		local assignments, argv: any, first = {}, {}, 1
		context.captureStatus = nil
		while node.words[first] do
			local name, place, append, raw = Syntax.assignment(node.words[first].raw)
			if not name then break end
			assignments[#assignments + 1] = { name = name, place = place, append = append, raw = raw, items = node.words[first].items }
			first += 1
		end
		local declared = {} -- the arrays of `local a=( ... )`, to fill once it has run
		for at = first, #node.words do
			local word = node.words[at]
			-- export/local assignment operands do not undergo splitting or globbing.
			local name, _, append = nil, nil, nil
			if Syntax.DECLARES[argv[1]] then name, _, append = Syntax.assignment(word.raw) end
			if word.items then
				local map = state.kinds[name] == "map"
				for index = 2, #argv do map = map or argv[index]:find("^%-%a*A") ~= nil end
				declared[#declared + 1] = { name = name, values = elements(name, word.items, append, map) }
				argv[#argv + 1] = name
			else
				local values: any = expand(word.raw, name and "assignment" or nil)
				for _, value in ipairs(values) do argv[#argv + 1] = value end
				for path in values.folders or {} do
					argv.folders = argv.folders or {}
					argv.folders[path] = true
				end
			end
			if context.fatal then return fatal() end
			if #argv > 10000 then error("command expansion exceeds 10000 arguments", 0) end
		end
		local saved = {}
		local ok, r = pcall(function()
			for _, assignment in ipairs(assignments) do
				if #argv > 0 and not SPECIAL[argv[1]] and saved[assignment.name] == nil then
					saved[assignment.name] = { state.vars[assignment.name], state.arrays[assignment.name] }
				end
				local name = assignment.name
				local kind = state.kinds[name]
				if state.fixed[name] then context.fatal = name .. ": readonly variable"
				elseif assignment.items then
					local values = elements(name, assignment.items, assignment.append, kind == "map")
					if not context.fatal then setArray(state, name, values) end
				else
					local index = assignment.place and place(name, assignment.place) or kind == "map" and "0" or 0
					local value = valued(name, table.concat(expand(assignment.raw, "assignment")))
					if assignment.append then
						local old = Words.element(state, name, index) or ""
						value = kind == "integer" and tostring((tonumber(old) or 0) + (tonumber(value) or 0)) or old .. value
					end
					if not context.fatal then store(name, index, value) end
				end
				if context.fatal then return fatal() end
			end
			if #argv == 0 then return result("", context.captureStatus or 0) end
			local bypass = false
			while argv[1] == "command" and argv[2] and argv[2]:sub(1, 1) ~= "-" do table.remove(argv, 1); bypass = true end
			local fn = not bypass and state.functions[argv[1]] or nil
			if fn then
				if depth + #state.locals > 32 then return errorResult("function call depth exceeds 32") end
				local oldArgs, scope = state.args, {}
				state.args = {}; table.move(argv, 2, #argv, 1, state.args)
				state.locals[#state.locals + 1] = scope
				local ran, answer = pcall(runNode, fn, stream)
				for name, old in pairs(scope) do
					state.vars[name], state.exported[name], state.arrays[name] = old[1], old[2], old[3]
					state.kinds[name], state.fixed[name] = old[4], old[5]
				end
				table.remove(state.locals); state.args = oldArgs
				if not ran then error(answer, 0) end
				if answer.flow == "return" then answer.flow = nil end
				return answer
			end
			local handled = builtin(argv, stream)
			if handled and handled.code == 0 then
				for _, array in ipairs(declared) do setArray(state, array.name, array.values) end
			end
			if handled then return handled end
			return dispatch(argv, stream)
		end)
		for name, old in pairs(saved) do state.vars[name], state.arrays[name] = old[1], old[2] end
		if not ok then error(r, 0) end
		return r
	end

	-- The status of a [[ ]] expression: 0 true, 1 false, 2 could not tell. The caller
	-- checks context.fatal, as with expand.
	local function holds(test: any): number
		local op = test.op
		if op == "!" then return holds(test.left) == 0 and 1 or 0 end
		if op == "&&" or op == "||" then
			local code = holds(test.left)
			if context.fatal or (code == 0) == (op == "||") then return code end
			return holds(test.right)
		end
		local function complain(message: string)
			context.diagnostics[#context.diagnostics + 1] = "bash: [[: " .. message .. "\n"
		end
		local arithmetic = ARITHMETIC[op]
		local argv = { "test" }
		for _, side in ipairs({ test.left, test.right }) do
			local raw, mode = side.raw, "assignment"
			if arithmetic then raw = "$((" .. raw .. "))"
			elseif side == test.right then mode = op == "=~" and "regex" or MATCHING[op] and "pattern" or mode end
			local ok, words = pcall(arithmetic and attempt or expand, raw, mode)
			if not ok then complain(tostring(words)); return 1 end
			if context.fatal then return 1 end
			argv[#argv + 1] = table.concat(words)
		end
		local left, right = argv[2], argv[3]
		if op == "-n" or op == "-z" then return (left == "") == (op == "-z") and 0 or 1 end
		if op == "-v" then
			local name, key = left:match("^([%a_][%w_]*)(%b[])$")
			if key == "[@]" or key == "[*]" then return #Words.elements(state, name) > 0 and 0 or 1 end
			return Words.element(state, name or left, key and place(name, key:sub(2, -2)) or 0) ~= nil and 0 or 1
		end
		if MATCHING[op] then return Words.matches(right, left) == (op ~= "!=") and 0 or 1 end
		if op == "<" then return left < right and 0 or 1 elseif op == ">" then return left > right and 0 or 1 end
		if op == "=~" then
			local matches, err = api.match(right, left)
			if err then complain(err); return 2 end
			local values = {}
			for index, match in ipairs(matches or {}) do values[index - 1] = match end
			setArray(state, "BASH_REMATCH", values)
			return matches and 0 or 1
		end
		-- Files and numbers are what `test` already answers.
		table.insert(argv, right and 3 or 2, op)
		local answer = api.command(terminal, argv, nil, nil)
		if answer.err ~= "" then context.diagnostics[#context.diagnostics + 1] = "bash: " .. answer.err end
		return answer.code
	end

	local function core(node: any, stream: any): any
		if node.kind == "simple" then return simple(node, stream) end
		if node.kind == "condition" then
			local code = holds(node.test)
			return context.fatal and fatal() or result("", code)
		end
		if node.kind == "arithmetic" then
			local value = compute(node.source, "((")
			return context.fatal and fatal() or result("", (value or 0) == 0 and 1 or 0)
		end
		if node.kind == "function" then state.functions[node.name] = node.body; return result() end
		if node.kind == "group" then return runList(node.body, stream) end
		if node.kind == "subshell" then return contained(execute(node.body, fork(terminal), api, budget, stream, depth + 1, guard > 0)) end
		if node.kind == "if" then
			local parts = {}
			for _, branch in ipairs(node.branches) do
				guard += 1
				local condition = runList(branch.condition, stream)
				guard -= 1
				absorb(parts, condition, budget)
				-- The conditions already run are carried out with the flow. Returning
				-- the bare result dropped whatever they had printed on the way.
				if condition.flow then condition.parts = parts; return condition end
				if condition.code == 0 then
					local answer = runList(branch.body, stream)
					absorb(parts, answer, budget); answer.parts = parts
					return answer
				end
			end
			local answer = node.otherwise and runList(node.otherwise, stream) or result()
			absorb(parts, answer, budget); answer.parts = parts
			return answer
		end
		if node.kind == "case" then
			local value = table.concat(expand(node.word.raw, "assignment"))
			if context.fatal then return fatal() end
			for _, arm in ipairs(node.arms) do
				for _, pattern in ipairs(arm.patterns) do
					local glob = table.concat(expand(pattern.raw, "pattern"))
					if context.fatal then return fatal() end
					if Words.matches(glob, value) then return runList(arm.body, stream) end
				end
			end
			return result()
		end
		local items = {}
		if node.kind == "for" then
			if node.items then
				for _, word in ipairs(node.items) do
					for _, value in ipairs(expand(word.raw)) do items[#items + 1] = value end
					if context.fatal then return fatal() end
				end
			else items = table.clone(state.args) end
		end
		local parts, answer, at = {}, result(), 1
		loopDepth += 1
		local ran, loopErr = pcall(function()
			-- One part of for ((first; test; next)), and whether it could be worked out.
			local function step(index: number): number?
				if not node.steps[index]:find("%S") then return 1 end
				local value = compute(node.steps[index], "((")
				if not value then answer = context.fatal and fatal() or result("", 1) end
				return value
			end
			if node.kind == "count" and not step(1) then return end
			while true do
				tick()
				if node.kind == "count" then
					if at > 1 and not step(3) then break end
					at += 1
					if (step(2) or 0) == 0 then break end
				elseif node.kind == "for" then
					if at > #items then break end
					state.vars[node.name] = items[at]; at += 1
				else
					guard += 1
					local condition = runList(node.condition, stream)
					guard -= 1
					absorb(parts, condition, budget)
					if condition.flow then answer = condition; break end
					if (condition.code == 0) ~= (node.kind == "while") then break end
				end
				answer = runList(node.body, stream)
				absorb(parts, answer, budget)
				if answer.flow then
					if answer.flow == "break" or answer.flow == "continue" then
						answer.levels -= 1
						if answer.levels > 0 then break end
						local stop = answer.flow == "break"; answer.flow = nil
						if stop then break end
					else break end
				end
			end
		end)
		loopDepth -= 1
		-- Out of steps, most likely. What the loop has printed says how far it got.
		if not ran then
			answer = errorResult(loopErr); answer.flow = "exit"
			absorb(parts, answer, budget)
		end
		answer.parts = parts
		return answer
	end

	function runNode(node: any, stream: any): any
		tick()
		-- Redirect targets are expanded and opened in order, before execution.
		-- Two redirects to the same descriptor still create/truncate both files.
		local descriptors = { [1] = { kind = "out" }, [2] = { kind = "err" } }
		local pendingAt = #context.diagnostics
		for _, redir in ipairs(node.redirects) do
			local op = redir.op
			local from, to = op:match("^(%d?)>&([%d%-])$")
			if to then
				local fd = tonumber(from) or 1
				descriptors[fd] = to == "-" and { kind = "null" } or descriptors[tonumber(to)]
				if not descriptors[fd] then return errorResult("unsupported file descriptor " .. to) end
			elseif op:find("<<<", 1, true) then
				local body = table.concat(expand(redir.word.raw, "assignment"))
				if context.fatal then return fatal() end
				stream = { text = body .. "\n", at = 1, connected = true, preserveNewline = true }
			else
				local targets = redir.body ~= nil and { Syntax.literal(redir.word.raw) } or expand(redir.word.raw)
				if context.fatal then return fatal() end
				if #targets ~= 1 or targets[1] == "" then return errorResult("ambiguous redirect: " .. redir.word.raw) end
				local path = targets[1]
				if op:find("<<", 1, true) then
					local body = redir.body
					if redir.expand then
						body = table.concat(expand(body, "heredoc"))
						if context.fatal then return fatal() end
					end
					stream = { text = body, at = 1, connected = true, preserveNewline = true }
				elseif op:find("<", 1, true) then
					local body, err = api.read(terminal, path)
					if body == nil then return errorResult(err) end
					stream = { text = body, at = 1, connected = true, preserveNewline = true }
				else
					local target = path == "/dev/stdout" and descriptors[1] or path == "/dev/stderr" and descriptors[2]
						or { kind = path == "/dev/null" and "null" or "file", path = path }
					if target.kind == "file" and target.path == path then
						local err = api.write(terminal, path, "", op:find(">>", 1, true) ~= nil)
						if err then return errorResult(err) end
					end
					if op:sub(1, 1) == "&" then descriptors[1], descriptors[2] = target, target
					else descriptors[op:sub(1, 1) == "2" and 2 or 1] = target end
				end
			end
		end
		local r = core(node, stream)
		-- Anything a substitution wrote to stderr while this node's words were
		-- being expanded happened BEFORE the command ran, so it leads the output
		-- and is routed through this node's descriptors like any other chunk.
		if #context.diagnostics > pendingAt then
			local merged = {}
			for index = pendingAt + 1, #context.diagnostics do
				merged[#merged + 1] = { fd = 2, text = context.diagnostics[index] }
				context.diagnostics[index] = nil
			end
			table.move(r.parts, 1, #r.parts, #merged + 1, merged)
			r.parts = merged
		end
		-- Chunk by chunk in write order. A descriptor aimed at a file collects its
		-- text and is written once at the end, so `> f` is one append per file
		-- rather than one per chunk, and `&> f` keeps both streams interleaved.
		local routed, files, order = {}, {}, {}
		for _, part in ipairs(r.parts) do
			local target = descriptors[part.fd]
			if target.kind == "out" or target.kind == "err" then
				emit(routed, target.kind == "out" and 1 or 2, part.text, budget)
			elseif target.kind == "file" then
				if not files[target.path] then files[target.path] = {}; order[#order + 1] = target.path end
				table.insert(files[target.path], part.text)
			end
		end
		for _, path in ipairs(order) do
			local body = table.concat(files[path])
			if body ~= "" then
				local writeErr, note = api.write(terminal, path, body, true)
				if writeErr then emit(routed, 2, "bash: " .. writeErr .. "\n", budget); r.code = 2 end
				if note then emit(routed, 2, note .. "\n", budget) end
			end
		end
		r.parts = routed
		if descriptors[1].kind ~= "out" then r.prose = nil end
		state.status = r.code
		return r
	end

	function runList(list: any, stream: any): any
		local parts, last, lastProse = {}, result("", state.status), nil
		for position, statement in ipairs(list) do
			if statement.joiner == "&&" and last.code ~= 0 or statement.joiner == "||" and last.code == 0 then continue end
			if statement.joiner == "||" then lastProse = nil end
			-- For whoever reads the output, so not when a command or a file does.
			if lastProse and not terminal.toFile then emit(parts, 1, lastProse .. "\n", budget) end
			lastProse = nil
			-- The output caps are a context-window measure, so they come off when the
			-- data is going into a FILE instead: `cat big.luau > copy.luau` was
			-- writing a copy 1000 lines long, with exit 0 and the truncation note on
			-- a stderr that no file ever sees. Decided per STATEMENT, from the last
			-- stage, because that is the stage holding the redirect.
			--
			-- A pipe and a $( ) are read by a command, not by the model, so they are
			-- uncapped as well (below, and in capture): `find . | while read f` ran on
			-- the first 100 files.
			--
			-- On the terminal because fork() clones it, so every stage, loop body and
			-- called function inherits it, and Runtime.run clears it, so an error
			-- thrown past this restore cannot leave the caps off for the session.
			local outerToFile, outerFiles = terminal.toFile, terminal.files
			local tail = statement.stages[#statement.stages]
			terminal.toFile = terminal.toFile or (tail ~= nil and writesFile(tail))
			-- set -e leaves a status alone when something looks at it: everything
			-- before the last && or ||, and whatever follows a !.
			local following = list[position + 1]
			local tested = statement.negate or (following ~= nil and following.joiner ~= ";")
			if tested then guard += 1 end
			local inputStream, failing, codes = stream, 0, {}
			local started = os.clock()
			for index, stage in ipairs(statement.stages) do
				if #statement.stages > 1 then
					local child, piped = fork(terminal), index < #statement.stages
					child.toFile = child.toFile or piped
					-- Bytes on their way down a pipe are not output yet, so they have an
					-- allowance of their own: `tree / | head` is a short answer.
					local share = piped and { steps = budget.steps, bytes = 0, limit = 40000000 } or budget
					last = contained(execute({ { joiner = ";", stages = { stage } } }, child, api, share, inputStream, depth + 1, guard > 0))
					budget.steps = share.steps
				else last = runNode(stage, inputStream) end
				if last.code ~= 0 then failing = last.code end
				codes[index - 1] = tostring(last.code)
				if index < #statement.stages then
					-- A stage's stdout goes down the pipe, not to the console. Its
					-- stderr goes to the console now, where bash puts it, rather than
					-- being held back until the last stage has finished.
					absorb(parts, last, budget, 2)
					last.prose = nil
				end
				inputStream = { text = text(last, 1), at = 1, connected = true, preserveNewline = last.preserveNewline }
			end
			terminal.toFile, terminal.files = outerToFile, outerFiles
			if tested then guard -= 1 end
			local alone = #statement.stages == 1
			local single = tail.kind == "simple" or tail.kind == "subshell" or tail.kind == "condition" or tail.kind == "arithmetic"
			-- A group, if, loop or case leaves what the last command in it left.
			if not alone or single then setArray(state, "PIPESTATUS", codes) end
			if state.options.pipefail then last.code = failing end
			if statement.negate then last.code = last.code == 0 and 1 or 0 end
			state.status = last.code
			absorb(parts, last, budget)
			lastProse = last.prose
			if statement.timed then
				if lastProse then emit(parts, 1, lastProse .. "\n", budget); lastProse = nil end
				local took = os.clock() - started
				local shown = statement.timed == "-p" and string.format("%.2f", took)
					or string.format("%dm%.3fs", took // 60, took % 60)
				emit(parts, 2, (statement.timed == "-p" and "real %s\nuser %s\nsys 0.00\n" or "\nreal\t%s\nuser\t%s\nsys\t0m0.000s\n")
					:format(shown, shown), budget)
			end
			-- A group, if, loop or case is not itself checked, only the commands in
			-- it, so `{ false && true; }` carries on while `(false && true)` ends.
			if state.options.errexit and last.code ~= 0 and guard == 0 and not tested and not last.flow
				and (not alone or single) then
				last.flow = "exit"
			end
			if budget.steps < 0 then last.flow = "exit" end
			if last.flow then break end
		end
		last.parts, last.prose = parts, lastProse
		return last
	end
	local answer = runList(ast, input)
	-- What `trap ... EXIT` left for the end of this shell. It sees the status in $?,
	-- and the shell keeps that status unless the trap exits with one of its own.
	local leaving = state.trap
	state.trap = nil
	if leaving and leaving ~= "" then
		state.status = answer.code
		local ok, list = pcall(Syntax.parse, leaving)
		local last = ok and #list > 0 and runList(list, input) or not ok and errorResult("exit trap: " .. tostring(list)) or nil
		if last then
			if answer.prose and #last.parts > 0 then emit(answer.parts, 1, answer.prose .. "\n", budget); answer.prose = nil end
			absorb(answer.parts, last, budget)
			if last.flow == "exit" then answer.code = last.code end
		end
	end
	return answer
end

-- One command of this module's, for a handler that starts others: find -exec.
-- With `given` it reads that, and what it leaves of it comes back last.
function Runtime.call(terminal: any, argv: { string }, api: any, given: string?): (string, string, number, string?)
	local words = {}
	for index, value in ipairs(argv) do words[index] = Builtins.quote(value) end
	terminal.shellState = terminal.shellState or initialState(terminal)
	local state = terminal.shellState
	local trap = state.trap
	state.trap = nil -- the line's, not this command's
	local input = { text = given or "", at = 1, connected = given ~= nil, preserveNewline = given ~= nil }
	local ran, answer = pcall(execute, Syntax.parse(table.concat(words, " ")), terminal, api,
		{ steps = 10000, bytes = 0, limit = 4000000 }, input, 0, false)
	state.trap = trap
	local rest = given and given:sub(input.at)
	if not ran then return "", "bash: " .. tostring(answer) .. "\n", 2, rest end
	return text(answer, 1), text(answer, 2), answer.code, rest
end

function Runtime.run(terminal: any, line: string?, api: any): (string, number)
	terminal.shellState = terminal.shellState or initialState(terminal)
	-- Cleared per line, not per statement: the restore in runList is on the happy
	-- path, and a Terminal outlives the line it ran, so a throw between the two
	-- would leave every cap off for the rest of the session.
	terminal.toFile, slept = nil, 0
	local ok, ast = pcall(Syntax.parse, line or "")
	if not ok then terminal.shellState.status = 2; return "bash: " .. tostring(ast), 2 end
	-- Options last one line, as a script's do: a leftover `set -e` would end some
	-- later line at its first empty grep. Put back after, because find -exec runs
	-- a line inside a line.
	local state = terminal.shellState
	local options, files, fixed, fresh = state.options, terminal.files, state.fixed, state.fresh
	state.options, state.fixed, state.fresh, state.sourcing = {}, {}, {}, nil
	local ran, answer = pcall(execute, ast, terminal, api, { steps = 10000, bytes = 0, limit = 4000000 },
		{ text = "", at = 1 }, 0, false)
	-- A line that was stopped still gets to delete its temporary files.
	if not ran and state.trap then
		pcall(execute, {}, terminal, api, { steps = 1000, bytes = 0, limit = 4000000 }, { text = "", at = 1 }, 0, false)
	end
	state.trap = nil
	state.options, terminal.files, state.fixed, state.fresh = options, files, fixed, fresh
	if not ran then terminal.shellState.status = 2; return "bash: " .. tostring(answer), 2 end
	terminal.shellState.status = answer.code
	local pieces = {}
	for _, part in ipairs(answer.parts) do pieces[#pieces + 1] = part.text end
	local output = table.concat(pieces)
	-- No newline is inserted between the streams: bash does not add one either,
	-- so `printf abc; cat missing` reports exactly what a terminal would show.
	if answer.prose then
		if output ~= "" and output:sub(-1) ~= "\n" then output ..= "\n" end
		output ..= answer.prose .. "\n"
	end
	-- Console messages are line-oriented. This is the only place a newline is
	-- removed; pipes, substitutions, groups and files above all carry real bytes.
	return answer.preserveNewline and text(answer, 2) == "" and output or (output:gsub("\n$", "")), answer.code
end

return Runtime
