+++
date = "2026-12-16"
title = "p2 news: perl5 and perl6 on potion"
tags = [ "p2", "perl6", "potion" ]
+++

# Introduction

[p2](https://github.com/perl11/p2) is the sister project of
[cperl](https://github.com/perl11/cperl): a perl5 and perl6 frontend on top of
why the lucky stiff's [potion](https://github.com/perl11/p2/blob/p2/README.potion.md)
VM, with its JITs, its small generational GC and its "everything is an object,
even the AST" object model. p2 stands for two perls, perl5 and perl6, hence 5+6=11.

Like cperl, p2 was dormant for many years.  In March 2026 it got a new
perl11.com domain, a perl6 parser, in June a first perl6 runtime, and since
October 2026 it is under heavy development again: about 780 commits from
October 4 to November 10, roughly 370 of them on the perl5 frontend and 120
on the perl6 frontend, the rest on the VM, the JITs, the GC, the build and
the CI.  This post summarizes what is new.  The details are in the
[ChangeLog](https://github.com/perl11/p2/blob/p2/ChangeLog), the
[docs](https://github.com/perl11/p2/tree/p2/doc) and the git log.

# The p6 frontend: pvip

p2 needs two parsers, one for perl5 and one for perl6, to run existing `.pl`
and `.p6`/`.raku` files. Tokuhiro Matsuno ([tokuhirom](https://github.com/tokuhirom))
wrote [pvip](https://github.com/tokuhirom/pvip) in 2013, a perl6 parser in C
based on the same PEG parser generator, greg, which p2 uses for its own grammars.
On March 19, 2026 p2 imported its grammar as `syn/syntax-p6.y` ("was pvip.y from
https://github.com/tokuhirom/pvip"), via Claude Fable together with a new translator,
`syn/pvip_to_pn.c`, which maps the pvip `PVIPNode` tree to potion's `PNSource`
AST. The rest of the pipeline is unchanged: the same compiler `core/compile.c`
emits the same register bytecode, which then runs in the bytecode VM or the JIT.

    use p6 { raw_text }
         |
    syntax-p5.y  --captures raw text-->  AST_MSG(PN_p6, raw)
         |
    compile.c  --dlopen libsyntax-p6.so-->  syntax_parse(P, raw, file)
         |
    syn/pvip_to_pn.c  --pvip parser + translator-->  PVIPNode* -> PNSource
         |
    compile.c  --existing compiler, unchanged-->  PNProto bytecode
         |
    VM  --method dispatch into the libp6 runtime-->  p6_range(), p6_junc_and(), ...

The initial translator handled all 192 `PVIP_NODE_*` types. About 70% map
directly to existing potion AST nodes (arithmetic, comparisons, control flow,
functions, basic OOP), the other 30% are perl6 specific and are translated to
calls of `p6_*` functions in a new runtime library, `libp6`: ranges, sequences,
reductions, junctions, roles, smartmatch, `Whatever`, ... (see
[doc/p6.md](https://github.com/perl11/p2/blob/p2/doc/p6.md)).

The perl6 parser is selected by the `-6` switch, by `use p6;` or `use v6;` for the
rest of a file, by a `use p6 { ... }` block inside perl5 code, or by the file
extension `.p6`/`.raku`:

    use p6 { say "Hello, World!" }   # block form
    use p6;                          # whole-file form
    p2 -6 -e'say "Hello, World!"'    # cmdline

The first libp6 runtime came in June (about 100 functions: constants, string
and numeric ops, logical ops, smartmatch, ranges, coercions), together with the
`-6` switch and `make test.p6`. In October most of the work went into the
translator crashes found by running the roast spec tests: use statements, named
subs and parameter signatures, for loops, class declarations, `$.attr`, slurpy
params, regex literals, empty sources and many more. The sigils are not stripped
anymore, so `$x` and `@x` are different variables, and syntax errors now set the
exit code.

## The perl6 language

The test files in `test/p6/` are plain raku scripts with the expected output in
`#=>` comments, and `make test.p6` cross-checks them against raku. Here is what
the libp6 runtime and the translator support now, as of the commits:

- classes with `has`, attribute defaults and accessors, `method`, `submethod BUILD`,
  `Foo.new(...)` with named arguments, single inheritance (`class B is A`),
  multiple `is` with C3 order (shared with the p5 `mro 'c3'`), roles with
  `does`, `callsame`, `nextsame`, `callwith`, `SUPER::` and `obj.Class::meth`,
- `multi sub` and `multi method` dispatch on arity and types, the most
  specific candidate first, `where` clauses (with blocks, Whatever, ranges,
  regexes and types), `proto` subs whose body wraps the multi dispatch,
- named parameters `:$x`, required `:$x!`, slurpy `*%rest`, sigilless
  parameters, default values, `returns TYPE` annotations, `is TRAIT` on subs,
- user defined operators `sub infix:<..>`, `prefix:<..>`, `postfix:<..>`,
  also called by name as `infix:<op>(..)`,
- the reduce meta-op `[+] [*] [~] [<] [min] ...` (`[**]` reduces right to
  left), the `X` cross and `Z` zip operators, WhateverCode (`* %% 3`),
  chained comparisons `5 < $x < 25`,
- `given`/`when`/`default`, `repeat { } while/until`, `loop`, `try` and `$!`,
  `CATCH { default { } }`, `next`/`last` in `grep`/`map` blocks, pointy
  blocks with unpacking signatures `-> ($a, $b)`,
- list methods (`map grep sum max min unique flat sort reduce ...`), hash
  subscripts, pair keys, anonymous hashes, slices, hyper method calls
  `@a».m` and `@a>>.m`,
- `s///` and `s:g///`, `rx/ /` and `rx:P5/ /`, `~~` against regexes and types,
- heredocs `q:to/DELIM/`, `qq:to`, `Q:to`, `EVAL`, `sprintf` (bigint aware),
  `slurp`, `spurt`, `.IO`, `.lines`, `.words`, the trig functions,
  `$?FILE`, `$*PROGRAM-NAME`, `$*PROGRAM` and generic `$*VAR` dynamic variables,
- bigint literals and exact bigint arithmetic (see below),
- the `Test` module as natives (`plan ok is isnt is-deeply like cmp-ok skip
  todo lives-ok dies-ok subtest ...`), for the roast spec tests.

Multi dispatch with types and `where` clauses, from `test/p6/where.p6`:

    multi sub f(Int $x) { "int" }
    multi sub f(Int $x where * > 10) { "big" }
    multi sub f(Int $x where * < 0) { "neg" }
    multi sub f($x) { "any" }
    say f(5);                        #=> int
    say f(50);                       #=> big
    say f(-3);                       #=> neg
    say f("s");                      #=> any

Roles and C3 inheritance, from `test/p6/role.p6`:

    class Base { has $.z = 100; method id(){ 'base' }; method zz(){ $.z } }
    class L is Base { method id(){ 'l' } }
    class R is Base { method id(){ 'r' }; method only_r(){ 7 } }
    class D is L is R { }
    say D.new.id; #=> l
    say D.new.only_r; #=> 7

Reductions, cross and Whatever, from `test/p6/reduce-try.p6`:

    say [*] 1..5;                    #=> 120
    say [<] 1,2,3;                   #=> True
    say [**] 2,3,2;                  #=> 512
    my @c = (1,2) X (3,4);
    say @c.elems;                    #=> 4
    say (1..6).grep(* %% 3).join(","); #=> 3,6

User defined operators, from `test/p6/operators.p6`:

    sub infix:<plus>($a, $b) { $a + $b };
    sub prefix:<neg>($a) { 0 - $a };
    sub postfix:<!>($n) { $n * 2 };
    say 1 plus 2 plus 3;          #=> 6
    say neg 5;                    #=> -5
    say 4!;                       #=> 8

## roast6

The perl6 spec tests (`test/roast6`, a submodule of
[perl6/roast](https://github.com/perl6/roast)) are run with the `-6` switch.
`make test.roast6` runs the files listed in `OK_ROAST6` in `test/roast6.sh` with
`prove`: these are the files which really pass (plan met, no failure) on every
CI platform. There are 36 of them now. This is a small part of the spec, of
course. Most of the roast work so far went into making the files parse and run
without crashing, the open TODOs are tracked in `AGENTS.md`
(e.g. the Sprintf tests need `.permutations`, `Pair.new` and the `|` slip
operator, and `CATCH` does not rethrow yet).

# p6 macros

p2 has perl6 macros with `quasi` blocks and `{{{ }}}` unquotes. A `macro` is
compiled when its declaration is translated and run when a call is translated,
with the ASTs of the arguments. The result is spliced into a copy of the quasi
block. `quasi` and `macro` are reserved words now. From `test/p6/macro.p6`,
checked against raku:

    use experimental :macros;
    macro twice($e) { quasi { {{{$e}}} + {{{$e}}} } }
    say twice(21);                 #=> 42
    macro scaled($a, $b) { quasi { {{{$a}}} * 10 + {{{$b}}} } }
    say scaled(4, 2);              #=> 42
    say scaled(1 + 1, 3) + 1;      #=> 24
    my $n = 5;
    say twice($n);                 #=> 10

# p6 grammars, natively compiled

The parsers of p2 are exposed as proper potion objects now.
A new `Syntax` class (`core/syntaxobj.c`)
wraps the potion, p5 and p6 parsers and greg-compiled grammars, and all parser
call sites go through `potion_syntax_parse`. `Syntax get("potion")` returns the
parser of a language, `parse` and `parsefile` return its AST.

A perl6 `grammar NAME { token|rule|regex R {..} }` is translated by libp6 into a
greg grammar `.p2-syntax/NAME-<hash>.y`, compiled with `bin/greg` and the C
compiler to a shared library, cached by the hash of its source, loaded with
`dlopen` and bound to `NAME`. `NAME.parse(str)` is a full-string match, done
by the compiled C parser.

On top of that came, all in October:

- `parse` returns a match object tree: every rule is a table with its submatches
  under the rule names, `~$m` is the matched text, `.from` and `.to` the positions,
- actions with `make` and `.made`, `subparse`, `$/` and `$<name>`, `<.rule>`
  (non-capturing), `<!before ...>`, the ratchet marker and character class
  lookaheads,
- grammar inheritance: `grammar B is A` inherits the rules of `A`,
- `proto token` with `op:sym<..>` alternatives,
- the `~` goal operator: `'(' ~ ')' <inner>`.

From `test/p6/grammar-actions.p6`:

    grammar Calc {
        token TOP { <num> [ '+' <num> ]* }
        token num { <[0..9]>+ }
    }
    class Act {
        method num($/) { make +$/ }
        method TOP($/) { my $s = 0; for $<num> -> $n { $s += $n.made }; make $s }
    }
    my $m = Calc.parse("1+22+3", :actions(Act.new));
    say $m.made;                 #=> 26

    grammar Ops {
        token TOP { <num> <op> <num> }
        token num { <[0..9]>+ }
        proto token op {*}
        token op:sym<+> { '+' }
        token op:sym<-> { '-' }
    }
    say Ops.parse("3*4") ?? "y" !! "n";       #=> n
    say ~Ops.parse("3-4")<op>;                #=> -

Only a subset of the perl6 regex syntax is translated so far.

# The p5 frontend

The perl5 frontend is the native greg grammar `syn/syntax-p5.y`, not pvip.
It was driven by the perl5 test suite in `test/roast5`, a fork
([perl11/roast5](https://github.com/perl11/roast5)) of the perl5 core `t/`
tests with 482 files, which also carries the TR39 secure `mro/*_utf8.t` variants
and the `op/sort.t` from cperl. The tests use p2's own `test/p5/test.pl`.
In early October a lot of basic perl5 was missing: no ternary, no `||`/`&&`,
no `.` concat, no string interpolation, no `qw`, no foreach, no real hashes.

The current status from `AGENTS.md` (2026-11-02): 383 of the 482 roast5 files
exit 0. That is an exit-code count: a file can still print `not ok` lines and
exit 0. The strict list is `OK_ROAST` in `test/roast5.sh`, the files that fully
pass; it has 92 files now and is run by `make test`. The remaining failures are
documented in `AGENTS.md`: regex-eval features (`(?{ })`, `(??{ })`, `\C`),
POSIX signal delivery (`alarm` with `$SIG{ALRM}`), `state sub` lexical subs,
autovivification on reads, and some exotic parses.

Besides roast5 there are now 165 regression tests in `test/p5/`, run by
`make test.p5` and cross-checked against perl (except the p2-only ones).

## perl5 features

A summary of what was added, grouped by theme. Every item is a commit, most
with a test in `test/p5/`.

- **Syntax:** ternary, `|| && // or and not xor`, `.` and `x`, `..` and `...`
  ranges (also string ranges), `**` with perl's precedence, chained
  assignments, `qw` with any delimiter, `q` `qq` with any delimiter (also
  non-ASCII ones), heredocs (also several per line, quoted tags, backticks),
  POD between statements, `__END__`/`__DATA__`, `10_000` digit separators,
  `\Q \U \L \E`, `format` blocks are stripped, unicode identifiers.
- **Control flow:** `foreach` with `$_` and aliasing of the elements, C-style
  `for`, `while`/`until`/`unless`, statement modifiers, `do BLOCK`, `do {}
  while`, labels (also lowercase and unicode), `last`/`next`/`redo`,
  `continue` blocks, `goto &sub`, `wantarray`, `BEGIN` and `END` blocks.
- **Data:** real hashes, references and arrow chains, anonymous arrays and
  hashes, slices (also hash and postfix deref slices `->@* ->%* ->@[..]`),
  `exists`/`delete` on elements and slices, `local` on scalars, arrays,
  hashes and elements, `our`, `state` variables, autovivification on stores,
  `splice`, `each`/`keys`/`values`, `tie`/`tied`/`untie`,
  typeglobs (`*name = sub {..}`, `*name{CODE}`, `*{"Pkg::$n"}`, `local(*F)`).
- **Subs:** `@_`, prototypes (incl. `(&...)` block calls and `\[$@%&*]`),
  coderefs, `&foo`, `&$c()`, `$h{cb}->()`, chained calls, calling a sub
  before its definition, sub attributes.
- **OO:** packages as classes: `bless`, `@ISA` with DFS and `use mro 'c3'`,
  `SUPER::`, `next::method`, `can`/`isa`/`DOES`, `AUTOLOAD`, `use overload`,
  `UNIVERSAL`, and the perl 5.38+ `class` feature with `field`, `:param`,
  `:reader`, `method`, `ADJUST` and `:isa`.
- **Builtins:** `lc uc reverse substr index rindex join sprintf split map grep
  sort chomp chop pos quotemeta oct hex chr ord`, math functions, `sprintf`
  rewritten (`%b`, `*`, `%N$`, `%vd`), `localtime`/`gmtime`, `use constant`,
  `pack`/`unpack` (cross-checked against perl 5.42.3), the magic string
  increment (`"az"++` is `"ba"`), string bitwise `& | ^`.
- **Regex:** see below.
- **I/O and the command line:** file handles, `open` with 2 and 3 args, dup
  opens, command pipes, `<>`/`<STDIN>`, `read sysread seek tell eof fileno
  getc flock binmode`, `$/ $\ $, $"`, file tests (also stacked `-f -e $file`
  and on typeglobs), file system builtins, `glob` and `<*.c>`, `system`,
  backticks, `%ENV`, `%Config`, `%INC`, the switches `-n -p -i -l -a -F -0 -x
  -e -E` and `#!` switches, `$SIG{__WARN__}` and `$SIG{__DIE__}`, `die` and
  `warn` with " at FILE line N.", `die` with a reference or object.
- **Numbers:** perl number semantics for `/ % **`, `%.15g` output, `use
  integer`/`no integer` block scoped via `$^H`, block scoped `%^H`, 64-bit
  unsigned `~ << >>`, exact UV/IV via bigints.
- **Hints:** `use`/`no` with a block, `$^H` and `%^H` at compile time; an
  `eval STRING` keeps the hints of its site.

String bitwise ops, from `test/p5/bitwise.t`:

    sub hx { my $s = shift; my $h = "";
      $h .= sprintf("%02x", ord(substr($s, $_, 1))) for 0 .. length($s) - 1;
      return $h; }
    print hx("abc" & "xyz"), "\n";        #=> 606062
    print hx("ab" | "xyz"), " ", length("ab" | "xyz"), "\n";    #=> 797b7a 3
    print 7 & 11, " ", 7 | 11, " ", 7 ^ 11, "\n";  #=> 3 15 12

Autovivification on stores, from `test/p5/autoviv-nested.t`:

    my $d; $d->{x}[1]{y} = 7; print $d->{x}[1]{y}, "\n"; #=> 7
    my %g; push @{$g{k}}, 1, 2; push @{$g{x}{y}}, 3; print "@{$g{k}} @{$g{x}{y}}\n"; #=> 1 2 3
    my %e; print exists $e{a}{b} ? "y" : "n", "\n"; #=> n

Typeglobs, from `test/p5/glob-assign.t`:

    my $c = "red"; *{"Foo::$c"} = sub { "<red>" }; $c = "green"; *{"Foo::$c"} = sub { "<green>" };
    print Foo->red, Foo->green, "\n"; #=> <red><green>
    *list = [1, 2, 3];
    *dict = { k => "v" };
    print "@list $dict{k}\n"; #=> 1 2 3 v

`sort SUBNAME LIST`, from `test/p5/map-expr-sort-sub.t`:

    sub backwards { $b <=> $a }
    my @e = sort backwards (3, 1, 2);
    say "@e";                                 #=> 3 2 1

The perl5-only natives moved out of the core into `lib/p5` (`libp5`), next to
`libp6`: the p5 string, number, OO, file, glob, tie, class and pack functions.

## p5 macros and user operators

p2 has the cperl macros (see [cperl 5.32c](https://perl11.github.io/blog/cperl-5.32c.html)), with the
syntax of cperl's `t/comp/macro.t`: `macro NAME(sig) { ... }`, `quasi { }`
blocks and backtick unquotes, optional signature params `$b?`. The macro body
runs at parse time, the call site is replaced by the returned quasi, and every
expansion works on its own copy of the AST. From `test/p5/macro-expand.p2`:

    macro bohr() {
        my $q1 = quasi { 6 };
        my $q2 = quasi { 6 * 10 };
        my $q3 = quasi { 100 + 200 + 300 };
        quasi { `$q1` + `$q2` + `$q3` }
    }
    print bohr(), "\n"; #=> 666
    macro sq($x) { quasi { `$x` * `$x` } }
    print sq 7; print "\n"; #=> 49

Operator macros: `:infix` macros can replace the builtin operators `+ - * / .
== < > <= >=`, and new `:prefix`, `:postfix` and `:infix` operators can be
declared with a symbol or a word as the operator. Since the macros are defined
by parser actions after the parse, the source is pre-scanned for such
declarations. From `test/p5/macro-userop.p2` and `test/p5/macro-infix.p2`:

    macro '!!' :prefix ($o) { quasi { "pre(" . `$o` . ")" } }
    macro '??' :postfix ($o) { quasi { "post(" . `$o` . ")" } }
    macro comet :infix ($l, $r) { quasi { `$l` . "<>" . `$r` } }
    print !! "a", "\n"; #=> pre(a)
    print "b" ??, "\n"; #=> post(b)
    print "x" comet "y", "\n"; #=> x<>y

    macro '*' :infix ($l, $r) { quasi { `$l` + `$r` } }
    print 3 * 4, "\n"; #=> 7

## The AST matcher

`core/compile.c` has a new tree matcher, `potion_ast_match`, `potion_ast_find`
and `potion_ast_walk`. Patterns are ordinary source trees with wildcards
(`wild`, `some`, `rest`, `lead`, `alt`). The p5 grammar uses it for its tree
rewrites, e.g. leading `my $x = shift;` or `my ($a, $b) = @_;` statements become
plain parameters instead of the 12 hidden `@_` parameters (the `my $x = shift;`
rewrite took `fib.pl` from 0.28s to 0.033s). The same matcher is available to macros as
methods of the AST, see [INTERNALS](https://github.com/perl11/p2/blob/p2/doc/INTERNALS.md#the-ast-matcher).
From `test/p5/macro-match.p2`:

    macro isshift($e) { ref($e->match($e->pattern('$__0 = shift'))) ? quasi { 1 } : quasi { 0 } }
    print isshift($x = shift), "\n"; #=> 1
    print isshift($x = $y), "\n"; #=> 0
    macro rhs($e) { my $c = $e->match($e->pattern('$__0 = $__1')); $c->[1] }
    print rhs($a = 7), "\n"; #=> 7

# The VM and the JITs

potion has a template JIT: each bytecode op is translated to a fixed snippet of
machine code, without IR and register allocation. There is also a bytecode VM,
selected with `-B`. Changes in this round:

- **ARM64:** the AArch64 JIT `core/vm-arm.c` is implemented for the full opcode
  set (started October 8, finished October 18), for Apple Silicon and Linux
  aarch64. It lowers frame, register and control operations directly and calls
  the C runtime helpers for the complex object operations. Apple Silicon uses
  `MAP_JIT`, write-protection toggles and instruction cache flushes. Closures
  per loop iteration and continuations (callcc) work there too. The
  implementation guide is [doc/ARM64-JIT.md](https://github.com/perl11/p2/blob/p2/doc/ARM64-JIT.md).
  The ivar inline cache is still disabled on ARM64.
- **Method cache:** the JIT'ed per-vtable method cache (`vt->mcache`) existed
  since potion, but was never enabled, because it embedded closure pointers which
  became stale under the moving GC. It now maps the method name's uniq to the
  khash bucket index, so it holds no GC pointers. Implemented for x86, AArch64
  and PPC32. This bumped the version to 0.4.
- **x86-64:** the Win64 calling convention, call sites padded to the widest
  native call, outgoing argument space, `''` is false in conditions, unsigned
  64-bit shifts, and an auto-disable of the JIT on kernels which reject
  executable mmaps (W^X, NetBSD).
- **VM:** bytecode VM parity with the JIT for math and comparison ops, perl's
  0-is-false semantics in `-B`, 64-bit ops (a program may have more than 2047
  constants), closures capture the variable of their own loop iteration,
  integer overflow via the `__builtin_*_overflow` builtins, a fix for frame
  corruption when a call fills default arguments.
- **Speed:** `@_` subs run in the x86-64 JIT now, and the quadratic signature
  walks are gone (`fib.pl` 9.3s to 0.8s), see also the parameter rewrite
  above.

The README benchmarks for `fib 28`:

| Command                     | Time      |
| --------------------------- | --------- |
| `perl example/fib.pl 28`    | 0m0.439s  |
| `potion example/fib.pn 28`  | 0m0.013s  |
| `p2 example/fib.p2 28`      | 0m0.013s  |
| `raku example/fib.p6 28`    | 0m0.569s  |
| `p2 example/fib.p6 28`      | 0m0.018s  |

`test/bench-summary.sh` prints a table for more programs (ackermann, fib,
nqueens, spectral-norm) with potion, perl, raku and p2. The README says
itself that these runs are short and the ratios noisy, and perl is faster on
some of them (ackermann, nqueens).

## Compiler backends

`--compile=BACKEND` has two new backends besides the bytecode dump:

- `--compile=c` emits readable C: every function of the program becomes a C
  function, which no bytecode interpreter or JIT executes. It compiles to a
  standalone executable or, with `-DPOTION_MODULE`, to a loadable module.
- `--compile=exe` embeds the serialized bytecode in a temporary C file and
  builds an executable, for potion, p5 and p6 programs.

`make test` runs `test.compile-c`.

# The GC

The Qish-based generational, moving, conservative GC got many fixes, mostly
found by the new test corpora and by a new stress mode: `-DP2_GCSTRESS`
collects at every Nth allocation. It found missing write barriers (closure
upvals, vtables, the AST, JIT upvals, loaded bytecode protos), raw pointers into
moving strings across allocations, and unrooted parser state (the greg value
stacks, nested parses). The conservative stack scan now spills the callee-saved
registers first (values that lived only in a register were missed, flaky
crashes on Windows x64), only accepts 8-byte aligned candidates, and uses an
object start map in DEBUG builds and on Windows, so that a stale integer on the
stack which is not the start of an object is ignored. There is a
`potion_gc_root`/`potion_gc_unroot` API for slots in non-GC memory, and an
ASAN recipe and build (`make ASAN=1`).

# bigint

Integers beyond 63 bits are bigints now, with
[libtommath](https://github.com/libtom/libtommath) as a new core type
`PN_TBIGINT`. The limbs live inline in the GC object, so the collector needs no
finalizer, and ordinary values never allocate one: a result that fits is a
tagged integer again. Integer overflow in the VM and the x86 JIT dispatches to
the number method. p5 gets exact UV/IV results in perl's 64-bit range (`~0`,
`1<<63`, `hex`/`oct`, `sprintf %d %u %x`) and a double beyond, like perl. p6
gets exact bigint arithmetic, as in raku. From `test/p6/bigint.p6`:

    say 9223372036854775807 + 1;      #=> 9223372036854775808
    say 123456789012345678901234567890; #=> 123456789012345678901234567890
    say 2 ** 100;                     #=> 1267650600228229401496703205376
    say 2 ** 3 ** 2;                  #=> 512

# Regex

Regex matching uses the bundled [PCRE2](https://github.com/PCRE2Project/pcre2)
(updated to upstream main, 10.49-143), for p5 `=~` and `!~` and the p6 smartmatch.
`Regex.compile(pattern, options)` returns persistent compiled expressions, which
keep the PCRE2 code for repeated matches and replacements, with an explicit
`close`. On the p5 side: `m//`, `s///` with `/g /e /r`, `tr///`, `qr//`, the
`/imsx` and the no-op `/o /u /a /d` flags, `$1..`, `$&`, `@-`, `@+`, `%+`,
`m//gc` and `pos`, `m?pat?`, `split`, interpolation of variables in patterns.
From `test/p5/regex.t`:

    my $text = "cafe/path-42";
    say $text =~ /path-[0-9]+/; #=> 1
    my @c1 = $text->captures("(path)-([0-9]+)");
    say "@c1"; #=> path-42 path 42
    say "CAFE" =~ /cafe/i; #=> 1

# Unicode identifiers

Identifiers in the potion, p5 and p6 grammars are checked against the Unicode
XID_Start/XID_Continue ranges (generated from libu8ident), and p5 and p6 warn
about mixed scripts and confusables per the TR39 security profile, as in cperl.
The warnings name the source file and line. There is no NFC normalization yet.

# SQL

There is a third syntax now besides perl5 and perl6: SQL. `p2 --sql`,
`potion --sql` or any `.sql` script runs SQL statements the way the
`sqlite3` shell does: the same `a|b` list output, NULL as an empty field,
the same error messages (`Parse error near line 3: no such table: t` with
its `^--- error here` marker), the script goes on after an error and exits
with 1 at the end. The shell commands `.open FILE` and `.backend btree|sqlite`
work.

    $ p2 --sql -e "create table t(a); insert into t values (1),(2); select sum(a) from t;"
    3

SQL can also be embedded in perl5 code. `use sql { .. }` is a closure that
runs the statements when it is called; as a statement it runs at once. The
parameters of a statement are the perl variables of that name, wherever they
are: a lexical (`my`), an upvalue of a closure or a global (`our`, `$Pkg::x`).
They are resolved by the compiler, like any other variable, and bound as SQL
parameters, so there is no quoting and no SQL injection. A query returns an
iterator, any other statement the number of changed rows:

    use sql { CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, n REAL); };
    for my $name (qw(ann bob cy)) {
      my $n = length($name) * 1.5;
      use sql { INSERT INTO t (name, n) VALUES ($name, $n); };
    }
    my $min = 2;
    my $q = use sql { SELECT id, name FROM t WHERE id >= $min ORDER BY id };
    my $it = $q->();
    while (my $row = $it->next) { print join("|", @$row), "\n" }   # 2|bob, 3|cy
    my $again = $q->();
    my @rows = $again->all;         # the rows as array refs
    my $up = use sql { UPDATE t SET n = n * 2 WHERE name <> 'ann' };
    my $changed = $up->();          # 2

`:x` and `@x` parameters name the variable `x` too, errors die with the
sqlite message (`SQL error: no such table: t`), so `eval { }` catches them.

The statements run with sqlite3 when p2 is built with it. Without it, or with
`--sql-backend=btree`, they run with p2's own engine, `syn/sqlbt.c`: a SQL
parser and executor over disk B+trees. A database `NAME.db` is two files:
`NAME.db` is an append-only log of the catalog and the rows, `NAME.idx` holds
the B+trees in 4 KiB pages, one per table keyed by the rowid and one per index
keyed by (value, rowid). A missing or stale index file is rebuilt from the log.
The SQL is a useful subset: CREATE/DROP TABLE and INDEX (UNIQUE too), INSERT,
UPDATE, DELETE, SELECT with WHERE, GROUP BY, HAVING, DISTINCT, ORDER BY,
LIMIT/OFFSET, the usual operators and functions, the aggregates, DEFAULT,
sqlite's type affinity and comparison rules and its number formatting. A
WHERE on the rowid or an indexed column is a B-tree range, anything else a
scan. No joins, subqueries, triggers, views or transactions yet. The test
scripts have one expected output for both engines, recorded from the sqlite3
shell.

A first benchmark, 20000 single-row INSERTs into a file database with a
secondary index, then 5000 point queries by rowid, 5000 by the index, 500
range queries of 500 rows, 20 full scans with GROUP BY, and 5000 single-row
UPDATEs, each run as a script by `p2 --sql` (CPU seconds, best of 3, sqlite
with `synchronous=OFF` and `journal_mode=OFF`, as the B-tree engine does not
sync either):

| phase   | sqlite 3.54 | p2 btree |
|---------|------------:|---------:|
| insert  |       1.669 |    0.962 |
| point   |       0.217 |    0.124 |
| index   |       0.244 |    0.132 |
| range   |       0.071 |    0.138 |
| scan    |       0.102 |    0.242 |
| update  |       0.343 |    0.202 |

The B-tree engine wins on the many small statements, where sqlite pays for
its far more general prepare and its pager, and loses on scans and ranges,
where it copies every row out of its log while sqlite reads its pages in
place. In memory both are about the same, except for the full scans (0.08s
against 0.61s). The files are bigger: 0.96 MB log plus 3.0 MB index against
sqlite's 0.87 MB, as the index trees keep fixed size keys and leave the split
pages half full.

# The debugger and the REPL

`p2 -d` starts an interactive loop which evaluates perl5 code with readline
(GH #25), `potion` without arguments one for potion code. In the `p2 -d` loop
variables, arrays, hashes, subs and closures persist between lines, `local` is
restored at the end of an input, and unclosed brackets, quotes and heredocs
continue on the next line. `p2 -d file.pl` runs the instrumented VM and stops
before every line, with the commands `:s :n :c :b :B :bl :subs :classes
:methods` and `/r /l /u /v /p` to show the registers, locals, upvals, constants
and paths of the frame. See [doc/debugger.md](https://github.com/perl11/p2/blob/p2/doc/debugger.md).

    $ p2 -d
    p2 -d: q or ^D quits, h shows this help, any other line is evaluated as perl5, :subs ...
    >> 1+2
    => 3
    >> die "boom\n"
    boom
    >> q

# Concurrency

Not much new here. For the asynchronous IO via libuv (`lib/aio.c`) the
aio handles are pinned outside the GC heap and their callbacks rooted, and the
bundled libuv was bumped from the 13-year-old 1.2.1 mirror to 1.51.0 and then to
the 1.53 master. Continuations (callcc) work on Win64 and ARM64 now.
There are no OS threads yet; p2 behaves like a perl built without ithreads
(`require threads` dies). [INTERNALS](https://github.com/perl11/p2/blob/p2/doc/INTERNALS.md#the-threading-model-that-should-be-added)
describes the threading model that fits the existing code: one interpreter and
birth region per OS thread, a shared old region, values copied between
threads. The language level ideas (automatic threads, parallel loops,
`atomic` blocks, spawn/sync) are collected in
[doc/concurrency.md](https://github.com/perl11/p2/blob/p2/doc/concurrency.md),
and [doc/UCONTEXT.md](https://github.com/perl11/p2/blob/p2/doc/UCONTEXT.md) has
notes on the lwan coroutines.

# Types

The type system is still a design document,
[doc/types.md](https://github.com/perl11/p2/blob/p2/doc/types.md), unchanged
since 2015. As the README says, there are no type checks and type
optimizations yet. What works are the dynamic types of the perl6 multi
dispatch and `where` clauses above, and the separate Integer, Double and BigInt
number types of the VM.

# The build, platforms and CI

- CI on GitHub Actions: Linux with gcc and clang, macOS, Windows (MinGW,
  with a downloadable dist), FreeBSD, NetBSD and OpenBSD. `make test`
  runs the potion, p2, p5 and p6 tests, the roast5 and roast6 OK lists, the C
  backend and the REPL.
- Windows: `PN` is pointer-width on win64 and `PN_INT` 64 bit, the Win64 JIT
  calling convention, callcc on Win64, a mingw cross build, and the dlls are
  found next to the exe.
- The bundled dependencies are git submodules: libuv, libtommath, PCRE2,
  roast5 and roast6. macOS builds them without autotools.
- `p2` finds its `lib/` directory relative to its own location, so it runs
  from the checkout and from an installed prefix.
- The docs are markdown only now, built with pandoc and doxygen, and there are
  `potion.1` and `p2.1` manpages.

# What's next

From the TODOs in `AGENTS.md`, the README and the docs:

- the remaining roast5 failures: regex-eval (`(?{ })`, `(??{ })`), signal
  delivery, lexical subs, autovivification on reads,
- many more roast6 files: Sprintf, `Pair`, slips, `CATCH` rethrow and typed
  exceptions, the perl6 regex syntax in grammars and `s///`,
- user defined syntax extensions with the `Syntax` objects, as planned in
  [p2-extensions](https://github.com/perl11/p2/blob/p2/doc/p2-extensions.md),
- the ivar inline cache on ARM64, open ends of `--compile=c` (tailcalls,
  continuations),
- OS threads, and the type checker and optimizer.
- SQL: joins and subqueries in the B-tree engine, transactions, more of the
  sqlite3 shell commands, SQL from potion code.
