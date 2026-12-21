+++
date = "2026-12-21"
title = "B::CC -O2: type inference and native arrays, Stalin style"
tags = [ "perlcc", "B::CC", "types", "stalin", "cperl" ]
+++

# Introduction

[B::CC](https://github.com/rurban/perl-compiler) is the optimizing backend of
perlcc. It compiles each perl sub into one C function, keeps the perl stack
at compile-time when it can, and compiles typed lexicals, `my int $i` and
`my num $d`, to C variables, so that their arithmetic is done in C without
any SV. The problem was always the types. Nobody writes `my num $dx` in perl,
and the old `$dx_d` naming hack was even worse.

So it came handy when Felix announced he fixed
[Stalin](https://codeberg.org/Bunny351/stalin) recently, Jeffrey Mark
Siskind's legendary whole-program optimizing Scheme compiler. Scheme
has the same problem as perl: every value is boxed, every operation
checks the types at run-time. Stalin removes most of the boxes and
checks with one whole-program analysis. This uses the same trick as I
proposed to Pony some time ago, to carry all possible types for every
type, in two passes, and when it converges to a single type, infer
that. Also for arrays, when every element of the array converge to a
single type, in all getters and setters.

B::CC -O2 now has this analysis, `-ftype-infer`, as flow analysis on the perl
optree, and with it *native arrays*: lexical arrays of numbers, which are
compiled to plain C arrays of doubles. nbody got 3.3x faster than with the
previous B::CC -O2, and 6.5-9.8x faster than perl.

# Stalin's flow analysis

Stalin's central pass is a whole-program, flow-insensitive *type-set*
analysis (0CFA-style). Every expression and every variable gets a set of
abstract types. The sets only grow, by a few monotone "assert" procedures:
`assert-member!` adds a type to a set, `assert-subset!` adds all types of one
set to another. When a set changes, the dependent expressions are pushed to
a worklist: the parent of an expression, or all references of a variable.
The analysis runs the inference rule of each expression from the worklist,
until no set changes anymore. It terminates, because the sets only grow and
the universe of types is finite.

The type sets are red-black trees of types, keyed by the type index. After
the fixpoint, a variable whose set has only one type gets the C type of
this type, a flonum a `double`. And a vector gets a C array of the C type
of its element type set, `{unsigned length; double element[1];}` for a
vector of flonums.

# The type sets in B::CC

B::CC does the same per sub, on the optree. The types are `undef`, `bool`,
`int`, `num`, `str` and `any`, and one reference type per allocating op
(`aref@op`, `href@op`, ...). Each op and each lexical gets a type set,
`B::CC::TypeSet`.

Stalin's red-black trees are not needed here. Its universe of types is
large: every lambda, closure and allocation site is a type, and its sets
of procedures and structures can be big. In B::CC almost every set has 1
to 3 of the 6 fixed types. So a type set is a bitset of the type indices,
a `vec()` string: `has` and `insert` are a single `vec`, and the members
come out in ascending order, so the generated C is deterministic. In a
micro-benchmark of the set operations it was 1.6x faster than a first
version with left-leaning red-black trees, with a fifth of the code.

The rules are simple:

* a constant has the type of its value
* a lexical gets the types of all values assigned to it, by `sassign`,
  `padsv_store`, as target of an op (`$x = $a + $b`), by an assignment op
  (`$x += 1`), by `++` and `--`
* `+ - * /` result in `num`, as B::CC does them in C doubles, the integer ops
  and `%` in `int`, the comparisons in `bool`, `and`/`or`/`?:` in the types of
  their branches
* the result of every other op is `any`

And then the most important rule: `any` is also the type of every lexical
which may be changed behind the back of the compiled function. As lvalue of
any other op: a sub argument (`$_[0]` aliases it), a reference (`\$x`), `tie`,
a list assignment, a loop variable, `=~` with its `pos` magic. Captured by a
closure, a named sub, a format or a sort block. In a sub with a string eval.
So tied and magical data is never typed, the analysis has to prove that no
magic can be attached.

A lexical with only `{int}` is compiled as `int`, with `{int,num}` as `num`.
`-Dy` shows the type sets in the generated C:

```c
	/* flow type $e: {num} => num */
	/* flow type $dx: {num} => num */
	/* flow type $distance: {int,num} => num */
	/* flow type $dt: {any} */
```

`$dt` is a sub argument, `my $dt = $_[0];`. Sub calls are not followed yet,
their arguments and results are `any`.

## `my $x;` is not undef

The first version typed only half of nbody. Its temporaries are declared as

```perl
my ($dx, $dy, $dz, $distance);
```

so every type set got `undef`, `{undef,num}`, and stayed boxed. Stalin's
analysis is flow-insensitive, but this case needs only a tiny bit of flow:
the `undef` of a declaration is never read, if the next statement of the
same sequence which accesses the lexical only assigns to it, from a value
which does not depend on it. Every path to a later use passes this
assignment: a loop runs the declaration again, `next`, `last`, `redo`,
`return` and `die` leave the scope. Only `goto` could jump over the
assignment, so a sub with a `goto` keeps the `undef`.

# Native arrays

Stalin unboxes the vectors with a single element type. nbody, the
[n-body benchmark](https://benchmarksgame-team.pages.debian.net/benchmarksgame/description/nbody.html),
keeps the planets in seven lexical arrays of numbers, filled in a BEGIN
block:

```perl
my (@xs, @ys, @zs, @vxs, @vys, @vzs, @mass, $last);
BEGIN {
  @xs = (0, 4.84143144246472090e+00, ...);
  ...
}
```

and its unrolled loops access them only with constant indices:

```perl
      $dx = $xs[0] - $xs[1];
      ...
      $vxs[0] -= $dx * $mm2;
```

Each `$xs[0]` was a call to `pp_aelemfast_lex`, which pushes the element SV,
and each store a `sv_setnv`. And every pp call forces B::CC to write all its
C variables back to their SVs, and to reload them afterwards.

A lexical array can be a C array, if *all* accesses to it are known. This
can only be proven for the whole program, so this is the first whole-program
analysis in B::CC, as in Stalin:

1. All functions which may run: main, the subs of all packages, INIT and END
   blocks, the closures and lexical subs in their pads, and the outer subs.
   With the string evals which defined nbody's subs, finished, and the BEGIN
   block, which do not run anymore.
2. The candidates: lexical arrays which hold only numbers at compile-time,
   without magic, whose refcount is the number of these pads. So nobody else
   holds a `\@xs`. The captured lexicals of a closure prototype are resolved
   through its outer subs, its pad has no value for them before it is
   cloned.
3. All their uses: the declaration, and elements with a constant index
   within the array: read, assigned to, or changed by a numeric assignment
   op. Not `$#xs`, not `$xs[$i]`, not a slice, not a sub argument, not a
   reference, not a string eval in this or an inner sub.
4. The element types: one type set per array, shared by all functions. A
   load has its types, a store adds the types of the value. The functions
   are inferred until no element type set changes anymore.

An array whose elements stay `{int,num}` becomes a static C array:

```c
static NV native1[5] = { 0, 4.8414314424647209, 8.3433667182445799, 12.894369562139131, 15.379697114850917 };
static NV native7[5] = { 39.478417604357432, 0.037693674870389493, ... };
```

`-Dy` says why an array is not native:

```c
	/* native array @xs: {int,num} => NV[5] */
	/* native array @arg: {int,num} (multideref) */
	/* native array @len: {int,num} (padav) */
	/* native array @clo: {int,num,str} */
	/* native array @ref: {int,num} (lvalue in srefgen) */
```

# The generated C

This is nbody's inner loop now, the code for one pair of planets in
`advance`. No SV, no pp call, no perl stack:

```c
	rnv0 = native1[1];
	lnv0 = native1[0];	/* subtract */
	d5_dx = lnv0 - rnv0;
	...
	d20_tmp = lnv0 + rnv0;
	lnv0 = d20_tmp;	/* sqrt */
	if (lnv0 < 0.0) DIE(aTHX_ "Can't take %s of %" NVgf, "sqrt", lnv0);
	d8_distance = Perl_sqrt(lnv0);
	...
	d23_tmp = lnv0 * rnv0;
	rnv0 = d23_tmp;
	lnv0 = d1_dt;	/* divide */
	d9_mag = lnv0 / rnv0;
	rnv0 = d9_mag;
	lnv0 = native7[0];	/* multiply */
	d2_mm = lnv0 * rnv0;
	rnv0 = d9_mag;
	lnv0 = native7[1];	/* multiply */
	d3_mm2 = lnv0 * rnv0;
	rnv0 = d3_mm2;
	lnv0 = d5_dx;	/* multiply */
	d29_tmp = lnv0 * rnv0;
	native4[0] = (NV)(native4[0] - d29_tmp);
	rnv0 = d2_mm;
	lnv0 = d5_dx;	/* multiply */
	d31_tmp = lnv0 * rnv0;
	native4[1] = (NV)(native4[1] + d31_tmp);
```

`sqrt` is inlined too, if its argument is a C number, which cannot be an
object with overloading. Before, this was:

```c
	PL_op = &op_list[221];
	PUTBACK; PL_op = Perl_pp_aelemfast_lex(aTHX); SPAGAIN;
	PUTBACK; PL_op = Perl_pp_aelemfast_lex(aTHX); SPAGAIN;
	rnv0 = POPn;
	lnv0 = POPn;	/* subtract */
	d5_dx = lnv0 - rnv0;
	sv_setnv(PL_curpad[5], d5_dx);
	...
	sv_setnv_mg(PL_curpad[16], d16_tmp);
	sv_setnv_mg(PL_curpad[17], d17_tmp);
	sv_setnv_mg(PL_curpad[18], d18_tmp);
	sv_setnv_mg(PL_curpad[19], d19_tmp);
	sv_setnv_mg(PL_curpad[20], d20_tmp);
	EXTEND(sp, 1);
	PUSHs((SV*)PL_curpad[20]);
	PUTBACK; PL_op = Perl_pp_sqrt(aTHX); SPAGAIN;
	d5_dx = SvOK(PL_curpad[5]) ? SvNV(PL_curpad[5]) : 0;
```

`$lex[const]` is now inlined with every -O level, not only for native
arrays.

# Benchmarks

nbody 500000 and spectral-norm 1200, user CPU seconds, best of 3, on
non-threaded cperl 5.32.0 and perl 5.44.0, compiled with `cc_harness`
(gcc -O2), each run only with a load average below 2. Both are in B::C as
`t/nbody.pl` and `t/spectralnorm.pl`, and are tested by `t/cc_bench.t`.
"CC before" is -O2 of the previous version, with `-ftype-infer` for the
lexicals, but without the native arrays, the inlined `$lex[const]` and
`sqrt`, and the bug fixes below. The other columns are the new version.

| | perl | CC before | CC -O1 | CC -O2,-fno-type-infer | CC -O2 |
|---|---|---|---|---|---|
| cperl5.32.0-nt nbody | 4.81 | panic | 1.11 | 1.12 | **0.49** |
| cperl5.32.0-nt spectral-norm | 4.66 | panic | 2.85 | 2.78 | **2.55** |
| perl5.44.0-nt nbody | 3.62 | 1.86 | 1.75 | 1.71 | **0.56** |
| perl5.44.0-nt spectral-norm | 4.09 | panic | 2.83 | 2.76 | **2.60** |

nbody with -O2 is 9.8x faster than interpreted cperl and 6.5x faster than
interpreted perl 5.44, and 3.3x faster than the previous B::CC -O2. Most of
it is `-ftype-infer` with the native arrays: 2.3x (cperl) and 3.1x (perl5)
faster than `-O2,-fno-type-infer`. The rest is from the inlined `$lex[const]`
and `sqrt`: the new -O2 without any inference, 1.71 seconds on perl5, is
already faster than the previous -O2 with typed lexicals, 1.86 seconds.

Interpreted, perl 5.44 is faster than cperl 5.32 on both. Compiled, cperl
is faster on nbody, at every -O level. spectral-norm is about the same on
both.

spectral-norm gains less, 1.6-1.8x over perl. Its inner loop calls a sub,
`eval_A($i, $_)`, through `pp_entersub`. Its arguments and its result are
`any` until the analysis follows the calls.

# Bugs found on the way

Benchmarks are good tests. The previous B::CC could not run spectral-norm
at all, and nbody not with cperl:

* The value of a block was pushed after `pp_leave`, which had already cleared
  its lexicals. `map { my $s = 7; $s } ...` returned empty values, and
  spectral-norm `NaN` with -O1.
* With -O2 a delayed `FREETMPS` before `pp_mapstart` freed the list of the
  map, `map { ... } 0 .. $#_`: `panic: attempt to copy freed scalar`.

And with cperl every `for (1 .. $n)` died with `panic: pp_iter, type=6`.
cperl specializes the `iter` op at run-time to the iterator of the loop type,
`iter_lazyiv`, by changing its `op_ppaddr` in `enteriter`. B::CC called the
generic `pp_iter` directly. It now calls the `op_ppaddr` of the op.

# What's next

Stalin goes much further. Its analysis follows the calls, with the type sets
of the arguments and the results, and it clones a procedure called with
different types (polyvariance). B::CC does not follow sub calls yet: `$dt`
in `advance(0.01)` stays `any`. With the call graph the native arrays could
also be extended to arrays with variable indices, with a bounds check, to
`$#xs` and to arrays filled at run-time.

The code is in the [flow-analysis
branch](https://github.com/rurban/perl-compiler/tree/flow-analysis) of B::C,
see `perldoc B::CC`, sections `flow_analysis` and `native_analysis`, and the
Stalin docs in
[stalin/doc](https://codeberg.org/Bunny351/stalin/src/branch/master/doc),
esp. [03-flow-analysis.md](https://codeberg.org/Bunny351/stalin/src/branch/master/doc/03-flow-analysis.md).
