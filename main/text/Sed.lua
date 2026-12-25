--!strict
-- The sed engine: addresses, s///, transliteration, the text commands.
--
-- Pure text, no DataModel, no terminal. HANDLERS.sed in Shell reads the files
-- and writes them back; everything about what sed MEANS is here.
--
-- ESCAPES is shared with tr, which is sed's sibling and wants the same table.
local Regex = require(script.Parent:WaitForChild("Regex"))

local ESCAPES: { [string]: string } = {
	n = "\n", t = "\t", r = "\r", f = "\f", v = "\v", a = "\a", b = "\b",
	["\\"] = "\\", ["-"] = "-", ["["] = "[", ["]"] = "]",
}

-- sed
-- GNU sed without what writes or runs something other than its operands (w, W, e)
-- and without l, z, F and R. Expressions come from -e (repeatable) or the first
-- operand and run in order against every line, which is what makes
-- `sed -e '/^%-%-/d' -e 's/a/b/'` mean what it does in sed.
--
-- Reading an arbitrary window of a script is the reason addresses exist here at
-- all: it was otherwise `head -N | tail -M` and a subtraction the caller had to
-- get right every time, and getting it wrong returns a plausible block from the
-- wrong part of the file.
-- An address is a line number, "$", { program } (none for an empty //, which is the
-- pattern last used), { first, step } for 1~2, or { plus } to end a range, for +3.
type SedAddress = any
type SedCommand = { from: SedAddress?, to: SedAddress?, negate: boolean, name: string, args: any, jump: number? }

-- `\x27` is how a quote gets into a quoted script. The character is read as if it had
-- been typed: `\x2e` is any character, as in GNU sed 4.9.
local function plainHex(pattern: string): string
	return (pattern:gsub("\\(.)(%x?%x?)", function(c, hex)
		if c ~= "x" or hex == "" then return nil end
		return string.char(tonumber(hex, 16) :: number)
	end))
end

