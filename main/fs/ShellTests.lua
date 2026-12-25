local Regression = {}
function Regression.run(Terminal, Shell)
	local fixture = Instance.new("Folder")
	fixture.Name = "ShellTests"
	fixture.Parent = game:GetService("ServerStorage")
	local ok, result = pcall(function()
		local term = Terminal.new(fixture)
		local root = term:pwd()
		local count = 0
		local function check(line, expected)
			local actual = term:shell(line)
			assert(actual == expected, string.format("%s\nexpected %q\nactual   %q", line, expected, actual))
			count += 1
		end
		local function file(name, text, parent)
			local item = Instance.new("ModuleScript"); item.Name, item.Source, item.Parent = name, text, parent or fixture; return item
		end
		local function contains(line, pattern)
			local actual = term:shell(line)
			assert(actual:find(pattern, 1, true), line .. " expected " .. pattern .. ", got " .. actual)
			count += 1
		end

		-- Source capture and the review renderer, in their own fixture so the
		-- scripts these create cannot turn up in another test's `ls`. First in the
		-- file deliberately: this is the path the console's diff is built from, and
		-- a failure anywhere later must not stop it being checked.
		local captureRoot = Instance.new("Folder")
		captureRoot.Name, captureRoot.Parent = "capture", fixture
		local cterm = Terminal.new(captureRoot)
		-- Source capture: what one tool call changed, for the console's diff.
		-- The rules worth pinning are that a scope collects only the writes made
		-- inside it, that several edits to one script within one call are ONE
		-- record rather than a replay of intermediate states, and that a write
		-- changing nothing records nothing.
		assert(#cterm:endCapture() == 0, "endCapture invented records with no scope open")
		cterm:write("cap.luau", "return 1\n")
		assert(#cterm:endCapture() == 0, "a write outside any capture scope was recorded")
		cterm:beginCapture()
		assert(cterm:write("made.luau", "return 1\n"), "capture fixture write failed")
		cterm:write("made.luau", "return 2\n")
		cterm:edit("made.luau", "return 2", "return 3")
		cterm:write("cap.luau", "return 1\n")
		local records = cterm:endCapture()
		assert(#records == 1, string.format("expected one merged record, got %d", #records))
		assert(records[1].kind == "created", "a script the call created was not marked as created")
		assert(records[1].before == "" and records[1].after == "return 3\n",
			string.format("merge kept %q -> %q", records[1].before, records[1].after))
		assert(#cterm:endCapture() == 0, "a closed scope kept collecting")

		-- A shell write is captured by the same hook, with nothing added for it:
		-- redirection, `sed -i`, curl-to-script and git materialization all route
		-- through Terminal:write. This is the check that says so.
		cterm:beginCapture()
		cterm:shell("echo one > redirected.luau")
		cterm:shell("sed -i 's/one/two/' redirected.luau")
		local shellRecords = cterm:endCapture()
		assert(#shellRecords == 1, string.format("shell writes: expected one record, got %d", #shellRecords))
		assert(shellRecords[1].kind == "created" and shellRecords[1].after == "two\n",
			string.format("shell write recorded %q, kind=%s",
				shellRecords[1].after, shellRecords[1].kind))

		-- The review renderer. Pure text, so what the console will draw is
		-- checked here rather than by looking at the widget.
		local SourceDiff = require(script.Parent.Parent:WaitForChild("ui"):WaitForChild("SourceDiff"))
		cterm:beginCapture()
		cterm:write("review.luau", "local a = 1\nlocal b = 2\nlocal c = 3\n")
		local made = SourceDiff.files(cterm:endCapture())
		assert(#made == 1 and made[1].kind == "created", "a created script did not reach the renderer as created")
		assert(SourceDiff.summary(made):find("(new)", 1, true), "a created script is not marked in the summary")
		assert(made[1].added == 3 and made[1].removed == 0,
			string.format("created script counted +%d -%d", made[1].added, made[1].removed))

		cterm:beginCapture()
		cterm:edit("review.luau", "local b = 2", "local b = 22")
		local edited = SourceDiff.files(cterm:endCapture())
		assert(edited[1].added == 1 and edited[1].removed == 1,
			string.format("a one-line edit counted +%d -%d", edited[1].added, edited[1].removed))
		local patch = SourceDiff.body(edited)
		assert(patch:find("@@", 1, true), "the patch carries no hunk header")
		assert(patch:find("\n-local b = 2\n", 1, true) and patch:find("\n+local b = 22", 1, true),
			"the patch does not show the replaced line both ways:\n" .. patch)
		assert(patch:find("\n local a = 1\n", 1, true), "the patch dropped its context lines")

		-- The cap says what it withheld rather than truncating in silence.
		local short, hidden = SourceDiff.body(edited, 2)
		assert(hidden == 4 and select(2, short:gsub("\n", "")) == 1,
			string.format("cap withheld %d lines and kept %q", hidden, short))

		cterm:beginCapture()
		cterm:write("m1.luau", "return 1\n")
		cterm:write("m2.luau", "return 2\n")
		local several = SourceDiff.files(cterm:endCapture())
		assert(#several == 2, "two changed scripts did not produce two files")
		assert(SourceDiff.summary(several):find("2 scripts changed", 1, true),
			"a multi-script call does not say so: " .. SourceDiff.summary(several))
		assert(SourceDiff.body(several):find("m2", 1, true),
			"a multi-script patch does not name each script")

		-- rm records what it took, read while the scripts were still in the tree
		-- and still had a path. A ModuleScript with children is ordinary here, so
		-- a deleted package reports every module in it, not only its root.
		cterm:shell("mkdir -p pkg")
		cterm:write("pkg/init.luau", "return 1\n")
		cterm:write("pkg/helper.luau", "return 2\n")
		cterm:beginCapture()
		cterm:remove("pkg")
		local removed = cterm:endCapture()
		assert(#removed == 2, string.format("rm of a package recorded %d scripts", #removed))
		for _, entry in ipairs(removed) do
			assert(entry.kind == "deleted" and entry.after == "" and entry.before ~= "",
				"rm did not record the source it removed")
			assert(entry.path:find("pkg", 1, true),
				"rm recorded a path from after the detach: " .. entry.path)
		end

		-- mv moves one Instance, so its source did not change. Reporting a delete
		-- plus a create there would invent two edits out of none.
		cterm:write("mover.luau", "return 1\n")
		cterm:beginCapture()
		cterm:move("mover.luau", "moved.luau")
		assert(#cterm:endCapture() == 0, "mv reported a source change")

		-- reload swaps in a fresh clone carrying the same text: same reasoning.
		cterm:beginCapture()
		cterm:reload({ "moved.luau" })
		assert(#cterm:endCapture() == 0, "reload reported a source change")

		-- mv ONTO an existing script is a real loss: the destination is
		-- unparented and its text is gone with nothing else recording it. The
		-- moved script itself is still not a change.
		cterm:write("keep.luau", "return 'kept'\n")
		cterm:write("victim.luau", "return 'doomed'\n")
		cterm:beginCapture()
		cterm:move("keep.luau", "victim.luau")
		local clobbered = cterm:endCapture()
		assert(#clobbered == 1, string.format("mv over a script recorded %d changes", #clobbered))
		assert(clobbered[1].kind == "deleted" and clobbered[1].before == "return 'doomed'\n",
			"mv did not record the script it replaced")
		assert(clobbered[1].path:find("victim", 1, true),
			"mv recorded a path from after the detach: " .. clobbered[1].path)

		-- cp records what landed. An overwrite is paired with what it replaced,
		-- so it reads as an edit rather than as a file appearing from nowhere.
		cterm:write("origin.luau", "return 'a'\n")
		cterm:beginCapture()
		cterm:copy("origin.luau", "fresh.luau")
		local copied = cterm:endCapture()
		assert(#copied == 1 and copied[1].kind == "created" and copied[1].after == "return 'a'\n",
			"cp did not record the script it created")
		cterm:write("target.luau", "return 'old'\n")
		cterm:beginCapture()
		cterm:copy("origin.luau", "target.luau")
		local over = cterm:endCapture()
		assert(#over == 1 and over[1].kind == "modified"
			and over[1].before == "return 'old'\n" and over[1].after == "return 'a'\n",
			"cp over an existing script did not pair with what it replaced")

		-- cp -r of a package records every module the clone landed, not just its
		-- root: a copied package that reported one file would be lying about the
		-- rest by omission.
		cterm:shell("mkdir -p tree")
		cterm:write("tree/one.luau", "return 1\n")
		cterm:write("tree/two.luau", "return 2\n")
		cterm:beginCapture()
		cterm:copy("tree", "treecopy", { recursive = true })
		local cloned = cterm:endCapture()
		assert(#cloned == 2, string.format("cp -r of a package recorded %d scripts", #cloned))
		for _, entry in ipairs(cloned) do
			assert(entry.kind == "created" and entry.path:find("treecopy", 1, true),
				"cp -r recorded the source rather than the copy: " .. entry.path)
		end

		-- The whole path the console draws from: dispatch opens the scope, the
		-- tool writes, dispatch hands the changes back BESIDE the model's result.
		--
		-- Tested here because a stale or unwired Tools.lua fails silently — no
		-- scope, so no changes, so no diff and no error — which looks exactly
		-- like the feature being switched off.
		local Tools = require(script.Parent.Parent:WaitForChild("agent"):WaitForChild("Tools"))
		cterm:write("dispatched.luau", "local a = 1\nprint(a)\nreturn a\n")
		local dispatched, dispatchedChanges = Tools.dispatch(term, "edit", {
			path = cterm:pwd() .. "/dispatched.luau",
			old_string = "print(a)",
			new_string = "print(a + 1)",
		})
		assert(dispatched:find("edited", 1, true),
			"dispatch did not run the edit tool: " .. tostring(dispatched))
		assert(dispatchedChanges and #dispatchedChanges == 1,
			"dispatch returned no source changes for an edit that changed source")
		assert(dispatchedChanges[1].after:find("print(a + 1)", 1, true),
			"dispatch returned a change that does not carry the new source")
		-- And a read-only call returns nothing, or every tool row would grow a diff.
		local _, readOnlyChanges = Tools.dispatch(term, "bash", { command = "ls" })
		assert(readOnlyChanges == nil, "a read-only call reported source changes")
		captureRoot:Destroy()

		check("true; echo $?; false; echo $?", "0\n1")
		check("false || true; echo $?", "0")
		check("printf '%s:%04d\\n' answer 7", "answer:0007")
		check("printf '%s' 'a\0b'", "a\0b")
		local quoted = term:shell("printf %.2q 'a b'")
		check("printf %s " .. quoted, "a ")
		check("printf '%s' a; printf '%s' b", "ab")
		check("printf '<%s>\\n' a b", "<a>\n<b>")
		check("printf '%s' 'x y' | wc -c", "3")
		check("echo -n a; echo b", "ab")
		check("NAME=world; echo \"hello $NAME\"", "hello world")
		check("echo '$NAME' \\$NAME", "$NAME $NAME")
		check("NAME='a; echo injected'; printf '%s' \"$NAME\"", "a; echo injected")
		check("NAME='a b'; printf '<%s>' $NAME", "<a><b>")
		check("printf '<%s>' \"$NAME\"", "<a b>")
		check("export KEY='a b'; echo \"$KEY\"", "a b")
		check("KEY=temporary true; echo \"$KEY\"", "a b")
		contains("KEY=temporary BAD=$((1/0)) true", "division by zero")
		check("echo \"$KEY\"", "a b")
		check("echo $HOME; echo $((1 + 2 * 3))", "/\n7")
		check("echo $((~0)) $((-8 >> 2)) $((1 << 40)) $((1099511627776 | 3)) $((-1 & 1099511627776))", "-1 -2 1099511627776 1099511627779 1099511627776")
		check("echo $((0 && 1/0)) $((1 ? 7 : 1/0)) $((-7 / 2)) $((-7 % 2))", "0 7 -3 -1")
		check("i=0; while [ $i -lt 3 ]; do printf %s $i; i=$((i+1)); done", "012")
		check("if false; then echo wrong; elif true; then echo right; else echo wrong; fi", "right")
		check("if true; then printf a; if false; then echo wrong; else printf b; fi; fi", "ab")
		check("false && echo $(cat missing); true || echo $(cat missing)", "")
		check("case foo.lua in *.txt) echo wrong;; *.lua|*.luau) echo right;; *) echo wrong;; esac", "right")
		check("case '*' in \"*\") echo literal;; *) echo wildcard;; esac", "literal")
		check("{ printf a; printf b; } | wc -c", "2")
		check("greet() { printf '%s:%s' \"$1\" \"$2\"; }; greet hi there", "hi:there")
		check("command -v greet; command -V greet", "greet\ngreet is a shell function")
		check("echo() { printf function; }; echo; command echo builtin; unset -f echo", "functionbuiltin")
		check("function first { local KEY=local; echo $KEY; return 7; echo wrong; }; first; echo $?; echo \"$KEY\"", "local\n7\na b")
		check("for f in a b; do echo \"$(echo \"$f\")\"; done", "a\nb")
		check("printf '%s' \"$(printf 'a; b')\"", "a; b")
		check("echo `echo nested`", "nested")
		check("echo {probe,verify}.luau", "probe.luau verify.luau")
		check("echo a{1,2}{x,y}", "a1x a1y a2x a2y")
		check("echo {03..01}", "03 02 01")
		check("echo '{a,b}'", "{a,b}")
		file("alpha", "return 1"); file("beta", "return 2")
		check("echo *.luau", "alpha.luau beta.luau")
		check("echo '*.luau'", "*.luau")
		check("echo [ab]*.luau", "alpha.luau beta.luau")
		check("echo [!b]*.luau", "alpha.luau")
		check("grep -l return *.luau | wc -l", "2")
		check("cat *.luau", "return 1return 2")
		file("literal*", "return 3")
		check("cat 'literal*.luau'", "return 3")
		check("case ']' in []]) echo yes;; *) echo no;; esac", "yes")
		check("printf 'a\\nb\\n' | while IFS= read -r line; do printf '[%s]' \"$line\"; done", "[a][b]")
		check("printf 'a\\nb' | while IFS= read -r line || [ -n \"$line\" ]; do printf '[%s]' \"$line\"; done", "[a][b]")
		check("for a in 1 2; do for b in x y; do printf '%s%s' $a $b; break; done; done", "1x2x")
		check("for a in 1 2 3; do [ $a -eq 2 ] && continue; printf %s $a; done", "13")
		check("printf %s data > plain.txt", "")
		assert(term:resolve("plain.txt").Source == "data", "printf redirection added a newline")
		check("cat plain.txt", "data")
		check("printf %s more >> plain.txt; cat plain.txt", "datamore")
		check("cat missing 2>/dev/null; echo $?", "2")
		check("cat missing 2>/dev/null | wc -c", "0")
		check("cat <<'EOF'\n$NAME arbitrary text\nEOF", "$NAME arbitrary text\n")
		check("NAME=ok; cat <<EOF\nhello $NAME\nEOF", "hello ok\n")
		check("cat <<EOF\n'$NAME' \"$NAME\" \\$NAME \\x\nEOF", "'ok' \"ok\" $NAME \\x\n")
		check("NAME=outer; echo $(NAME=inner; echo $NAME); echo $NAME", "inner\nouter")
		check("NAME=outer; (NAME=inner; echo $NAME); echo $NAME", "inner\nouter")
		check("printf -v MESSAGE 'hello %s' world; echo \"$MESSAGE\"", "hello world")
		check("printf -v MESSAGE %d invalid 2>/dev/null; echo \"$?:$MESSAGE\"", "1:0")
		contains("echo $((1/0))", "division by zero")
		contains("while true; do :; done", "execution budget exceeded")
		-- A set option this shell lacks ends the line: carrying on would run the
		-- script without the safety net it asked for. Options end with their line,
		-- and a line run inside one by find -exec does not switch them off.
		check("set -x; echo no", "bash: set: -x is not supported, so nothing after it ran; -e, -u and -o pipefail are")
		check("set -e; false; echo no", "")
		check("false; echo next", "next")
		check("set -e; find . -name plain.txt -exec true {} \\;; echo ran; false; echo no", "ran")
		check("echo kept; echo ${NOPE?bad}; echo no", "kept\nbash: NOPE: bad")
		file("ranged.txt", "1\n2\n3\n4\n5\n")
		check("sed -i '2,4c NEW' ranged.txt 2>/dev/null; cat ranged.txt", "1\nNEW\n5\n")
		-- An inserted line of code keeps its indentation and its semicolon.
		check("sed -i '2i\\    return x;' ranged.txt 2>/dev/null; cat ranged.txt", "1\n    return x;\nNEW\n5\n")
		contains("echo x | sed 1a", "expected text after a")
		contains("echo should-not-run > forbidden.txt; if true; then echo x", "missing `fi`")
		assert(not term:resolve("forbidden.txt"), "malformed compound command caused a write")
		local src, dst = file("src", "return 123"), file("dst", "return 456")
		check("cp -n src dst", "")
		assert(dst.Source == "return 456" and #dst:GetChildren() == 0, "cp -n mutated an existing file")
		contains("cp src dst", "copied to")
		assert(term:resolve("dst") == dst and dst.Source == "return 123", "cp did not preserve destination identity while overwriting")
		local executable = Instance.new("Script"); executable.Name, executable.Source, executable.Parent = "executable", "return 789", fixture
		contains("cp executable dst", "copied to")
		assert(term:resolve("dst") == dst and dst.ClassName == "ModuleScript" and dst.Source == "return 789", "cp changed the destination script class")
		local duplicates = 0; for _, child in ipairs(fixture:GetChildren()) do if child.Name == "dst" then duplicates += 1 end end
		assert(duplicates == 1, "cp created duplicate siblings")
		local dir = Instance.new("Folder"); dir.Name, dir.Parent = "dest", fixture
		contains("cp -T src dest", "directory with a file")
		assert(term:resolve("dest") == dir and #dir:GetChildren() == 0, "cp -T mutated a mismatched destination")
		local sourceDir = Instance.new("Folder"); sourceDir.Name, sourceDir.Parent = "sourceDir", fixture
		file("new", "return 1", sourceDir); file("kept", "return 2", dir)
		contains("cp -rT sourceDir dest", "copied to")
		assert(dir:FindFirstChild("new") and dir:FindFirstChild("kept"), "cp -rT failed to merge")
		file("kept", "return 999", sourceDir)
		check("cp -rnT sourceDir dest", "")
		assert(dir:FindFirstChild("kept").Source == "return 2", "cp -rn overwrote an existing child")
		local conflict = Instance.new("Folder"); conflict.Name, conflict.Parent = "conflict", dir
		file("conflict", "return 1", sourceDir); file("pending", "return 1", sourceDir)
		contains("cp -rT sourceDir dest", "directory with a file")
		assert(not dir:FindFirstChild("pending") and dir:FindFirstChild("kept").Source == "return 2", "a rejected copy partially changed the destination")
		local hidden = file("uncloneable", "return 1"); hidden.Archivable = false
		contains("cp uncloneable newCopy", "not Archivable")
		assert(not term:resolve("newCopy"), "copy silently accepted a non-Archivable script")
		file("child", "return 1", dst)
		contains("rm -rf dst", "removed")
		assert(not term:resolve("dst"), "rm -rf left a script root behind")
		contains("rm -rf dest", "removed")
		assert(not term:resolve("dest"), "rm -rf left its root behind")
		contains("rm -rf /", "refusing")
		for _, name in ipairs({ "notes.txt", "config.json", "README.md", "page.html" }) do
			local message = assert(term:write(name, "arbitrary text that is not Luau"))
			assert(not message:find("syntax error", 1, true), name .. " was parsed as Luau")
			check("cat " .. name, "arbitrary text that is not Luau")
		end
		-- Diagnostics reach the console where they were written, not in a block at
		-- the end. Read stream by stream, an error from the middle of a line looked
		-- like it came from the last command that ran.
		check("echo start; cat missing 2>&1; echo end",
			"start\ncat: no child named \"missing\" in " .. root .. "\nend")
		check("for f in 1 2; do echo line$f; cat missing 2>&1; done",
			"line1\ncat: no child named \"missing\" in " .. root .. "\n" ..
			"line2\ncat: no child named \"missing\" in " .. root)
		check("echo x; cat missing 2>&1 | cat; echo y",
			"x\ncat: no child named \"missing\" in " .. root .. "\ny")
		check("echo one; cat missing 2>/dev/null; echo two", "one\ntwo")

		-- cd is silent, and PWD/OLDPWD are the variables that say where it went.
		local nook = Instance.new("Folder"); nook.Name, nook.Parent = "nook", fixture
		check("cd nook", "")
		check("echo $PWD", root .. "/nook")
		check("cd ..; echo $PWD; echo $OLDPWD", root .. "\n" .. root .. "/nook")
		check("cd -", root .. "/nook")
		check("cd ..", "")
		-- A pipeline stage is its own shell, so its cd does not move the caller.
		check("cd nook | wc -l", "0")
		check("echo $PWD", root)
		check("PWD=/fake; echo $PWD", "/fake")
		check("cd nook; echo $PWD", root .. "/nook")
		check("cd ..", "")

		-- -delete unlinks a directory, it does not empty one: a matched folder must
		-- not take children the expression never named.
		local shed = Instance.new("Folder"); shed.Name, shed.Parent = "shed", fixture
		file("tool", "return 1", shed)
		contains("find . -name shed -delete", "Directory not empty")
		assert(term:resolve("shed/tool"), "-delete destroyed an unmatched child")
		-- An action belongs to the `-o` branch it was written in.
		check("find shed -name tool -o -name zzz -delete", "")
		assert(term:resolve("shed/tool"), "-delete fired for another branch's match")
		contains("find shed -name zzz -o -name tool -delete", "removed")
		check("find . -name shed -delete", "removed " .. root .. "/shed")

		-- diff -r descends. Comparing one level and stopping reported two trees that
		-- differ below the top as identical, which is the one answer diff cannot give.
		local left = Instance.new("Folder"); left.Name, left.Parent = "left", fixture
		local right = Instance.new("Folder"); right.Name, right.Parent = "right", fixture
		local leftDeep = Instance.new("Folder"); leftDeep.Name, leftDeep.Parent = "deep", left
		local rightDeep = Instance.new("Folder"); rightDeep.Name, rightDeep.Parent = "deep", right
		file("same", "return 1", leftDeep); file("same", "return 2", rightDeep)
		contains("diff -r left right", "-return 1")
		contains("diff -r left right", "+return 2")
		file("rightOnly", "return 1", rightDeep)
		-- Named distinctly: a top-level-only diff can never reach inside `deep`, so
		-- seeing this at all is the proof that -r descended.
		contains("diff -r left right", "Only in right/deep: rightOnly.luau")
		local clash = Instance.new("Folder"); clash.Name, clash.Parent = "clash", leftDeep
		file("clash", "return 1", rightDeep)
		contains("diff -r left right", "is a directory while file")

		-- Scripts can own Instances too: -R must reach nested modules both when
		-- the script is the operand and when the walk enters it from a folder.
		for _, className in ipairs({ "ModuleScript", "Script", "LocalScript" }) do
			local parent = Instance.new(className)
			parent.Name, parent.Parent = className .. "Package", fixture
			local child = file("Child", "return {}", parent)
			file("Grandchild", "return {}", child)
			-- Headed by the path as it was typed.
			local function expected(typed: string, heading: string?): string
				return (heading or typed) .. ":\nChild\nChild.luau\n\n" .. typed .. "/Child:\nGrandchild.luau"
			end
			check("ls -R " .. parent.Name, expected(parent.Name))
			check("ls --recursive " .. parent.Name .. ".luau", expected(parent.Name, parent.Name .. ".luau"))
			check("ls -R " .. root .. "/" .. parent.Name .. " | head -20", expected(root .. "/" .. parent.Name))
			contains("ls -R .", expected("./" .. parent.Name))
			assert(Terminal.new(parent):shell("ls -R") == expected("."),
				"ls -R from a script cwd missed its descendants")
			check("ls " .. parent.Name, "Child\nChild.luau")
			check("ls " .. parent.Name .. ".luau", parent.Name .. ".luau")
			check("ls -dR " .. parent.Name, parent.Name)
			check("ls -R " .. parent.Name .. "/Child/Grandchild", parent.Name .. "/Child/Grandchild")
			parent:Destroy()
		end

		-- A DataModel allows siblings to share a name, so a path is not always a
		-- unique handle: `find` could match one and `rm` destroy the other, which is
		-- data loss under a correct-looking transcript. MUTATION refuses; reading
		-- follows the first match, because a read cannot corrupt anything and
		-- refusing there made a quarter of a real place unreachable.
		local twinScript = Instance.new("ModuleScript")
		twinScript.Name, twinScript.Source, twinScript.Parent = "twin.luau", "return 1", fixture
		file("scriptHeld", "return 3", twinScript)
		local twinFolder = Instance.new("Folder")
		twinFolder.Name, twinFolder.Parent = "twin.luau", fixture
		file("held", "return 2", twinFolder)
		contains("rm -r twin.luau", "ambiguous")
		contains("find . -type d -name twin.luau -exec rm -r {} ';'", "ambiguous")
		-- Reading is unaffected: navigation still works over duplicate names.
		check("cat twin.luau", "return 1")
		check("ls twin.luau", "twin.luau")
		contains("ls -R .", "held")
		contains("ls -R .", "scriptHeld")
		assert(twinScript.Parent == fixture and twinFolder.Parent == fixture,
			"an ambiguous path destroyed an instance")
		assert(twinFolder:FindFirstChild("held"), "an ambiguous path destroyed a child")
		twinFolder:Destroy()
		-- With the duplicate gone the same path resolves again, and the `.luau`
		-- alias still prefers an exact name over a script's rendered one.
		check("cat twin.luau", "return 1")
		twinScript:Destroy()

		-- A substitution's stderr is not fatal, and does not eat what came before.
		check("printf 'B\\n'; V=\"$(cat missing)\"; printf 'A\\n'; printf '[%s]' \"$V\"",
			"B\ncat: no child named \"missing\" in " .. root .. "\nA\n[]")
		check("i=5; printf '%s %s' \"$((++i))\" \"$i\"", "6 6")
		check("i=5; printf '%s %s' \"$((i++))\" \"$i\"", "5 6")

		-- diff's status is the whole reason it is scriptable.
		local same1 = Instance.new("Folder"); same1.Name, same1.Parent = "same1", fixture
		local same2 = Instance.new("Folder"); same2.Name, same2.Parent = "same2", fixture
		check("diff -r same1 same2; echo $?", "0")
		check("if diff -r same1 same2; then echo identical; fi", "identical")
		file("odd", "return 1", same1)
		check("diff -r same1 same2 > /dev/null; echo $?", "1")

		-- find's status reports ERRORS, not the match count: GNU exits 0 when
		-- nothing matched, so `set -e` must not abort a correct search that found
		-- nothing. grep is the opposite and still exits 1. The sentence explaining
		-- the emptiness must still not reach a pipe as if it were a row.
		check("find . -name definitelyNotHere >/dev/null; echo $?", "0")
		check("if find . -name definitelyNotHere >/dev/null; then echo ran; fi", "ran")
		check("find . -name definitelyNotHere | wc -l", "0")
		check("find /Nope -name x 2>/dev/null; echo $?", "2")
		file("odd", "return 2", same2)
		check("diff same1/odd same2/odd > /dev/null; echo $?", "1")
		check("diff same1/odd same1/odd; echo $?", "0")

		-- rmdir -p removes the components it was given and stops there.
		check("mkdir -p nest/b/c; rmdir -p nest/b/c 2>/dev/null; echo $?", "0")
		assert(not term:resolve("nest"), "rmdir -p left a named component behind")
		term:shell("mkdir -p nest/b/c")
		term:shell("touch nest/keep.luau")
		contains("rmdir -p nest/b/c", "Directory not empty")
		check("rmdir -p nest/b/c 2>/dev/null; echo $?", "2")
		assert(term:resolve("nest/keep.luau"), "rmdir -p removed an unnamed sibling")
		term:shell("rm -r nest")

		-- A mutation announces on stderr, so a capture gets the value and not the
		-- announcement. `$(touch f)` used to evaluate to "created /path [Class]".
		check("printf '[%s]' \"$(touch captured.luau)\" 2>/dev/null", "[]")
		check("printf '[%s]' \"$(rm captured.luau)\" 2>/dev/null", "[]")
		check("printf '[%s]' \"$(mkdir capdir)\" 2>/dev/null", "[]")
		check("printf '[%s]' \"$(rmdir capdir)\" 2>/dev/null", "[]")
		file("edited", "return 1")
		check("printf '[%s]' \"$(sed -i 's/1/2/' edited.luau)\" 2>/dev/null", "[]")
		check("cat edited.luau", "return 2\n")

		-- One named file is grep's bare form: no path, no line number without -n.
		file("hay", "alpha one\nbeta two")
		check("grep alpha hay.luau", "alpha one")
		check("printf '[%s]' \"$(grep alpha hay.luau)\"", "[alpha one]")
		check("grep -n beta hay.luau", "2:beta two")
		-- <(cmd) is a file for one statement: read by anything, changed by nothing.
		check("cat <(cat hay.luau) <(echo end) | grep -c a", "2")
		check("x=<(echo q); cat $x 2>/dev/null; echo $?", "2")
		contains("cp <(echo hi) copied.luau", "not a regular file")
		contains("sed -i s/a/b/ <(echo a)", "not a regular file")
		-- Not cut at cat's 1000 lines: it is a file, not the reply.
		term:shell("{ seq 1 800; seq 801 1500; } > long.txt")
		check("wc -l < <(cat long.txt)", "1500")
		check("diff <(cat long.txt) long.txt && echo same", "same")
		term:shell("rm long.txt")
		check("[[ -f hay.luau && -s hay.luau && -d . && ! -d hay.luau ]] && echo files", "files")
		check("[[ -r hay.luau ]] 2>/dev/null; echo $?", "2")
		contains("[[ -r hay.luau ]]", "no permissions")
		check("grep -H alpha hay.luau", "hay.luau\n  alpha one")

		-- An empty last line is a line, in a file as in a pipe. find -exec writes what
		-- the command wrote, with nothing between.
		term:shell("mkdir lines; cd lines; printf 'a\\n\\n' > one.txt; printf 'b\\n' > two.txt")
		check("sort one.txt > out.txt; wc -l < out.txt", "2")
		check("sed -i s/a/c/ one.txt 2>/dev/null; cat -E one.txt", "c$\n$\n")
		check("sed -i d two.txt 2>/dev/null; wc -c < two.txt", "0")
		term:shell("printf 'b\\n' > two.txt; rm out.txt")
		check("find . -name two.txt -exec cat {} {} \\; | cat -E", "b$\nb$")
		check("find . -name '*.txt' -exec cat {} \\; | wc -l", "3")
		check("find . -name '*.txt' -exec grep b {} \\;", "b")
		check("sort two.txt -o two.txt 2>/dev/null", "")
		check("printf 'k\\nv\\n' > s1.txt; printf 'm\\n' > s2.txt; sed -i.bak s/k/K/ s1.txt 2>/dev/null; cat s1.txt s1.txt.bak; sed '/K/r s2.txt' s1.txt; echo in | sed '1r /dev/stdin' s2.txt",
			"K\nv\nk\nv\nK\nm\nv\nm\nin")
		check("sed -s '$!N;s/\\n/+/;x;G' s1.txt s2.txt; sed -i -z 's/K\\nv/one/' s1.txt 2>/dev/null; cat s1.txt; sed -i 1q s1.txt s2.txt 2>/dev/null; cat s2.txt; rm s1.txt s2.txt s1.txt.bak 2>/dev/null",
			"\nK+v\n\nm\none\nm")
		contains("echo a | sed ':a;G;h;ba'", "check the loop")
		contains("echo a | sed 'bx'", "no label :x")
		contains("echo a | sed '1{p'", "{ without a }")
		contains("echo a | sed 's//x/'", "there is none yet")
		contains("echo a | sed 'w out'", 'unsupported command "w"')
		contains("echo a | sed '1r nosuch.txt'", "nosuch.txt")
		contains("echo a | sed 1dfoo", "a command ends at a ;")
		-- One character repeated over a whole file is a loop, not a call for each.
		check("for i in {1..500}; do echo \"local value$i = compute($i) -- and something after it, to make it long\"; done | sed -z 's/.*compute/X/;s/[^X]*$/Y/'", "XY")
		-- Several files are one stream to sed, but not under -i or -s.
		check("sed s/b/d/ one.txt two.txt > out.txt; cat -E out.txt", "c$\n$\nd$\n")
		check("sed -n '3p;$=' one.txt two.txt", "b\n3")
		check("sed -s -n '$p' one.txt two.txt | cat -E", "$\nb$")
		check("sed -i 1d one.txt two.txt 2>/dev/null; cat -E one.txt two.txt", "$\n")
		check("find . -name '[!t]*.txt' -exec echo hit \\;", "hit\nhit")
		-- A command given a file leaves the loop's own input alone.
		term:shell("printf 'a\\nb\\n' > p.txt; printf 'b\\n' > pp.txt; printf 'p.txt\\npp.txt\\n' > list.txt")
		check('while read -r f; do grep -c b "$f"; sed -n 1p "$f"; done < list.txt', "1\na\n1\nb")
		check("echo in | cat p.txt - | wc -l; echo b | diff - pp.txt && echo same", "3\nsame")
		check("echo x | head -n 1 - pp.txt | head -n 1", "==> standard input <==")
		contains("echo b | rm -", "not a regular file")
		check("cat -n p.txt pp.txt | tail -n 1", "     3\tb")
		-- One bad name out of several: the rest are still done, the message is on
		-- stderr, and the status says something went wrong.
		term:shell("mkdir box; printf 'b\\n' > q.txt")
		check("cat p.txt no q.txt 2>/dev/null; echo $?", "a\nb\nb\n2")
		check("cat no p.txt 2>/dev/null | wc -l; cat p.txt no 2>&1 >/dev/null | wc -l", "2\n1")
		check("cat p.txt no 2>/dev/null && echo yes || echo no", "a\nb\nno")
		check("cat box p.txt 2>/dev/null", "a\nb\n")
		check("head -q -n 1 p.txt no q.txt 2>/dev/null; tail -n 1 no q.txt 2>/dev/null | tail -n 1", "a\nb\nb")
		check("wc -l no box p.txt q.txt 2>/dev/null | tail -n 1", "3 total")
		check("cut -c1 no q.txt 2>/dev/null; sed s/b/B/ no q.txt 2>/dev/null; stat -c %n no q.txt 2>/dev/null", "b\nB\nq.txt")
		check("grep -h b no p.txt q.txt 2>/dev/null; echo $?; grep -q b no q.txt 2>/dev/null; echo $?; grep -s b no; echo $?",
			"b\nb\n2\n0\n2")
		check("touch t1 no/x t2 2>/dev/null; echo $?; rm no t1 t2 2>/dev/null; ls -d t1 t2 2>/dev/null; echo $?", "2\n2")
		check("mkdir m1 no/x box m2 2>/dev/null; rmdir m1 no m2 2>/dev/null; ls -d m1 m2 2>/dev/null; echo $?", "2")
		check("cp no q.txt box 2>/dev/null; mv no q.txt box 2>/dev/null; ls -R box q.txt 2>/dev/null | wc -l", "2")
		check("printf 'b\\n' > q.txt; sed -i s/b/c/ no q.txt p.txt 2>/dev/null; cat q.txt p.txt", "c\na\nc\n")
		check("sed -i s/c/d/ q.txt box p.txt 2>/dev/null; echo $?; cat q.txt p.txt", "2\nd\na\nc\n")
		term:shell("printf 'a\\nb\\n' > p.txt")
		check("find no q.txt -name 'q*' 2>/dev/null | wc -l; find no -name x 2>&1 | wc -l", "1\n1")
		check("find . -name 'q.*' -exec cat no {} \\; 2>/dev/null; echo $?; find . -name 'q.*' -exec cat no {} + 2>/dev/null; echo $?",
			"b\nd\n0\nb\nd\n1")
		contains("find box -delete", "requires a pattern or a test")
		-- ls names scripts before it looks in containers, sorted as one list.
		check("ls box q.txt no p.txt 2>/dev/null", "p.txt\nq.txt\n\nbox:\nq.txt")
		check("printf 'long line\\n' > q.txt; ls -S p.txt q.txt; which ls no.such cat 2>/dev/null; command -v ls cat",
			"q.txt\np.txt\nls: shell builtin\ncat: shell builtin\nls\ncat")
		term:shell("rm -r box q.txt")
		-- xargs, tee and sh -c over real paths, and names that end in a NUL.
		term:shell("mkdir 'x y'; printf 'one\\n' > 'x y/m n.txt'; printf 'two\\none\\n' > 'x y/o.txt'")
		check("find 'x y' -name '*.txt' -print0 | xargs -0 cat | sort | tr '\\n' ' '", "one one two ")
		check("grep -rlZ one 'x y' | xargs -0 -n1 sh -c 'wc -l < \"$0\"' | sort", "1\n2")
		check("find 'x y' -name '*.txt' -print0 | while IFS= read -r -d '' f; do grep -c one \"$f\"; done", "1\n1")
		check("find 'x y' -name 'o*' | xargs -I{} sed -i s/two/2/ {} 2>/dev/null; cat 'x y/o.txt'", "2\none\n")
		check("find 'x y' -name '*.txt' -exec sh -c 'for f; do cat \"$f\"; done' _ {} + | wc -l", "3")
		check("find 'x y' -name '*.txt' -exec printf '%s,' z \\;", "z,z,")
		check("{ echo t | tee 'x y/t1' 'x y/t2' | cat; echo u | tee -a 'x y/t1' > /dev/null; cat 'x y/t1'; echo z | tee no/x; echo $?; } 2>/dev/null",
			"t\nt\nu\nz\n1")
		check("cd 'x y'; echo 'echo $0 $1' > s.sh 2>/dev/null; bash s.sh q; bash no.sh 2>/dev/null; echo $?; echo q | grep -rhc one | sort -r; cd ..", "s.sh q\n127\n1\n1\n0\n0\n0")
		contains("find 'x y' -name '*.txt' -print0 | xargs -0 rm", "removed")
		term:shell("rm -r 'x y'")
		-- --include is a glob over the whole name, and repeats.
		check("grep -rl b . --include=p.txt | wc -l; grep -rl b . --include=P.txt | wc -l", "1\n0")
		check("grep -rl b . --include='p.*' --include='pp*' | wc -l", "2")
		check("grep -rl b . --exclude=p.txt | wc -l", "1")
		term:shell("cd ..; rm -r lines")

		-- A prefix assignment in front of a special builtin persists; in front of
		-- an ordinary command it is restored.
		check("C=outer; C=temp export C=operand; echo $C", "operand")
		check("C=outer; C=temp true; echo $C", "outer")

		-- Tilde expands at the head of an assignment value and after each colon.
		check("A=~/x; printf '%s' \"$A\"", "//x")
		check("export B=~/x; printf '%s' \"$B\"", "//x")
		check("D=x:~/z; printf '%s' \"$D\"", "x://z")
		check("g() { local E=~/x; printf '%s' \"$E\"; }; g", "//x")

		-- tree descends the whole way; two levels was a silent, unmarked cut.
		term:shell("mkdir -p deep/a/b/c")
		term:shell("touch deep/a/b/c/leaf.luau")
		contains("tree deep", "leaf.luau")
		check("tree -L 2 deep | wc -l", "3")
		term:shell("rm -r deep")

		-- mkdir refuses an existing name, and -p is still the "already fine" form.
		term:shell("mkdir once")
		contains("mkdir once", "File exists")
		check("mkdir once 2>/dev/null; echo $?", "2")
		check("mkdir -p once; echo $?", "0")
		term:shell("rm -r once")

		for _, name in ipairs({ "NoExtension", "Script.lua", "Other.luau" }) do
			local message = assert(term:write(name, "local ="))
			assert(message:find("syntax error", 1, true), name .. " lost Luau diagnostics")
		end


		-- A redirect takes the output caps off. They exist to stop one command
		-- evicting the context window, and a file is not the context window: `cat
		-- big.txt > copy.txt` used to write a copy 1000 lines long, with exit 0 and
		-- the truncation note landing on a stderr that no file ever sees. The cap
		-- itself is still pinned above; what is pinned here is that a redirect --
		-- including one at the END of a pipeline, which is where the whole
		-- pipeline's data is headed -- turns it off, and that a plain read keeps it.
		local wide = {}
		for i = 1, 1200 do wide[i] = "l" .. i end
		file("big.txt", table.concat(wide, "\n") .. "\n")
		contains("cat big.txt", "TRUNCATED")
		contains("cat big.txt big.txt 2>/dev/null", "l1000\nl1\n")
		check("cat big.txt | wc -l; x=$(cat big.txt); echo \"$x\" | wc -l", "1200\n1200")
		check("cat big.txt > copy.txt; wc -l < copy.txt", "1200")
		contains("cat big.txt | wc -l > n.txt; cat n.txt", "1200")
		term:shell("rm big.txt copy.txt n.txt")

		-- cmp's answers, and the two filters the test machine has no original of.
		file("one.txt", "a\nb\nc\n")
		file("two.txt", "a\nbx\nc\n")
		check("cmp one.txt two.txt; echo $?; cmp one.txt one.txt; echo $?; cat two.txt | cmp one.txt; echo $?",
			"one.txt two.txt differ: byte 4, line 2\n1\n0\none.txt - differ: byte 4, line 2\n1")
		check("cmp one.txt <(printf 'a\\nb') 2>/dev/null; echo $?; cmp -s one.txt nothere; echo $?", "1\n2")
		check("printf 'abc\\n\\ndé f\\n' | rev", "cba\n\nf éd")
		if pcall(game.GetService, game, "EncodingService") then
			check("printf abc | md5sum; md5sum one.txt | cut -c33-", "900150983cd24fb0d6963f7d28e17f72  -\n  one.txt")
		end
		term:shell("rm one.txt two.txt")

		-- /tmp is there without being made, and what a script does with it.
		file("sorted.sh", 'set -euo pipefail\ntmp=$(mktemp)\ntrap \'rm -f "$tmp"\' EXIT\nsort "$1" > "$tmp"\n'
			.. 'cmp -s "$tmp" "$1" && echo sorted || { echo unsorted; exit 1; }\n')
		check("seq 3 > s.txt; bash sorted.sh s.txt 2>/dev/null; echo $?; printf '2\\n1\\n' > s.txt; bash sorted.sh s.txt 2>/dev/null; echo $?",
			"sorted\n0\nunsorted\n1")
		check("[ -d /tmp ] && echo dir; mktemp -u | sed 's/[A-Za-z0-9]\\{10\\}$/R/'; f=$(mktemp -t q.XXXX.txt); echo ${#f} ${f##*.}; echo hi > \"$f\"; cat \"$f\"; ls /tmp | grep -c '^q[.]....[.]txt$'; rm \"$f\" 2>/dev/null; d=$(mktemp -d); [ -d \"$d\" ] && rm -r \"$d\" 2>/dev/null; mktemp x 2>/dev/null; echo $?",
			"dir\n/tmp/tmp.R\n15 txt\nhi\n1\n2")
		check("printf 'b a\\n' > list; cat list; bash sorted.sh list 2>/dev/null", "b a\nsorted")
		contains("printf 'local =' > broken.luau", "syntax error")
		term:shell("rm sorted.sh s.txt list broken.luau")
		-- The write tool makes the folders on the way, the shell does not.
		contains("echo x > no/such/f.txt", "mkdir -p no/such")
		assert(term:write("no/such/f.txt", "x\n", true))
		check("cat no/such/f.txt; echo y > no/g.txt; ls no", "x\ng.txt\nsuch")
		assert(not term:write("/nosuch/a/f.txt", "x\n", true), "write made a folder beside the services")
		term:shell("rm -r no")

		-- The same for find, ls and grep, whose cap is 100 rows, and for what find
		-- does to its results. A note says what a plain read left out.
		term:shell("mkdir -p many; cd many")
		local many = assert(term:resolve("."))
		for i = 1, 120 do file("m" .. i, "hit\nhit\n", many) end
		local here = term:shell("pwd")
		contains("find . -type f", "20 more matches")
		contains("grep -rl hit .", "20 more files")
		check("find . -name m7", "./m7.luau")
		check("find . -type f | wc -l; ls | wc -l; grep -rl hit . | wc -l; grep -rL no . | wc -l", "120\n120\n120\n120")
		check("grep -rn hit . | wc -l; grep -rh hit . | sort | uniq -c", "240\n 240 hit")
		check("n=0; for f in $(find . -type f); do n=$((n+1)); done; echo $n", "120")
		check('find . -type f | while read -r f; do grep -c hit "$f"; done | sort -u', "2")
		check("find . -type f -exec echo x \\; | wc -l", "120")
		check("find . -type f -delete 2>/dev/null; find . -type f | wc -l", "0")

		-- grep over several files heads each with its path for a reader, and is
		-- grep's own path:N:text for a command.
		term:shell("printf 'a\\nb\\nc\\nd\\n' > x.luau; printf 'a\\n' > y.luau")
		check("grep -n a x.luau y.luau", "x.luau\n  1:a\n\ny.luau\n  1:a")
		check("grep -n a x.luau y.luau | cat", "x.luau:1:a\ny.luau:1:a")
		check("grep a x.luau y.luau | cut -d: -f2", "a\na")
		check("grep -m1 '[ab]' x.luau", "a")
		check("grep -n -A1 '[ad]' x.luau y.luau > o.txt; cat o.txt",
			"x.luau:1:a\nx.luau-2-b\n--\nx.luau:4:d\n--\ny.luau:1:a\n")

		-- One name for a thing, whichever command says it, from the path as typed. A
		-- script that holds others is a file beside a folder.
		term:shell("mkdir -p p/src/lib; cd p; printf 'return 1\\n' > src/Main.luau; printf 'return 2\\n' > src/Main/Child.luau; "
			.. "printf 'return 3\\n' > src/lib/Util.spec.luau; echo hi > src/notes.md; cp -r src old; printf 'return 9\\n' > src/Main/Child.luau")
		local every = "src/Main.luau\nsrc/Main/Child.luau\nsrc/lib/Util.spec.luau"
		check("find src -name '*.luau' | sort", every)
		check("find src/ -type f | grep '[.]luau$' | sort", every)
		check("grep -rl return src | sort", every)
		check("grep -rl return | sort", (every:gsub("src/", "old/")) .. "\n" .. every)
		check("find . -path './src/Main/*'; find src -regex 'src/lib/.*'", "./src/Main/Child.luau\nsrc/lib/Util.spec.luau")
		check("cd src; find .. -name notes.md | sort; cd ..", "../old/notes.md\n../src/notes.md")
		check("echo src/*.luau src/*/*; for d in src/*/; do echo $d; done",
			"src/Main.luau src/Main/Child.luau src/lib/Util.spec.luau\nsrc/Main/\nsrc/lib/")
		check("ls src src/lib", "src:\nMain\nMain.luau\nlib\nnotes.md\n\nsrc/lib:\nUtil.spec.luau")
		-- A pattern that fits the script and the folder names both, as it would there.
		check("grep -rn return src/M* | sort; grep -rl return src/*.luau; grep -rl return src/* | wc -l; grep -rn 'return 1' src/Main.l*",
			"src/Main.luau:1:return 1\nsrc/Main/Child.luau:1:return 9\nsrc/Main.luau\n3\n1:return 1")
		check("find src/M*; find src/*.luau; ls src/M*; ls -d src/M*; cat src/M*; ls -1 src/lib; cd src; ls -1 | head -2; cd ..",
			"src/Main.luau\nsrc/Main/Child.luau\nsrc/Main.luau\nsrc/Main.luau\n\nsrc/Main:\nChild.luau\nsrc/Main.luau\nreturn 1\nUtil.spec.luau\nMain\nMain.luau")
		-- A name that keeps its own ending is the file and the folder at once.
		check("echo in > src/notes.md/in.md; ls src/notes.md; ls src/notes.md/; ls -l src | grep notes; rm src/notes.md/in.md 2>/dev/null",
			"src/notes.md\n\nsrc/notes.md:\nin.md\nin.md\n-a-  notes.md [ModuleScript]  1 lines  1 children")
		contains("tree src", "── notes.md  [")
		check("printf 'a\\n\\nb\\n' > src/lib/n.md; grep -n '' src/lib/n.md; grep -c '' src/lib/n.md; grep -vc '' src/lib/n.md; rm src/lib/n.md 2>/dev/null",
			"1:a\n2:\n3:b\n3\n0")
		check("echo q > /shellTestTop.txt; rm /shellTestTop.txt 2>/dev/null; ls /shellTestTop.txt 2>/dev/null; echo $?", "2")
		check("find src/lib -name '*.luau' -exec wc -l {} \\;; stat -c %n src/Main.luau", "1 src/lib/Util.spec.luau\nsrc/Main.luau")
		-- The file is the file: what it holds is not searched, compared or listed as it.
		check("grep -n return src/Main.luau; grep -rn return src/Main.luau; grep -c return src/Main.luau", "1:return 1\n1:return 1\n1")
		-- Every file is counted, the ones without a match too.
		check("cd src; grep -c 'return 1' Main.luau notes.md lib/Util.spec.luau; echo $?; grep -hc hi *.*; grep -c zz Main.luau notes.md; echo $?; cd ..",
			"Main.luau:1\nnotes.md:0\nlib/Util.spec.luau:0\n0\n0\n1\nMain.luau:0\nnotes.md:0\n1")
		check("grep -rc 'return 1' src | grep ':0$' | sort; echo 'return 1' | grep -c 'return 1' - src/notes.md; echo hi | grep -l hi - src/notes.md; grep -cl hi src/notes.md src/Main.luau",
			"src/Main/Child.luau:0\nsrc/lib/Util.spec.luau:0\nsrc/notes.md:0\n(standard input):1\nsrc/notes.md:0\n(standard input)\nsrc/notes.md\nsrc/notes.md")
		check("mkdir many 2>/dev/null; for i in $(seq 101); do echo q > many/$i.md; done; echo hit >> many/7.md; grep -rc hit many 2>&1; grep -rc hit many | wc -l; rm -r many 2>/dev/null",
			"many/7.md:1\n… 100 files with 0 matches left out\n101")
		check("grep -rn return src/Main | cat; find src/Main.luau -type f", "src/Main.luau:1:return 1\nsrc/Main/Child.luau:1:return 9\nsrc/Main.luau")
		check("diff -rq old src; echo $?", "Files old/Main/Child.luau and src/Main/Child.luau differ\n1")
		check("echo 'return 7' > src/Main.luau; diff -rq old/Main.luau src/Main.luau; diff -rq old/Main src/Main",
			"Files old/Main.luau and src/Main.luau differ\nFiles old/Main and src/Main differ\nFiles old/Main/Child.luau and src/Main/Child.luau differ")
		check("find src | sort", "src\nsrc/Main.luau\nsrc/Main/Child.luau\nsrc/lib\nsrc/lib/Util.spec.luau\nsrc/notes.md")
		file("Boot.server", "return 1"); check("cat ../../Boot.server.luau; cd ..; rm -r p ../Boot.server.luau 2>/dev/null; ls p 2>/dev/null; echo $?", "return 12")
		check("printf 'return 1\\n' | tee K.old.luau K.luau.old K.md >/dev/null 2>&1; ls K*; find . -name 'K*.luau'; rm K* 2>/dev/null",
			"K.luau.old\nK.md\nK.old.luau\n./K.old.luau")
		check("command -v run; echo $?; command -v cat run", "1\ncat")

		-- (( )) is arithmetic: its > used to be a redirect, to a new script named 5.
		term:shell("mkdir -p arith; cd arith")
		check("n=6; ((n > 5)) && echo big; if ((n >> 1 > 2)); then echo yes; fi; for ((i = 0; i < 2; i++)); do echo $i; done; ls | wc -l",
			"big\nyes\n0\n1\n0")
		check("touch b.luau 'a c.luau' n.md 2>/dev/null; f=(*.luau); echo ${#f[@]} ${f[0]%.luau}; for x in \"${f[@]}\"; do echo 'return 1' > \"$x\"; done; wc -l \"${f[@]}\" | tail -n 1",
			"2 a c\n 2 total")
		check("mapfile -t f < <(find . -name '*.luau' | sort); printf '<%s>' \"${f[@]}\"; echo; rm \"${f[@]}\" 2>/dev/null; ls", "<./a c.luau><./b.luau>\nn.md")
		contains("declare -l m=V; echo reached", "declare: -l is not supported, so nothing after it ran")
		-- Variables outlive a line, and what a script starts from does not.
		term:shell("declare -A seen; seen[a]=1; ((seen[a]++)); readonly ONCE=1")
		check("declare -A seen; ((seen[a]++)); echo ${seen[a]}; readonly ONCE=2; echo $ONCE; declare -p seen", "1\n2\ndeclare -A seen=([a]=\"1\")")
		check("mkdir -p g/a/b; touch g/x.luau g/a/y.luau g/a/b/z.luau 2>/dev/null; echo g/**/*.luau; shopt -s globstar; echo g/**/*.luau; echo g/**; echo g/**/; echo g/!(a); rm -r g 2>/dev/null",
			"g/a/y.luau\ng/a/b/z.luau g/a/y.luau g/x.luau\ng/ g/a g/a/b g/a/b/z.luau g/a/y.luau g/x.luau\ng/ g/a/ g/a/b/\ng/x.luau")
		check("touch 'P (1).luau' 2>/dev/null; find . -name '*(1)*'; type -t run; echo $?; rm P*luau 2>/dev/null", "./P (1).luau\n1")
		check("declare -p f; unset f; cd ..; rm -r arith 2>/dev/null; echo ${#f[@]}", "declare -a f=([0]=\"./a c.luau\" [1]=\"./b.luau\")\n0")

		-- An error in the middle of a line leaves what was printed before it.
		check("echo a; echo $((1/0)); echo b", "a\nbash: arithmetic: division by zero")
		contains("echo first; for i in {1..6000}; do echo $i; done; echo last", "first\n1\n2\n")
		contains("echo first; for i in {1..6000}; do echo $i; done; echo last", "budget exceeded")

		-- tree's filters are the whole name, `a|b` is two, and -P keeps the way there.
		term:shell("mkdir -p t/Test t/sub/deep; touch t/sub/TestRunner.luau t/sub/deep/Inner.luau t/Main.luau")
		contains("tree -I Test t", "TestRunner")
		check("tree -I Test t | grep -c 'Test '; tree -I 'Test|sub' t | grep -c luau", "0\n1")
		contains("tree -P Inner t", "Inner")
		check("tree -P 'Inner.luau|Main*' t | grep -c luau; tree -P inner t | grep -c luau", "2\n0")
		term:shell("cd ..; rm -r many")
		return count
	end)
	fixture:Destroy()
	if not ok then error(result, 0) end
	return result
end
return Regression
