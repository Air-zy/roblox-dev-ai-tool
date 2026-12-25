# FIDELITY — the shell, measured against real bash

Scope: `fs/Shell.lua`, `fs/ShellSyntax.lua`, `fs/ShellWords.lua`,
`fs/ShellRuntime.lua`, `fs/ShellBuiltins.lua`, `fs/Terminal.lua`, `fs/Fs.lua`,
`text/Regex.lua`, `text/Sed.lua`, `text/Awk.lua`. The `bash` tool and `/sh` are the same call —
`Shell.run`.

Keep this honest or delete it. The point of the file is the **Lies** section;
everything else is context for it.

The tool description says "real bash shell over a live in-memory vfs, with
network". That first phrase is the strongest claim the plugin makes, and this is
the audit of it: §2 is what backs it, and §3 and §4 are where it does not hold.

---

## 1. The shape

```
raw line
  → Syntax.lex        quotes, escapes, operators, heredoc bodies lifted per line
  → Syntax.parse      full AST: if/case/while/until/for/functions/{ }/( )/pipelines
  → Runtime.execute   walks the AST
      → Words.expand  per word, immediately before the command runs:
                      brace → tilde → parameter/command/arithmetic → split → glob
      → redirects     descriptors opened in order, then routed per output chunk
      → HANDLERS[cmd] receives fully expanded argv; never sees shell syntax
```

