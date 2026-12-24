+++
date = "2026-12-24"
title = "cperl 5.32c"
tags = [ "cperl", "jit", "hash", "symtab" ]
+++

# Introduction

cperl is back. After four years of standstill (the last commit was in July 2022) the
[perl11/cperl](https://github.com/perl11/cperl) repository is unarchived and
under active development again, thanks to the sponsoring of **Anthropic** with
a Claude Ultra plan. Most of the work below was done in a few weeks with oh-my-pi
as pair programmer: reading the old WIP branches from 2016-2020, rebasing them,
finishing them, fixing the CI, benchmarking and writing the docs. Every change
went through the full test suite on 12 CI configurations.

This post describes the major new features of the upcoming **cperl 5.32.0c**.
See [STATUS](https://perl11.github.io/cperl/STATUS.html) and [perlcdelta](https://perl11.github.io/cperl/perlcdelta.html) for the full list.

# perl5 5.32.0

cperl is now based on perl5 5.32.0 ([#416](https://github.com/perl11/cperl/issues/416)),
including the upstream chained comparisons `0 < $x <= $y < 256` and the
Unicode operators `≤ ≥ ≠` ([#401](https://github.com/perl11/cperl/issues/401)),
and all the perl5 security fixes since then, see below.
It made no much sense to merge all of 5.34-5.44 into it, because perl5 development is still at glacial speed, and there was not much done. try/catch, their own attempt of classes, which make no sense at all without types, native booleans, `defer`/`finally`, `^^`, `for my ($k, $v)`, `0o` octals.

# Macros

Macros are already implemented in [p2](https://github.com/perl11/p2), see
below. cperl now has them too, as S06-style macros harmonized with perl5
([#261](https://github.com/perl11/cperl/issues/261)), with
`use experimental 'macros';`. A `macro` is a lexical sub which runs at
compile-time, when its call is parsed. It gets the syntax trees of its args, and
the call is replaced by the syntax tree it returns. A `quasi` block quotes code,
which is not run in the macro but returned as syntax tree. Inside a `quasi` the
code in backticks is run in the macro, and its value is spliced into the quoted
code: the syntax tree of a macro arg or of another `quasi`, or a plain value as
literal.

    use experimental 'macros';
    macro sq($x) { quasi { `$x` * `$x` } }
    print sq(7);                  # print 7 * 7;
    macro LOG($message) {
        quasi { print STDERR `$message` } if DEBUG;
    }

The macros are hygienic: the lexicals of the macro itself in a `quasi` are
captured as values, all other variables are looked up in the scope of the
caller.

    macro hygienic($ast) { my $x = 3; quasi { $x + `$ast` } }
    my $x = 4;
    print hygienic($x);           # 7

Operator macros are declared with a quoted symbol or a word and `:infix`,
`:prefix` or `:postfix`. An `:infix` macro for a builtin binary operator
replaces it in its lexical scope, others add new operators:

    macro '+' :infix ($l, $r) { quasi { `$l` . `$r` } }
    macro '!!' :postfix ($o) {
        quasi { die "undefined\n" unless defined `$o`; `$o` }
    }
    macro comet :infix ($l, $r) { quasi { `$l` . "<>" . `$r` } }

Not yet supported are `:circumfix` and `:postcircumfix` operators, the `quasi`
attributes `:ast`, `:lang` and `:unquote`, the `COMPILING::` pseudo-package and
the introspection of syntax trees. See
[perlcperl](https://perl11.github.io/cperl/perlcperl.html#Macros).

# p2: macros and natively compiled grammars

The sister project [p2](https://github.com/perl11/p2), the perl5 and perl6 frontends
on the potion VM with its jit, got the macros first, as planned since 2013 as
compile-time parser extensions (see the
[p2 extensions](https://github.com/perl11/p2/blob/master/doc/p2-extensions.md)).
The p6 frontend has perl6 macros with `quasi` and `{{{ }}}` unquotes, expanded when
the call is translated, with the arguments as syntax trees:

    use experimental :macros;
    macro twice($e) { quasi { {{{$e}}} + {{{$e}}} } }
    say twice(21);                 #=> 42
    macro scaled($a, $b) { quasi { {{{$a}}} * 10 + {{{$b}}} } }
    say scaled(1 + 1, 3) + 1;      #=> 24

The p5 frontend has operator macros: infix macros overriding the builtin
`+ - * / . == < > <= >=`, and new prefix, postfix and word or symbol infix user
operators.

p2 also compiles **perl6 grammars natively**. A `grammar NAME { token|rule|regex
R { ... } }` is translated at declaration time into a PEG grammar for greg, the
parser generator p2 uses for its own syntax, compiled with the C compiler into a
shared library, cached by the hash of its source in `.p2-syntax/`, loaded with
`dlopen` and bound to `NAME`. So a grammar runs as native C parser code, not
interpreted by a regex engine, and is only compiled again when it changes:

    use v6;
    grammar Calc {
        token TOP { <num> [ '+' <num> ]* }
        token num { <[0..9]>+ }
    }
    say Calc.parse("1+22+3") ?? "match" !! "no match"; #=> match

`parse` returns a match object tree with `.from` and `.to`, `$/` and `$<name>`,
with actions, `subparse`, `<.rule>`, `before`, `proto token` with
`op:sym<..>` alternatives, ratchet, the `~` goal operator, and grammar
inheritance with `grammar B is A`. It is a subset of perl6 grammars yet.
The same Syntax objects wrap the potion, p5 and p6 parsers, which is the base
for the dynamic syntax extensions planned for p2.

# The LLVM jit, perl -j

The old 2017 LLVM jit branch ([#220](https://github.com/perl11/cperl/issues/220))
did not even link anymore. It is now rewritten for current LLVM (15 to 22) with
the ORC LLJIT, as the new extension `jit`, which links to libLLVM and is only
loaded by the new switch `-j[N]`. A perl without `-j` does not load libLLVM, so
the startup is unchanged.

    ./Configure -des -Dusellvmjit
    perl -j  script.pl  # jit the subs after their first call, the main program, hot loops
    perl -j3 script.pl  # after 3 calls

It is a method jit: one LLVM function per sub or hot loop, which calls the same
pp functions for each op as the interpreter, but without the run loop dispatch.
The `op_next` and `op_other` branches become direct jumps, and the constant
fields of the ops are folded into the code. Sort blocks and regex code blocks,
which are run by nested run loops, are jitted too, and hot loops in subs called
only once are entered on-stack, with a counter on the loop back edge.

## Inlining with the bitcode

When clang of the same LLVM is found, `auto/jit/pp.bc` holds the LLVM bitcode of
`pp_hot.c`, `pp.c` and `pp_type.c` with the typed and native ops. With
`PERL_JIT_INLINE=1` the jit inlines the small pp functions (up to 100 LLVM
instructions, or `PERL_JIT_INLINE=N`), with the addresses of the ops and of
perl's globals as constants, and an O2 pass afterwards.

## The code cache

Loading the bitcode and compiling cost time. So with `PERL_JIT_CACHE=1` the jit
saves the compiled code of each optree as an object file in `.jitcache/` next to
the source file (or in the directory given), keyed by a hash of the perl, the
jit, LLVM, the CPU, the inlining and the ops. A warm-up run dumps the prejitted
code, and the later runs only load and link it, without live jitting:

    PERL_JIT_CACHE=1 PERL_JIT_INLINE=1 perl -j s.pl  # warm-up, dumps
    PERL_JIT_CACHE=1 PERL_JIT_INLINE=1 perl -j s.pl  # loads the code

The live code embeds the addresses of the ops and of perl's functions as
immediates. The cached code refers to them as relocations, resolved to the
same immediates by the linker when loaded, so it is as fast. Only directories
and files owned by the user and not writable by others are used, as the cached
files are loaded as code.

## Performance

It is not faster yet. Current CPUs predict the indirect calls of the
run loop very well, and the jitted code still calls the generic ops, which
handle all types of values. Instructions of a warm call in millions, counted
with the hardware counters, of the inlined live and cached code, and of the
first cold run with the startup and compiling, or loading the cache:

| benchmark | perl | -j live | -j cached | first: perl | live | cached |
|---|---:|---:|---:|---:|---:|---:|
| concat | 895 | 839 | 868 | 1791 | 2478 | 1772 |
| fib | 330 | 309 | 306 | 662 | 1391 | 648 |
| loop | 1566 | 1439 | 1491 | 3134 | 3615 | 3018 |
| loop int | 981 | 811 | 813 | 1964 | 2423 | 1662 |

The cached code is within 4% of the live code, and a cold run with the cache is
already faster than the interpreter. `loop int` uses the new native types, which
the jit inlines: 17% fewer instructions. The real speedup needs ops specialized
on the types of their values, which is the planned tracing jit.

# Native types

The old `feature/gh14-native-types` branch from 2020 is finished and merged
([#14](https://github.com/perl11/cperl/issues/14)). Expressions with the native
`int`, `uint` and `num` lexicals and numeric constants are compiled to native
ops, which pass raw unboxed values to each other on the stack, without SVs.
Native int and uint arithmetic wraps around on overflow, as in C.

    my int $s = 0;
    for my int $i (1..1000) { $s += $i * 2 }

**Natively typed arrays**: `my int @a`, `my uint @a`, `my num @a` and shaped
arrays like `my int @a[N]` store their values unboxed in one contiguous buffer,
without an SV per element. This is a massive memory win: 1e6 `int` elements
take about 8 MB instead of 33 MB, 4x less. Elements are only boxed when they
reach generic code; aliases such as `\$a[0]`, `foreach`, `map`/`grep` and sub
arguments go through a proxy which reads and writes the element, as for tied
arrays. Native element fetch and store, `push`/`pop`, the length and `$#a` stay
unboxed in native expressions, and numeric `sort` and `reverse` work in place on
the raw buffer. Native arrays have no undef elements, new elements are 0. They
cannot be tied or shared with `threads::shared`, and XS gets boxed values via
`av_fetch`, never the raw buffer. B::C and the bytecode compiler save them
natively too.

    my int @a = (1..1_000_000);   # 8 MB, not 33 MB
    my int $sum = 0;
    $sum += $a[$_] for 0..$#a;

**Native str**: `my str` lexicals use native str ops now: `eq`, `ne`, `lt`,
`gt`, `le`, `ge`, `cmp`, `length`, `ord`, the rvalue `substr`, `index` and
`rindex`, with `str` and native `int` arguments. A raw `str` is the string SV
itself, so these ops skip the checks for magic, overloading, references and
numbers, and their int results feed the native int ops directly. Assigning to
a `str` stringifies the value: `undef` becomes the empty string, a reference
warns.

    my str $s = "the quick brown fox ...";
    for my int $i (0 .. length($s) - 1) {
        $n++ if substr($s, $i, 1) eq "o";
    }

User-space instructions per iteration on an optimized build, against the same
code when `my str` was still a boxed `Str`:

|                                   | before | my str |        |
|-----------------------------------|-------:|-------:|-------:|
| `substr`/`eq` loop over 176 chars | 102402 |  80347 | -21.5% |
| `eq`, `ne`, `lt`, `index`, `length` |   1443 |   1168 | -19.1% |
| `my str $u = $s; .=; "<$u>"`      |   1223 |   1192 |  -2.5% |

Code without `str` lexicals runs the same instructions as before.

**Type origins** ([#415](https://github.com/perl11/cperl/issues/415)): every
type now knows where it came from: *declared* by the user, *inferred* by the
compiler, or a *hint*, observed at run-time and only used behind a guard which
falls back to the generic code. An inferred type is not treated as a promise
anymore. Passing an untyped variable, which was assigned from `Class->new`, to
a `Str` parameter now warns "should be Str (not inferred Class)" instead of
dying at compile-time, because the variable may hold something else by then.
The first hint is a polymorphic inline cache for multi subs, see below.

**The float fast path** ([#469](https://github.com/perl11/cperl/issues/469)):
this one is for untyped code. `+` and `*` on two non-integer floating point
numbers first tried to convert both arguments to integers, on every call,
which perl5 skips. perl 5.44 was faster than cperl on the nbody benchmark
because of that. With perl5's fast path back, float heavy code is up to 27%
faster.

**Type inference, `use types::infer`**
([#488](https://github.com/perl11/cperl/issues/488)): the native ops above need
declared types. The new XS extension `ext/types-infer` infers them, as `B::CC -O2`
does for compiled code (see the
[B::CC stalin post](/blog/bcc-o2-stalin.html)), but for the interpreter. With the
lexical pragma a hook runs on the pristine optree of each new sub, before the
inliner cache and the optimizer. It collects a set of types for every lexical
from all its assignments, to a fixpoint, and marks the ops which are proven
`int`, `num` or `str`. The optimizer then converts them to the native ops, and
arrays which only ever hold ints or nums to native arrays. Without the pragma
nothing changes, and the result with it must be the same as without: `num` is
only inferred where perl does not observe the difference to its integer
preferring arithmetic. `use types::infer 'float'` opts into the semantics of a
declared `num`.

    use types::infer;
    sub sum ($n) {
        my $s = 0;
        for my $i (0 .. $n) { use integer; $s += $i * 2 }
        $s
    }

Instructions in millions, on an optimized `-O2` build:

| | without | infer | | float | |
|---|---:|---:|---:|---:|---:|
| `perl -e1` | 1.94 | 2.58 | | 2.61 | |
| int loops | 218.7 | 194.1 | -11% | 194.1 | |
| `use integer` hash loop | 71.9 | 56.9 | -21% | 57.0 | |
| float loop with sqrt | 209.3 | 210.0 | | 127.8 | -39% |
| int and num arrays in subs | 389.8 | 269.5 | -31% | 254.1 | -35% |
| sieve, array of unknown size | 183.7 | 174.3 | -5% | 174.3 | |
| sum of a pushed array | 66.0 | 66.8 | | 66.8 | |
| nbody 2000 | 104.5 | 107.6 | +3% | 107.6 | |
| spectral-norm 60 | 79.5 | 80.5 | +1% | 80.5 | |

Loops over ints and arrays inside subs gain 11-35%, float code only with the
`float` option. nbody and spectral-norm gain nothing yet, they only pay for the
analysis: the inference is per sub, and their file-scope lexicals are captured
by subs. Types across sub calls, for arguments, return values and captured
lexicals, are the next step. Until then it stays on the
[feature/gh488-types-infer](https://github.com/perl11/cperl/tree/feature/gh488-types-infer)
branch.

# Subs, the inliner and the op cloner

The **sub inliner** ([#23](https://github.com/perl11/cperl/issues/23)) is finally
merged. Small subs, up to 10 ops, with `@_` only accessed via `$_[N]`, `shift`
or `pop`, without loops, calls, `caller`, `wantarray`, `goto`, `eval`, closures
or `state` vars, are inlined into their callers. The pristine optree of each new
sub is cloned into an inline cache by the new **op cloner**, which copies the
optree with all its `op_next`/`op_other` links and remaps the pad slots into the
caller's pad: named lexicals get hidden names, the targets new temps, and the
`@_` accesses are replaced by the arguments. Constants and lexical arguments are
aliased, all other arguments are evaluated once into hidden lexicals. Each
inlined call is guarded by the new `cvcheck` op, which checks that the glob still
holds the inlined sub, and otherwise does the original call, e.g. after Memoize,
a redefinition or `local *name`. `no inline;` disables it lexically, `-Dk` shows
the decisions.

The op cloner is also used by the new **loop unroller**. Small `foreach` loops
over constant ranges or lists, up to 8 iterations and 200 ops, are unrolled into
straight-line copies of the body. When the loop variable is only read, it
becomes a constant in each copy; otherwise each copy aliases its element. Each
copy keeps fresh `my` variables and undoes `local` per iteration. Loops with
`next`, `last`, `redo`, `goto`, labels, `continue` blocks, `eval`, closures,
`state` vars, sort blocks, regexes, `tr` or `split` are not unrolled, and
neither are range loops over `$_` or a modified loop variable, which got slower
when unrolled, as every copy needs a fresh value where the loop reuses one. The
original loop stays in the tree, never executed, so B::Deparse still prints it.
`no unroll;` disables it lexically, `-Dk` shows the decisions. A sub called from
an unrolled body can no longer leave the loop with `last` or `next`.

CPU time against `no unroll`, on an optimized build:

| loop | change |
|---|---:|
| 2 iterations, `$s += $i` | −60% |
| 4 iterations, `$s += $a[$i]` | −57% |
| 8 iterations, sum | −50% |
| 3 iterations, 2 statements | −48% |
| `qw` list, `$h{$x}++` | −47% |
| `my $t` in the body | −23% |
| `qw` list, aliased `my $x` | −6% |
| `$_` over a constant list | 0% |

The **contiguous op layout**, `-Duseoplinear`, on the
[feature/oplinear-2](https://github.com/perl11/cperl/tree/feature/oplinear-2)
branch, copies the ops of each sub,
format and the main program after compilation into one new slab, in execution
order: the main path first, then the branches and code blocks, and the never
executed ops last. The op structs and all pointers stay, so the pp functions, B,
B::C, the jit and XS modules are unchanged; every link is relocated, and a
verifier (`-Dk`) checks that nothing still points to an old op.
`PERL_OP_LINEAR=0` turns it off at run time. Same binary with and without, median
of 11 runs, from the hardware counters:

| case | instructions | cycles | L1d misses | dTLB misses |
|---|---:|---:|---:|---:|
| loop, 3M iterations | 0% | 0% | +9% | ~ |
| sub calls, fib(24) | 0% | +0.3% | −20% | ~ |
| method calls | 0% | 0% | −1% | ~ |
| regex, `s///`, `tr` | 0% | −0.2% | −1% | ~ |
| Pod::Text of perlfunc.pod | +0.9% | −1.5% | −10% | −9% |
| `perl -e1` | +0.3% | +1% | +1% | 0% |
| `perl -c` of mktables | +13% | +10% | +14% | +2% |

Larger programs get noticeably fewer data cache and TLB misses, but this does
not show up in the cycles on a Zen+, and compiling costs 10-13% more. So it is
not merged. It found an old core bug, which is fixed in master: a lone
`:prototype(...)` attribute was freed during sub creation, and then used by the
parser.

**Op pointer compression** ([#440](https://github.com/perl11/cperl/issues/440)),
on the [feature/op-compress](https://github.com/perl11/cperl/tree/feature/op-compress)
branch, is the other op layout experiment. An op is mostly pointers to other
ops, which are almost always nearby in the same slab. So the links (`op_next`,
`op_sibparent`, `op_first`, `op_last`, `op_other`, the loop targets) are stored
as 16-bit offsets relative to the op, scaled by the op alignment, with an
escape table for the rare far or unslabbed target. 8-bit offsets need too many
escapes. This saves 27% of the measured optree struct bytes. All the links go
through accessor macros now, `OpNEXT(o)` and `OpNEXT_set(o, p)`, which expand
to the plain field in a normal build.

But decoding `op_next` in the run loop is not free. In a second variant the
run-time links `op_next` and `op_other` stay absolute pointers, and only the
tree links are relative. Instructions against master (`-O2 -flto`, cachegrind):

| workload | all links relative | `op_next`, `op_other` absolute |
|---|---:|---:|
| fib | +7.9% | 0% |
| loop | +16.2% | 0% |
| hash | +7.3% | 0% |
| method calls | +5.0% | 0% |
| sort | +9.9% | 0% |
| Pod::Text | +4.2% | −0.3% |
| `perl -c` of mktables | +2.7% | +1.6% |

With absolute run-time links the interpreter runs the very same instructions
as master, the +5-16% were only the decoding. But then `BASEOP` and `LOGOP`
are 8 bytes larger again, and most of the memory win is gone: the peak RSS was
even 2-6% higher on the small workloads. So neither variant is worth merging,
and it stays an experiment. The accessor macros are the useful part, for the
next layout idea.

Many old bugs of subs and signatures are fixed:

* `goto &sub` into or between subs with signatures leaked the call depth, so
  100 calls of `goto &Test::More::ok` warned "Deep recursion" although nothing
  recursed. A `goto` to a running signature sub reused its lexicals, the
  caller's `@_` was not restored, and `goto` between two signature subs with
  more than one argument crashed ([#409](https://github.com/perl11/cperl/issues/409)).
* `goto &sub` from a signature sub to a sub without signature set the stack
  pointer of the signature call as `@_` of the caller, which corrupted `@_`.
* With `use feature 'signatures'` an empty `()` is an empty signature, not an
  empty prototype, as in perl5 ([#405](https://github.com/perl11/cperl/issues/405)).
* Return types of coretypes, as in `sub f () :int`, were ignored when the type
  was not used before.
* `Foo->import` without an import method left a freed dummy method in the
  stash, which namespace::autoclean and B saw as garbage
  ([#427](https://github.com/perl11/cperl/issues/427)).
* B::Deparse deparses `foreach` loops again ([#408](https://github.com/perl11/cperl/issues/408)).
* `$SIG{__DIE__}` handlers leaving via `goto &sub` recursed until they crashed
  (perl #123878).

# Classes and native classes

* Classes use the C3 mro by default now, with `next::method`, `next::can` and
  `maybe::next::method`, without `use mro` ([#312](https://github.com/perl11/cperl/issues/312)).
* **Native classes** ([#314](https://github.com/perl11/cperl/issues/314)):
  `class NAME :native`, `is repr(CStruct)`, `is repr(CUnion)` and
  `is repr(CPointer)` declare classes with mandatory native field types and the
  field layout of a C struct or union. Their objects are passed to extern subs
  as pointer to a C copy of their fields, which is copied back after the call;
  `ffi::sizeof` and `ffi::offsetof` return the C layout.

        use ffi;
        class Point :native { has int $x; has int $y; }
        extern sub memset(Point $p, int $c, size_t $n) :ptr;
        my $p = Point->new(1, 2);
        memset($p, 0, ffi::sizeof("Point")); # $p->x == 0

* **Multi dispatch** ([#16](https://github.com/perl11/cperl/issues/16)):
  `multi` subs and methods dispatch on their argument types now. A generated
  dispatcher selects the best candidate, left to right without backtracking:
  exact type, subclass via the C3 mro, near coretypes (`Int` for `Num`), an
  object with a `""` overload for `Str`, then `Scalar`, `Mu` and untyped.
  Multi methods merge the candidates along the mro of the invocant, so a
  subclass can add candidates to an inherited multi method, and roles compose
  theirs into the class.

        multi sub area (Int $side)        { $side * $side }
        multi sub area (Num $r)           { 3.14159 * $r * $r }
        multi sub area (Int $w, Int $h)   { $w * $h }

  Calls with declared argument types are bound to their candidate at
  compile-time. The others get the inline cache mentioned above: up to 4
  different argument types per call site skip the dispatcher.
* **Method combinations** ([#98](https://github.com/perl11/cperl/issues/98)):
  `:before`, `:after` and `:around` methods in classes and roles, the standard
  method combination of CLOS, without the Moose syntax. Around methods wrap the
  call, most specific first, each calling the next with `next::method`. Then
  the before methods run, most specific first, the primary method, and the
  after methods, least specific first. They also work around the selected
  candidate of a multi method. Only methods with combinations pay for it,
  plain method calls are as fast as before.

        class Account {
          has $balance = 0;
          method deposit ($amount) { $balance += $amount }
          method deposit ($amount) :before {
            die "negative amount\n" if $amount < 0;
          }
          method deposit ($amount) :after { $self->log("deposit $amount") }
        }

* `Mu::new` stored its arguments as aliases into the new object and shared the
  field defaults between all objects of a class; each object gets its own
  copies now. The field defaults and types are read from the class, not the
  current pad, so creating objects in subs, string evals or of classes from
  other files works.
* The ffi: lexical `my extern sub` and `state extern sub`, extern subs without
  arguments, `:symbol("SYM")`, proper argument and return type conversions, and
  package variables as `:native($lib)` arguments, which corrupted the outer pad
  with threads ([#22](https://github.com/perl11/cperl/issues/22)).

# SwissTable hashes

Google's [SwissTable](https://abseil.io/blog/20180927-swisstables)
([#378](https://github.com/perl11/cperl/issues/378)), as in my C version in
[rurban/ctl](https://github.com/rurban/ctl), is now available as two compile
options, both off by default:

* `-Dusehashswiss`: open addressing with SwissTable control bytes, one entry per
  slot of `HvARRAY`, 7 bits of the hash per slot in a separate control byte
  array, compared 16 at once with SSE2 on x86_64, or 8 at once with portable
  SWAR code on all other platforms, also on 32-bit. Tombstones on delete, a max.
  load of 7/8 and quadratic probing over groups. `HE`, `HEK` and the API stay
  the same, XS walking `HvARRAY` via `HeNEXT` still works.
* `-Accflags=-DPERL_HASH_SWISS_INLINE`: the slots of plain hashes hold the
  value, the hash and keys up to 8 bytes (4 on 32-bit) inline, without any `HE`
  allocation. Stashes keep `HE` slots. The `HE*` API returns temporary `HE`
  views of the slots, and `HvARRAY` is not available to XS anymore.

The CPU time in ns per operation, optimized builds, medians of
`Porting/bench-hash.pl`:

| case | keys | chained | swiss | inline |
|---|---|---:|---:|---:|
| insert | 1e3 | 154 | 191 | 109 |
| insert | 1e5 | 391 | 513 | 185 |
| insert | 1e6 | 568 | 1059 | 768 |
| hit | 1e5 | 123 | 102 | 109 |
| hit | 1e6 | 152 | 216 | 225 |
| miss | 1e6 | 144 | 116 | 97 |
| delete | 1e6 | 245 | 396 | 362 |
| iterate | 1e5 | 249 | 313 | 199 |
| wordcount | - | 112 | 122 | 104 |
| bytes/key | 1e6 | 106 | 110 | 53 |

The inline slots halve the memory of large hashes and make inserts into hashes
up to 1e5 keys 2x faster, and misses of large hashes 33% faster. But hits and
deletes of large hashes are slower than the old chained hashes, which already
had move-to-front collision lists and a 90% fill rate (see
[cperl hash tables](cperl-hash-tables.html)): with perl's indirection through
`SV`, `HE` and `HEK`, the control bytes are one more cache line, not one less.
So both stay opt-in for now.

# The flat symbol table

The oldest wish ([#127](https://github.com/perl11/cperl/issues/127), 2016): get
rid of the slow and huge hash of hashes for the symbol table. With
`-Dusesymtabflat` all symbols live in one global SwissTable, `PL_symtab`, keyed
by the full name `Pkg::name`. Stashes become virtual: they have no hash table of
their own anymore, all keyed operations on `%Foo::` go to the flat table, and
each stash only keeps the list of its own entries, so `keys %Foo::`, `each`, B
and the mro walks work unchanged. A fully qualified name like
`Foo::Bar::Baz::f` is found with one probe instead of one hash lookup per `::`
level. Each key is hashed once with the configured `PERL_HASH`, combined with
the hash of the package prefix.

I also evaluated letting the glob names point into the flat table and making it
a typed name table for method, stash, sub and mro names, to get rid of the
shared `PL_strtab` entries. Rejected: `HEK`s store their keys inline, and the
glob names already share their HEK with the stash entry, so the gain would only
be 16-24 bytes per name, for a big change including B::C. `PL_strtab` stays.
It is merged, but off by default.

The benchmark (`Porting/bench-symtab.pl`, optimized `-O2` builds, CPU time per
operation, median of 15 runs):

| case | default ns/op | flat ns/op | change |
|---|---:|---:|---:|
| `Foo::Bar::Baz::f()`, resolved at compile-time | 48.5 | 49.3 | +2% |
| `$A::B::C::D::x`, resolved at compile-time | 24.0 | 23.9 | 0% |
| `&{"Foo::Bar::Baz::f"}()` | 270.1 | 209.0 | -23% |
| `${"A::B::C::D::x"}` | 204.0 | 117.5 | -42% |
| `${"Foo::x"}` | 120.1 | 103.6 | -14% |
| `$Foo::Bar::Baz::{f}`, a stash entry | 65.8 | 80.8 | +23% |
| `->can("f")` | 375.6 | 409.0 | +9% |
| a method inherited over 3 levels | 113.7 | 155.4 | +37% |
| export, `*{"Imp::f"} = \&{"Exp::f"}` | 761.4 | 995.8 | +31% |
| compile, `eval` of a call and a variable | 7262 | 6966 | -4% |
| `keys %Many::`, per symbol | 74.2 | 57.7 | -22% |
| memory per symbol | 304 B | 327 B | +8% |
| `-MPOSIX -MData::Dumper -MStorable -e1` | 20.76 ms | 20.16 ms | -3% |
| `perl -e1` | 2.36 ms | 2.45 ms | +4% |

Symbolic references get much faster, the deeper the package the more, and so
do walks over a stash. Names resolved at compile-time are unaffected. But every
single-key lookup in a stash, as for `can`, inherited methods and the imports
of Exporter, now probes one big table instead of a small per-package hash,
which is slower, and each symbol needs 8% more memory. Method calls and imports
are much more common than symbolic references, so the flat symbol table stays
off by default.

# More language features

* Exact integer arithmetic with the compiler overflow builtins, now also on
  32-bit, fixing wrong results at the IV/UV limits ([#2](https://github.com/perl11/cperl/issues/2)).
* cperl versions with the `c` suffix are parsed everywhere: `use v5.32.0c`,
  `package Foo 1.0c`, `use Foo 1.0c` ([#211](https://github.com/perl11/cperl/issues/211)).
* Type checks of user classes on assignment under `use types`
  ([#247](https://github.com/perl11/cperl/issues/247)).
* Static read-only copy-on-write strings, `SVppv_STATIC`, as in perl5 blead,
  needed by the compiler ([#8](https://github.com/perl11/cperl/issues/8)).

# Security

All perl5 security fixes since 5.32.0 were checked against cperl. 18 applied and
are backported, among them CVE-2023-47038 (regcomp user-defined properties), the
threads working directory race CVE-2025-40909, the Windows `cmd.exe` path
CVE-2023-47039, pack size overflows, several regex and trie overflows, and fixes
in Storable, Socket, Encode, Archive::Tar, CPAN::Meta::YAML, libnet and Pod::Text.
The `tr///` heap overflow CVE-2024-56406 does not affect cperl: it was
introduced in perl 5.33.1 by a change cperl never took.

The bundled zlib is 1.4 (CVE-2018-25032), CPAN.pm (CVE-2023-31484) and
HTTP::Tiny (CVE-2023-31486) now verify TLS certificates by default, and the
jQuery in the Devel::NYTProf reports is updated.

# Bug fixes

All open bugs reported by other people were fixed, or documented where the fix
belongs elsewhere. Among them:

* the `perl -d` debugger: "Bizarre copy of CODE in block exit", XSLoader and
  DynaLoader returning freed values, signature subs breaking `shift` in main
  ([#360](https://github.com/perl11/cperl/issues/360));
* static perls and `perlcc --staticxs` work again
  ([#423](https://github.com/perl11/cperl/issues/423)), B::C with threads and
  DEBUGGING ([#172](https://github.com/perl11/cperl/issues/172));
* `getcwd` with paths longer than `PATH_MAX`
  ([#270](https://github.com/perl11/cperl/issues/270)), case-insensitive
  filesystems and microperl ([#424](https://github.com/perl11/cperl/issues/424)),
  `make install` man pages ([#429](https://github.com/perl11/cperl/issues/429)),
  the `-Dextras` endless loop ([#426](https://github.com/perl11/cperl/issues/426));
* `make install-base` and `install-nobase` for a debloated base installation
  ([#328](https://github.com/perl11/cperl/issues/328));
* the public headers are `-Wconversion` clean
  ([#203](https://github.com/perl11/cperl/issues/203)).

**CPAN.** I smoked the CPAN river, the most depended-on distributions, with
cperl 5.32. The failures were either real cperl bugs, which got tickets and
fixes in core (about 40, [#442](https://github.com/perl11/cperl/issues/442)
to [#483](https://github.com/perl11/cperl/issues/483)), or modules which
depend on perl5 internals or on things cperl is deliberately strict about:
hash pairs, names, the `'` package separator, no delete while iterating with
`each`, read-only `@ISA` after `base.pm`, the signature ops. Those got patches:
137 new patches and 115 new prefs files in
[rurban/distroprefs](https://github.com/rurban/distroprefs) this month, with
51 older prefs updated or limited to the versions they still apply to. It has
454 patches for 333 distributions now, from Moose, Mojolicious, Catalyst and
Dancer to Object::Pad, Future::AsyncAwait, Devel::Cover, Devel::NYTProf and
Sereal. They are on CPAN under `RURBAN/patches`, and the prefs are shipped with
cperl, so `cpan Coro` or `cpan Object::Pad` just work.

# CI

Travis is gone. Every push is now tested with GitHub Actions on linux default,
DEBUGGING, threads, quadmath, asan, the LLVM jit, the SwissTable variants,
miniperl, macOS, and Windows MSVC and mingw64. The actions are locked by commit
in a lockfile.

# What's next

* a tracing jit with type-specialized ops, the only way to make the jit really faster;
* a faster single-key lookup in the flat symbol table, to make it the default;
* ports of newer perl5 features: `builtin::`, stable booleans on top of
  `SVppv_STATIC`, `defer`/`finally`, `^^`, `for my ($k, $v)`, `0o` octals;
* and then the 5.32.0c release.

Thanks again to Anthropic for the sponsoring, which made this possible.
