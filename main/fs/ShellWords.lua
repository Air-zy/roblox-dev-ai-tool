--!optimize 2
-- Expansion happens on parsed words, immediately before execution. Values never
-- go back through the lexer, so a filename containing ';' cannot become code.
local Syntax = require(script.Parent:WaitForChild("ShellSyntax"))
local Builtins = require(script.Parent:WaitForChild("ShellBuiltins"))
local Words = {}
local MAX_WORDS, MAX_BYTES = 10000, 1000000
local function bad(message: string): never error(message, 0) end
-- Ends the shell the way bash does, not the whole line: ShellRuntime turns it
-- into an exit, so output already printed survives and a subshell dies alone.
local function fatal(message: string): never error({ fatal = message }, 0) end

-- Element 0 of an array is the variable of the same name, as `$a` has it, so
-- `scope.arrays` holds only the rest and whatever knows variables knows both. A
-- table in there is replaced, never changed: a subshell shares it. A map, from
-- declare -A, is one with strings for indices and no element 0, read in the order
-- of its keys, where bash has one of its own.
function Words.elements(scope: any, name: string): ({ any }, { string })
	local rest = scope.arrays[name] or {}
	local indices, values = {}, {}
	if scope.vars[name] ~= nil and scope.kinds[name] ~= "map" then indices[1] = 0 end
	for index in pairs(rest) do indices[#indices + 1] = index end
	table.sort(indices)
	for at, index in ipairs(indices) do values[at] = index == 0 and scope.vars[name] or rest[index] end
	return indices, values
end

-- A negative index counts back from the end. Nil when it goes past the start.
function Words.index(scope: any, name: string, index: any): any
	if type(index) == "string" then return index end
	if index < 0 then
		local indices = Words.elements(scope, name)
		index += (indices[#indices] or -1) + 1
	end
	return index >= 0 and index or nil
end

function Words.element(scope: any, name: string, index: any): string?
	local at = Words.index(scope, name, index)
	if not at or at == 0 then return at and scope.vars[name] end
	return scope.arrays[name] and scope.arrays[name][at]
end

function Words.store(scope: any, name: string, index: any, value: string?)
	local at = Words.index(scope, name, index)
	if at == "" then bad(name .. "[]: bad array subscript") end
	if not at then fatal(name .. "[" .. index .. "]: bad array subscript") end
	if at == 0 then scope.vars[name] = value; return end
	local rest = table.clone(scope.arrays[name] or {})
	rest[at] = value
	scope.arrays[name] = rest
end

-- Integer arithmetic, parsed rather than executed as Luau. Shell arithmetic has
-- its own precedence, integer division, and short circuit operators.
function Words.arithmetic(source: string, scope: any, nesting: number?, strict: boolean?): number
	local depth = nesting or 0
	-- An unset name is 0, or an error under `set -u`.
	local function read(name: string, index: any): number
		local value = Words.element(scope, name, index)
		if strict and value == nil then fatal(name .. ": unbound variable") end
		return Words.arithmetic(value or "0", scope, depth + 1, strict)
	end
	if depth > 32 or #source > 10000 then bad("arithmetic expression is too large or recursive") end
	local tokens, i = {}, 1
	local keys = {} -- by token, the key of a map, which is text and not arithmetic
	while i <= #source do
		local tail = source:sub(i)
		local space = tail:match("^%s+")
		if space then i += #space; continue end
		-- Longest first, always: `++` before `+`, `<<=` before `<<` before `<`,
		-- `**=` before `**`. Reversing any pair silently changes the expression.
		local token = tail:match("^0[xX][%da-fA-F]+") or tail:match("^%d+")
			or tail:match("^[%a_][%w_]*")
			or tail:match("^(<<=)") or tail:match("^(>>=)") or tail:match("^(%*%*=)")
			or tail:match("^(%+%+)") or tail:match("^(%-%-)")
			or tail:match("^([%+%-%*/%%&|^]=)")
			or tail:match("^([<>=!]=)")
			or tail:match("^([<>][<>])") or tail:match("^(&&)") or tail:match("^(||)")
			or tail:match("^(%*%*)") or tail:match("^([()+*/%%<>&|^!~?:%-=,%[%]])")
		if not token then bad("unsupported arithmetic near " .. tail:sub(1, 20)) end
		tokens[#tokens + 1] = token; i += #token
		local key = scope.kinds[token] == "map" and source:match("^%b[]", i)
		if key then keys[#tokens] = key:sub(2, -2); i += #key end
	end
	local precedence = { ["||"] = 1, ["&&"] = 2, ["|"] = 3, ["^"] = 4, ["&"] = 5,
		["=="] = 6, ["!="] = 6, ["<"] = 7, ["<="] = 7, [">"] = 7, [">="] = 7,
		["<<"] = 8, [">>"] = 8, ["+"] = 9, ["-"] = 9,
		["*"] = 10, ["/"] = 10, ["%"] = 10, ["**"] = 11 }
	local ASSIGN = { ["="] = true, ["+="] = true, ["-="] = true, ["*="] = true, ["/="] = true,
		["%="] = true, ["<<="] = true, [">>="] = true, ["&="] = true, ["|="] = true,
		["^="] = true, ["**="] = true }
	local at, parse = 1, nil
	local function variable(node: any, what: string): any
		if not node or not node.value or not node.value:match("^[%a_][%w_]*$") then
			bad("arithmetic: " .. what .. " needs a variable")
		end
		return node
	end
	-- One expression, or several with commas between them, for the last one's value.
	local function sequence(level: number): any
		local left = parse(0, level)
		while tokens[at] == "," do at += 1; left = { op = ",", lhs = left, rhs = parse(0, level) } end
		return left
	end
	function parse(minimum: number, level: number): any
		if level > 64 then bad("arithmetic nested more than 64 deep") end
		local token = tokens[at]; at += 1
		local left
		if token == "(" then
			left = sequence(level + 1)
			if tokens[at] ~= ")" then bad("arithmetic: missing )") end
			at += 1
		elseif token == "++" or token == "--" then
			-- Pre-increment yields the NEW value. Read as two unary signs this was
			-- the old value, unchanged, with no error to say so.
			left = { step = token, pre = true, target = variable(parse(12, level + 1), token) }
		elseif token == "+" or token == "-" or token == "!" or token == "~" then
			left = { unary = token, rhs = parse(12, level + 1) }
		elseif token and token:match("^[%w_]+$") then
			left = { value = token, index = keys[at - 1] and { key = keys[at - 1] } }
			if tokens[at] == "[" and token:match("^[%a_]") then
				at += 1; left.index = sequence(level + 1)
				if tokens[at] ~= "]" then bad("arithmetic: missing ]") end
				at += 1
			end
		else bad("arithmetic: expected a number or variable") end
		-- Post-increment yields the old value and binds tighter than any operator.
		while tokens[at] == "++" or tokens[at] == "--" do
			left = { step = tokens[at], pre = false, target = variable(left, tokens[at]) }; at += 1
		end
		-- Assignment is right-associative and lower than everything but `?:`.
		if minimum == 0 and tokens[at] and ASSIGN[tokens[at]] then
			local op = tokens[at]; at += 1
			return { assign = op, target = variable(left, op), rhs = parse(0, level + 1) }
		end
		while tokens[at] do
			local op = tokens[at]
			local priority = precedence[op]
			if not priority or priority < minimum then break end
			at += 1
			left = { op = op, lhs = left, rhs = parse(op == "**" and priority or priority + 1, level + 1) }
		end
		if minimum == 0 and tokens[at] == "?" then
			at += 1; local yes = parse(0, level + 1)
			if tokens[at] ~= ":" then bad("arithmetic: expected :") end
			at += 1; left = { condition = left, yes = yes, no = parse(0, level + 1) }
		end
		return left
	end
	if #tokens == 0 then return 0 end
	local root = sequence(0)
	if tokens[at] then bad("unsupported arithmetic operator " .. tokens[at]) end
	local function integer(value: number): number
		if value ~= value or math.abs(value) > 9007199254740991 or value % 1 ~= 0 then
			bad("arithmetic result exceeds the exact integer range")
		end
		return value
	end
	-- Luau's bit32 operates on unsigned 32-bit values. Split safe integers into
	-- signed high / unsigned low limbs instead, so ~0 and negative shifts retain
	-- shell semantics. Results outside our documented exact range are errors.
	local function bitwise(fn: any, a: number, b: number): number
		local high = fn(math.floor(a / 4294967296), math.floor(b / 4294967296))
		if high >= 2147483648 then high -= 4294967296 end
		return integer(high * 4294967296 + fn(a % 4294967296, b % 4294967296))
	end
	local function eval(node: any): any
		if node.key then return node.key end
		local target = node.target
		local index = target and target.index and eval(target.index) or 0
		if node.step then
			local before = read(target.value, index)
			local after = integer(node.step == "++" and before + 1 or before - 1)
			Words.store(scope, target.value, index, tostring(after))
			return node.pre and after or before
		end
		if node.assign then
			local value = eval(node.rhs)
			if node.assign ~= "=" then
				local current = read(target.value, index)
				value = eval({ op = node.assign:sub(1, -2), lhs = { literal = current }, rhs = { literal = value } })
			end
			Words.store(scope, target.value, index, tostring(value))
			return value
		end
		if node.literal then return node.literal end
		if node.value then
			local value = node.value
			if value:match("^[%a_]") then return read(value, node.index and eval(node.index) or 0) end
			local n = value:match("^0[0-9]+$") and tonumber(value, 8) or tonumber(value)
			if value:match("^0[0-9]+$") and value:find("[89]") then bad("invalid octal number " .. value) end
			if not n then bad("invalid number " .. value) end
			return integer(n)
		end
		if node.condition then return eval(eval(node.condition) ~= 0 and node.yes or node.no) end
		if node.unary then
			local rhs = eval(node.rhs)
			if node.unary == "+" then return rhs elseif node.unary == "-" then return -rhs
			elseif node.unary == "!" then return rhs == 0 and 1 or 0 else return integer(-rhs - 1) end
		end
		local a, op = eval(node.lhs), node.op
		if op == "&&" and a == 0 then return 0 end
		if op == "||" and a ~= 0 then return 1 end
		local b = eval(node.rhs)
		if op == "," then return b end
		if op == "&&" or op == "||" then return b ~= 0 and 1 or 0 end
		if op == "==" then return a == b and 1 or 0 elseif op == "!=" then return a ~= b and 1 or 0
		elseif op == "<" then return a < b and 1 or 0 elseif op == "<=" then return a <= b and 1 or 0
		elseif op == ">" then return a > b and 1 or 0 elseif op == ">=" then return a >= b and 1 or 0 end
		if op == "+" then return integer(a + b) elseif op == "-" then return integer(a - b)
		elseif op == "*" then return integer(a * b) elseif op == "**" then return integer(a ^ b)
		elseif op == "/" or op == "%" then
			if b == 0 then bad("arithmetic: division by zero") end
			local quotient = a / b; quotient = quotient < 0 and math.ceil(quotient) or math.floor(quotient)
			return integer(op == "/" and quotient or a - quotient * b)
		elseif op == "&" then return bitwise(bit32.band, a, b) elseif op == "|" then return bitwise(bit32.bor, a, b)
		elseif op == "^" then return bitwise(bit32.bxor, a, b)
		else
			if b < 0 or b > 52 then bad("arithmetic shift count must be between 0 and 52") end
			return integer(op == "<<" and a * 2 ^ b or math.floor(a / 2 ^ b))
		end
	end
	return eval(root)
end

-- `&` is no glob character, but an unquoted one in ${x/pattern/replacement}
-- stands for the matched text, so quoting has to be recorded for it as well.
local function quotedChar(char: string): string
	return char:find("[\\*?%[%]&()|]") and ("\\" .. char) or char
end

local CLASSES = { alnum = "%w", alpha = "%a", blank = "[ \t]", cntrl = "%c", digit = "%d",
	graph = "[%w%p]", lower = "%l", print = "[%w%p ]", punct = "%p", space = "%s", upper = "%u", xdigit = "%x" }

-- The choices of @(a|b), from just past its parenthesis, and where it closes.
local function alternatives(pattern: string, at: number): ({ string }?, number)
	local out, level, from, i = {}, 0, at, at
	while i <= #pattern do
		local c = pattern:sub(i, i)
		if c == "\\" then i += 1
		elseif c == "[" then i = pattern:find("]", i + 2, true) or i
		elseif c == "(" then level += 1
		elseif c == ")" and level > 0 then level -= 1
		elseif c == ")" or c == "|" and level == 0 then
			out[#out + 1] = pattern:sub(from, i - 1); from = i + 1
			if c == ")" then return out, i end
		end
		i += 1
	end
	return nil, at
end

-- Glob matcher shared by pathname expansion, case and ${x#pattern}. Backslash
-- records quote protection; bracket classes/ranges have shell spelling, not
-- regex spelling. `extended` reads @(a|b), ?( ), *( ), +( ) and !( ).
local function glob(pattern: string, extended: boolean?): { any }
	local tokens, i = {}, 1
	local function character(at: number): (string, number)
		if pattern:sub(at, at) == "\\" and at < #pattern then return pattern:sub(at + 1, at + 1), at + 2 end
		return pattern:sub(at, at), at + 1
	end
	while i <= #pattern do
		local c = pattern:sub(i, i)
		local choices, close = nil, i
		if extended and pattern:find("^[@?*+!]%(", i) then choices, close = alternatives(pattern, i + 2) end
		if choices then
			local options = {}
			for index, choice in ipairs(choices) do options[index] = glob(choice, true) end
			tokens[#tokens + 1] = { group = c, options = options }; i = close + 1
		elseif c == "\\" then
			local value, after = character(i); tokens[#tokens + 1] = { literal = value }; i = after
		elseif c == "*" or c == "?" then
			if c ~= "*" or not tokens[#tokens] or not tokens[#tokens].star then
				tokens[#tokens + 1] = c == "*" and { star = true } or { any = true }
			end
			i += 1
		elseif c == "[" then
			local at, negate, members, count = i + 1, false, {}, 0
			if pattern:sub(at, at) == "!" or pattern:sub(at, at) == "^" then negate = true; at += 1 end
			while at <= #pattern and (pattern:sub(at, at) ~= "]" or count == 0) do
				local class = pattern:match("^%[:(%a+):%]", at)
				if class and CLASSES[class] then
					for byte = 0, 255 do
						if string.char(byte):match(CLASSES[class]) then members[string.char(byte)] = true end
					end
					at += #class + 4; count += 1
					continue
				end
				local first, after = character(at)
				if pattern:sub(after, after) == "-" and after + 1 <= #pattern and pattern:sub(after + 1, after + 1) ~= "]" then
					local last, finish = character(after + 1)
					for byte = first:byte(), last:byte() do members[string.char(byte)] = true end
					at = finish
				else members[first] = true; at = after end
				count += 1
			end
			if pattern:sub(at, at) == "]" then
				tokens[#tokens + 1] = { members = members, negate = negate }; i = at + 1
			else tokens[#tokens + 1] = { literal = "[" }; i += 1 end
		else tokens[#tokens + 1] = { literal = c }; i += 1 end
	end
	return tokens
end

-- Where in `text` the tokens can stop, having started anywhere in `previous`.
local function advance(tokens: { any }, text: string, previous: { [number]: boolean }, budget: any): { [number]: boolean }
	-- Dynamic programming bounds work to pattern x text, avoiding exponential
	-- backtracking on inputs such as *a*a*a*a*a* followed by a failing suffix.
	for _, token in ipairs(tokens) do
		budget.steps -= #text + 1
		if budget.steps < 0 then bad("glob match exceeds 1000000 steps") end
		local current = {}
		if token.group then
			local op = token.group
			local function once(starts: { [number]: boolean }): { [number]: boolean }
				local ends = {}
				for _, option in ipairs(token.options) do
					for at, on in pairs(advance(option, text, starts, budget)) do ends[at] = ends[at] or on end
				end
				return ends
			end
			if op == "!" then
				for start, on in pairs(previous) do
					if not on then continue end
					local ends = once({ [start] = true })
					for at = start, #text do current[at] = current[at] or not ends[at] end
				end
			else
				if op == "?" or op == "*" then current = table.clone(previous) end
				local starts, more = previous, true
				while more do
					more = false
					local fresh = {}
					for at, on in pairs(once(starts)) do
						if on and not current[at] then current[at] = true; fresh[at] = true; more = op == "*" or op == "+" end
					end
					starts = fresh
				end
			end
		else
			current[0] = token.star and previous[0] or false
			for at = 1, #text do
				local c = text:sub(at, at)
				if token.star then current[at] = previous[at] or current[at - 1]
				else
					local matches = token.any or token.literal == c
						or (token.members ~= nil and (token.members[c] == true) ~= token.negate)
					current[at] = previous[at - 1] and matches
				end
			end
		end
		previous = current
	end
	return previous
end

-- Every length of `text` the whole pattern matches from the front: ends[n] is
-- true when it matches text:sub(1, n).
local function reach(tokens: { any }, text: string): { [number]: boolean }
	return advance(tokens, text, { [0] = true }, { steps = 1000000 })
end

local function reversed(tokens: { any }): { any }
	local out = {}
	for at = #tokens, 1, -1 do
		local token = tokens[at]
		if token.group then
			local options = {}
			for index, option in ipairs(token.options) do options[index] = reversed(option) end
			token = { group = token.group, options = options }
		end
		out[#out + 1] = token
	end
	return out
end

function Words.matcher(pattern: string, extended: boolean?): (string) -> boolean
	local tokens = glob(pattern, extended)
	return function(text) return reach(tokens, text)[#text] == true end
end

-- As the shell has it. find's -name knows no @( ), so `*(1)` is a name to it.
function Words.matches(pattern: string, text: string): boolean
	return Words.matcher(pattern, true)(text)
end

-- How many characters of one end of `text` the pattern covers, or nil. A suffix
-- is the same question asked of both read backwards.
local function covers(tokens: { any }, text: string, suffix: boolean, longest: boolean): number?
	if suffix then tokens, text = reversed(tokens), text:reverse() end
	local ends = reach(tokens, text)
	for n = longest and #text or 0, longest and 0 or #text, longest and -1 or 1 do
		if ends[n] then return n end
	end
	return nil
end

-- ${x/pattern/replacement}. `with` is still a pattern, so an unquoted & can be
-- told from a quoted one.
local function replace(text: string, tokens: { any }, with: string, anchor: string?, global: boolean): string
	local function filled(matched: string): string
		return (with:gsub("\\?.", function(c)
			if c == "&" then return matched end
			return c:sub(-1)
		end))
	end
	if anchor then
		local n = covers(tokens, text, anchor == "%", true)
		if not n then return text end
		if anchor == "%" then return text:sub(1, #text - n) .. filled(text:sub(#text - n + 1)) end
		return filled(text:sub(1, n)) .. text:sub(n + 1)
	end
	if #tokens == 0 then return text end
	local star, first = false, tokens[1].literal
	for _, token in ipairs(tokens) do star = star or token.star == true or token.group ~= nil end
	local out, at, steps = {}, 1, 0
	repeat
		local n = nil
		if not first or first == text:sub(at, at) then
			-- Without a star the match is exactly one character per token.
			local rest = text:sub(at, star and -1 or at + #tokens - 1)
			steps += (#tokens + 1) * (#rest + 1)
			if steps > 1000000 then bad("pattern replacement exceeds 1000000 steps") end
			n = covers(tokens, rest, false, true)
		end
		if n and (n > 0 or text == "") then
			out[#out + 1] = filled(text:sub(at, at + n - 1)); at += n
			if not global then break end
		elseif n then
			-- Matched nothing, which *(x) can: the replacement goes in before the character.
			out[#out + 1] = filled("") .. text:sub(at, at); at += 1
			if not global then break end
		else out[#out + 1] = text:sub(at, at); at += 1 end
	until at > #text
	return table.concat(out) .. text:sub(at)
end

-- The unquoted slash between pattern and replacement. One in first position is
-- the pattern's own: ${x////-} replaces slashes.
local function delimiter(text: string): number?
	local i, quote = 1, nil
	while i <= #text do
		local c, pair = text:sub(i, i), text:sub(i, i + 1)
		if quote == "'" then
			if c == "'" then quote = nil end
			i += 1
		elseif c == "\\" then i += 2
		elseif pair == "$'" and not quote then i = Syntax.ansiQuote(text, i)
		elseif pair == "${" then i = Syntax.substitutionEnd(text, i + 2, "}", 1)
		elseif pair == "$(" then i = Syntax.substitutionEnd(text, i + 2, ")", 1)
		elseif c == "`" then i = Syntax.substitutionEnd(text, i + 1, "`", 1)
		elseif c == '"' then quote = quote == nil and '"' or nil; i += 1
		elseif c == "'" and not quote then quote = "'"; i += 1
		elseif c == "/" and not quote and i > 1 then return i
		else i += 1 end
	end
	return nil
end

-- The colon between offset and length, past one that belongs to a ?: or sits in
-- parentheses.
local function lengthAt(text: string): number?
	local i, level, ternary = 1, 0, 0
	while i <= #text do
		local c, pair = text:sub(i, i), text:sub(i, i + 1)
		if pair == "${" then i = Syntax.substitutionEnd(text, i + 2, "}", 1); continue end
		if pair == "$(" then i = Syntax.substitutionEnd(text, i + 2, ")", 1); continue end
		if c == "(" then level += 1 elseif c == ")" then level -= 1
		elseif c == "?" and level == 0 then ternary += 1
		elseif c == ":" and level == 0 then
			if ternary == 0 then return i end
			ternary -= 1
		end
		i += 1
	end
	return nil
end

-- What ${x#p} ${x%p} ${x/p/r} ${x^p} ${x,p} do to a value, or nil when the tail is
-- none of them. A function because $@ applies it to each argument.
local function rewriter(tail: string, nested: (string, string) -> string, extended: boolean?): ((string) -> string)?
	local op = tail:sub(1, 1)
	local twice = tail:sub(2, 2) == op
	local rest = tail:sub(twice and 3 or 2)
	if op == "#" or op == "%" then
		local tokens = glob(nested(rest, "pattern"), extended)
		return function(text)
			local n = covers(tokens, text, op == "%", twice) or 0
			return op == "%" and text:sub(1, #text - n) or text:sub(n + 1)
		end
	elseif op == "/" then
		local slash = delimiter(rest)
		local pattern = slash and rest:sub(1, slash - 1) or rest
		local anchor = not twice and pattern:match("^[#%%]") or nil
		local tokens = glob(nested(anchor and pattern:sub(2) or pattern, "pattern"), extended)
		local with = slash and nested(rest:sub(slash + 1), "pattern") or ""
		return function(text) return replace(text, tokens, with, anchor, twice) end
	elseif op == "^" or op == "," then
		local tokens = rest ~= "" and glob(nested(rest, "pattern"), extended) or nil
		return function(text)
			return (text:gsub(twice and "." or "^.", function(c)
				if tokens and not reach(tokens, c)[1] then return c end
				return op == "^" and c:upper() or c:lower()
			end))
		end
	end
	return nil
end

-- Braces are expanded before parameters. Quoted braces, ${...}, and braces in
-- command substitutions are skipped, so expansion cannot come from a value.
local function braces(raw: string, depth: number): { string }
	if depth > 32 then bad("brace expansion nested more than 32 deep") end
	local open, level, commas, quote, i = nil, 0, {}, nil, 1
	while i <= #raw do
		local c = raw:sub(i, i)
		if c == "\\" then i += 2; continue end
		-- Skipped inside double quotes too: a quote in there is not the word's own.
		if quote ~= "'" and raw:sub(i, i + 1) == "$(" then i = Syntax.substitutionEnd(raw, i + 2, ")", 1); continue
		elseif quote ~= "'" and raw:sub(i, i + 1) == "${" then i = Syntax.substitutionEnd(raw, i + 2, "}", 1); continue
		elseif quote ~= "'" and c == "`" then i = Syntax.substitutionEnd(raw, i + 1, "`", 1); continue
		elseif quote then if c == quote then quote = nil end
		elseif raw:sub(i, i + 1) == "$'" then i = Syntax.ansiQuote(raw, i); continue
		elseif raw:sub(i, i + 1) == "<(" then i = Syntax.substitutionEnd(raw, i + 2, ")", 1); continue
		elseif c == "'" or c == '"' then quote = c
		elseif c == "{" then level += 1; if level == 1 then open = i; commas = {} end
		elseif c == "," and level == 1 then commas[#commas + 1] = i
		elseif c == "}" and level > 0 then
			level -= 1
			if level == 0 then
				local choices = {}
				if #commas > 0 then
					local at = open + 1
					for _, comma in ipairs(commas) do choices[#choices + 1] = raw:sub(at, comma - 1); at = comma + 1 end
					choices[#choices + 1] = raw:sub(at, i - 1)
				else
					local body = raw:sub(open + 1, i - 1)
					local first, last, step = body:match("^([%-]?%d+)%.%.([%-]?%d+)%.%.([%-]?%d+)$")
					if not first then first, last = body:match("^([%-]?%d+)%.%.([%-]?%d+)$") end
					local letters = false
					if not first then first, last = body:match("^(%a)%.%.(%a)$"); letters = first ~= nil end
					if first then
						local a, b = letters and first:byte() or tonumber(first), letters and last:byte() or tonumber(last)
						local increment = math.abs(tonumber(step) or 1)
						if math.abs(a) > 9007199254740991 or math.abs(b) > 9007199254740991 or increment > 9007199254740991 then
							bad("brace range exceeds the exact integer range")
						end
						if increment == 0 then increment = 1 end
						if a > b then increment = -increment end
						if math.floor(math.abs((b - a) / increment)) + 1 > MAX_WORDS then bad("brace expansion exceeds 10000 words") end
						local width = (first:match("^%-?0%d") or last:match("^%-?0%d")) and math.max(#first, #last) or 0
						for n = a, b, increment do choices[#choices + 1] = letters and string.char(n) or string.format("%0" .. width .. "d", n) end
					end
				end
				if #choices > 0 then
					local out = {}
					for _, choice in ipairs(choices) do
						for _, result in ipairs(braces(raw:sub(1, open - 1) .. choice .. raw:sub(i + 1), depth + 1)) do
							out[#out + 1] = result
							if #out > MAX_WORDS then bad("brace expansion exceeds 10000 words") end
						end
					end
					return out
				end
			end
		end
		i += 1
	end
	return { raw }
end

-- `folders` collects the paths that name a script which holds others, when the
-- pattern fits its folder too: Main* is Main.luau and Main, *.luau only the file.
local function paths(field: any, context: any, folders: { [string]: boolean }): { string }
	if not field.magic then return { field.text } end
	local options = context.options
	local absolute = field.text:sub(1, 1) == "/"
	local function shown(name: string, segment: string): boolean
		return name:sub(1, 1) ~= "." or segment:sub(1, 1) == "." or options.dotglob == true
	end
	local current = { absolute and "/" or "" }
	for segment, slash in field.pattern:gmatch("([^/]+)(/?)") do
		local nextPaths = {}
		for _, parent in ipairs(current) do
			local prefix = parent == "" and "" or parent == "/" and "/" or parent .. "/"
			if segment == "**" and options.globstar then
				-- Itself and every folder under it, and what they hold when nothing follows.
				local last = slash == ""
				if not last then nextPaths[#nextPaths + 1] = parent
				elseif parent ~= "" then nextPaths[#nextPaths + 1] = prefix end
				local function under(folder: string, start: string)
					for _, name in ipairs(last and context.list(folder, false) or {}) do
						if shown(name, segment) then nextPaths[#nextPaths + 1] = start .. name end
					end
					for _, name in ipairs(context.list(folder, true)) do
						if shown(name, segment) then
							if not last then nextPaths[#nextPaths + 1] = start .. name end
							under(start .. name, start .. name .. "/")
						end
					end
					if #nextPaths > MAX_WORDS then bad("pathname expansion exceeds 10000 words") end
				end
				under(parent == "" and "." or parent, prefix)
			elseif not segment:find("[*?%[]") and not segment:find("[@+!]%(") then
				nextPaths[#nextPaths + 1] = prefix .. segment:gsub("\\(.)", "%1")
			else
				local names, holders = context.list(parent == "" and "." or parent, slash ~= "")
				for _, name in ipairs(names) do
					if shown(name, segment) and Words.matches(segment, name) then
						nextPaths[#nextPaths + 1] = prefix .. name
						local folder = slash == "" and holders and holders[name]
						if folder and Words.matches(segment, folder) then folders[prefix .. name] = true end
					end
				end
			end
			if #nextPaths > MAX_WORDS then bad("pathname expansion exceeds 10000 words") end
		end
		current = nextPaths
	end
	local result = {}
	for _, path in ipairs(current) do
		if context.exists(path) then result[#result + 1] = path .. (field.text:sub(-1) == "/" and "/" or "") end
	end
	if #result == 0 then return options.nullglob and {} or { field.text } end
	table.sort(result)
	return result
end

-- context supplies variables, positional parameters, status, command capture,
-- and directory reads; there is no dependency here on Instances or handlers.
function Words.expand(raw: string, context: any, mode: string?, nesting: number?): { string }
	local depth = nesting or 0
	if depth > 32 then bad("parameter expansion nested more than 32 deep") end
	local split = mode == nil
	local variants = split and braces(raw, 0) or { raw }
	local result: any, folders = {}, {}
	for _, variant in ipairs(variants) do
		local function emptyField() return { parts = {}, patterns = {}, bytes = 0, magic = false, keep = false } end
		-- `quoted` is inside the word of a "${x:-word}", where a double quote is
		-- dropped and a single one is text.
		local quoted = mode == "quoted"
		local fields, field, quote, i = {}, emptyField(), quoted and '"' or nil, 1
		local function flush(force: boolean?)
			if field.keep or field.bytes > 0 or force then
				field.text, field.pattern = table.concat(field.parts), table.concat(field.patterns)
				field.parts, field.patterns = nil, nil
				fields[#fields + 1] = field
			end
			field = emptyField()
		end
		local function append(text: string, protected: boolean, splitting: boolean?)
			if #text > MAX_BYTES then bad("expansion exceeds 1000000 bytes") end
			local ifs = context.vars.IFS
			if ifs == nil then ifs = " \t\n" end
			for c in text:gmatch(".") do
				if split and splitting and not protected and ifs:find(c, 1, true) then
					flush(not c:match("[ \t\n]"))
				else
					field.bytes += 1
					if field.bytes > MAX_BYTES then bad("expansion exceeds 1000000 bytes") end
					field.parts[#field.parts + 1] = c
					if mode == "regex" then
						field.patterns[#field.patterns + 1] = protected and c:find("[.*+?{}%[%]^$|()\\]") and "\\" .. c or c
					else field.patterns[#field.patterns + 1] = protected and quotedChar(c) or c == "\\" and "\\\\" or c end
					field.magic = field.magic or (not protected and c:find("[*?%[(]") ~= nil)
				end
			end
		end
		-- As one string, $@ is joined by spaces and $* by the first IFS character.
		local function joined(list: { string }, name: string): string
			return table.concat(list, name == "*" and (context.vars.IFS or " "):sub(1, 1) or " ")
		end
		local function parameter(name: string, index: any): string?
			if index then return Words.element(context, name, index) end
			if name == "?" then return tostring(context.status()) end
			if name == "#" then return tostring(#context.args) end
			if name == "0" then return context.name or "bash" end
			if name:match("^%d+$") then return context.args[tonumber(name)] end
			if name == "@" or name == "*" then return joined(context.args, name) end
			return context.vars[name]
		end
		-- Every read but ${x-d} and its kin, which exist to ask about an unset name.
		local function required(name: string, index: any): string
			local value = parameter(name, index)
			if value == nil and context.nounset then
				fatal((name:match("^%d") and "$" or "") .. name .. (index and "[" .. index .. "]" or "") .. ": unbound variable")
			end
			return value or ""
		end
		local function nested(source: string, as: string): string
			return table.concat(Words.expand(source, context, as, depth + 1))
		end
		local function number(source: string): number
			return Words.arithmetic(nested(source, "assignment"), context, 0, context.nounset)
		end
		-- What is between the brackets of name[...]: a key as text, or an index.
		local function place(name: string, source: string): any
			if context.kinds[name] == "map" then return nested(source, "assignment") end
			return number(source)
		end
		-- ${!x} reads the variable x names. Anything after the name applies to that one.
		local function followed(expression: string): string
			local name, rest = expression:match("^!([%a_][%w_]*)(.*)$")
			if not name then name, rest = expression:match("^!(%d+)(.*)$") end
			if not name then name, rest = expression:match("^!(#)(.*)$") end
			if not name or rest == "[@]" or rest == "[*]" or rest == "*" or rest == "@" then return expression end
			local subscript = rest:match("^%b[]")
			local target = parameter(name, subscript and place(name, subscript:sub(2, -2)))
			if not target then fatal(name .. ": invalid indirect expansion") end
			if not (target:find("^[%a_][%w_]*$") or target:find("^[%a_][%w_]*%b[]$") or target:find("^%d+$")) then
				fatal(target .. ": invalid variable name")
			end
			return target .. rest:sub(#(subscript or "") + 1)
		end
		-- The word of ${x:-word} is read in place of the expansion, so its quotes and
		-- its "$@" make words as they do outside one. `outer` is what to go back to.
		local outer = nil
		while outer or i <= #variant do
			if i > #variant then
				variant, i, quote, quoted, outer = outer.variant, outer.i, outer.quote, outer.quoted, outer.outer
				continue
			end
			local c = variant:sub(i, i)
			local protected = quote ~= nil or mode == "assignment" or mode == "heredoc"
			if c == "\\" and quote ~= "'" then
				local after = variant:sub(i + 1, i + 1)
				if mode == "heredoc" and not quoted and not (after == "\\" or after == "$" or after == "`" or after == "\n") then
					append(c, true); i += 1
				elseif quote == nil or after:find('[\\$`"]') or after == "\n" or quoted and after == "}" then
					if after ~= "\n" then append(after, true); field.keep = true end
					i += 2
				else append(c, protected); i += 1 end
			elseif quoted and c == '"' then i += 1
			elseif mode ~= "heredoc" and c == quote then quote = nil; i += 1
			elseif mode ~= "heredoc" and not quote and variant:sub(i, i + 1) == "$'" then
				local after, body = Syntax.ansiQuote(variant, i)
				append(Builtins.ansi(body), true); field.keep = true; i = after
			-- $"..." asks for a translation, and there are none: the $ just goes.
			elseif mode ~= "heredoc" and not quote and variant:sub(i, i + 1) == '$"' then i += 1
			elseif mode ~= "heredoc" and not quote and (c == "'" or c == '"') then quote = c; field.keep = true; i += 1
			-- Not when nested: 1<(2) in arithmetic is a comparison.
			elseif mode ~= "heredoc" and not quote and depth == 0 and variant:sub(i, i + 1) == "<(" then
				local after = Syntax.substitutionEnd(variant, i + 2, ")", 1)
				append(context.file(variant:sub(i + 2, after - 2)), true); i = after
			elseif quote ~= "'" and variant:sub(i, i + 2) == "$((" then
				local after = Syntax.substitutionEnd(variant, i + 2, ")", 1)
				if variant:sub(after - 2, after - 1) ~= "))" then bad("arithmetic: missing ))") end
				append(tostring(number(variant:sub(i + 3, after - 3))), protected, true); i = after
			elseif quote ~= "'" and (variant:sub(i, i + 1) == "$(" or c == "`") then
				local backtick = c == "`"
				local after = Syntax.substitutionEnd(variant, i + (backtick and 1 or 2), backtick and "`" or ")", 1)
				local inner = variant:sub(i + (backtick and 1 or 2), after - 2)
				if backtick then inner = inner:gsub("\\([\\$`])", "%1") end
				local output = context.capture(inner)
				append(output:gsub("\n+$", ""), protected, true); i = after
			elseif quote ~= "'" and c == "$" then
				local name, after, value
				local words = nil -- $@ and $* as a list
				local instead = nil -- the word of ${x:-word} or ${x:+word}, when it is used
				local within = quote == '"' or mode == "heredoc"
				if variant:sub(i + 1, i + 1) == "{" then
					after = Syntax.substitutionEnd(variant, i + 2, "}", 1)
					local expression = followed(variant:sub(i + 2, after - 2))
					local counted = expression:match("^#([%a_][%w_]*)$") or expression:match("^#(%d+)$")
					-- name[subscript], with # for how many or how long and ! for which.
					local sigil, array, subscript = expression:match("^([#!]?)([%a_][%w_]*)(%b[])")
					local every = subscript == "[@]" or subscript == "[*]"
					local whole = array and expression == sigil .. array .. subscript
					if sigil == "#" and whole then
						local at = not every and place(array, subscript:sub(2, -2)) or 0
						local exists = context.vars[array] ~= nil or context.arrays[array] ~= nil
						if every and context.nounset and not exists then fatal(array .. ": unbound variable")
						elseif exists and not Words.index(context, array, at) then fatal(array .. subscript .. ": bad array subscript") end
						value = tostring(every and #Words.elements(context, array) or #required(array, at))
					elseif sigil == "!" and whole and every then
						name, words = subscript:sub(2, 2), {}
						for at, index in ipairs((Words.elements(context, array))) do words[at] = tostring(index) end
						value = joined(words, name)
					elseif expression:find("^![%a_][%w_]*[@*]$") then
						local prefix = expression:sub(2, -2)
						name, words = expression:sub(-1), {}
						for _, from in ipairs({ context.vars, context.arrays }) do
							for variable in pairs(from) do
								if variable:sub(1, #prefix) == prefix and not table.find(words, variable) then words[#words + 1] = variable end
							end
						end
						table.sort(words)
						value = joined(words, name)
					elseif counted then value = tostring(#required(counted))
					elseif expression == "#@" or expression == "#*" then value = tostring(#context.args)
					else
						if sigil ~= "" then array = nil end
						name = array or expression:match("^([%a_][%w_]*)") or expression:match("^(%d+)") or expression:match("^([?@*#])")
						if not name then bad("bad substitution: ${" .. expression .. "}") end
						local tail = expression:sub(#name + (array and #subscript or 0) + 1)
						words = (name == "@" or name == "*") and context.args or nil
						local index, indices = nil, nil
						if array and every then
							name = subscript:sub(2, 2)
							indices, words = Words.elements(context, array)
						elseif array then index = place(array, subscript:sub(2, -2)) end
						value = words and joined(words, name) or parameter(name, index)
						local op, operand = tail:match("^(:?[%-%+%=%?])(.*)$")
						if tail == "" then value = words and value or required(name, index)
						elseif op then
							local absent = value == nil or (op:sub(1, 1) == ":" and value == "")
								or (words ~= nil and #words == 0)
							local action = op:sub(-1)
							if (action == "+" and not absent) or (action ~= "+" and absent) then
								if action == "-" or action == "+" then instead = operand
								else
									value, words = nested(operand, within and "quoted" or "assignment"), nil
									if action == "?" then fatal(name .. ": " .. (value ~= "" and value or "parameter null or not set")) end
									if not name:match("^[%a_][%w_]*$") then bad("cannot assign to " .. name) end
									Words.store(context, name, index or 0, value)
								end
							elseif action == "+" then value = "" end
						elseif tail:match("^:.") then
							value = words and value or required(name, index)
							local colon = lengthAt(tail:sub(2))
							local from = number(tail:sub(2, colon or -1))
							local count = colon and number(tail:sub(colon + 2)) or nil
							if indices then
								-- By index, which is not by place when some are missing.
								if context.kinds[array] == "map" then bad("a map has no order to slice: ${" .. expression .. "}") end
								if count and count < 0 then bad(count .. ": substring expression < 0") end
								if from < 0 then from += (indices[#indices] or -1) + 1 end
								local all = words
								words = {}
								for at, position in ipairs(indices) do
									if from >= 0 and position >= from and (not count or #words < count) then words[#words + 1] = all[at] end
								end
								value = joined(words, name)
							else
								-- $@ counts from $0, so ${@:1} is every argument.
								local total = words and #words + 1 or #value
								if from < 0 then from += total end
								local stop = not count and total or count < 0 and total + count or math.min(total, from + count)
								if from < 0 or from > total then from, stop = 0, 0
								elseif count and count < 0 and (words or stop < from) then
									bad(count .. ": substring expression < 0")
								end
								if words then
									local all = { parameter("0"), table.unpack(words) }
									words = {}; table.move(all, from + 1, stop, 1, words)
								else value = value:sub(from + 1, stop) end
							end
						else
							local unset = value == nil
							value = words and value or required(name, index)
							local rewrite = rewriter(tail, nested, context.options.extglob)
							if not rewrite then bad("unsupported parameter expansion: ${" .. expression .. "}") end
							if words then
								local rewritten = {}
								for index, word in ipairs(words) do rewritten[index] = rewrite(word) end
								words = rewritten
							-- ${x/#/-} puts a - before an empty x, and nothing before no x.
							elseif not unset then value = rewrite(value) end
						end
						if words then value = joined(words, name) end
					end
				else
					name = variant:sub(i + 1):match("^([%a_][%w_]*)") or variant:sub(i + 1):match("^([%d?@*#])")
					if name then value = required(name); after = i + #name + 1 end
					words = (name == "@" or name == "*") and context.args or nil
				end
				if instead then
					outer = { variant = variant, i = after, quote = quote, quoted = quoted, outer = outer }
					variant, i, quoted, quote = instead, 1, within, within and '"' or nil
				elseif after then
					-- Unquoted, both are joined for IFS to split again, unless it is empty.
					if words and split and (quote and name == "@" or not quote and context.vars.IFS == "") then
						for index, arg in ipairs(words) do
							if index > 1 then flush(quote ~= nil) end
							append(arg, protected, true); field.keep = field.keep or quote ~= nil
						end
						if #words == 0 and not quoted and variant == '"' .. variant:sub(i, after - 1) .. '"' then field.keep = false end
					else append(words and split and joined(words, "*") or value or "", protected, true) end
					i = after
				else append(c, protected); i += 1 end
			elseif c == "~" and not quote and mode ~= "heredoc" and (i == 1 or (mode == "assignment"
				and variant:sub(i - 1, i - 1):find("[:=]") ~= nil))
				and (variant:sub(i + 1, i + 1) == "/" or i == #variant
					or (mode == "assignment" and variant:sub(i + 1, i + 1) == ":")) then
				-- bash expands a tilde at the start of an assignment's value AND after
				-- each unquoted colon in it, which is what makes PATH-shaped values
				-- work. Only position 1 of the whole word expanded here, so `A=~/x`
				-- did and `export B=~/x`, `local C=~/x` and `D=x:~/z` did not -- three
				-- spellings of one thing disagreeing.
				append(context.vars.HOME or "~", true); i += 1
			else append(c, protected, outer ~= nil); i += 1 end
		end
		flush(not split)
		for _, part in ipairs(fields) do
			if mode == "pattern" or mode == "regex" then result[#result + 1] = part.pattern
			elseif split then for _, path in ipairs(paths(part, context, folders)) do result[#result + 1] = path end
			else result[#result + 1] = part.text end
			if #result > MAX_WORDS then bad("expansion exceeds 10000 words") end
		end
	end
	if next(folders) then result.folders = folders end
	return result
end

return Words