The order is the load-bearing part. **The whole line is parsed before any
command runs**, so a missing `fi` cannot apply half of it. **Expansion happens
after parsing and its results never re-enter the lexer**, so a filename
containing `;` is a filename and cannot become a second command. The previous
design spliced `$(...)` into the raw text *before* tokenizing, which is why it
had to refuse any substitution output containing `; | & ' " \` — that whole
class of refusal is gone with the design that caused it.

**92 commands**, from `help`:

```
. : [ awk basename bash break cat cd chmod cmp column comm command continue
cp curl cut date declare diff dirname du echo egrep env eval exit export
false fgrep file find getopts git grep head help let ln local ls mapfile
md5sum mkdir mktemp mv nl paste printf pwd read readarray readlink readonly
realpath return rev rm rmdir sed seq set sh sha1sum sha256sum shift shopt
shuf sleep sort source stat tac tail tee test timeout touch tr trap tree
true type typeset uniq unset wc wget which whoami xargs
```

Not a filesystem underneath — a DataModel. A "file" is a `LuaSourceContainer`
and its `.Source`; a "directory" is any other `Instance`. `find -type f` is
`IsA("LuaSourceContainer")`; `-type d` is the negation, not `Folder`.

---

## 2. What is genuinely faithful

Not a short list, and worth stating before the divergences. Everything in this
table is pinned by a test — see **Verification**.

| Area | Detail |
|---|---|
| Grammar | `if/elif/else/fi`, `case/esac`, `for`, `for ((a; b; c))`, `while`, `until`, `{ }`, `( )`, `[[ ]]`, `(( ))`, `name() { }` and `function name { }`, `!`, `&&`/`\|\|`/`;`, pipelines. Compound commands take redirections and feed pipes. |
| Quoting | Only `$ " \ \`` escape inside double quotes; single quotes are literal; `$'...'` decodes `\n \t \e \xHH \nnn \uHHHH \cX` and the rest. Matches bash exactly. |
| Expansion order | Brace, then tilde, then parameter/command/arithmetic, then field splitting on `IFS`, then pathname. Values are never re-lexed. |
| Parameters | `$1 $# $@ $* $?`, `${x}`, `${#x}`, `${x-d} ${x:-d} ${x=d} ${x:=d} ${x+s} ${x:+s} ${x?m} ${x:?m}`, `${x#p} ${x##p} ${x%p} ${x%%p}`, `${x/p/r} ${x//p/r} ${x/#p/r} ${x/%p/r}`, `${x:off:len}`, `${!x}`, `${!pre*}`, `${x^} ${x^^} ${x,} ${x,,}`, each on `$@` too. An unquoted `&` in a replacement is the matched text, as in bash 5.2 and later. Lengths and offsets count bytes, as under `LC_ALL=C`. `"$@"` expands to one word per argument and to nothing when empty. |
| `[[ ]]` | `! ( ) && \|\|` with bash's precedence, evaluated lazily. `==`/`!=` match a pattern whose quoted parts are literal, `=~` an ERE likewise, `<`/`>` compare text, `-eq` and its kin take arithmetic. `-n -z -v` and the file tests of `[`. A match fills `BASH_REMATCH`, read as `${BASH_REMATCH[n]}`, `[@]`, `[*]` and `${#…}`. |
| Process substitution | `<(cmd)` is a `/dev/fd/N` file for the statement it is in, read by every command that takes a path and by `< <(cmd)`. Its status is dropped, its output is not cut, and nothing can write to it. It can be read twice, where bash's pipe is empty the second time. |
| `-` | Piped input, for every command that takes a path. Nothing can write to it. |
| `set` | `-e`, `-u`, `-o pipefail`, the long names, bundles like `-euo pipefail`, `+` to turn off, and `set -- args`. `-e` has bash's exemptions: a condition, the left of `&&`/`\|\|`, anything after `!`, a brace group ending in a failed `&&`, and command substitutions. |
| Arithmetic | Own integer parser, not Luau execution. bash precedence including `**` right-associative, C truncation on `/` and `%`, `&& \|\| ?:` short-circuit (so `$((0 && 1/0))` is 0, not a division error), `a[i]`, commas. The same in `$(( ))`, `(( ))`, `let` and a subscript. Exact to ±(2^53−1). |
| Globbing | `*`, `?`, `[a-z]`, `[!x]`, `[[:alpha:]]`, across multiple path segments. Dotfiles need an explicit leading dot. Unmatched patterns pass through untouched (nullglob off). Matching is dynamic-programming, so `*a*a*a*` cannot backtrack exponentially. |
| Brace expansion | `{a,b}`, nesting, `{1..9}`, `{01..10}` zero-padded, `{a..z}`, `{1..9..2}`. Before parameters, and quoted braces stay literal. |
| Variables | Per-Terminal, surviving shell calls. `NAME=value`, `NAME+=value`, `export`, `declare` (`-a -A -g -i -p -r -x`), `readonly`, `unset`, `local`, prefix assignments (`X=1 cmd` restores, bare `X=1` persists), `local X` with no `=` declares it unset. |
| Maps | `declare -A m`, `m[key]=`, `m=([k]=v)`, `${m[$k]}`, `((m[$w]++))`, `"${!m[@]}"` and the rest of what arrays have but slices. Read in the order of the keys, where bash has a hash order. |
| `shopt` | `extglob`, `globstar`, `nullglob`, `dotglob`. `@(a\|b) ?( ) *( ) +( ) !( )` work without it in `[[ ]]`, as in bash, and in `case` and file names, where bash would not parse them. `${x%…}` needs it. |
| Arrays | `a=(x "y z" *.luau)`, `a+=(…)`, `a[i]=`, `a=([4]=x)`, negative and missing indices, `"${a[@]}"`, `${a[*]}`, `${#a[@]}`, `${!a[@]}`, `${a[@]:1:2}` and every other operator on each element, `unset 'a[i]'`, `local`, `mapfile`/`readarray` (`-t -d -n -s`), `read -a`, `PIPESTATUS`. `$a` is element 0. |
| Scoping | Subshells, pipeline stages and command substitutions fork: they see the caller's variables and functions, and their changes do not escape. Brace groups and functions share the caller's state. `exit`/`return`/`break` inside a fork end that fork only. |
| Streams | Two of them, ordered. `>` `>>` `<` `2>` `2>>` `&>` `2>&1` `>&2` `>&-` `<<` `<<-`, glued or spaced, in any order. `2>/dev/null` silences without changing status. |
| Output order | stdout and stderr reach the console interleaved in write order, so a diagnostic appears beside the command that produced it. No newline is injected between them, so `printf abc; cat missing` is byte-identical to bash's. |
| `read` | `-r`, `-d`, `-a`, `IFS` splitting, leading/trailing whitespace rules, the remainder-to-the-last-name rule, and a false status at EOF so `while read \|\| [ -n "$line" ]` terminates. |
| `printf` | Own format grammar: reusable formats, `-v`, `%s %b %c %q %d %i %u %o %x %X %e %f %g`, `*` widths, precisions, flags, escapes, 64-bit integer conversion. Only float digit conversion defers to Luau. |
| Heredocs | `<<` expands parameters and substitutions; `<<'EOF'` does not; `<<-` strips leading tabs from body and terminator. `<<< word` is one expanded word and a newline, neither split nor globbed. |
| Regex | Real BRE/ERE engine (`text/Regex.lua`), not Lua patterns in costume. `grep` is BRE, `-E`/`egrep` is ERE, `-F`/`fgrep` is literal — and `egrep`/`fgrep` are *definitions*, not aliases, so `egrep '[0-9]'` is a class. |
| `sort` keys | Repeated `-k F.C,F.C` with `b f n r V` per key, inheriting the command's letters when a key has none; whole-line last resort, dropped by `-s` and `-u`; stable. |
| Flag bundling | `-rn` is `-r -n`; a value letter ends its bundle (`-nA3` = `-n -A 3`). `head -20` and `-` stay operands. |
| `head`/`tail` signs | `head -n -5` (all but last 5) and `tail -n +5` (from line 5) both carry the sign. `-c` is bytes. Multi-file `==> path <==` headers match coreutils. |
| Pipeline status | The pipeline's status is the last stage's. `&&`/`\|\|` short-circuit. `!` inverts status only. |
| grep exit semantics | "errored" and "found nothing" are separate. `grep X f \| wc -l` still runs `wc`; `grep X f \|\| echo miss` still fires; `grep -c X f` prints `0` and exits 1. Over more than 100 files a reader gets the counts above 0 and a note of how many were left out; a pipe, a `$( )` and a file get every one. |
| `-m`/`-A`/`-B`/`-C` | `-m` caps matches before the context window opens; `-C` is both sides, `-A`/`-B` per side, last wins. `--` separators only appear between *context* groups. |
| `cut` | LIST syntax (`1`, `1,3`, `2-`, `-3`, `2-4`), always file order with duplicates collapsed; TAB default delimiter; `-s`; empty fields are real fields. |
| `test`/`[` | `]` required; `!` chains; `-eq` on a non-number is an error, not a false — as bash has it. |
| `cd` | Silent. `PWD` and `OLDPWD` are ordinary exported variables it maintains; `cd -` reads `$OLDPWD` and prints where it landed. |
| `find` | `-delete` and `-exec` bind to the `-o` branch they were written in, and the first matching branch claims the node. `-delete` unlinks and refuses a non-empty directory, as `rmdir` does. With no test a path lists everything under it, but `-delete` alone is refused. |
| `date` | `-u`, `-I`, `-Iseconds`, `-R`, `+FORMAT` and `-d` with `@SECONDS`, `now` or a `YYYY-MM-DD [HH:MM[:SS]]` and a zone. Words like `yesterday` and the week numbers are refused by name. |
| `sed` | GNU's, with `-n -E -i[.bak] -s -z -e`: `s y d D p P n N g G h H x a i c r = q Q`, `{ }`, labels with `b t T`, `!`, `0,/x/`, `/x/I`, `\,x,`, `1~2`, `/x/,+3`, `//` for the last pattern, `\U \L \u \l \E` and `\x27`. A script that never ends is stopped after 10 seconds, before anything is written. |
| `seq` | GNU decimal inference, `first + i*step` (never an accumulator), `-w` pads after the sign. |
| `xargs` | `-0 -d -n -L -I -r -t -a -P`, its own quoting rules, and its statuses: 123 when a run failed, 124 after a 255, 127 when there is no such command. What it starts reads nothing. `-P` is accepted and runs them one at a time. |
| `tee` | `-a`; `/dev/stdout` and `/dev/stderr` as targets, here and after `>`. |
| `trap` | `EXIT`, in a line, a script and a subshell, with the status in `$?`. It also runs when the line is stopped for taking too long. |
| `source` / `.` | A script in this shell, with arguments of its own, and `return`. |
| `env` / `timeout` | `env -i -u NAME=value command`; `timeout` takes the time and runs the command, whose limits are the ones everything here has. |
| `getopts` | Letters, arguments, `:` first for silence, `--`, and `OPTIND` set back to 1. |
| `realpath` / `readlink` | `-e -m -s -q --relative-to`, and `readlink -f -e -m`. Nothing is a link, so `readlink` alone prints nothing and returns 1. |
| `time` | A keyword, before a pipeline, with `-p`. `user` is the same as `real` and `sys` is 0. |
| `sleep` | Waits, for 120 seconds in one line at most. More than that ends the line. |
| `mktemp` | `-d -u -p -t --suffix`, and a template. |
| `/tmp` | The scratch folder, `/ServerStorage/tmp`. It is made when it is first named. |
| `bash` / `sh` | `-c 'commands' name args`, a script by path, or piped commands, with `-e -u -o pipefail`. A shell of its own: exported variables go in, nothing comes out. |
| NUL-ended names | `find -print0`, `grep -lZ`, `sort -z`, `xargs -0`, `read -d ''`, `tr '\0' '\n'`. |
| `tac` `rev` `nl` `paste` `comm` | `nl` with `-b a\|t\|n -n -w -s -v -i`; `paste` with `-d` and `-s`, and `paste - - -`; `comm` with `-1 -2 -3`, `--output-delimiter` and its complaint about files that are not sorted. Their other flags are refused by name. |
| `column` | `-t`, with `-s` and `-o`. Without `-t` it fills a terminal's width, and there is none. |
| `cmp` | `-s`, and where the first difference is. |
| `md5sum` `sha1sum` `sha256sum` | The engine's own hashes. `-c` is refused. |
| `shuf` | Lines of a file or stdin, `-e` operands, or an `-i LO-HI` range, uniformly permuted; `-n` draws only the slots it prints, so `shuf -i 1-1000000 -n 1` is one draw. `-r`, `-o` and `-z` are not taken. |
| Catastrophic backtracking | 200k step budget per line, and the refusal *names the pattern shape*. Without it Studio freezes — Luau cannot preempt a running chunk. |

---

## 3. Lies — divergences that can produce a wrong answer silently

Five remain.

The list was longer. A 20-area conformance pass run **first-hand through the
`bash` tool inside Studio** found ten more that a CLI
harness could not see; all ten are closed and in the ledger below.

One of its findings does not survive checking, and is recorded here so it is not
re-filed: it reported `$((-2**2))` as 4 where bash gives -4. Bash gives **4** —
unary minus binds tighter than `**` there, unlike ksh93 and Python — so the
implementation is correct and the differential vector covering it is right.

### 3.1 One command's errors come after its output

```
cat a missing b 2>&1    prints a, b, then the error.  GNU: a, the error, b.
```

A handler returns its output and its complaints as two whole strings, so the two
streams of a *single* command concatenate rather than interleave. It shows only
when both go to the same place. Ordering is correct *between* commands,
statements, loop iterations and pipeline stages — the runtime carries
`{fd, text}` chunks. Marked `ponytail:` in `ShellRuntime.simple`.

**Upgrade path:** handlers write chunks to a sink instead of returning a pair.
The runtime side already models it.

### 3.2 `wc -l` counts editor lines, not newline characters

A file whose last line has no newline counts that line. GNU `wc -l` counts
newline *characters* and answers one fewer.

```
printf 'a\nb' > g.luau ; wc -l g.luau   →  2      GNU: 1
```

Deliberate, and documented in `Fs.splitLines` as the editor's reading: it is the
answer a model asking "how long is this file" wants, and it agrees with what the
Script Editor shows in the gutter. An empty file is 0 lines; a file holding only
`"\n"` is 1. Left as the only counting rule in the shell, rather than having
`wc` disagree with `sed -n '$='` and the editor.

For the same reason `head`, `tail` and `sed` end a last line that had no newline,
where GNU leaves it open.

### 3.3 `sort -V` orders odd mixes differently

Digit runs compare as numbers, so `v1.9` sorts before `v1.10` and `Part9` before
`Part10`. GNU also ranks letters before punctuation, puts `~` first and sets file
suffixes aside, and this does not, so `a1` against `a-1` can come out the other
way round. Every other `sort` key matched GNU over 480 random commands.

### 3.4 The longest match is looked for, but not for ever

The regex engine backtracks and stops at the first way to match, so for the
longest one, which POSIX wants, it has to go through the others too. It does for
4,000 steps a match and then takes the longest so far. 660 random commands with
choices and repeated groups in them matched the real tools. A Perl pattern
(`grep -P`, or one with `+?` or a lookahead) keeps the first, as Perl does.

### 3.5 `$@` in two corners

With no arguments `"${@:+x}"` is no word in bash and an empty one here. Under a
custom `IFS`, an unquoted `$@` inside another expansion, `${x:-$@}`, is split
again here and not in bash. `"$@"` and `${1+"$@"}` are right in both.

### Closed

Kept as a ledger, not as prose — what was wrong is worth not re-deriving, but
the fixes are old enough now that the reasoning lives in the code comments.

| Was | Now |
|---|---|
| `miss()` prose flowed down pipes | prose is a separate channel, dropped for a downstream stage and by a `\|\|` that supersedes it |
| Truncation trailers rode on stdout | they are stderr, and reach the console from any pipeline stage |
| `-name` was a case-insensitive substring | a glob, exact; `-iname` is the case-folding one |
| Glued `echo hi>f` printed instead of writing | `>` `>>` `<` are word delimiters, with the `1`/`2` stream-digit clause |
| `2>/dev/null` was parsed and discarded | a real fd, routed per chunk |
| `>` appended a trailing newline | bytes are written verbatim; `echo -n hi > f` is 2 bytes |
| `cat a b` invented `==>` headers | byte-exact concatenation |
| Multi-statement output was prefixed `$ cmd` | statements concatenate, as bash |
| A quoted `>` was parsed as a redirection, truncating the file being searched | quoting survives into the parser; expansion cannot produce an operator at all |
| A quoted or backslashed `;` `&&` `\|` still split the line | same |
| `( exit 5 )` ended the whole line | flow is contained at every fork |
| `local`/`return` failed inside a pipeline stage in a function | forks carry the function scope, with their own save slots |
| `local X` with no `=` showed the caller's value | declares it unset |
| `cd` printed its destination every time | silent; `cd -` prints, as bash |
| `$PWD` ignored assignment, `OLDPWD` never existed | both are ordinary exported variables |
| `find -delete` destroyed unmatched children of a matched directory | refuses a non-empty directory |
| `find -delete`/`-exec` fired for every branch of an `-o` | bind to the branch they were written in |
| `diff -r` compared one level and stopped | descends, name-sorted, and reports file/directory mismatches |
| A path named whichever duplicate sibling came first, so `find -name x` matched one instance and `rm x` destroyed another | mutation refuses an ambiguous path; reading still follows the first match. `ls -R` descends by instance instead of re-resolving what it printed |
| A substitution writing to stderr aborted the line and discarded output already printed | its stderr is queued for the enclosing command; stdout substitutes and the line continues |
| `$((++i))` parsed as two unary pluses: wrong value, no increment, no error | `++`/`--` pre and post, and `= += -= *= /= %= <<= >>= &= \|= ^= **=` |
| `diff` exited 0 whether or not the inputs differed, so `if diff` could never fire | 0 same, 1 different, 2 trouble, as GNU |
| `rmdir -p` exited 0 after failing on a non-empty parent, and climbed past the path it was given into the cwd | removes the named components only, and reports the one it could not |
| `touch`/`rm`/`mkdir`/`rmdir`/`cp`/`mv`/`sed -i`/`find -delete` announced on stdout, so `X=$(touch f)` captured `created …` | the announcement is stderr; a capture and a pipe get nothing |
| `grep PATTERN file` added a path header and `N: ` prefixes the piped spelling did not | one named file prints the bare line; `-n` numbers it, `-H` re-adds the path |
| `C=temp export C=operand` restored `outer`, undoing the operand export had just written | a prefix assignment in front of a POSIX special builtin persists |
| Tilde expanded in `A=~/x` but not `export B=~/x`, `local C=~/x` or `D=x:~/z` | expands at the head of an assignment value and after each unquoted colon |
| `tree` stopped at depth 2 with no marker, rendering a populated directory as empty | unlimited like GNU, with a row cap that names what it dropped |
| `mkdir existing` printed "already exists" and exited 0, so `mkdir d && cd d` entered someone else's d | refuses with `File exists`; `-p` is still the idempotent form |
| `sort -k2,2n` ignored the letters and sorted as text, only the last `-k` counted, ties kept no order and `-s` did nothing | full key parsing, every key in turn, whole-line last resort, stable |
| `sed '2,4c X'` printed X once per line, so `sed -i` wrote duplicates | once, where the range ends |
| `grep '2 ^ (n'`, `grep 'cost $5'` and the same in `sed` found nothing: `^` and `$` were anchors wherever they stood | in BRE they are text away from the edge of a pattern, a group or a branch |
| `grep -oE 'fun\|function'` printed `fun`, and `sed`, `awk` and `[[ =~ ]]` took the first choice that fits too | the longest; `(a?)+` also matches where there is no `a` |
| `grep -c x a b` left out the files without a match, so `grep -c x *.luau \| grep ':0$'` found none; `grep -hc` printed one total | `b:0`, a number for every file |
| `grep x - b` labelled its input `-.luau` | `(standard input)` |
| `grep -o -e foo -e foobar` printed both for one `foobar` | several patterns are one search |
| `grep -o '[0-9]*'` printed an empty line for every place without a digit | the matches that have text |
| `cat /dev/null`, `grep -n x f /dev/null` and `cat /dev/stdin` said there is no `dev` | both are read, by every command that reads files |
| `sed 'p;s/a/b/'` printed the changed line first; `/a/,2p` from past line 2 ran to the end of the file | `p`, `=`, `i` and `c` print as they run; a range whose end has passed is one line |
| `sed '3i\    return x;'` lost the indentation and the `;`, so `sed -i` inserted damaged code | text after `a\`, `i\`, `c\` keeps its leading blanks, runs to the end of the line and continues past a trailing backslash |
| `s/a;b/c/` and `/a;/d` were refused, and `1d # note; d` ran the comment | a script is cut where its commands end, not at every `;`; several `-e` are one script |
| `$'a\tb'` printed `$a\tb`, and `$'it\'s'` was an unterminated quote | decoded, and quoted like any other string |
| `grep -n` put a space after the number (`2:   x` for `2:  x`), so a line copied from it had the wrong indentation | GNU's `2:  x` |
| `head`, `tail`, `sort`, `uniq`, `shuf`, `cut`, `sed` and `grep` dropped a last line that was empty, into files too | every line carries its own newline |
| `cat -n f; echo x` glued `x` to the last line; `find -exec cat` put a blank line between files, `find -exec grep` a "no matches" | output is the command's bytes and nothing else |
| `while read f; do grep x "$f"; done` stopped after one file: `grep`, `cat`, `sed` and the rest used up the loop's input even when given a file | only a command that read it does |
| `cat a missing b` put the error in with the files' text and exited 0; `head` `tail` `wc` `cut` `sed` `grep` `ls` `stat` and `find` printed the error and nothing else | the rest is printed, the error is on stderr, the status is 2 |
| `rm missing a` left `a`, and `touch` `mkdir` `rmdir` `cp` `mv` `chmod` and `sed -i` stopped at the bad name too | they carry on; `sed` stops at a container, as GNU does at a directory |
| `find src lib -exec …` read `src` as a name pattern, and `find src -delete` was every name with `src` in it | paths, and so is any word with a `/` |
| `find -exec` dropped what its commands said on stderr, a truncation notice included, and took its status from the last one | kept; 0 after `\;`, 1 after `+` if any failed |
| `ls Folder a.luau` listed `a.luau` under `Folder:`, and `ls -S *.luau` sorted nothing | scripts first, sorted as one list |
| `cat src/* > all.luau` wrote the folders' property listings into it | beside a script a container is `Is a directory` |
| `wc -l folder a` answered for the folder alone, and `which a b` and `command -v a b` for the first | each is answered |
| `grep -s` on a missing file exited 0; `grep -h` over several files numbered the lines | 2; the bare lines |
| `find`, `grep`, `wc`, `head`, `stat`, `file`, `du` and `diff` printed `/A/src/Main` for what `ls` called `Main.luau`, so `find src -type f \| grep '\.luau$'` found nothing | one name everywhere, `src/Main.luau`, from the path as it was typed |
| `ls *.luau` and `for f in *.luau` passed over `Util.spec.luau`, `find -name '*.luau'` counted `notes.md`, and `git push` committed `Util.spec` without its suffix | a dot makes a file name only when the ending is a text file's (`.md .json .csv …`) |
| `diff -r a b` never looked inside a script that holds others, so trees that differ there compared equal; on two scripts it compared only what they held | both |
| `grep x Main.luau` searched what `Main` holds and showed those lines as its own | the file; `grep -r x Main` is the folder |
| `find -path` matched the absolute path, and any part of it | the path it prints, whole |
| `find src` listed every name with `src` in it | a word that is there is a path |
| `wc -l f` left the name out, and plain `wc` printed labels, so `awk '{print $2}'` got `lines` | wc's own layout |
| `echo */` and `for d in */` listed scripts that hold nothing | folders only |
| `command -v run` named a tool the shell cannot start | nothing, status 1 |
| `((n > 5))` was a subshell running `n` with its output sent to a new script named `5` | arithmetic |
| `x+=y`, `((i++))`, `let`, `for ((…))`, arrays, `declare`, `type`, `shopt` and `*.@(a\|b)` were errors | all of them |
| `${x/#/-}` with `x` unset gave `-` | nothing, as for any unset variable |
| A bad `$((…))` or `${…}`, or a loop out of steps, threw away everything the line had printed | the output, then the error, and the line ends |
| `no matches` was data once another command followed: `{ grep zz a; cat a; } \| wc -l` counted it and `x=$(grep zz a; echo y)` held it | dropped whenever a command or a file takes the output |
| `echo x \| grep -r y` searched the piped text, so a loop's `grep -r` found nothing | with `-r` and no path, the cwd |
| An unknown command was status 2 | 127 |
| `find` printed `  [ModuleScript]` after each path, so `find \| while read f` and `$(find …)` named files that do not exist | the path alone |
| A pipe or `$( )` was fed the capped output: `find . \| wc -l` was at most 100, and a loop over it ran on the first 100 files | caps apply to what the model reads (§5) |
| `find -delete` and `-exec` acted on the first 100 matches | on all of them |
| `grep -rl` listed only the files the first 100 matching lines came from, and `-L` listed the rest as having no match | both go by the per-file counts |
| `grep` over several files sent its path headers down a pipe, so `grep -rn x . \| wc -l` counted them | `path:N:text` into a pipe, a `$( )` or a file |
| `tree -I Test` hid every name containing `Test`, `a\|b` was one pattern, and `-P` showed only top-level matches | whole names, two patterns, and the containers on the way to a match |
| `grep --include=Main.luau` also matched `MyMain.luau`, in any case, and only the last `--include` counted | the whole name, any number of them |
| `grep -r x src/*`, `grep -r x Main*` and `find Main*` left out the scripts inside a script | a pattern that fits the folder goes into it |
| `ls Main` printed `Main`, so nothing said that it holds scripts | what it holds; the folder is listed beside the file |
| `grep -n "" f` was an error, and `ls -1` looked for a file named `-1` | every line; one name a line |
| `tree` called `README.md` `README.md.luau` | one name everywhere |
| `echo x > /a.txt; rm /a.txt` refused to touch "the service" | removed |
| `tr -cd '[:print:]'` deleted everything and `[:blank:]` was read as letters; `tr -s a b` took `b` for a file | both classes, and two sets with `-s` |
| `cat -n x y` numbered each file from 1 | one stream |
| `sed s/a/b/ x y` put `head`'s `==> x <==` between files and restarted line numbers and `$` in each | one stream, as GNU; `-i` and `-s` still go file by file |
| `sed '0,/x/s//y/'`, the way to change only the first match, changed nothing, and `/x/s//y/` put `y` at the start of the line | an empty pattern is the last one used, and `0,/x/` can end on line 1 |
| `sed 's/x/\u&/'` and `\x27` came out as the letters; `y/a-z/A-Z/` changed every letter; `1dfoo` and `pp` ran; `q5` exited 0 | as GNU |
| `.*` over about 20 000 characters ended in `stack overflow` | one repeated character is a loop |
| `find -name '[ab]*'` and `'a\*'` read the bracket and the backslash as text and found nothing | the shell's own glob matcher |
| `${x:-"a b"}` split at the space, `${1+"$@"}` split arguments, and `"${x:-'a'}"` lost its quotes | the word is read in place, with its own quoting |
| `${@-x}` with no arguments gave nothing; `x=$@` joined with `IFS`, and `IFS=; f $@` passed one argument | no arguments counts as unset; joined by spaces; one word each |
| A heredoc starting with `~/` had it expanded | text |
| `set` was an unknown command, so a script carried on without its `-e` | supported; an option it lacks ends the line |
| `x=$1` as the first command of a function read the caller's `$1` | reads the function's |
| `${x?message}` threw away what the line had already printed, and ended the caller from inside a subshell | exits that shell with 1, output kept |

---

## 4. Honest divergences — announced, refuse rather than fake

Correct calls, listed so they are not mistaken for the section above.

- **`&` and job control do not exist.** No process table, no `wait`, and a tool
  call returns one string. The parser names it rather than ignoring it.
- **A miss prints prose.** `grep zzz f` says `no matches` and exits 1 where bash
  prints nothing. `find` and `ls` print the same kind of sentence on an empty
  result but exit 0, as GNU does — their status reports errors, not the match
  count, so `set -e` does not abort a correct search that found nothing. The
  prose is the divergence here; the status is not. The prose is dropped for a
  downstream stage and by a `||` that handles it, so `grep X f | wc -l` is 0 and
  `grep X f || echo absent` prints exactly `absent`.
- **`UNSUPPORTED` table** — `chown sudo ps kill man quit compgen unzip tar`
  each fail with a specific reason and a working substitute, instead of
  "command not found".
- **`find` with no test is refused**, even with `-delete` or `-maxdepth`: a path
  on its own means "everything under here", and that is not a set to delete or
  print by accident. `ls -R` is the listing.
- **`find -delete` together with `-exec` is refused.** GNU interleaves them in
  expression order; this find has one action pass per branch, and running half
  of what was written silently is worse than saying so.
- **`find -exec` stops on an invocation that could not run at all**, a bad flag
  or pattern, rather than repeat the message per file. A missing file named to
  the command is only complained about. `-execdir` and `-ok` are refused and
  point at `-exec`.
- **`seq` refuses past 1000** (100 000 into a pipe, a file or `$( )`) rather than truncating — half a sequence is the
  wrong sequence, and the loop built from one quietly does the wrong number of
  things. `shuf -i` without `-n` refuses past 1000 for the same reason.
- **`ls /` collapses empty services** with a count and a way to see them
  (`ls -a /`). Studio instantiates 100+ services whether the place uses them or
  not.
- **A script that holds others is a file and a folder.** `ls` lists both,
  `Main.luau` and `Main`; `ls Main` is what it holds and `ls Main.luau` the file.
  `cat Main` still reads the script, and `*` and `find` name it once, as the file,
  so a loop does not read it twice; `grep -r x M*`, `find M*` and `ls M*` go into
  the folder all the same. `README.md` has one name for both, so `ls README.md`
  lists the file and then what is in it.
- **`ls -R Main.luau` goes in too**, where GNU would list a file.
- **A mutation announces what it did, on stderr.** `touch`, `rm`, `mkdir`,
  `rmdir`, `cp`, `mv`, `sed -i` and `find -delete` are silent on success in
  POSIX; here they say what changed, because a transcript that does not is
  unreadable. On stderr, so a capture or a pipe gets the value and not the
  announcement — that half was a real bug (§3 ledger) and is fixed.
- **`grep` across several files prints the path once as a header**, then
  `N:line`, rather than GNU's `path:line` per line. DataModel paths are deep: a
  40-hit grep over 6 scripts spends ~430 characters on paths this way against
  ~1800 flat, and a tool result is re-sent every remaining turn. **One** named
  file gets GNU's bare line, with `-n` and `-H` meaning what they do there. Into
  a pipe, a `$( )` or a file it is GNU's `path:line` as well.
- **`tree -P` leaves out containers with no match inside.** GNU shows them empty;
  here nearly every instance is a container.
- **A command-handler error exits 2 where GNU exits 1.** The shell keeps "found
  nothing" (1) and "the command failed" (2) apart on purpose — it is what lets
  `grep X f || echo miss` fall back while a genuine error still stops a `&&`
  chain. Collapsing them onto 1 would make an error indistinguishable from an
  empty search.
- **`stat` omits `%U %G %y`** rather than inventing owner/group/date.
- **A duplicate sibling name is a read-first, write-never path.** A DataModel
  lets siblings share a name and a filesystem does not, so a path is not always
  a unique handle. Reading follows the first match; `rm`, `cp`, `mv`, `write`
  and `edit` refuse and point at `ls -i` / `find -inum`. Refusing on *every*
  lookup was tried and reverted: a stock place has ~2892 duplicate-name groups
  across ~11371 containers (`Keyframe`, `WeldConstraint`, `Model`), and it made
  a quarter of the tree unreachable to read for no safety gain.

  The remaining sharp edge: when an *intermediate* component is ambiguous, a
  path reaches whichever sibling comes first, so `dup/deep.luau` can report "no
  child named deep.luau" while the file sits under the other `dup`. The error
  names the container it actually reached. `find` and `tree` enumerate children
  directly and are unaffected; they are the way to reach into a duplicate.
- **`ln` is an ObjectValue**, and nothing resolves through one.
- **`export` marks shell variables**, not the host computer's environment.
  Nothing here spawns a process for one to be inherited by.
- **No state persists across Studio restarts.** Variables, functions and the cwd
  belong to the Terminal.
- **Text files skip the Luau parse check.** `notes.txt`, `config.json` and
  `README.md` are text, by a list of known endings. Any other name is assumed to
  be a script and is shown with `.luau`, `data.xyz` included, which is what nearly
  every dotted name in a place actually is.

### awk

A real interpreter (`text/Awk.lua`), not a column cutter: the whole POSIX
language, including user functions, every form of `getline`, `system()`,
printf, range patterns, paragraph mode and `print > file`, plus the extensions
every awk in use shares (`delete arr`, `nextfile`, `length(arr)`, `**`, hex
constants, a regex `RS`). Where POSIX leaves a choice, gawk's reading is taken,
and 260 vectors are checked against a real gawk (see **Verification**).

`system()`, `cmd | getline` and `print | cmd` run their command as `sh -c` does,
in a shell of its own. Nothing runs side by side: a command that awk reads from
has ended before the first record, and one that awk writes to starts at its
`close()` or when awk ends. gawk-only functions (`gensub`, `strftime`, `asort`,
…) are undefined, as in POSIX awk, and the error says where they come from.

Where it differs from gawk:

- `for (k in a)` visits keys in insertion order. POSIX leaves the order open and
  every awk picks its own.
- `010` is ten, as POSIX has it. gawk reads it as octal.
- A parse-time warning (`"\."` is read as `.`) is printed after the program's
  output rather than before it. That is the per-command stream concatenation of
  §3.1.
- Strings are bytes: `length("é")` is 2, which is also what gawk says under
  `LC_ALL=C`.

The exit status is gawk's: `exit N` gives N, a syntax error 1, and a runtime
error 2. A runtime error keeps whatever was printed before it; awk
is the one handler that can report output and an error together (see
`exitStatus` in `Shell.lua`).

### Not implemented

- `set` options other than the three above. `-x` and the rest end the line with
  the reason, where bash would carry on after an invalid one. `-E` is accepted:
  it extends the ERR trap, and EXIT is the only trap. The names of signals are
  accepted by `trap`, and nothing here sends one.
- `set` options outliving their line. A leftover `-e` would end some later tool
  call at its first empty `grep`. Positional parameters do persist, as variables do.
- `declare -l`, `-u` and `-n`, and `shopt` options other than those four. Each ends
  the line. `${x@Q}`.
- `readonly` lasts for its line, because a script that is run twice sets it twice.
  Assigning, `declare`, `export`, `local` and `unset` respect it; `read`, `for` and
  `(( ))` do not.
- `declare -A m` and `declare -a a` start empty on a new line, whatever an earlier
  one left there. Other variables outlive theirs.
- `sed`: `w`, `W`, `R`, `e`, `F`, `l`, `z`, `/x/,~4` and the `M` flag. An `r` file that is
  missing is an error before anything runs, where GNU says nothing.
- `>(cmd)`.
- `read -n` and `-t`; `bash -x`; `xargs -p`, `-s` and `-E`. Each is refused by name.
- Base-N arithmetic literals: `$((2#101))`, `$((16#ff))`. Decimal, `0x` and
  leading-`0` octal all work.
- Arithmetic is exact to ±(2^53−1) and errors past it, while `printf %d` carries
  full 64-bit. The two disagree at the top of the range; the error is loud.

### Bounded rather than unbounded

Every limit refuses with a message naming the limit; none of them truncates
silently.

| Limit | Value |
|---|---|
| Shell input | 1 MB per line |
| Shell output | 4 MB per line; 40 MB down each pipe |
| Loop/step budget | 10 000 steps, yielding: a `while read` over about 3000 files. What was printed before it is kept. `find -exec` has no such limit |
| Words from one expansion | 10 000 |
| Bytes from one expansion | 1 MB |
| Syntax and arithmetic nesting | 64 |
| Call, function and expansion depth | 32 |
| `printf` output | 1 MB |
| awk run time | 20 s, yielding |
| awk output, files included | 4 MB |
| awk call depth | 200 |
| awk field index and NF | 100 000 |

---

## 5. Output cutting — the full ladder

Four independent caps, and none of them is a bare cut. Every one names what it
dropped and how to see it.

> The shape and size of these limits are deliberate: coding-agent benchmarks show
> that tool output and interface design can materially affect agent performance.
> See [Methodology](./Methodology.md#tool-interface-benchmark-evidence).


| Cap | Value | Where | On overflow |
|---|---|---|---|
| `MAX_CAT_LINES` | 1000 lines | `Terminal.lua` | `… TRUNCATED: 1000 of 3182 lines shown. Page the rest with `sed -n '1001,2000p' /Path`` — the exact next command, pre-computed |
| `MAX_RESULTS` | 100 hits | `Terminal.lua` | `… N more matches (narrow the path or the pattern)` — **the walk continues past the cap** so N is a real number, not a shrug |
| `MAX_LIST` | 100 rows | `Shell.lua` | `… N more from "Workspace" on (narrow it: `ls /A*`, or `ls \| grep <name>`)` — names the *first casualty*, so "Workspace is missing" is visible rather than "the boring tail" |
| `MAX_SEQ` | 1000 values | `Shell.lua` | refuses outright |
| `MAX_TREE` | 1000 rows | `Terminal.lua` | `… N more entries (narrow it with `tree -L <depth>` or a subdirectory)`. Depth is unlimited by default, as GNU has it; this replaced a silent depth-2 cut that rendered populated directories as empty |

Then two more on the wire, in `agent/Agent.lua`:

| Cap | Value | Behaviour |
|---|---|---|
| `MODEL_RESULT_CHARS` | 100 000 | per tool_result. Head, not tail (shell output front-loads). `safeCut` backs up to the last newline if that keeps >50% of the budget, else steps off UTF-8 continuation bytes — a cut landing mid-codepoint makes `JSONEncode` reject the whole request. Marker: `... [N characters truncated] ...` plus the narrower commands to re-run with. |
| `MODEL_TURN_CHARS` | 200 000 | per *turn*, across all parallel tool_results in the one user message. Smallest-first fair share: results already under their share release the remainder, so one huge `tree` beside three small listings gets nearly the whole budget instead of a quarter. Only binds from the third large result onward. |

**Answer to "is it just a pure cut?"** — no. Every cap is announced, four of the
six carry the exact narrowing command, and `MAX_RESULTS`/`MAX_LIST` carry a
count that is *true* rather than "≥100". The console still shows the user
everything; only the copy going on the wire is cut.

The flaw this section used to end on — trailers riding on stdout, so a cap
warning was itself data — is closed: they are stderr, and a pipe does not carry
them.

Every one of those caps answers a single question — what the *model* has to read
— so when the output is not going to the model they come off. `> file` is that
case: `cat big.luau > copy.luau` writes all 3182 lines, `ls > listing.luau` all
105 rows, and the truncation note has nothing left to report. A pipe and a `$( )`
are read by a command, so they are the same: `find . | wc -l` counts every file.
What the last stage prints is held only by the two wire caps above. For a file the decision is
per statement, taken from the last stage (`ShellRuntime.runList`), so a pipeline
ending in a file passes the whole file through it — `cat big.luau | grep x >
hits.luau` searches 3182 lines, not 1000 — and it is inherited, so a loop body
redirected as a whole is uncapped too. `Runtime.run` clears it per line, because
a Terminal outlives the line and a cap that stayed off would be invisible.

This is bash's own behaviour, and the version that capped a redirect was the
deviation: `cat big.luau > copy.luau` wrote a copy silently 1000 lines long,
exit 0, its only warning on a stderr that no file ever sees. The remaining
ceiling is the `.Source` setter's own 200 000 character refusal, which is loud
and refuses the whole write.

---

## 6. Performance — 10k nested instances

### grep

Per script, in `Terminal:grep` → `Fs.getSource` → `Fs.grepLines` →
`Fs.matchSpans` → `Regex.Program:find`. Takes several roots now, deduped by
instance, and records the paths it actually read so `-L` does not re-walk.

**Good:**
- Patterns compile **once per command**, not per line.
- Two fast paths in `Regex.compile`: a wholly-literal pattern never enters the
  engine (`string.find` plain), and otherwise the **fixed texts every match has
  to hold** are `string.find`-ed first: all of them, or one per branch of `a\|b`.
  This is what real grep does with Boyer-Moore. It is skip-only — it can produce
  false negatives for the *skip*, never change a match.
- The same question is asked of the whole file before its lines are split. On a
  game with 2,386 scripts (11 MB) `grep -rn "a\|b\|c" /` went from 35 s to 0.1 s
  in the Luau CLI; the branches used to have no fast path at all.
- `anchored` — a leading `^` tries exactly one start position.
- Step budget is per `find()` over the whole scan, so it cannot reset per start.
- `Fs.breather()` yields a frame every 1/60s of held thread — a 10k-instance
  walk does not freeze Studio.
- `MAX_RESULTS` caps *emission*, not the walk, and `-m` is applied per file
  before the context window opens.
- `matchSpans` takes a `first` flag and returns after the first span whenever
  `-o` is off. The waste it removed was proportional to how *much* a file
  matched, so it was worst on the searches that find something.
- The prefilter has a case-folded path, so `grep -i` is no longer the one search
  that runs the full backtracker over every line in the place.
- `instancePath` appends and reverses once — O(depth), not O(depth²).

**Remaining cost at 10k:** one `FindScriptDocument` engine call per script, per
grep. Marked `ponytail:` in `Fs.lua`. Stateless by design — a cached open-set
can drift, and stale text is the exact failure the branch exists to remove. The
upgrade path is named in the comment: `TextDocumentDidOpen`/`DidClose`
maintaining a set.

Rough shape: 10k scripts × ~200 lines is 2M line-matches. With a prefilter hit
that is 2M `string.find` calls — Luau will do that, but not instantly, and the
`FindScriptDocument` calls are likely the larger half.

### find

`Terminal:find` is a recursive `GetChildren()` walk (not `GetDescendants()`) so
`-maxdepth` stops early rather than building the whole list and filtering.
Breathes. The cap counts past itself deliberately.

- `-path`/`-ipath`/`-regex` call `instancePath(inst)` **per node** — O(n·depth)
  string building for the whole subtree, now that `instancePath` itself is
  linear in depth. `-name` does not (it reads `.Name`), so `-name` is still the
  cheap one, and `-tag` is cheaper again: one `HasTag`, no string.
- Tests are a flat OR of AND-groups evaluated per node with closure calls, and
  the group that matched is recorded so an action can ask which branch claimed
  the node. Fine.
- `-delete` orders by real depth, measured once per instance into a table, so a
  child is never left behind its destroyed parent.

### ls

- `ls -S` computes its rank once per row before the sort. `Fs.size` on a
  container is `#inst:GetDescendants()`, so inside the comparator it was walking
  10k parts O(n log n) times to order one listing — making the flag that exists
  to find the big thing the slowest command in the shell. (`ls -t` was always
  fine — `Fs.mtime` is a table lookup.)
- `ls -R /` re-resolves a path string per container; breathes, so it is slow
  rather than fatal.

### diff

`diff -r` recurses, and it sorts each directory's children by name before
comparing. `GetChildren` has no defined order, so without the sort the same two
trees compare differently between runs. It breathes once per directory.

### Memory

Slowness is not what runs Studio out of memory. ALLOCATION between two frames
is, and a huge place has the process near its ceiling before this plugin
allocates anything at all — so the number that matters is how much garbage a
command makes without yielding, not how long it takes.

`Fs.size` is the shared primitive, and on a container it is
`#inst:GetDescendants()`: the engine builds a table holding a pointer to every
instance in the subtree, to return one integer. At `/Workspace` in a big place
that is a several-hundred-thousand-entry table per call.

- **`ls -S` called it inside `table.sort`'s comparator** — fixed above, and it
  was the worst allocation site in the codebase for a second reason:
  `table.sort` is the one loop here that *cannot breathe*, so the collector got
  no scheduled step for the entire sort.
- **`du` did not breathe at all** — fixed. Every other recursive walk yields a
  frame once it has held the thread for one; du held it for the whole walk, and
  it is the walk with the largest per-node allocation.
- **`find -size`** calls it per node, inside a walk that does breathe. Left as
  is: the yield is what makes it survivable, and there is no cheaper way to ask
  the engine how big a subtree is.

Reads are the other half. `.Source` hands back a full copy of the script, and
`splitLines` used to concatenate a newline onto it — copying the whole file a
**second** time — before allocating one string per line. It is a plain
`find(source, "\n", pos, true)` scan now: same lines out, one copy less per file
read. `grep -r /` over 10k scripts still allocates every source once; that is
the read itself, and it breathes.

The shell runtime adds one allocation shape of its own: output is a list of
`{fd, text}` chunks rather than two accumulating strings. That is strictly less
copying than the `..=` it replaced — chunks are appended, never re-concatenated,
until the one join at the end — and it is bounded by the 4 MB output budget.

Not profiled in Studio. These are allocation counts read off the code, and they
say which commands are capable of it, not which one did it.

### Regex engine

Backtracking with continuations, `MAX_STEPS = 200000` per line, or 16 a character for
one over 12 500 long. Marked
`ponytail:` — a legitimate but expensive pattern is refused rather than served
slowly; the upgrade path (Thompson NFA) is linear but cannot do backreferences,
which is why every real grep still ships a backtracker. Correct call.

### Glob matcher

`Words.matches` is dynamic programming over pattern × text, bounded at 1M steps.
Not a backtracker: `*a*a*a*a*` against a failing subject is linear-ish rather
than exponential, which matters because a glob is expanded per path segment per
candidate name and the pattern comes from the model.

---

## 7. Studio APIs not being used

Researched against the engine reference. Only the ones that would actually pay.

### Confirmed available, would pay

**`StudioService.ActiveScript`** — **used, then removed.** `Instance`, read-only.
It returns the script currently being edited. It fed the
`[open in the editor: … [ACTIVE] …]` line that used to be appended to every user
message, and that line is gone: Claude Code has nothing like it. Its IDE hook
names one focused file, or the lines selected in it, in a separate reminder
(`utils/messages.ts:3613-3631`). If an editor hint comes back, that is the shape
to copy.

**`ScriptDocument:GetText(startLine, startChar, endLine, endChar)`,
`:GetLine(n)`, `:GetLineCount()`** — ranged reads on an *open* document.
Today `cat`/`head`/`sed -n '10,40p'` on an open script pull the entire buffer
via `GetEditorSource` and slice in Luau. `GetLineCount()` alone would let
`Terminal:cat` decide about `MAX_CAT_LINES` without materializing a 3000-line
string. Only helps open documents, so it is a fast path, not a replacement.

**`ScriptDocument:GetSelectedText()` / `HasSelectedText()`** — "fix *this*"
where the user has literally highlighted it. Nothing reports the editor state
today; this is the half of Claude Code's `selected_lines_in_ide` a plugin can
have.

**`CollectionService`** — **DONE, as a predicate.** `find -tag Enemy` is
`Fs.hasTag` per node, and `stat` lists an instance's tags sorted.

What is *not* taken is the indexed half: `GetTagged` is the only lookup in the
whole shell that could beat a walk (**O(matches)**, not O(10k)). Seeding
`Terminal:find` from it means rebuilding the depth bounds and the deterministic
tree ordering off an unordered list, and it only holds while `-tag` is the
entire expression — so it is marked `ponytail:` on `Fs.hasTag` rather than done.

**`Instance:GetAttributes()`** — **DONE.** The xattr analogue, on `stat`, sorted
and rendered through the same `Fs.formatValue` that `cat` uses for properties.
Omitted entirely when empty, along with the tag line.

### Available, probably not worth it

- **`ScriptEditorService:RegisterScriptAnalysisCallback`** — publish the
  `vendor/LuauParser` syntax check as real editor diagnostics. Nice product
  feature, zero shell fidelity value.
- **`ScriptDocument:ReviewableTextEditsAsync(changes)`** — surfaces edits in
  Studio's review UI instead of applying them. A real alternative to
  `UpdateSourceAsync` for the `edit` tool, and it puts a human in the loop.
  Behaviour change, not a bug fix — worth a decision, not a patch.
- **`ScriptEditorService.TextDocumentDidOpen/DidClose`** — the named upgrade
  path for the `FindScriptDocument`-per-read cost in §6. The comment argues
  against it (drift), and that argument holds until a place is big enough to
  feel the cost.
- **`StudioService:PromptImportFileAsync()`** — a real file picker. Would give
  the shell an actual host-filesystem read. Large scope, and it needs a human
  click every time, so it is not a `cat`.
- **`ScriptEditorService:OpenScriptDocumentAsync(script)`** — an `edit`/`code`
  command that opens a file for the user.

### Checked, no

`Selection`, `ChangeHistoryService`, `HttpService`, `LogService`,
`InsertService`, `MarketplaceService`, `EncodingService`, `RunService`,
`StudioService:GetUserId` are all already wired. `AssetService`'s editable
image/mesh APIs, `AnalyticsService`, physics queries — nothing shell-shaped.

---

## 8. Summary

The shell is not pretending. What it does not do is refused **by name, with the
working substitute in the error message**, which is a higher standard than bash
itself holds.

The language is now a language: parsed whole before it runs, expanded after it
is parsed, with two ordered streams and per-Terminal state. That single change
closed most of this document.

Then a 20-area conformance pass driven **through the tool itself, inside
Studio**, found what a CLI harness could not: a path was not a unique handle, so
`find` could match one instance and `rm` destroy another with the same name. That
is fixed at `Fs.resolve` rather than at the `-exec` boundary where it was first
seen, because plain `rm x` had it too. Two more criticals from the same pass —
a substitution's stderr aborting the line, and `$((++i))` silently not
incrementing — are fixed and pinned against real bash.

**Five divergences remain open**:

- **§3.1** one command's output and errors concatenate instead of interleaving,
  because a handler returns each whole. The upgrade path is handlers writing
  chunks; the runtime already models it.
- **§3.2** `wc -l` counts a final line with no newline. Deliberate — the
  editor's reading, and the one a model asking "how long is this file" wants.
- **§3.3** `sort -V` agrees with GNU on ordinary version numbers, not on every
  mix of letters and punctuation.
- **§3.4** the longest match is given up on after 4,000 steps.
- **§3.5** `"${@:+x}"` with no arguments, and `${x:-$@}` under a custom `IFS`.

The security property worth stating separately, because it is not a fidelity
question: **expansion output never re-enters the lexer.** An instance named
`a; rm -rf /` expands to one word and stays one word. The previous design
spliced substitutions into raw text before tokenizing and had to refuse output
containing shell punctuation to stay safe; that refusal is gone because the
thing it defended against is now structurally impossible.

Performance: every cheap win is taken — first-span-only matching, a case-folded
prefilter for `grep -i`, precomputed sort keys for `ls -S` and `find -delete`,
a linear `instancePath`, a non-backtracking glob matcher. What remains is the
one already marked `ponytail:` in the source: `FindScriptDocument` runs once per
script per grep, by design.

Memory is tracked separately, in §6, because it is a different question: not how
long a command takes but how much it allocates without yielding, which is what
ends a session in a huge place. The two sites that could not yield are closed,
and reads cost one whole-file copy less apiece. `Fs.size` on a container is
still `#GetDescendants()`, which is the ceiling rather than a bug.

### Verification

None of this was checked by reading alone. `tests/run.mjs` loads the **real**
Luau modules under a small Roblox shim (`tests/RobloxShim.lua`) and runs them
against **actual bash** as the oracle:

```
node tests/run.mjs <path-to-luau> <path-to-bash>
```

| What | How | Count |
|---|---|---|
| `printf` | every vector passed as argv to a real Bash `printf` builtin, compared byte for byte including NUL, and on success/failure | 56 |
| Shell language | every case run through `bash --noprofile --norc`, comparing stdout **and** numeric exit status: quoting, expansion, arithmetic, `if`/`case`/loops, functions, `local`, forks, `read`/`IFS`, stream ordering under `2>&1`, `set`, `[[ ]]`, `<(cmd)`, and `sort`, `sed` and `grep -n` | 276 |
| awk | every vector run through a real gawk under `LC_ALL=C`, argv passed NUL-separated so MSYS cannot re-parse it, comparing stdout byte for byte **and** the exit status: fields, `RS`, patterns and ranges, strnum comparison, number formatting, printf, every builtin, arrays, functions, getline, `-v`, errors | 260 |
| Copy semantics | editor-buffer carry and rollback on a failed `cp` | `tests/CopyBuffers.lua` |
| DataModel behaviour | everything with no bash equivalent — `cp`/`mv`/`rm` on Instances, `cd`/`PWD`/`OLDPWD`, `find -delete` and `-o` scoping, `diff -r`, the `.luau` parse-check rule, stderr interleaving through real handlers | `fs/ShellTests.lua`, run inside `Shell.selfTest` |
| Everything else | `Shell.selfTest`, `Regex.selfTest`, `Props.selfTest` | in full |

The bash oracle is the part that matters: a vector is not "what we think bash
does", it is what bash on this machine actually did, captured at test time. A
divergence introduced by a future change fails the run rather than becoming the
new expected value.

Studio's startup self-tests are still the real gate; this is what catches things
before they get there.