-- One endpoint of an address, starting at `at`. Returns the endpoint and the
-- position after it, or nil when there is no address here at all, and why if there
-- was meant to be one.
local function parseAddressPart(expr: string, at: number, ere: boolean): (SedAddress?, number, string?)
	local c = expr:sub(at, at)
	if c == "$" then
		return "$", at + 1
	end
	if c == "/" or c == "\\" then
		-- \,a/b, is /a\/b/ with a delimiter that needs no escaping.
		local delim = c == "/" and c or expr:sub(at + 1, at + 1)
		local i = c == "/" and at + 1 or at + 2
		local buf: { string } = {}
		while i <= #expr do
			local ch = expr:sub(i, i)
			if ch == "\\" then
				local following = expr:sub(i + 1, i + 1)
				buf[#buf + 1] = following == delim and following or ch .. following
				i += 2
			elseif ch == delim then
				local fold = expr:sub(i + 1, i + 1) == "I"
				local after = fold and i + 2 or i + 1
				local source = plainHex(table.concat(buf))
				if source == "" then
					return {}, after
				end
				-- Compiled here rather than matched as text later: an address is a
				-- real pattern in sed, in the same dialect as the s/// it sits
				-- beside, and compiling once beats compiling per line.
				local program, err = Regex.compile(source, { ere = ere, ignoreCase = fold })
				if not program then
					return nil, at, err
				end
				return { program = program }, after
			else
				buf[#buf + 1] = ch
				i += 1
			end
		end
		return nil, at, "unterminated address: " .. expr:sub(at)
	end
	local first, step, stepped = expr:match("^(%d+)~(%d+)()", at)
	if first and tonumber(step) == 0 then
		return tonumber(first), stepped
	elseif first then
		return { first = tonumber(first), step = tonumber(step) }, stepped
	end
	local digits = expr:match("^%d+", at)
	if digits then
		return tonumber(digits), at + #digits
	end
	return nil, at
end

-- sed's replacement syntax, which is not Lua's: `\1`-`\9` are the groups, `&` is
-- the whole match, and `\&` is a literal ampersand. Lua's `%1` went with the Lua
-- patterns it belonged to. `\U` and `\L` change case up to `\E`, `\u` and `\l` the
-- next character.
local function expandReplacement(replacement: string, whole: string, caps: { string }): string
	local buf: { string } = {}
	local case: string?, once: string? = nil, nil
	local function add(text: string)
		if case then
			text = case == "U" and text:upper() or text:lower()
		end
		if once and text ~= "" then
			local first = text:sub(1, 1)
			text = (once == "u" and first:upper() or first:lower()) .. text:sub(2)
			once = nil
		end
		buf[#buf + 1] = text
	end
	local i = 1
	while i <= #replacement do
		local c = replacement:sub(i, i)
		if c == "\\" and i < #replacement then
			local following = replacement:sub(i + 1, i + 1)
			local group = tonumber(following)
			local hex = following == "x" and replacement:match("^%x%x?", i + 2)
			if group and group >= 1 then
				-- An unmatched group is the empty string, as it is in sed, not an
				-- error, and not the literal text "\1".
				add(caps[group] or "")
			elseif hex then
				add(string.char(tonumber(hex, 16) :: number))
				i += #hex
			elseif following == "U" or following == "L" then
				case = following
			elseif following == "E" then
				case, once = nil, nil
			elseif following == "u" or following == "l" then
				once = following
			else
				add(ESCAPES[following] or following)
			end
			i += 2
		elseif c == "&" then
			add(whole)
			i += 1
		else
			add(c)
			i += 1
		end
	end
	return table.concat(buf)
end

-- One s/// pass over a line. Written out rather than handed to gsub because the
-- engine is ours now: gsub only speaks Lua patterns.
-- Returns the new text and HOW MANY replacements happened: `p` needs the count,
-- since it prints only when the line actually changed.
local function substitute(program: any, text: string, replacement: string,
	global: boolean, occurrence: number): (string, number)
	local out: { string } = {}
	local at = 1
	local seen, changed = 0, 0
	-- Where the last non-empty match ended, for the rule below.
	local lastEnd = -1
	while at <= #text + 1 do
		local start, finish, caps = program:find(text, at)
		if not start then
			break
		end
		-- An empty match right where a real one ended is not another match, and
		-- is not counted as one: `s/b*/-/g` on "abc" is "-a-c-" and `s/b*/-/2`
		-- on "bbb" changes nothing, as GNU sed has both. Taking it gave "-a--c-".
		if (finish :: number) < start and start == lastEnd + 1 then
			if start > #text then
				break
			end
			out[#out + 1] = text:sub(at, start)
			at = start + 1
			continue
		end
		seen += 1
		-- `s/x/y/2` replaces the second match and no other; `s/x/y/2g` replaces
		-- from the second onwards. Everything before the Nth is copied through.
		local replace = seen >= occurrence and (global or seen == occurrence)
		out[#out + 1] = text:sub(at, start - 1)
		if replace then
			out[#out + 1] = expandReplacement(replacement, text:sub(start, finish), caps)
			changed += 1
		else
			out[#out + 1] = text:sub(start, finish)
		end
		-- An empty match consumes nothing, so it has to be stepped past by hand or
		-- `s/x*/-/g` never terminates.
		if (finish :: number) < start then
			out[#out + 1] = text:sub(start, start)
			at = start + 1
		else
			at = (finish :: number) + 1
			lastEnd = finish :: number
		end
		if replace and not global then
			break
		end
	end
	out[#out + 1] = text:sub(at)
	return table.concat(out), changed
end

-- Split `expr` into its address (if any), whether a `!` turns that around, and the
-- command that follows.
local function parseAddress(expr: string, ere: boolean): (SedAddress?, SedAddress?, boolean, string, string?)
	local from, at, err = parseAddressPart(expr, 1, ere)
	if not from then
		return nil, nil, false, expr, err
	end
	local to: SedAddress? = nil
	local comma = expr:match("^%s*,%s*()", at) :: any
	if comma then
		local count, after = expr:match("^%+(%d+)()", comma)
		if count then
			to, at = { plus = tonumber(count) }, after :: any
		else
			to, at, err = parseAddressPart(expr, comma, ere)
			if not to then
				return nil, nil, false, expr, err or "expected an address after the comma"
			end
		end
	end
	local after = expr:match("^%s*!%s*()", at) :: any
	return from, to, after ~= nil, expr:sub(after or at)
end

-- Split `s/a/b/flags` (or y///) on its delimiter.
--
-- A backslash is only consumed when it escapes the DELIMITER. Every other one is
-- data and has to survive intact: `\d` and `\+` mean something to the regex,
-- `\1` and `\&` to the replacement. This used to strip them all, a leftover
-- from when the replacement was Lua's `%1` and a backslash could only ever be
-- protecting a slash, so `s/(al)(pha)/\2\1/` arrived as the literal text "21"
-- and substituted that.
local function splitDelimited(rest: string, delim: string): { string }
	local parts: { string } = {}
	local current: { string } = {}
	local i = 1
	while i <= #rest do
		local c = rest:sub(i, i)
		if c == "\\" then
			local following = rest:sub(i + 1, i + 1)
			if following == delim then
				current[#current + 1] = following
			else
				current[#current + 1] = c
				current[#current + 1] = following
			end
			i += 2
		elseif c == delim then
			parts[#parts + 1] = table.concat(current)
			current = {}
			i += 1
		else
			current[#current + 1] = c
			i += 1
		end
	end
	parts[#parts + 1] = table.concat(current)
	return parts
end

-- Cut a script into single commands. A `;`, a newline or a `}` ends one, except
-- inside an /address/, inside s/// and y///, and in the text of a, i and c and the
-- name after r, which run to the end of the line. Cutting at every `;` took the one
-- off `i\    return x;`. A `{` ends after itself and a `}` is a command of its own.
local function splitSedScript(script: string, extended: boolean): { string }
	local pieces: { string } = {}
	local at = script:match("^[%s;]*()") :: any
	while at <= #script do
		local _, _, _, body = parseAddress(script:sub(at), extended)
		body = body:gsub("^[ \t]+", "")
		local i = #script - #body + 1
		local name = body:sub(1, 1)
		local isText = name == "a" or name == "i" or name == "c"
		if isText then
			-- A backslash takes the next character with it, a newline included.
			while i <= #script and script:sub(i, i) ~= "\n" do
				i += if script:sub(i, i) == "\\" then 2 else 1
			end
		elseif name == "{" or name == "}" then
			i += 1
		elseif name == "r" then
			i = script:find("\n", i, true) or #script + 1
		else
			if name == "s" or name == "y" then
				local delim, seen = body:sub(2, 2), 0
				i += 2
				while i <= #script and seen < 2 do
					local c = script:sub(i, i)
					if c == delim then
						seen += 1
					end
					i += if c == "\\" then 2 else 1
				end
			end
			i = script:find("[;\n#}]", i) or #script + 1
		end
		local piece = script:sub(at, i - 1)
		if not isText then
			piece = piece:gsub("%s+$", "")
		end
		if piece ~= "" then
			pieces[#pieces + 1] = piece
		end
		if script:sub(i, i) == "#" then
			i = script:find("\n", i, true) or #script + 1
		end
		at = script:match("^[%s;]*()", i) or #script + 1
	end
	return pieces
end

-- Parse one expression into a command. `extended` is -E/-r, so sed is BRE by
-- default and ERE on request, the same two dialects grep has, chosen the same
-- way. Patterns and addresses are compiled HERE rather than matched as text
-- later, so a bad one is refused before a single line runs.
local function parseSedCommand(expr: string, extended: boolean): (SedCommand?, string?)
	local from, to, negate, body, addressErr = parseAddress((expr:gsub("^%s+", "")), extended)
	if addressErr then
		return nil, addressErr
	end
	body = body:gsub("^%s+", "")
	-- 0 is the line before the first, so that 0,/x/ can end on line 1.
	if from == 0 and not (type(to) == "table" and not to.plus) then
		return nil, "line 0 can only start a range that ends at a pattern, as in 0,/x/"
	end
	-- 3,3 is line 3, and not a range that n can jump into.
	if from == to then
		to = nil
	end
	local function command(name: string, args: any): (SedCommand?, string?)
		return { from = from, to = to, negate = negate, name = name, args = args }, nil
	end
	-- A reversed numeric range selects nothing. sed would print nothing and call
	-- it a success, which is indistinguishable from "those lines were empty"
	-- and `10,2p` is always a typo for `2,10p`.
	if type(from) == "number" and type(to) == "number" and (from :: number) > (to :: number) then
		return nil, string.format("empty range: line %d comes after line %d", from, to)
	end
	local name = body:sub(1, 1)
	if name == "" then
		if from then
			-- `sed -n '10,40'` with no command: printing is what was meant, and
			-- guessing beats an error nobody can act on.
			return command("p")
		end
		return nil, "empty expression"
	end

	if name == "s" or name == "y" then
		local delim = body:sub(2, 2)
		if delim == "" or delim:match("%s") or delim:match("%w") then
			return nil, string.format("invalid delimiter after %s", name)
		end
		local parts = splitDelimited(body:sub(3), delim)
		if #parts < 3 then
			return nil, string.format("malformed expression, expected %s/old/new/%s",
				name, name == "s" and "[g]" or "")
		end
		local pattern = parts[1]
		local mod = parts[3] or ""
		local args: any = { replacement = parts[2], mod = mod }
		if name == "s" then
			-- Suffix flags are VALIDATED and then actually READ. `p` was parsed
			-- and dropped, so `sed -n 's/x/y/p'`, the standard "print only the
			-- changed lines" idiom, printed nothing at all, and `s/x/y/qqqzzz`
			-- was accepted in silence. Both are the declared-but-never-read shape
			-- this file keeps finding.
			local occurrence = 1
			local digits = mod:match("%d+")
			if digits then
				occurrence = tonumber(digits) :: number
				if occurrence < 1 then
					return nil, "the number after s/// is which occurrence to replace, counting from 1"
				end
			end
			for char in mod:gmatch("%D") do
				if not ("gpiI"):find(char, 1, true) then
					return nil, string.format("unknown flag %q after s/// — g (every match), " ..
						"p (print when changed), i (ignore case), or a number (which occurrence)",
						char)
				end
			end
			args.global = mod:find("g", 1, true) ~= nil
			args.print = mod:find("p", 1, true) ~= nil
			args.occurrence = occurrence
			-- sed is BRE by default and ERE under -E/-r, exactly as grep is.
			-- An empty pattern is the last one used, which only running it can tell.
			if pattern ~= "" then
				local program, compileErr = Regex.compile(plainHex(pattern),
					{ ere = extended, ignoreCase = mod:find("[iI]") ~= nil })
				if not program then
					return nil, compileErr
				end
				args.program = program
			end
			return command(name, args)
		end
		-- Characters, not ranges: y/a-z/A-Z/ is about a, - and z.
		local map: { [string]: string } = {}
		local sets: { { string } } = {}
		for index = 1, 2 do
			local set: { string } = {}
			for escape, c in parts[index]:gmatch("(\\?)(.)") do
				set[#set + 1] = escape == "" and c or ESCAPES[c] or c
			end
			sets[index] = set
		end
		if #sets[1] ~= #sets[2] then
			return nil, "y/// needs both sets to be the same length"
		end
		for index, c in ipairs(sets[1]) do
			map[c] = map[c] or sets[2][index]
		end
		return command(name, map)
	end

	local rest = body:sub(2):gsub("^%s+", "")
	if name == ":" or name == "b" or name == "t" or name == "T" then
		if name == ":" and (from or rest == "") then
			return nil, from and ": does not take an address" or ": needs a label, as in :a"
		end
		return command(name, rest)
	end
	if name == "q" or name == "Q" then
		if not rest:find("^%d*$") then
			return nil, "expected an exit status after " .. name .. ", got " .. rest
		elseif to then
			return nil, name .. " takes one address, not a range"
		end
		return command(name, tonumber(rest) or 0)
	end
	if name == "r" then
		if rest == "" then
			return nil, "expected a file name after r"
		end
		return command(name, rest)
	end
	if name:find("[dDpPnNgGhHx={}]") then
		if name == "}" and from then
			return nil, "} does not take an address"
		end
		if rest ~= "" and name ~= "{" then
			return nil, string.format("%q after %s: a command ends at a ; or a new line", rest, name)
		end
		return command(name)
	end

	if name == "a" or name == "i" or name == "c" then
		-- `a text` loses its leading blanks. GNU's `a\text` keeps them, which is how
		-- an indented line goes in, and `a\` on its own takes the next line.
		local text = body:sub(2):gsub("^[ \t]+", "")
		if text == "" then
			return nil, string.format("expected text after %s, e.g. 2%s\\    indented line", name, name)
		end
		if text == "\\" then
			-- `$a\` is the idiom for "end the file with a newline": no text at all.
			return command(name)
		end
		text = text:gsub("^\\\n?", ""):gsub("\\(.?)", function(c)
			return c ~= "b" and ESCAPES[c] or c
		end)
		return command(name, text)
	end

	return nil, string.format("unsupported command %q — sed here does s y d D p P n N g G h H x, " ..
		"a i c r, =, q Q, { }, and : b t T, each with an optional address", name)
end

-- Where every { and every jump goes. Returns what is wrong, if anything is.
local function linkSedCommands(commands: { SedCommand }): string?
	local labels: { [string]: number }, open: { number } = {}, {}
	for index, command in ipairs(commands) do
		if command.name == ":" then
			labels[command.args] = index
		elseif command.name == "{" then
			open[#open + 1] = index
		elseif command.name == "}" then
			local start = table.remove(open)
			if not start then
				return "} without a {"
			end
			commands[start].jump = index
		end
	end
	if #open > 0 then
		return "{ without a }"
	end
	for _, command in ipairs(commands) do
		if command.name == "b" or command.name == "t" or command.name == "T" then
			command.jump = command.args == "" and #commands + 1 or labels[command.args]
			if not command.jump then
				return "no label :" .. command.args .. " to jump to"
			end
		end
	end
	return nil
end

-- Does this command's address select line `index`? `state` carries what cannot be
-- decided from one line alone: where each range is up to (`active`, by the command's
-- position), and the pattern last used, which is what an empty one means.
--
-- The second answer is whether the range goes on past this line. Only `c` asks:
-- it prints its text once, where the range ends.
local function sedSelects(command: SedCommand, index: number, text: () -> string,
	total: number, state: any, slot: number): (boolean, boolean)
	local from, to = command.from, command.to
	local function matches(address: SedAddress): boolean
		if address == "$" then
			return index == total
		elseif type(address) == "number" then
			return index == address
		elseif address.step then
			return index >= address.first and (index - address.first) % address.step == 0
		end
		local program = address.program or state.last
		if not program then
			error("an empty pattern means the last one used, and there is none yet", 0)
		end
		state.last = program
		return program:find(text(), 1, true) ~= nil
	end

	if from == nil then
		return true, false
	elseif to == nil then
		return matches(from), false
	end
	-- What the range is waiting for: a line to end on, or true for a pattern.
	local active = state.active[slot]
	if active == nil and from == 0 then
		active = true
	end
	if type(active) == "number" then
		-- n and N can have gone past the line it was to end on.
		state.active[slot] = if index < active then active else false
		return index <= active, index < active
	elseif active then
		state.active[slot] = not matches(to)
		return true, state.active[slot]
	end
	-- They can go past a line it was to start on, too.
	if type(from) == "number" then
		if active ~= nil or index < from or type(to) == "number" and index > to then
			return false, false
		end
	elseif not matches(from) then
		return false, false
	end
	local last = if to == "$" then total
		elseif type(to) == "number" then to
		elseif to.plus then index + to.plus
		else nil
	-- A closing pattern is looked for from the next line. A line already reached
	-- closes the range here: /a/,2 from line 3 is line 3.
	if last then
		state.active[slot] = if index < last then last else false
		return true, index < last
	end
	state.active[slot] = true
	return true, true
end


return {
	parseSedCommand = parseSedCommand,
	splitSedScript = splitSedScript,
	linkSedCommands = linkSedCommands,
	sedSelects = sedSelects,
	substitute = substitute,
	ESCAPES = ESCAPES,
}
